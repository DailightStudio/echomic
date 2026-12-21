package com.dailightstudio.echomic

import android.Manifest
import android.app.Activity
import android.content.ContentUris
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.StatFs
import android.provider.MediaStore
import android.provider.OpenableColumns
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.util.UUID
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger
import org.json.JSONObject

/**
 * MR (accompaniment) import: system picker, share-in / open-with (via
 * [MrShareActivity]), the "phone songs" MediaStore list, and the copy into app
 * storage (`filesDir/mr/<id>.<ext>` + `<id>.json` with title / duration).
 * `pickUri` hands a picked URI to Dart without copying (file echo reuses it).
 */
class MrImportPlugin :
    FlutterPlugin,
    ActivityAware,
    MethodChannel.MethodCallHandler,
    PluginRegistry.ActivityResultListener,
    PluginRegistry.NewIntentListener,
    PluginRegistry.RequestPermissionsResultListener {

    private lateinit var channel: MethodChannel
    private lateinit var eventChannel: EventChannel
    private lateinit var appContext: Context
    private val main = Handler(Looper.getMainLooper())
    // Copies (one at a time, can take seconds) vs. quick metadata calls, so a
    // list / delete never waits behind a large import.
    private var worker: ExecutorService? = null
    private var meta: ExecutorService? = null

    // Bumped by cancelImport / detach; a copy that sees a new value aborts.
    private val cancelGen = AtomicInteger(0)

    private var activityBinding: ActivityPluginBinding? = null
    private var eventSink: EventChannel.EventSink? = null

    // Share-in events that arrive before Dart listens (cold start).
    private val heldEvents = ArrayList<Map<String, Any?>>()

    // One picker / permission round trip at a time.
    private var pendingKind: String? = null
    private var pendingResult: MethodChannel.Result? = null

    // State of the audio-permission request in flight (survives a config change).
    private var permRationaleBefore = false
    private var permAskedBefore = false

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        worker = Executors.newSingleThreadExecutor()
        meta = Executors.newSingleThreadExecutor()
        channel = MethodChannel(binding.binaryMessenger, CHANNEL)
        channel.setMethodCallHandler(this)
        eventChannel = EventChannel(binding.binaryMessenger, EVENT_CHANNEL)
        eventChannel.setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                eventSink = events
                val held = ArrayList(heldEvents)
                heldEvents.clear()
                held.forEach { events?.success(it) }
            }

            override fun onCancel(arguments: Any?) {
                eventSink = null
            }
        })
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
        eventSink = null
        cancelGen.incrementAndGet()
        worker?.shutdown()
        worker = null
        meta?.shutdown()
        meta = null
    }

    // ---- ActivityAware ----------------------------------------------------

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        bind(binding)
        // Cold start via share / open-with.
        handleIncoming(binding.activity.intent)
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        bind(binding)
    }

    // A config change keeps an open picker / permission dialog alive.
    override fun onDetachedFromActivityForConfigChanges() = unbind(cancelPending = false)

    override fun onDetachedFromActivity() = unbind(cancelPending = true)

    private fun bind(binding: ActivityPluginBinding) {
        activityBinding = binding
        binding.addActivityResultListener(this)
        binding.addOnNewIntentListener(this)
        binding.addRequestPermissionsResultListener(this)
    }

    private fun unbind(cancelPending: Boolean) {
        activityBinding?.let {
            it.removeActivityResultListener(this)
            it.removeOnNewIntentListener(this)
            it.removeRequestPermissionsResultListener(this)
        }
        activityBinding = null
        // An open picker / permission dialog dies with the activity.
        if (cancelPending) finishPending { it.success(null) }
    }

    // ---- Method channel ---------------------------------------------------

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "pick", "pickUri" -> {
                val activity = activityBinding?.activity
                if (activity == null) {
                    result.error("no_activity", "no activity", null)
                } else if (beginPending(call.method, result)) {
                    try {
                        activity.startActivityForResult(AudioUri.pickerIntent(), REQ_PICK)
                    } catch (e: Exception) {
                        // No DocumentsUI on the device.
                        finishPending { it.error("no_picker", e.message, null) }
                    }
                }
            }
            "deviceSongs" -> deviceSongs(result)
            "cancelImport" -> {
                cancelGen.incrementAndGet()
                result.success(null)
            }
            "importDeviceSong" -> {
                val id = (call.argument<Number>("id"))?.toLong()
                if (id == null) {
                    result.error("bad_args", "id required", null)
                } else if (!hasAudioPermission()) {
                    result.success(mapOf("error" to "permission"))
                } else {
                    val uri = ContentUris.withAppendedId(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, id)
                    runOn(worker, result) { importUri(uri) }
                }
            }
            "list" -> runOn(meta, result) { listFiles() }
            "setDuration" -> {
                val file = call.argument<String>("file")
                val ms = call.argument<Number>("durationMs")?.toLong()
                if (file == null || ms == null) {
                    result.error("bad_args", "file and durationMs required", null)
                } else {
                    runOn(meta, result) { setDuration(file, ms) }
                }
            }
            "delete" -> {
                val file = call.argument<String>("file")
                if (file == null) {
                    result.error("bad_args", "file required", null)
                } else {
                    runOn(meta, result) { deleteFile(file) }
                }
            }
            else -> result.notImplemented()
        }
    }

    /** Claims the single pending slot; answers `busy` and returns false if taken. */
    private fun beginPending(kind: String, result: MethodChannel.Result): Boolean {
        if (pendingResult != null) {
            result.error("busy", "another request is open", null)
            return false
        }
        pendingKind = kind
        pendingResult = result
        return true
    }

    private fun finishPending(block: (MethodChannel.Result) -> Unit) {
        val r = pendingResult ?: return
        pendingResult = null
        pendingKind = null
        block(r)
    }

    /** Runs [block] on [exec] and answers on the main thread. */
    private fun runOn(exec: ExecutorService?, result: MethodChannel.Result, block: () -> Any?) {
        if (exec == null || exec.isShutdown) {
            result.error("detached", "plugin detached", null)
            return
        }
        exec.execute {
            val out = try {
                block()
            } catch (e: Exception) {
                android.util.Log.w(TAG, "worker failed", e)
                mapOf("error" to "unreadable")
            }
            main.post { result.success(out) }
        }
    }

    // ---- Picker result ----------------------------------------------------

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQ_PICK) return false
        val kind = pendingKind
        val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
        if (kind == null || uri == null) {
            finishPending { it.success(null) }
            return true
        }
        val r = pendingResult ?: return true
        pendingResult = null
        pendingKind = null
        if (kind == "pickUri") runOn(meta, r) { describeUri(uri) } else runOn(worker, r) { importUri(uri) }
        return true
    }

    private fun describeUri(uri: Uri): Map<String, Any?> =
        mapOf(
            "uri" to uri.toString(),
            "name" to displayName(uri),
            "durationMs" to durationMs(uri),
        )

    // ---- Share-in / open-with (forwarded by MrShareActivity) ---------------

    override fun onNewIntent(intent: Intent): Boolean {
        if (activityBinding == null) return false
        return handleIncoming(intent)
    }

    private fun prefs() = appContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    /**
     * True when [id] was not handled before; records it. Persisted, because the
     * system re-delivers the original intent to a recreated activity and a
     * mutated Intent object does not survive that.
     */
    private fun markHandled(id: String): Boolean {
        val p = prefs()
        val seen = p.getString(KEY_HANDLED, "").orEmpty().split(',').filter { it.isNotEmpty() }
        if (id in seen) return false
        p.edit().putString(KEY_HANDLED, (seen + id).takeLast(MAX_HANDLED).joinToString(",")).apply()
        return true
    }

    /** Imports a forwarded share once; returns true if [intent] was one. */
    private fun handleIncoming(intent: Intent?): Boolean {
        if (intent == null || intent.action != MrShare.ACTION) return false
        val id = intent.getStringExtra(MrShare.EXTRA_ID) ?: return false
        // Forged, or re-delivered after process death / from recents: not a new share.
        if (intent.getStringExtra(MrShare.EXTRA_TOKEN) != MrShare.token) return false
        if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return false
        if (!markHandled(id)) return false

        val uri = intent.data
        val err = intent.getStringExtra(MrShare.EXTRA_ERROR)
        if (err != null || uri == null || uri.scheme != "content") {
            emit(mapOf("type" to "import_error", "code" to (err ?: "unreadable")))
            return true
        }
        val hint = intent.getStringExtra(MrShare.EXTRA_TYPE)
        val w = worker
        if (w == null || w.isShutdown) {
            emit(mapOf("type" to "import_error", "code" to "unreadable"))
            return true
        }
        w.execute {
            val r = try {
                importUri(uri, hint)
            } catch (e: Exception) {
                android.util.Log.w(TAG, "share import failed", e)
                mapOf("error" to "unreadable")
            }
            val event: Map<String, Any?> =
                if (r["error"] != null) {
                    mapOf("type" to "import_error", "code" to r["error"])
                } else {
                    mapOf<String, Any?>("type" to "imported") + r
                }
            main.post { emit(event) }
        }
        return true
    }

    private fun emit(event: Map<String, Any?>) {
        val sink = eventSink
        if (sink != null) {
            sink.success(event)
        } else if (heldEvents.size < MAX_HELD_EVENTS) {
            heldEvents.add(event)
        }
    }

    // ---- Device songs (MediaStore) ---------------------------------------

    private fun audioPermission(): String =
        if (Build.VERSION.SDK_INT >= 33) {
            Manifest.permission.READ_MEDIA_AUDIO
        } else {
            Manifest.permission.READ_EXTERNAL_STORAGE
        }

    private fun hasAudioPermission(): Boolean =
        ContextCompat.checkSelfPermission(appContext, audioPermission()) == PackageManager.PERMISSION_GRANTED

    private fun deviceSongs(result: MethodChannel.Result) {
        if (hasAudioPermission()) {
            runOn(meta, result) { mapOf("granted" to true, "items" to querySongs()) }
            return
        }
        val activity = activityBinding?.activity
        if (activity == null) {
            result.error("no_activity", "no activity", null)
            return
        }
        // Asked only here, when the user opens the phone-songs list.
        if (beginPending("deviceSongs", result)) {
            permRationaleBefore = ActivityCompat.shouldShowRequestPermissionRationale(activity, audioPermission())
            permAskedBefore = prefs().getBoolean(KEY_PERM_ASKED, false)
            ActivityCompat.requestPermissions(activity, arrayOf(audioPermission()), REQ_PERMISSION)
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != REQ_PERMISSION) return false
        val r = pendingResult
        if (r == null || pendingKind != "deviceSongs") return true
        pendingResult = null
        pendingKind = null
        // Empty results: the request was interrupted (cancelled), not denied.
        if (grantResults.isEmpty()) {
            r.success(mapOf("granted" to false, "permanentlyDenied" to false, "items" to emptyList<Any>()))
            return true
        }
        prefs().edit().putBoolean(KEY_PERM_ASKED, true).apply()
        if (grantResults[0] == PackageManager.PERMISSION_GRANTED) {
            runOn(meta, r) { mapOf("granted" to true, "items" to querySongs()) }
        } else {
            // Permanent only if the dialog can no longer appear: the system gave a
            // rationale (or we asked before) and now gives none.
            val activity = activityBinding?.activity
            val rationaleNow = activity != null &&
                ActivityCompat.shouldShowRequestPermissionRationale(activity, audioPermission())
            val permanent = !rationaleNow && (permRationaleBefore || permAskedBefore)
            r.success(mapOf("granted" to false, "permanentlyDenied" to permanent, "items" to emptyList<Any>()))
        }
        return true
    }

    private fun querySongs(): List<Map<String, Any?>> {
        val out = ArrayList<Map<String, Any?>>()
        val proj = arrayOf(
            MediaStore.Audio.Media._ID,
            MediaStore.Audio.Media.TITLE,
            MediaStore.Audio.Media.ARTIST,
            MediaStore.Audio.Media.DURATION,
            MediaStore.Audio.Media.MIME_TYPE,
            MediaStore.Audio.Media.SIZE,
        )
        appContext.contentResolver.query(
            MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
            proj,
            "${MediaStore.Audio.Media.DURATION} >= ?",
            arrayOf(MIN_SONG_MS.toString()),
            "${MediaStore.Audio.Media.DATE_ADDED} DESC",
        )?.use { c ->
            // A LIMIT in sortOrder is rejected on API 30+, so stop reading instead.
            while (c.moveToNext() && out.size < MAX_SONGS) {
                val artist = c.getString(2)
                out.add(
                    mapOf(
                        "id" to c.getLong(0),
                        "title" to (c.getString(1) ?: ""),
                        "artist" to if (artist == null || artist == "<unknown>") "" else artist,
                        "durationMs" to c.getLong(3),
                        "mime" to (c.getString(4) ?: ""),
                        "bytes" to c.getLong(5),
                    ),
                )
            }
        }
        return out
    }

    // ---- Import into filesDir/mr -----------------------------------------

    private fun mrDir(): File {
        val dir = File(appContext.filesDir, "mr")
        if (!dir.isDirectory) dir.mkdirs()
        return dir
    }

    private fun displayName(uri: Uri): String? = AudioUri.displayName(appContext, uri)

    private fun sizeOf(uri: Uri): Long =
        try {
            appContext.contentResolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)
                ?.use { c -> if (c.moveToFirst() && !c.isNull(0)) c.getLong(0) else -1L } ?: -1L
        } catch (e: Exception) {
            -1L
        }

    private fun durationMs(uri: Uri): Long? = AudioUri.durationMs(appContext, uri)

    private fun extensionFor(mime: String?, name: String?): String {
        when (mime?.lowercase()) {
            "audio/mpeg", "audio/mp3" -> return "mp3"
            "audio/mp4", "audio/x-m4a", "audio/m4a" -> return "m4a"
            "audio/aac", "audio/aacp" -> return "aac"
            "audio/wav", "audio/x-wav", "audio/wave" -> return "wav"
            "audio/flac", "audio/x-flac" -> return "flac"
            "audio/ogg", "application/ogg" -> return "ogg"
        }
        val ext = name?.substringAfterLast('.', "")?.lowercase().orEmpty()
        return if (ext in AUDIO_EXTENSIONS) ext else "audio"
    }

    /**
     * Copies [uri] into `mr/`, probes the `.part`, writes the sidecar, then
     * renames into place, so a kill never leaves an unprobed file visible.
     * [typeHint] is the sender's MIME type, used only if the provider has none.
     */
    private fun importUri(uri: Uri, typeHint: String? = null): Map<String, Any?> {
        val gen = cancelGen.get()
        val dir = mrDir()
        purgeStale(dir)
        val name = displayName(uri)
        val mime = appContext.contentResolver.getType(uri) ?: typeHint
        val size = sizeOf(uri)
        if (size > MAX_BYTES) return mapOf("error" to "too_large")
        // size + 50 MB; unknown size still needs the 50 MB margin.
        if (StatFs(dir.path).availableBytes < maxOf(size, 0L) + FREE_MARGIN) {
            return mapOf("error" to "no_space")
        }

        val id = UUID.randomUUID().toString()
        val part = File(dir, "$id.part")
        val dest = File(dir, "$id.${extensionFor(mime, name)}")
        val sidecar = File(dir, "$id.json")
        var copied = 0L
        try {
            val input = appContext.contentResolver.openInputStream(uri)
                ?: return mapOf("error" to "unreadable")
            input.use { ins ->
                part.outputStream().use { outs ->
                    val buf = ByteArray(64 * 1024)
                    while (true) {
                        if (cancelGen.get() != gen) {
                            part.delete()
                            return mapOf("error" to "cancelled")
                        }
                        val n = ins.read(buf)
                        if (n < 0) break
                        copied += n
                        if (copied > MAX_BYTES) {
                            part.delete()
                            return mapOf("error" to "too_large")
                        }
                        outs.write(buf, 0, n)
                    }
                }
            }
        } catch (e: IOException) {
            part.delete()
            val m = e.message ?: ""
            return mapOf("error" to if (m.contains("ENOSPC") || m.contains("No space")) "no_space" else "unreadable")
        } catch (e: Exception) {
            part.delete()
            return mapOf("error" to "unreadable")
        }
        if (copied == 0L) {
            part.delete()
            return mapOf("error" to "unreadable")
        }
        if (cancelGen.get() != gen) {
            part.delete()
            return mapOf("error" to "cancelled")
        }

        val dur = probe(part)
        if (dur == null) {
            part.delete()
            return mapOf("error" to "unreadable")
        }
        val title = (name ?: uri.lastPathSegment ?: "MR").substringBeforeLast('.').ifBlank { "MR" }
        // Sidecar first: a media file without one is an orphan and gets purged.
        if (!writeSidecar(sidecar, title, dur, decoded = false) || !part.renameTo(dest)) {
            part.delete()
            sidecar.delete()
            return mapOf("error" to "unreadable")
        }
        return mapOf(
            "id" to id,
            "file" to dest.absolutePath,
            "title" to title,
            "durationMs" to dur,
            "decoded" to false,
            "bytes" to dest.length(),
        )
    }

    /**
     * Writes `{title, durationMs, decoded}` via a temp file + rename so it is never torn. [decoded]: the length
     * was counted by a whole decode ([setDuration]); false: it is what the container said at import.
     */
    private fun writeSidecar(target: File, title: String, durationMs: Long, decoded: Boolean): Boolean {
        val tmp = File(target.parentFile, target.name + ".tmp")
        return try {
            FileOutputStream(tmp).use { out ->
                val json = JSONObject().put("title", title).put("durationMs", durationMs).put("decoded", decoded)
                out.write(json.toString().toByteArray())
                out.fd.sync()
            }
            tmp.renameTo(target)
        } catch (e: Exception) {
            tmp.delete()
            false
        }
    }

    private fun readSidecar(f: File): JSONObject? =
        try {
            JSONObject(f.readText())
        } catch (e: Exception) {
            null
        }

    /**
     * Duration in ms when [f] has an audio track the platform can open, else null. It is what the container
     * says, an estimate that only stands until the file has been decoded once ([setDuration]).
     */
    private fun probe(f: File): Long? {
        val ex = MediaExtractor()
        try {
            ex.setDataSource(f.absolutePath)
            var trackUs = -1L
            var found = false
            for (i in 0 until ex.trackCount) {
                val fmt = ex.getTrackFormat(i)
                if (fmt.getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true) {
                    found = true
                    if (fmt.containsKey(MediaFormat.KEY_DURATION)) trackUs = fmt.getLong(MediaFormat.KEY_DURATION)
                    break
                }
            }
            if (!found) return null
            val mmr = MediaMetadataRetriever()
            try {
                mmr.setDataSource(f.absolutePath)
                mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()?.let { return it }
            } catch (_: Exception) {
            } finally {
                try { mmr.release() } catch (_: Exception) {}
            }
            return if (trackUs > 0) trackUs / 1000 else 0L
        } catch (e: Exception) {
            return null
        } finally {
            try { ex.release() } catch (_: Exception) {}
        }
    }

    /** Leftovers of an import killed mid-copy (old enough not to be in flight). */
    private fun purgeStale(dir: File) {
        val cutoff = System.currentTimeMillis() - STALE_MS
        dir.listFiles { f -> (f.name.endsWith(".part") || f.name.endsWith(".tmp")) && f.lastModified() < cutoff }
            ?.forEach { it.delete() }
    }

    private fun isMedia(f: File) =
        f.isFile && !f.name.endsWith(".part") && !f.name.endsWith(".tmp") && !f.name.endsWith(".json")

    /** Imported files with their stored title / duration; purges orphans. */
    private fun listFiles(): List<Map<String, Any?>> {
        val dir = mrDir()
        purgeStale(dir)
        val files = dir.listFiles() ?: return emptyList()
        val media = files.filter { isMedia(it) }
        val ids = media.map { it.nameWithoutExtension }.toSet()
        // A sidecar without media is either mid-import (fresh) or left by a kill (old).
        val cutoff = System.currentTimeMillis() - STALE_MS
        files.filter { it.isFile && it.name.endsWith(".json") && it.nameWithoutExtension !in ids && it.lastModified() < cutoff }
            .forEach { it.delete() }
        val out = ArrayList<Map<String, Any?>>()
        for (f in media.sortedByDescending { it.lastModified() }) {
            val id = f.nameWithoutExtension
            val side = readSidecar(File(dir, "$id.json"))
            if (side == null) {
                // No (valid) sidecar: never fully imported. Sidecar is written before the rename.
                f.delete()
                continue
            }
            out.add(
                mapOf(
                    "id" to id,
                    "file" to f.absolutePath,
                    "title" to side.optString("title", ""),
                    "durationMs" to side.optLong("durationMs", 0L),
                    "decoded" to side.optBoolean("decoded", false),
                    "bytes" to f.length(),
                    "modifiedMs" to f.lastModified(),
                ),
            )
        }
        return out
    }

    /**
     * Stores the decoded length of [path] (a direct child of `mr/`) in its sidecar, marked as decoded, in place of
     * the container's estimate the import wrote; the title stays.
     */
    private fun setDuration(path: String, durationMs: Long): Boolean {
        val f = File(path).canonicalFile
        val dir = mrDir().canonicalFile
        if (durationMs <= 0 || f.parentFile != dir || !isMedia(f)) return false
        val sidecar = File(dir, f.nameWithoutExtension + ".json")
        val side = readSidecar(sidecar) ?: return false
        return writeSidecar(sidecar, side.optString("title", ""), durationMs, decoded = true)
    }

    /** Deletes [path] (and its sidecar) only when it is a direct child of `mr/`. */
    private fun deleteFile(path: String): Boolean {
        val f = File(path).canonicalFile
        val dir = mrDir().canonicalFile
        if (f.parentFile != dir || !isMedia(f)) return false
        File(dir, f.nameWithoutExtension + ".json").delete()
        // f is canonical: the string PeaksCache hashes. The cache entry goes with the file under one lock.
        return PeaksCache.deleteSource(peaksCacheDir(appContext), f)
    }

    companion object {
        private const val TAG = "MrImportPlugin"
        private const val CHANNEL = "com.dailightstudio.echomic/mr_import"
        private const val EVENT_CHANNEL = "com.dailightstudio.echomic/mr_import_events"
        private const val PREFS = "mr_import"
        private const val KEY_HANDLED = "handled_ids"
        private const val KEY_PERM_ASKED = "audio_perm_asked"
        private const val MAX_HANDLED = 16
        private const val STALE_MS = 10 * 60 * 1000L

        // Distinct from other plugins' request codes (only the low 16 bits count).
        private const val REQ_PICK = 41701
        private const val REQ_PERMISSION = 41702

        private const val MAX_BYTES = 200L * 1024 * 1024
        private const val FREE_MARGIN = 50L * 1024 * 1024
        private const val MIN_SONG_MS = 30_000L
        private const val MAX_SONGS = 500
        private const val MAX_HELD_EVENTS = 8

        private val AUDIO_EXTENSIONS = setOf(
            "mp3", "m4a", "mp4", "aac", "wav", "flac", "ogg", "oga", "opus",
            "amr", "awb", "3gp", "mka",
        )
    }
}
