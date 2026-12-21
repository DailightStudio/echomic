package com.dailightstudio.echomic

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.io.File
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * "Add echo to a file" (plan_grow_109 F2): system picker, MediaExtractor/MediaCodec decode ([PcmDecoder]), render
 * through the shared C++ `OfflineFx` + `WavWriter`, result as `recordings/echo_<name>.wav`. Separate from the live
 * engine plugin; the only engine state it reads is "is a recording running".
 *
 * Methods (channel `com.dailightstudio.echomic/file_echo`):
 *  - `pick` -> `{uri, name, durationMs}` or null (cancelled).
 *  - `render {uri, maxSeconds, delayMs, feedback, tone, reverbMix}` -> true once started; refused with a
 *    PlatformException code `bad_args` | `busy` | `recording` | `no_space`.
 *  - `cancel` -> null; the running render ends with an `error` event, code `cancelled`.
 * Events (`.../file_echo_events`): `{type: progress, p: 0..0.99}`, `{type: done, path}`,
 * `{type: error, code: unreadable | write_failed | cancelled}`.
 *
 * The WAV is written to `cacheDir/echo_render.tmp` and moved into the recordings directory only after the writer
 * closed; cancel and errors delete it and a leftover one (killed process) is deleted when the plugin attaches.
 */
