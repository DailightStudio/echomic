package com.dailightstudio.echomic

import android.app.ActivityManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build
import androidx.core.content.ContextCompat
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import java.io.File
import java.nio.ByteBuffer
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * Bridges the Dart MethodChannel to the native Oboe engine via JNI.
 */
class AudioEnginePlugin : FlutterPlugin, MethodCallHandler {

    private lateinit var channel: MethodChannel
    private lateinit var eventChannel: EventChannel
    private lateinit var appContext: Context

    private var eventSink: EventChannel.EventSink? = null
    private var pollingHandler: android.os.Handler? = null
    private var expectedRunning = false

    // Recording state seen by the poll loop; a flip emits a 'record' event.
    private var lastRecording = false
    private var lastRecordingPath: String? = null

    // Speaker mode as the poll loop last saw it. Native switches mode on its
    // own thread ~300 ms after a route change and sends nothing when done, so
    // a flip here emits the 'route' event the UI needs to re-apply the cap.
    private var lastSpeakerAecActive = false

    // Fires just before the active output route disappears (e.g. wired
    // headset unplugged) and audio would otherwise fall back to the
    // built-in speaker -- switch to speaker (AEC) mode, or with the policy
    // off stop immediately instead of letting the native ErrorDisconnected
    // auto-reconnect land on the speaker and howl into the still-open mic.
    private var noisyReceiver: BroadcastReceiver? = null

    // Pushes a 'route' event whenever an output device comes or goes so the
    // UI can re-evaluate speaker/wired/bluetooth hints without polling.
    private var deviceCallback: AudioDeviceCallback? = null

    // Why the engine last stopped on its own ("unplug"); null after a user
    // stop. Attached to the running:false event so the UI can say what happened.
    private var stopReason: String? = null

    // Dart-owned policy ("스피커 모드 자동"): when true, the native engine runs
    // the VoiceCommunication (platform AEC) input whenever the output is the
    // built-in speaker. Native owns the actual mode switch.
    private var speakerAecPolicyAuto = true

    // MR state as the poll loop last saw it (state 4 = loaded but unusable at the stream rate -> one
    // {type: mr, error: unsupportedRate} event per entry), and the 1 s tick that refreshes the
    // recording delay from the live stream latencies.
    private var lastMrState = 0
    private var pollTick = 0

