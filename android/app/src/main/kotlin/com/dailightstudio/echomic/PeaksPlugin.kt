package com.dailightstudio.echomic

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import android.util.Log
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/** Where the peaks cache lives; [PeaksPlugin] and [MrImportPlugin.deleteFile] share this one definition. */
internal fun peaksCacheDir(context: Context): File = File(context.cacheDir, "peaks")

/**
 * Waveform peaks (plan_waveform_109) on `com.dailightstudio.echomic/peaks`. Own single low-priority thread and own
 * decoder: nothing here touches the MR transport or the live engine. Replies follow `MrImportPlugin.runOn`: a map,
 * errors inside it, never a PlatformException.
 *
 *  - `peaks {path, count}`: an MR file, a direct child of `filesDir/mr`; cached on disk (`cached: true` on a hit).
 *  - `peaks {uri, count}`: a picked `content://` document (file echo); never cached.
 *    Reply `{peaks: Uint8List(count), durationMs, cached, complete}` ([peaksReply]) or
 *    `{error: bad_args | unreadable | cancelled | timeout}`.
 *  - `cancel {key}` (the `path` or `uri` of a request) -> null. A running job stops at its next chunk, a queued one
 *    answers `cancelled` without decoding.
 */
class PeaksPlugin :
    FlutterPlugin,
    MethodChannel.MethodCallHandler {

    private lateinit var channel: MethodChannel
    private lateinit var appContext: Context
    private val main = Handler(Looper.getMainLooper())
    // MR files and file echo picks get a thread each: a slow pick (20 s budget) must not hold up the MR card.
    private val mrExec: ExecutorService = Executors.newSingleThreadExecutor { r -> Thread(r, "peaks-mr") }
    private val uriExec: ExecutorService = Executors.newSingleThreadExecutor { r -> Thread(r, "peaks-uri") }
    // elapsedRealtime counts through device sleep, so a mark is gone after its TTL of real time.
    private val negatives = PeaksNegatives(elapsedMs = { SystemClock.elapsedRealtime() })
    private val jobs = ConcurrentHashMap<String, PeaksJob>()

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL)
        channel.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        for (j in jobs.values) j.cancel()
        mrExec.shutdownNow()
        uriExec.shutdownNow()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "peaks" -> peaks(call, result)
            "cancel" -> {
                call.argument<String>("key")?.let { jobs[it]?.cancel() }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun peaks(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path")
        val uriStr = call.argument<String>("uri")
        val count = (call.argument<Number>("count")?.toInt() ?: DEFAULT_COUNT).coerceIn(MIN_COUNT, MAX_COUNT)
        val key = path ?: uriStr
        if (key == null || (path != null && uriStr != null)) return bad(result)

        // Validated on the main thread, before anything is queued.
        var src: File? = null
        var uri: Uri? = null
        if (path != null) {
            val f = try { File(path).canonicalFile } catch (e: Exception) { return bad(result) }
            if (f.parentFile != File(appContext.filesDir, "mr").canonicalFile) return bad(result)
            src = f
        } else {
            val u = Uri.parse(uriStr)
            if (u.scheme != "content") return bad(result)
            uri = u
        }

        val exec = if (src != null) mrExec else uriExec
        if (exec.isShutdown) return result.success(mapOf("error" to "cancelled"))
        val job = PeaksJob()
        jobs[key] = job
        try {
            exec.execute {
                try {
                    Process.setThreadPriority(Process.THREAD_PRIORITY_BACKGROUND)
                } catch (_: Throwable) {
                }
                val out = try {
                    work(job, src, uri, count)
                } catch (e: Exception) {
                    Log.w(TAG, "peaks worker failed", e)
                    mapOf("error" to "unreadable")
                } finally {
                    jobs.remove(key, job)
                }
                main.post { result.success(out) }
            }
        } catch (e: java.util.concurrent.RejectedExecutionException) {
            jobs.remove(key, job)
            result.success(mapOf("error" to "cancelled"))
        }
    }

    /** Worker thread. */
    private fun work(job: PeaksJob, src: File?, uri: Uri?, count: Int): Map<String, Any?> {
        if (job.isCancelled) return mapOf("error" to "cancelled")
        val t0 = SystemClock.elapsedRealtime()
        val cacheDir = peaksCacheDir(appContext)
        // Taken before the decode: a file replaced while it runs must not get these peaks stamped as its own.
        val stamp = src?.let { PeaksCache.stamp(it) }
        if (src != null) {
            if (stamp == null) return mapOf("error" to "unreadable")
            PeaksCache.read(cacheDir, src, count)?.let { (peaks, durationMs) ->
                Log.d(TAG, "peaks ${SystemClock.elapsedRealtime() - t0} ms cached=true")
                return peaksReply(peaks, durationMs, cached = true)
            }
            if (negatives.has(src.path, stamp)) return mapOf("error" to "timeout")
        }
        val o = PeaksCompute.run(
            { if (src != null) PcmDecoder(src.path) else PcmDecoder(appContext, uri!!) },
            count,
            job,
        )
        Log.d(TAG, "peaks ${SystemClock.elapsedRealtime() - t0} ms cached=false code=${o.code}")
        val peaks = o.peaks
        if (o.code == "timeout" && src != null && stamp != null) negatives.mark(src.path, stamp)
        if (o.code != null || peaks == null) return mapOf("error" to (o.code ?: "unreadable"))
        if (src != null && stamp != null) PeaksCache.write(cacheDir, src, stamp, peaks, o.durationMs, job)
        return peaksReply(peaks, o.durationMs, cached = false)
    }

    private fun bad(result: MethodChannel.Result) = result.success(mapOf("error" to "bad_args"))

    companion object {
        private const val TAG = "PeaksPlugin"
        private const val CHANNEL = "com.dailightstudio.echomic/peaks"
        private const val DEFAULT_COUNT = 160
        private const val MIN_COUNT = 16
        private const val MAX_COUNT = 512
    }
}