class FileEchoPlugin :
    FlutterPlugin,
    ActivityAware,
    MethodChannel.MethodCallHandler,
    PluginRegistry.ActivityResultListener {

    private class Job {
        val cancelled = AtomicBoolean(false)
    }

    private lateinit var channel: MethodChannel
    private lateinit var eventChannel: EventChannel
    private lateinit var appContext: Context
    private val main = Handler(Looper.getMainLooper())

    private var eventSink: EventChannel.EventSink? = null
    private var activityBinding: ActivityPluginBinding? = null
    private var pickResult: MethodChannel.Result? = null

    // Main thread only; set while a render is queued or running.
    private var job: Job? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL)
        channel.setMethodCallHandler(this)
        eventChannel = EventChannel(binding.binaryMessenger, EVENT_CHANNEL)
        eventChannel.setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                eventSink = events
            }

            override fun onCancel(arguments: Any?) {
                eventSink = null
            }
        })
        // Behind any render of an earlier engine on the same thread, so it cannot delete a live file.
        renderExec.execute { tempFile().delete() }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
        eventSink = null
        job?.cancelled?.set(true)  // the worker deletes its temp file and ends
        job = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) = bind(binding)

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = bind(binding)

    // A config change keeps the open picker alive.
    override fun onDetachedFromActivityForConfigChanges() = unbind(cancelPending = false)

    override fun onDetachedFromActivity() = unbind(cancelPending = true)

    private fun bind(binding: ActivityPluginBinding) {
        activityBinding = binding
        binding.addActivityResultListener(this)
    }

    private fun unbind(cancelPending: Boolean) {
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
        if (cancelPending) finishPick { it.success(null) }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "pick" -> pick(result)
            "render" -> render(call, result)
            "cancel" -> {
                job?.cancelled?.set(true)
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    // ---- Picker -----------------------------------------------------------

    private fun pick(result: MethodChannel.Result) {
        val activity = activityBinding?.activity
        if (activity == null) {
            result.error("no_activity", "no activity", null)
        } else if (pickResult != null) {
            result.error("busy", "picker is open", null)
        } else {
            pickResult = result
            try {
                activity.startActivityForResult(AudioUri.pickerIntent(), REQ_PICK)
            } catch (e: Exception) {
                finishPick { it.error("no_picker", e.message, null) }  // no DocumentsUI on the device
            }
        }
    }

    private fun finishPick(block: (MethodChannel.Result) -> Unit) {
        val r = pickResult ?: return
        pickResult = null
        block(r)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQ_PICK) return false
        val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
        val r = pickResult ?: return true
        pickResult = null
        if (uri == null) {
            r.success(null)
            return true
        }
        metaExec.execute {
            val info: Map<String, Any?> = mapOf(
                "uri" to uri.toString(),
                "name" to AudioUri.displayName(appContext, uri),
                "durationMs" to AudioUri.durationMs(appContext, uri),
            )
            main.post { r.success(info) }
        }
        return true
    }

    // ---- Render -----------------------------------------------------------

    private fun render(call: MethodCall, result: MethodChannel.Result) {
        val uri = call.argument<String>("uri")?.let { Uri.parse(it) }
        val maxSeconds = call.argument<Number>("maxSeconds")?.toInt()
        if (uri == null || uri.scheme != "content" || maxSeconds == null) {
            result.error("bad_args", "uri (content://) and maxSeconds required", null)
            return
        }
        val delayMs = (call.argument<Number>("delayMs") ?: 0).toFloat()
        val feedback = (call.argument<Number>("feedback") ?: 0).toFloat()
        val tone = (call.argument<Number>("tone") ?: 0).toFloat()
        val reverbMix = (call.argument<Number>("reverbMix") ?: 0).toFloat()
        if (job != null) {
            result.error("busy", "a render is running", null)
            return
        }
        if (nativeIsRecording()) {
            result.error("recording", "the live engine is recording", null)
            return
        }
        if (!RecordingFiles.hasFreeSpace(RecordingFiles.dir(appContext))) {
            result.error("no_space", "Less than 200 MB free", null)
            return
        }
        val j = Job()
        job = j
        renderExec.execute {
            val outcome = try {
                FileEchoRender.render(
                    openSource = { PcmDecoder(appContext, uri) },
                    openSink = { tmp, sr, ch ->
                        val h = nativeOfxBegin(tmp.absolutePath, sr, ch, delayMs, feedback, tone, reverbMix)
                        if (h == 0L) null else NativeSink(h)
                    },
                    tmp = tempFile(),
                    destDir = RecordingFiles.dir(appContext),
                    stem = FileEchoRender.outputStem(AudioUri.displayName(appContext, uri)),
                    maxSeconds = maxSeconds,
                    isCancelled = { j.cancelled.get() },
                    onProgress = { p -> main.post { if (job === j) emit(mapOf("type" to "progress", "p" to p)) } },
                )
            } catch (e: Exception) {
                android.util.Log.w(TAG, "render failed", e)
                tempFile().delete()
                FileEchoOutcome("unreadable")
            }
            main.post {
                if (job === j) {
                    job = null
                    emit(
                        if (outcome.code == "done") mapOf("type" to "done", "path" to outcome.path)
                        else mapOf("type" to "error", "code" to outcome.code),
                    )
                }
            }
        }
        result.success(true)
    }

    private fun emit(event: Map<String, Any?>) {
        eventSink?.success(event)
    }

    private fun tempFile() = File(appContext.cacheDir, FileEchoRender.TEMP_NAME)

    private inner class NativeSink(private var handle: Long) : EchoSink {
        override fun feed(buf: FloatArray, frames: Int) = nativeOfxFeed(handle, buf, frames)
        override fun finish() = nativeOfxFinish(handle)
        override fun release() {
            if (handle != 0L) nativeOfxEnd(handle)
            handle = 0L
        }
    }

    // JNI entry points implemented in jni_bridge.cpp (offline_fx.h).
    private external fun nativeOfxBegin(
        path: String, sampleRate: Int, channels: Int,
        delayMs: Float, feedback: Float, tone: Float, reverbMix: Float,
    ): Long
    private external fun nativeOfxFeed(handle: Long, buf: FloatArray, frames: Int): Boolean
    private external fun nativeOfxFinish(handle: Long): Boolean
    private external fun nativeOfxEnd(handle: Long)
    private external fun nativeIsRecording(): Boolean

    companion object {
        private const val TAG = "FileEchoPlugin"
        private const val CHANNEL = "com.dailightstudio.echomic/file_echo"
        private const val EVENT_CHANNEL = "com.dailightstudio.echomic/file_echo_events"

        // Distinct from MrImportPlugin's request codes (41701/41702); only the low 16 bits count.
        private const val REQ_PICK = 41711

        // One render at a time per process; a second engine's plugin queues behind it.
        private val renderExec: ExecutorService = Executors.newSingleThreadExecutor { r ->
            Thread(r, "file-echo").apply { isDaemon = true }
        }
        private val metaExec: ExecutorService = Executors.newSingleThreadExecutor { r ->
            Thread(r, "file-echo-meta").apply { isDaemon = true }
        }

        init {
            System.loadLibrary("echomic_engine")
        }
    }
}