    // MR transport methods (decoder thread, audio focus, Dart-facing calls): MrController.kt.
    private val mrNative = object : MrNative {
        override fun load(fileRate: Int, durationMs: Long) = nativeMrLoad(fileRate, durationMs)
        override fun unload() = nativeMrUnload()
        override fun setPlaying(on: Boolean) = nativeMrSetPlaying(on)
        override fun setVolume(v: Float) = nativeMrSetVolume(v)
        override fun beginSeek(ms: Long) = nativeMrBeginSeek(ms)
        override fun freeFrames() = nativeMrFreeFrames()
        override fun isRunning() = nativeIsRunning()
        override fun push(buf: ByteBuffer, frames: Int, ch: Int) = nativeMrPush(buf, frames, ch)
        override fun markEnd() = nativeMrMarkEnd()
        override fun positionMs() = nativeMrPositionMs()
        override fun state() = nativeMrState()
        override fun endCount() = nativeMrEndCount()
    }
    private val mrLazy = lazy {
        MrController(appContext, mrNative, ::nativeIsRunning, ::nativeIsRecording) { eventSink?.success(it) }
    }
    private val mr by mrLazy

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL)
        channel.setMethodCallHandler(this)

        eventChannel = EventChannel(binding.binaryMessenger, EVENT_CHANNEL)
        eventChannel.setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                eventSink = events
                startPolling()
                registerDeviceCallback()
            }

            override fun onCancel(arguments: Any?) {
                eventSink = null
                stopPolling()
                unregisterDeviceCallback()
            }
        })
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
        stopPolling()
        unregisterDeviceCallback()
        eventSink = null
        endSession()
        if (mrLazy.isInitialized()) mr.shutdown()  // never create a transport just to close it
    }

    override fun onMethodCall(call: MethodCall, result: Result) {
        when (call.method) {
            "start" -> {
                // Start tapped, then the app left before Dart's setters
                // finished: Android would refuse the microphone FGS, and the
                // mic must not run without it. Say so instead of "failed".
                if (!inForeground()) {
                    result.error(ERR_BACKGROUND, "app is not in the foreground", null)
                    return
                }
                stopReason = null
                applyDesiredMode()
                val ok = nativeStart()
                if (ok) {
                    try {
                        EchoMicForegroundService.start(appContext)
                    } catch (e: Exception) {
                        android.util.Log.w("AudioEnginePlugin", "mic FGS refused", e)
                        nativeStop()
                        result.error(ERR_BACKGROUND, "foreground service refused", null)
                        return
                    }
                    expectedRunning = true
                    EchoMicForegroundService.onStopFromNotification = { endSession(reason = "user") }
                    EchoMicForegroundService.onForegroundRefused = { endSession(reason = ERR_BACKGROUND) }
                    registerNoisyReceiver()
                }
                result.success(ok)
            }
            "stop" -> {
                endSession()
                result.success(null)
            }
            "routeInfo" -> result.success(routeInfo())
            "setGain" -> {
                val gain = (call.argument<Double>("gain") ?: 1.0).toFloat()
                nativeSetGain(gain)
                result.success(null)
            }
            "setEchoDelay" -> {
                val delayMs = (call.argument<Double>("delayMs") ?: 0.0).toFloat()
                nativeSetEchoDelay(delayMs)
                result.success(null)
            }
            "setEchoFeedback" -> {
                val feedback = (call.argument<Double>("feedback") ?: 0.0).toFloat()
                nativeSetEchoFeedback(feedback)
                result.success(null)
            }
            "setEchoTone" -> {
                val tone = (call.argument<Double>("tone") ?: 0.0).toFloat()
                nativeSetEchoTone(tone)
                result.success(null)
            }
            "setReverbMix" -> {
                val wet = (call.argument<Double>("mix") ?: 0.0).toFloat()
                nativeSetReverbWet(wet)
                result.success(null)
            }
            "setMasterVolume" -> {
                val gain = (call.argument<Double>("volume") ?: 1.0).toFloat()
                nativeSetMasterGain(gain)
                result.success(null)
            }
            "setGateThreshold" -> {
                val db = (call.argument<Double>("db") ?: -40.0).toFloat()
                nativeSetGateThreshold(db)
                result.success(null)
            }
            "setEQBand" -> {
                val band = call.argument<Int>("band") ?: 0
                val gainDb = (call.argument<Double>("gainDb") ?: 0.0).toFloat()
                nativeSetEQBand(band, gainDb)
                result.success(null)
            }
            "setBoost" -> {
                val enabled = call.argument<Boolean>("enabled") ?: true
                nativeSetBoost(enabled)
                result.success(null)
            }
            "setFrequencyShift" -> {
                val enabled = call.argument<Boolean>("enabled") ?: true
                nativeSetFrequencyShift(enabled)
                result.success(null)
            }
            "setSpeakerAec" -> {
                speakerAecPolicyAuto = call.argument<Boolean>("enabled") ?: true
                applyDesiredMode()
                result.success(null)
            }
            "setAutotuneHold" -> {
                nativeSetAutotuneHold(call.argument<Boolean>("on") ?: false)
                result.success(null)
            }
            "setPitchMonitor" -> {
                nativeSetPitchMonitor(call.argument<Boolean>("on") ?: false)
                result.success(null)
            }
            "recordingsDir" -> result.success(recordingsDir().absolutePath)
            "startRecording" -> {
                val dir = recordingsDir()
                if (!RecordingFiles.hasFreeSpace(dir)) {
                    result.error("disk_full", "Less than 200 MB free", null)
                    return
                }
                val stem = SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(Date())
                // 1 s resolution + native "wb" truncation: never reuse a name.
                val path = RecordingFiles.uniqueFile(dir, stem).absolutePath
                val ok = nativeStartRecording(path, MAX_RECORD_SECONDS, RecordingFiles.STOP_FREE_BYTES)
                if (ok) lastRecordingPath = path
                result.success(ok)
            }
            "stopRecording" -> {
                nativeStopRecording()
                result.success(null)
            }
            // Debug builds only: 10 s of 440 Hz at 44.1 kHz through the MR transport (as a PcmSource),
            // to check the mix and the latency-aligned recording without an imported file.
            "mrDebugTone" -> {
                if ((appContext.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) == 0) {
                    result.notImplemented()
                } else if (!nativeIsRunning()) {
                    result.error("not_running", "engine is not running", null)
                } else {
                    mr.debugTone { result.success(it) }
                }
            }
            else -> if (!mr.onMethodCall(call, result)) result.notImplemented()
        }
    }

    private fun startPolling() {
        stopPolling()  // ensure a single polling loop even on repeated onListen
        lastSpeakerAecActive = false
        lastMrState = 0
        pollTick = 0
        pollingHandler = android.os.Handler(android.os.Looper.getMainLooper())
        val runnable = object : Runnable {
            override fun run() {
                val sink = eventSink ?: return
                val running = nativeIsRunning()
                // 상태 변화 감지: 시작을 기대했으나 엔진이 멈춘 경우
                if (expectedRunning && !running) {
                    // Native died on its own (e.g. a failed input read/
                    // reconnect) without going through stop(): the FGS
                    // notification would otherwise outlive the engine.
                    endSession(reason = "engine")
                }
                // Mode switch finished: tell the UI (same 'route' event).
                val aecActive = running && nativeIsSpeakerAecActive()
                if (aecActive != lastSpeakerAecActive) {
                    lastSpeakerAecActive = aecActive
                    emitRoute()
                }
                // 레벨 이벤트
                val mrState = nativeMrState()
                if (running) {
                    val rms = nativeGetRmsLevel()
                    val level = mutableMapOf<String, Any>(
                        "type" to "level",
                        "rms" to rms.toDouble(),
                        "hz" to nativeGetPitchHz().toDouble(),
                    )
                    if (mrState != 0) {
                        level["mrPos"] = nativeMrPositionMs()
                        level["mrState"] = mrState
                    }
                    sink.success(level)
                    if (++pollTick % 20 == 0) nativeMrUpdateDelay()  // ~1 s
                }
                if (mrState == 4 && lastMrState != 4) {
                    sink.success(mapOf("type" to "mr", "error" to "unsupportedRate"))
                }
                if (mrLazy.isInitialized()) mr.onPoll(mrState)  // every tick: MrPlayState needs each reading
                lastMrState = mrState
                // 녹음 상태 변화: native stops it on its own (cap, engine stop)
                val recording = nativeIsRecording()
                if (recording != lastRecording) {
                    lastRecording = recording
                    sink.success(
                        if (recording) mapOf("type" to "record", "recording" to true, "path" to lastRecordingPath)
                        else mapOf(
                            "type" to "record",
                            "recording" to false,
                            "path" to lastRecordingPath,
                            "durationMs" to nativeRecordingDurationMs(),
                            "reason" to nativeRecordingStopReason(),
                        )
                    )
                }
                pollingHandler?.postDelayed(this, 50)
            }
        }
        pollingHandler?.post(runnable)
    }

    private fun recordingsDir(): File = RecordingFiles.dir(appContext)

    private fun stopPolling() {
        pollingHandler?.removeCallbacksAndMessages(null)
        pollingHandler = null
    }

    /**
     * The one way a session ends: engine, foreground service, noisy receiver.
     * [reason] non-null tells Dart it ended without Dart asking
     * ("user" = 정지 in the notification, "interrupted" = unplug/engine death).
     */
    private fun endSession(reason: String? = null) {
        nativeStop()
        mr.onSessionEnd()
        expectedRunning = false
        EchoMicForegroundService.onStopFromNotification = null
        EchoMicForegroundService.onForegroundRefused = null
        EchoMicForegroundService.stop()
        unregisterNoisyReceiver()
        // reason == null: user-initiated stop (Dart already knows). Otherwise tell Dart why,
        // in the same event shape iOS sends ('unplug' | 'interruption' | other).
        stopReason = reason
        if (reason != null) eventSink?.success(stateStoppedEvent())
    }

    private fun inForeground(): Boolean {
        val info = ActivityManager.RunningAppProcessInfo()
        ActivityManager.getMyMemoryState(info)
        return info.importance <= ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND
    }

    // --- Route falls back to the speaker: switch to speaker (AEC) mode, or
    // stop when the policy is off (fix: unplug-> howl) ---
    private fun registerNoisyReceiver() {
        if (noisyReceiver != null) return
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                // The departing device is still listed at this point, and the
                // fallback may be Bluetooth, not the speaker: re-decide from
                // the device list once it is gone.
                if (speakerAecPolicyAuto) {
                    android.os.Handler(android.os.Looper.getMainLooper())
                        .postDelayed({ if (expectedRunning) applyDesiredMode() }, 300)
                } else endSession(reason = "unplug")
            }
        }
        ContextCompat.registerReceiver(
            appContext,
            receiver,
            IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY),
            ContextCompat.RECEIVER_NOT_EXPORTED
        )
        noisyReceiver = receiver
    }

    private fun stateStoppedEvent(): Map<String, Any> {
        val event = mutableMapOf<String, Any>("type" to "state", "running" to false)
        stopReason?.let { event["reason"] = it }
        return event
    }

    // --- Output route (speaker / wired / bluetooth) + latency for the UI ---
    private fun outputKind(): String {
        val am = appContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        // Wired wins over BT (that is how the platform routes when both are
        // attached); anything attached beats the built-in speaker.
        var hasWired = false
        var hasBt = false
        for (d in am.getDevices(AudioManager.GET_DEVICES_OUTPUTS)) {
            when (d.type) {
                AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
                AudioDeviceInfo.TYPE_USB_HEADSET, AudioDeviceInfo.TYPE_USB_DEVICE -> hasWired = true
                AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> hasBt = true
                else -> if (Build.VERSION.SDK_INT >= 33 &&
                    (d.type == AudioDeviceInfo.TYPE_BLE_HEADSET || d.type == AudioDeviceInfo.TYPE_BLE_SPEAKER)) hasBt = true
            }
        }
        return if (hasWired) "wired" else if (hasBt) "bluetooth" else "speaker"
    }

    private fun applyDesiredMode() {
        val kind = outputKind()
        // Same order as AudioEngine::Route; the route keys the remembered MR recording delay.
        nativeSetOutputRoute(when (kind) { "speaker" -> 0; "wired" -> 1; "bluetooth" -> 2; else -> 3 })
        nativeSetSpeakerAec(speakerAecPolicyAuto && kind == "speaker")
    }

    private fun routeInfo(withLatency: Boolean = true): Map<String, Any> {
        val info = mutableMapOf<String, Any>("output" to outputKind())
        info["mode"] = if (nativeIsSpeakerAecActive()) "speaker_aec" else "raw"
        if (withLatency) {
            val latency = nativeGetLatencyMs()
            if (latency >= 0) {
                info["latencyMs"] = latency
                info["latencyEstimated"] = nativeIsLatencyEstimated()
            }
        }
        return info
    }

    private fun emitRoute() {
        val sink = eventSink ?: return
        val event = mutableMapOf<String, Any>("type" to "route")
        // No latency here: the new output kind would be paired with the OLD streams' reading (they reopen
        // ~300 ms later via the restart debounce / scheduleModeSwitch). The UI polls routeInfo once settled.
        event.putAll(routeInfo(withLatency = false))
        sink.success(event)
    }

    private fun registerDeviceCallback() {
        if (deviceCallback != null) return
        val am = appContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val cb = object : AudioDeviceCallback() {
            override fun onAudioDevicesAdded(added: Array<out AudioDeviceInfo>?) = pushRoute()
            override fun onAudioDevicesRemoved(removed: Array<out AudioDeviceInfo>?) = pushRoute()
            private fun pushRoute() {
                applyDesiredMode()
                emitRoute()
            }
        }
        am.registerAudioDeviceCallback(cb, android.os.Handler(android.os.Looper.getMainLooper()))
        deviceCallback = cb
    }

    private fun unregisterDeviceCallback() {
        deviceCallback?.let {
            (appContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager).unregisterAudioDeviceCallback(it)
            deviceCallback = null
        }
    }

    private fun unregisterNoisyReceiver() {
        noisyReceiver?.let {
            appContext.unregisterReceiver(it)
            noisyReceiver = null
        }
    }

    // --- JNI entry points implemented in jni_bridge.cpp ---
    private external fun nativeStart(): Boolean
    private external fun nativeStop()
    private external fun nativeSetGain(gain: Float)
    private external fun nativeSetEchoDelay(delayMs: Float)
    private external fun nativeSetEchoFeedback(feedback: Float)
    private external fun nativeSetEchoTone(tone: Float)
    private external fun nativeGetRmsLevel(): Float
    private external fun nativeIsRunning(): Boolean
    private external fun nativeGetLatencyMs(): Double
    private external fun nativeIsLatencyEstimated(): Boolean
    private external fun nativeSetReverbWet(wet: Float)
    private external fun nativeSetMasterGain(gain: Float)
    private external fun nativeSetGateThreshold(db: Float)
    private external fun nativeSetEQBand(band: Int, gainDb: Float)
    private external fun nativeSetBoost(enabled: Boolean)
    private external fun nativeSetFrequencyShift(enabled: Boolean)
    private external fun nativeSetSpeakerAec(on: Boolean)
    private external fun nativeSetOutputRoute(route: Int)
    private external fun nativeSetAutotuneHold(on: Boolean)
    private external fun nativeSetPitchMonitor(on: Boolean)
    private external fun nativeGetPitchHz(): Float
    private external fun nativeIsSpeakerAecActive(): Boolean
    private external fun nativeStartRecording(path: String, maxSeconds: Int, minFreeBytes: Long): Boolean
    private external fun nativeStopRecording()
    private external fun nativeIsRecording(): Boolean
    private external fun nativeRecordingDurationMs(): Long
    private external fun nativeRecordingStopReason(): String

    // MR (accompaniment) transport, see mr_player.h. nativeMrLoad: 0 ok, 1 file rate above 2x the
    // stream rate, 2 bad arguments. nativeMrPush takes a direct ByteBuffer in native byte order.
    private external fun nativeMrLoad(fileRate: Int, durationMs: Long): Int
    private external fun nativeMrUnload()
    private external fun nativeMrSetPlaying(on: Boolean)
    private external fun nativeMrSetVolume(v: Float)
    private external fun nativeMrBeginSeek(ms: Long)
    private external fun nativeMrFreeFrames(): Int
    private external fun nativeMrPush(buf: ByteBuffer, frames: Int, ch: Int): Int
    private external fun nativeMrMarkEnd()
    private external fun nativeMrPositionMs(): Long
    private external fun nativeMrState(): Int
    private external fun nativeMrEndCount(): Int
    private external fun nativeMrUpdateDelay()

    companion object {
        private const val CHANNEL = "com.dailightstudio.echomic/audio"
        private const val EVENT_CHANNEL = "com.dailightstudio.echomic/events"

        // Start refused because the app is not in the foreground. Also the
        // 'state' event reason when Android refuses startForeground() later.
        private const val ERR_BACKGROUND = "background"

        private const val MAX_RECORD_SECONDS = 600

        init {
            System.loadLibrary("echomic_engine")
        }
    }
}
