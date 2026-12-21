package com.dailightstudio.echomic

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * "Add echo to a file" (plan_grow_109 F2): MediaExtractor/MediaCodec decode ([PcmDecoder]), render through the
 * shared C++ `OfflineFx` + `WavWriter`, result as `recordings/echo_<name>.wav`. Separate from the live engine
 * plugin; the only engine state it reads is "is a recording running". No picker of its own: the file comes from
 * [MrImportPlugin]'s `pickUri` (`{uri, name, durationMs}`), the one document picker in the app.
 *
 * Methods (channel `com.dailightstudio.echomic/file_echo`):
 *  - `supported` -> true. The Dart entry point shows only when this answers (a platform without the plugin throws
 *    MissingPluginException, which reads as "not supported").
 *  - `render {uri, maxSeconds, decodedMs?, delayMs, feedback, tone, reverbMix}` -> true once started; refused with a
 *    PlatformException code `bad_args` | `busy` | `recording` | `no_space` | `io_error` (the Recordings folder
 *    cannot be made and the volume is not full).
 *  - `cancel` -> null; the running render ends with an `error` event, code `cancelled`, at once (a decoder that
 *    is still opening finishes and cleans up in the background, a new render queues behind it).
 * Events (`.../file_echo_events`): `{type: progress, p: 0..0.99}`, `{type: done, path}`,
 * `{type: error, code: unreadable | write_failed | no_space | cancelled}` (`no_space`: the free space does not
 * cover the WAV expected for this file, known only once it is opened).
 *
 * The WAV is written to `cacheDir/echo_render.tmp` and moved into the recordings directory only after the writer
 * closed; cancel and errors delete it and a leftover one (killed process) is deleted when the plugin attaches.
 */
class FileEchoPlugin :
    FlutterPlugin,
    MethodChannel.MethodCallHandler {

    private lateinit var channel: MethodChannel
    private lateinit var eventChannel: EventChannel
    private lateinit var appContext: Context
    private val main = Handler(Looper.getMainLooper())

    private var eventSink: EventChannel.EventSink? = null
    // Main thread only; set while a render is queued or running (freed at once by cancel).
    private var job: FileEchoJob? = null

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
        job?.cancel()  // the worker deletes its temp file and ends
        job = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "supported" -> result.success(true)
            "render" -> render(call, result)
            // A content URI is read in place: there is no picker copy to delete (iOS has one).
            "discardPicked" -> result.success(true)
            "cancel" -> {
                val j = job
                if (j != null && j.cancel()) {
                    job = null
                    emit(mapOf("type" to "error", "code" to "cancelled"))
                }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    // ---- Render -----------------------------------------------------------

    private fun render(call: MethodCall, result: MethodChannel.Result) {
        val uri = call.argument<String>("uri")?.let { Uri.parse(it) }
        val maxSeconds = call.argument<Number>("maxSeconds")?.toInt()
        if (uri == null || uri.scheme != "content" || maxSeconds == null) {
            result.error("bad_args", "uri (content://) and maxSeconds required", null)
            return
        }
        val decodedMs = call.argument<Number>("decodedMs")?.toLong() ?: 0L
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
        val dir = RecordingFiles.dir(appContext)
        // A Recordings folder that cannot be made: no_space only when the volume is full, else io_error (as iOS).
        RecordingFiles.unusableReason(dir)?.let {
            result.error(it, "Cannot create the recordings folder", null)
            return
        }
        if (!RecordingFiles.hasFreeSpace(dir)) {
            result.error("no_space", "Less than 200 MB free", null)
            return
        }
        val j = FileEchoJob()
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
                    decodedMs = decodedMs,
                    isCancelled = { j.isCancelled },
                    onProgress = { p -> main.post { if (job === j) emit(mapOf("type" to "progress", "p" to p)) } },
                    diskFull = {
                        RecordingFiles.isNearlyFull(RecordingFiles.dir(appContext)) ||
                            RecordingFiles.isNearlyFull(appContext.cacheDir)
                    },
                    hasSpace = { need ->
                        RecordingFiles.hasFreeSpace(RecordingFiles.dir(appContext), need) &&
                            RecordingFiles.hasFreeSpace(appContext.cacheDir, need)
                    },
                )
            } catch (e: Exception) {
                android.util.Log.w(TAG, "render failed", e)
                tempFile().delete()
                FileEchoOutcome("unreadable")
            }
            if (j.finish()) {
                main.post {
                    if (job === j) {
                        job = null
                        emit(
                            if (outcome.code == "done") mapOf("type" to "done", "path" to outcome.path)
                            else mapOf("type" to "error", "code" to outcome.code),
                        )
                    }
                }
            } else if (outcome.code == "done") {
                // Cancelled (already reported) just after the last check: leave no file behind.
                outcome.path?.let { File(it).delete() }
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

        // One render at a time per process; a second engine's plugin queues behind it.
        private val renderExec: ExecutorService = Executors.newSingleThreadExecutor { r ->
            Thread(r, "file-echo").apply { isDaemon = true }
        }

        init {
            System.loadLibrary("echomic_engine")
        }
    }
}
