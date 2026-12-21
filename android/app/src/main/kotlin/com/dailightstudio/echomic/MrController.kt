package com.dailightstudio.echomic

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel.Result
import java.io.File

/**
 * Dart-facing MR transport on the audio channel (plan_grow_109 M4), kept out of AudioEnginePlugin:
 * `mrSupported`, `mrLoad {path, durationMs?, decoded?}`, `mrUnload`, `mrPlay`, `mrPause`, `mrSeek {ms}`,
 * `mrVolume {v}`, `mrState`, `mrDuration {path, ms}`. [emit] delivers an event on the plugin's event sink
 * (main thread).
 *
 * The `durationMs` of the `mrLoad` reply is the container's, an estimate. The length is what a whole decode
 * counts: Dart hands over the one of the peaks pass (`mrDuration`), or the transport played the file from its
 * start to its end and says so (`{type: mr, durationMs}`), whichever is first. Dart stores it with the song and
 * gives it back at the next `mrLoad` (`decoded: true`): the reply then carries that length.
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
    private val state = MrPlayState()
    private val transport = MrTransport(
        nat,
        { if (it == DEBUG_TONE) ToneSource() else PcmDecoder(it) },
        onDuration = { ms -> main.post { emit(mapOf("type" to "mr", "durationMs" to ms)) } },
    ) { code ->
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
                    state.onUnload()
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
                    state.onSeek(nat.state(), nat.endCount())
                    transport.seek(ms)
                    result.success(null)
                }
            }
            "mrDuration" -> {
                val path = call.argument<String>("path")
                val ms = call.argument<Number>("ms")?.toLong()
                if (path == null || ms == null) {
                    result.error("bad_args", "path or ms missing", null)
                } else {
                    // The transport knows the loaded file by the canonical path [load] gave it.
                    transport.setDuration(try { File(path).canonicalPath } catch (e: java.io.IOException) { path }, ms)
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

    /** Every poll tick, with the native state: after the end of the track or an error nothing plays. */
    fun onPoll(nativeState: Int) {
        if (state.onPoll(nativeState, nat.endCount())) focus.abandon()
    }

    /** Debug builds: 10 s of 440 Hz mono at 44.1 kHz through the transport (the single producer). */
    fun debugTone(done: (Boolean) -> Unit) {
        transport.load(DEBUG_TONE, 10_000L, { !isRecording() }) { r ->
            main.post {
                onLoadResult(r)
                if (r.error == null) {
                    nat.setVolume(1f)
                    nat.setPlaying(true)
                    transport.wake()
                }
                done(r.error == null)
            }
        }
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
        val canonical = try {
            val f = File(path).canonicalFile
            if (f.isFile && f.path.startsWith(File(context.filesDir, "mr").canonicalPath + File.separator)) f else null
        } catch (e: java.io.IOException) {
            null
        }
        if (canonical == null) {
            result.success(mapOf("error" to "unreadable"))
            return
        }
        val hint = call.argument<Number>("durationMs")?.toLong() ?: 0L
        val decoded = call.argument<Boolean>("decoded") == true
        // The decoder opens the checked canonical file (no symlink swap after the check); recording
        // is re-checked on the decode thread.
        transport.load(canonical.path, hint, { !isRecording() }, decoded) { r ->
            main.post {
                onLoadResult(r)
                result.success(
                    if (r.error != null) mapOf("error" to r.error)
                    else mapOf("durationMs" to r.durationMs, "sampleRate" to r.sampleRate, "channels" to r.channels)
                )
            }
        }
    }

    // Focus and seek state of the old song are dropped only once the load really replaced it: the
    // decode thread may still refuse the load (a recording started), and then the old song plays on.
    private fun onLoadResult(r: MrTransport.LoadResult) {
        if (state.onLoadResult(r.error, nat.state())) focus.abandon()
    }

    private fun play(): Boolean {
        if (!isRunning()) return false
        val s = nat.state()
        if (s == MrPlayState.STATE_NONE || s == MrPlayState.STATE_ERROR) return false
        // A denied request (e.g. during a call) still plays: the mic session is the product and a
        // device that refuses focus must not lose the feature. Loss later pauses us.
        focus.request()
        if (state.onPlay(s, nat.endCount())) transport.seek(0)  // ended, no seek of the user waiting: replay from the start
        nat.setPlaying(true)
        transport.wake()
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
        const val DEBUG_TONE = "debug:tone"
    }
}

/** Debug-only 440 Hz sine (see [MrController.debugTone]). */
private class ToneSource : PcmSource {
    override val sampleRate = RATE
    override val channels = 1
    override val durationUs = TOTAL * 1_000_000L / RATE
    private var pos = 0

    override fun read(dst: FloatArray): Int {
        val n = minOf(dst.size, TOTAL - pos)
        for (i in 0 until n) dst[i] = (0.3 * Math.sin(2.0 * Math.PI * 440.0 * (pos + i) / RATE)).toFloat()
        pos += n
        return n
    }

    override fun seekTo(us: Long) { pos = (us * RATE / 1_000_000L).toInt().coerceIn(0, TOTAL) }
    override fun close() {}

    private companion object {
        const val RATE = 44100
        const val TOTAL = RATE * 10
    }
}
