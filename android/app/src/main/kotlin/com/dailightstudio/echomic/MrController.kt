package com.dailightstudio.echomic

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel.Result
import java.io.File

/**
 * Dart-facing MR transport on the audio channel (plan_grow_109 M4), kept out of AudioEnginePlugin:
 * `mrSupported`, `mrLoad {path, durationMs?}`, `mrUnload`, `mrPlay`, `mrPause`, `mrSeek {ms}`,
 * `mrVolume {v}`, `mrState`. [emit] delivers an event on the plugin's event sink (main thread).
 * Everything except the decode thread's callbacks runs on the main thread.
 */
class MrController(
    private val context: Context,
    private val nat: MrNative,
    private val isRunning: () -> Boolean,
    private val isRecording: () -> Boolean,
    private val emit: (Map<String, Any?>) -> Unit,
) {
    private val main = Handler(Looper.getMainLooper())
    private val focus = MrFocus(context) { onFocusLoss() }
    private val transport = MrTransport(nat, { PcmDecoder(it) }) { code ->
        main.post {
            focus.abandon()
            emit(mapOf("type" to "mr", "error" to code))
        }
    }

    /** True when [call] was an MR method (result is answered). */
    fun onMethodCall(call: MethodCall, result: Result): Boolean {
        when (call.method) {
            "mrSupported" -> result.success(true)
            "mrLoad" -> load(call, result)
            "mrUnload" -> {
                // Load/unload are disabled while recording (the recording would lose the MR mid-take).
                if (isRecording()) {
                    result.success(false)
                } else {
                    focus.abandon()
                    transport.unload { main.post { result.success(true) } }
                }
            }
            "mrPlay" -> result.success(play())
            "mrPause" -> {
                pause()
                result.success(null)
            }
            "mrSeek" -> {
                val ms = call.argument<Number>("ms")?.toLong()
                if (ms == null) {
                    result.error("bad_args", "ms missing", null)
                } else {
                    transport.seek(ms)
                    result.success(null)
                }
            }
            "mrVolume" -> {
                nat.setVolume((call.argument<Number>("v") ?: 1.0).toFloat())
                result.success(null)
            }
            "mrState" -> result.success(
                mapOf(
                    "state" to nat.state(),
                    "positionMs" to nat.positionMs(),
                    "durationMs" to transport.durationMs,
                )
            )
            else -> return false
        }
        return true
    }

    /** Session ended (stop, unplug, engine death): the MR pauses at its position. */
    fun onSessionEnd() {
        nat.setPlaying(false)
        focus.abandon()
    }

    /** Poll loop saw the native state change: after the end of the track or an error nothing plays. */
    fun onStateChange(state: Int) {
        if (state == STATE_ENDED || state == STATE_ERROR) focus.abandon()
    }

    fun shutdown() {
        focus.abandon()
        transport.shutdown()
    }

    private fun load(call: MethodCall, result: Result) {
        val path = call.argument<String>("path")
        if (path == null) {
            result.error("bad_args", "path missing", null)
            return
        }
        if (isRecording()) {
            result.success(mapOf("error" to "recording"))
            return
        }
        // Only files imported into filesDir/mr (MrImportPlugin) are playable through the channel.
        val ok = try {
            val f = File(path).canonicalFile
            f.isFile && f.path.startsWith(File(context.filesDir, "mr").canonicalPath + File.separator)
        } catch (e: java.io.IOException) {
            false
        }
        if (!ok) {
            result.success(mapOf("error" to "unreadable"))
            return
        }
        focus.abandon()
        val hint = call.argument<Number>("durationMs")?.toLong() ?: 0L
        transport.load(path, hint) { r ->
            main.post {
                result.success(
                    if (r.error != null) mapOf("error" to r.error)
                    else mapOf("durationMs" to r.durationMs, "sampleRate" to r.sampleRate, "channels" to r.channels)
                )
            }
        }
    }

    private fun play(): Boolean {
        if (!isRunning()) return false
        val s = nat.state()
        if (s == STATE_NONE || s == STATE_ERROR) return false
        // A denied request (e.g. during a call) still plays: the mic session is the product and a
        // device that refuses focus must not lose the feature. Loss later pauses us.
        focus.request()
        if (s == STATE_ENDED) transport.seek(0)  // queued before the next play; replay from the start
        nat.setPlaying(true)
        return true
    }

    private fun pause() {
        nat.setPlaying(false)
        focus.abandon()
    }

    private fun onFocusLoss() {
        nat.setPlaying(false)
        focus.abandon()
        emit(mapOf("type" to "mr", "state" to "paused", "reason" to "focus"))
    }

    private companion object {
        const val STATE_NONE = 0
        const val STATE_ENDED = 3
        const val STATE_ERROR = 4
    }
}
