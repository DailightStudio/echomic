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
import java.io.IOException
import java.util.UUID
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * MR (accompaniment) import: system picker, share-in / open-with, the
 * "phone songs" MediaStore list, and the copy into app storage (`filesDir/mr/`).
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
    private var worker: ExecutorService? = null

    private var activityBinding: ActivityPluginBinding? = null
    private var eventSink: EventChannel.EventSink? = null

    // Share-in events that arrive before Dart listens (cold start).
    private val heldEvents = ArrayList<Map<String, Any?>>()

    // One picker / permission round trip at a time.
    private var pendingKind: String? = null
    private var pendingResult: MethodChannel.Result? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        worker = Executors.newSingleThreadExecutor()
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
        worker?.shutdown()
        worker = null
    }

    // ---- ActivityAware ----------------------------------------------------

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        bind(binding)
        // Cold start via share / open-with.
        handleIncoming(binding.activity.intent, binding.activity)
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
                        activity.startActivityForResult(pickerIntent(), REQ_PICK)
                    } catch (e: Exception) {
                        // No DocumentsUI on the device.
                        finishPending { it.error("no_picker", e.message, null) }
                    }
                }
            }
            "deviceSongs" -> deviceSongs(result)
            "importDeviceSong" -> {
                val id = (call.argument<Number>("id"))?.toLong()
                if (id == null) {
                    result.error("bad_args", "id required", null)
                } else if (!hasAudioPermission()) {
                    result.success(mapOf("error" to "permission"))
                } else {
                    val uri = ContentUris.withAppendedId(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, id)
                    runWorker(result) { importUri(uri) }
                }
            }
            "list" -> runWorker(result) { listFiles() }
            "delete" -> {
                val file = call.argument<String>("file")
                if (file == null) {
                    result.error("bad_args", "file required", null)
                } else {
                    runWorker(result) { deleteFile(file) }
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun pickerIntent(): Intent =
        Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "audio/*"
            putExtra(Intent.EXTRA_MIME_TYPES, PICK_MIME_TYPES)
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

    /** Runs [block] on the worker thread and answers on the main thread. */
    private fun runWorker(result: MethodChannel.Result, block: () -> Any?) {
        val w = worker
        if (w == null) {
            result.error("detached", "plugin detached", null)
            return
        }
        w.execute {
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
        runWorker(r) { if (kind == "pickUri") describeUri(uri) else importUri(uri) }
        return true
    }

    private fun describeUri(uri: Uri): Map<String, Any?> =
        mapOf(
            "uri" to uri.toString(),
            "name" to displayName(uri),
            "durationMs" to durationMs(uri),
        )

    // ---- Share-in / open-with --------------------------------------------

    override fun onNewIntent(intent: Intent): Boolean {
        val activity = activityBinding?.activity ?: return false
        return handleIncoming(intent, activity)
    }

    /** Imports an audio SEND / VIEW intent once; returns true if it was one. */
    private fun handleIncoming(intent: Intent?, activity: Activity): Boolean {
        if (intent == null) return false
        // A launch from the recents list re-delivers the original intent.
        if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return false
        val uri: Uri? = when (intent.action) {
            Intent.ACTION_SEND -> streamExtra(intent) ?: intent.clipData?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.uri
            Intent.ACTION_VIEW -> intent.data
            else -> null
        }
        if (uri == null || uri.scheme != "content") return false
        val type = intent.type ?: appContext.contentResolver.getType(uri)
        if (type == null || !type.startsWith("audio/")) return false
        // So a recreate does not import the same share again.
        activity.intent = Intent(Intent.ACTION_MAIN)
        worker?.execute {
            val r = try {
                importUri(uri)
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

    @Suppress("DEPRECATION")
    private fun streamExtra(intent: Intent): Uri? =
        if (Build.VERSION.SDK_INT >= 33) {
            intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            intent.getParcelableExtra(Intent.EXTRA_STREAM)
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
            runWorker(result) { mapOf("granted" to true, "items" to querySongs()) }
            return
        }
        val activity = activityBinding?.activity
        if (activity == null) {
            result.error("no_activity", "no activity", null)
            return
        }
        // Asked only here, when the user opens the phone-songs list.
        if (beginPending("deviceSongs", result)) {
            ActivityCompat.requestPermissions(activity, arrayOf(audioPermission()), REQ_PERMISSION)
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != REQ_PERMISSION) return false
        val granted = grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED
        val r = pendingResult
        if (r == null || pendingKind != "deviceSongs") return true
        pendingResult = null
        pendingKind = null
        if (granted) {
            runWorker(r) { mapOf("granted" to true, "items" to querySongs()) }
        } else {
            // Denied and the system will not show the dialog again: Dart should
            // point the user to Settings.
            val activity = activityBinding?.activity
            val permanent = activity != null &&
                !ActivityCompat.shouldShowRequestPermissionRationale(activity, audioPermission())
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

    private fun displayName(uri: Uri): String? =
        try {
            appContext.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                ?.use { c -> if (c.moveToFirst()) c.getString(0) else null }
        } catch (e: Exception) {
            null
        }

    private fun sizeOf(uri: Uri): Long =
        try {
            appContext.contentResolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)
                ?.use { c -> if (c.moveToFirst() && !c.isNull(0)) c.getLong(0) else -1L } ?: -1L
        } catch (e: Exception) {
            -1L
        }

    private fun durationMs(uri: Uri): Long? {
        val mmr = MediaMetadataRetriever()
        return try {
            mmr.setDataSource(appContext, uri)
            mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
        } catch (e: Exception) {
            null
        } finally {
            try { mmr.release() } catch (_: Exception) {}
        }
    }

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
        return if (ext.matches(Regex("[a-z0-9]{1,5}"))) ext else "audio"
    }

    /** Copies [uri] into `mr/`, probes it, and returns the item or `{error}`. */
    private fun importUri(uri: Uri): Map<String, Any?> {
        val dir = mrDir()
        purgeParts(dir)
        val name = displayName(uri)
        val mime = appContext.contentResolver.getType(uri)
        val size = sizeOf(uri)
        if (size > MAX_BYTES) return mapOf("error" to "too_large")
        // size + 50 MB; unknown size still needs the 50 MB margin.
        if (StatFs(dir.path).availableBytes < maxOf(size, 0L) + FREE_MARGIN) {
            return mapOf("error" to "no_space")
        }

        val id = UUID.randomUUID().toString()
        val part = File(dir, "$id.part")
        val dest = File(dir, "$id.${extensionFor(mime, name)}")
        var copied = 0L
        try {
            val input = appContext.contentResolver.openInputStream(uri)
                ?: return mapOf("error" to "unreadable")
            input.use { ins ->
                part.outputStream().use { outs ->
                    val buf = ByteArray(64 * 1024)
                    while (true) {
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
        if (copied == 0L || !part.renameTo(dest)) {
            part.delete()
            return mapOf("error" to "unreadable")
        }

        val dur = probe(dest)
        if (dur == null) {
            dest.delete()
            return mapOf("error" to "unreadable")
        }
        val title = (name ?: uri.lastPathSegment ?: "MR").substringBeforeLast('.').ifBlank { "MR" }
        return mapOf(
            "id" to id,
            "file" to dest.absolutePath,
            "title" to title,
            "durationMs" to dur,
            "bytes" to dest.length(),
        )
    }

    /** Duration in ms when [f] has an audio track the platform can open, else null. */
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

    /** Leftovers of an import killed mid-copy. */
    private fun purgeParts(dir: File) {
        val cutoff = System.currentTimeMillis() - 10 * 60 * 1000L
        dir.listFiles { f -> f.name.endsWith(".part") && f.lastModified() < cutoff }?.forEach { it.delete() }
    }

    private fun listFiles(): List<Map<String, Any?>> =
        mrDir().listFiles { f -> f.isFile && !f.name.endsWith(".part") }
            ?.sortedByDescending { it.lastModified() }
            ?.map {
                mapOf(
                    "id" to it.nameWithoutExtension,
                    "file" to it.absolutePath,
                    "bytes" to it.length(),
                    "modifiedMs" to it.lastModified(),
                )
            } ?: emptyList()

    /** Deletes [path] only when it is a direct child of `mr/`. */
    private fun deleteFile(path: String): Boolean {
        val f = File(path).canonicalFile
        if (f.parentFile != mrDir().canonicalFile) return false
        return f.delete()
    }

    companion object {
        private const val TAG = "MrImportPlugin"
        private const val CHANNEL = "com.dailightstudio.echomic/mr_import"
        private const val EVENT_CHANNEL = "com.dailightstudio.echomic/mr_import_events"

        // Distinct from other plugins' request codes (only the low 16 bits count).
        private const val REQ_PICK = 41701
        private const val REQ_PERMISSION = 41702

        private const val MAX_BYTES = 200L * 1024 * 1024
        private const val FREE_MARGIN = 50L * 1024 * 1024
        private const val MIN_SONG_MS = 30_000L
        private const val MAX_SONGS = 500
        private const val MAX_HELD_EVENTS = 8

        private val PICK_MIME_TYPES = arrayOf(
            "audio/mpeg", "audio/mp4", "audio/x-m4a", "audio/aac",
            "audio/wav", "audio/x-wav", "audio/flac", "audio/ogg",
        )
    }
}
