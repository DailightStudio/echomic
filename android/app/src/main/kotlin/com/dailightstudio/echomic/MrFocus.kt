package com.dailightstudio.echomic

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper

/**
 * Fallback switch (plan_grow_109 audio-focus decision): set false when requesting focus makes
 * Android 12+ fade the voice monitor along with the MR (unverified, D check).
 */
const val MR_REQUEST_FOCUS = true

/**
 * `AUDIOFOCUS_GAIN` while the MR plays so other players (Melon, YouTube) pause. [onLoss] runs on the
 * main thread when another app or a call takes focus (permanent or transient); ducking is ignored.
 * Main thread only.
 */
class MrFocus(context: Context, private val onLoss: () -> Unit) {
    private val am = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private var held = false
    private var request: AudioFocusRequest? = null

    private val listener = AudioManager.OnAudioFocusChangeListener { change ->
        if (change == AudioManager.AUDIOFOCUS_LOSS || change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT) {
            onLoss()
        }
    }

    /** True when focus is held (or not requested because of [MR_REQUEST_FOCUS]). */
    @Suppress("DEPRECATION")
    fun request(): Boolean {
        if (!MR_REQUEST_FOCUS) return true
        if (held) return true
        val r = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                        .build()
                )
                .setOnAudioFocusChangeListener(listener, Handler(Looper.getMainLooper()))
                .build()
            request = req
            am.requestAudioFocus(req)
        } else {
            am.requestAudioFocus(listener, AudioManager.STREAM_MUSIC, AudioManager.AUDIOFOCUS_GAIN)
        }
        held = r == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
        return held
    }

    @Suppress("DEPRECATION")
    fun abandon() {
        if (!held) return
        held = false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            request?.let { am.abandonAudioFocusRequest(it) }
            request = null
        } else {
            am.abandonAudioFocus(listener)
        }
    }
}
