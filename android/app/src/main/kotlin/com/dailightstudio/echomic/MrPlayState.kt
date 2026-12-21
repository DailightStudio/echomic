package com.dailightstudio.echomic

/**
 * Main-thread bookkeeping of [MrController] that has no Android dependency (JVM-tested):
 * when play() must rewind an ended song, and when a polled end-of-track may release audio focus.
 */
internal class MrPlayState {
    // The native state stays ENDED until the audio thread applies a queued seek, so "ENDED" alone
    // cannot tell a finished song from one the user already seeked back into.
    private var seekedSinceEnd = false
    private var playSeq = 0      // bumped by every play()/load/unload
    private var polledSeq = 0    // playSeq at the previous polled state change

    fun onSeek() { seekedSinceEnd = true }

    fun onLoadOrUnload() {
        seekedSinceEnd = false
        playSeq++
    }

    /** True when play() must queue a seek to 0 first (ended, and the user has not seeked since). */
    fun onPlay(nativeState: Int): Boolean {
        playSeq++
        val rewind = nativeState == STATE_ENDED && !seekedSinceEnd
        if (rewind) seekedSinceEnd = true  // a second tap must not rewind again
        return rewind
    }

    /**
     * The poll saw the native state change to [state]. True = abandon audio focus. A play() since the
     * previous change makes an ENDED/ERROR reading stale (the native state lags a queued seek).
     */
    fun onStateChange(state: Int): Boolean {
        val fresh = polledSeq == playSeq
        polledSeq = playSeq
        if (state != STATE_ENDED && state != STATE_ERROR) return false
        if (!fresh) return false
        if (state == STATE_ENDED) seekedSinceEnd = false
        return true
    }

    companion object {
        const val STATE_NONE = 0
        const val STATE_ENDED = 3
        const val STATE_ERROR = 4
    }
}
