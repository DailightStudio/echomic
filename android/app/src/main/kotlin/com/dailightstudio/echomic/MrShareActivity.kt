package com.dailightstudio.echomic

import android.app.Activity
import android.content.ClipData
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import java.util.UUID

/** Contract between [MrShareActivity] and [MrImportPlugin]. */
object MrShare {
    const val ACTION = "com.dailightstudio.echomic.action.IMPORT_MR"
    const val EXTRA_ID = "mr_import_id"
    const val EXTRA_TOKEN = "mr_import_token"
    const val EXTRA_TYPE = "mr_import_type"
    const val EXTRA_ERROR = "mr_import_error"

    // Process-lifetime secret. A forged intent from another app, or one the system
    // re-delivers after process death, carries no / a stale token and is ignored.
    val token: String = UUID.randomUUID().toString()
}

/**
 * No-UI entry for share-in / open-with. It owns the SEND / VIEW filters so
 * [MainActivity] is never started inside the sender's task (a second activity
 * would build a second FlutterEngine and its teardown would stop the live
 * session). It re-launches the single existing MainActivity task and forwards
 * the URI with a read grant, then finishes.
 */
class MrShareActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) {
            try {
                forward(intent)
            } catch (e: Exception) {
                android.util.Log.w("MrShareActivity", "forward failed", e)
            }
        }
        finish()
    }

    private fun forward(src: Intent?) {
        val uri: Uri? = when (src?.action) {
            Intent.ACTION_SEND -> streamExtra(src) ?: src.clipData?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.uri
            Intent.ACTION_VIEW -> src.data
            else -> null
        }
        val fwd = Intent(this, MainActivity::class.java).apply {
            action = MrShare.ACTION
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            putExtra(MrShare.EXTRA_ID, UUID.randomUUID().toString())
            putExtra(MrShare.EXTRA_TOKEN, MrShare.token)
            src?.type?.let { putExtra(MrShare.EXTRA_TYPE, it) }
            if (uri != null && uri.scheme == "content") {
                data = uri
                clipData = ClipData.newRawUri("mr", uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            } else {
                // Reported to Dart as import_error instead of vanishing.
                putExtra(MrShare.EXTRA_ERROR, "unreadable")
            }
        }
        startActivity(fwd)
    }

    @Suppress("DEPRECATION")
    private fun streamExtra(intent: Intent): Uri? =
        if (Build.VERSION.SDK_INT >= 33) {
            intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            intent.getParcelableExtra(Intent.EXTRA_STREAM)
        }
}
