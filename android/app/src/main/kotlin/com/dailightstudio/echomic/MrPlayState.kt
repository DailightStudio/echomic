package com.dailightstudio.echomic

/**
 * Main-thread bookkeeping of [MrController] that has no Android dependency (JVM-tested):
 * when play() must rewind an ended song, and when the poll may release audio focus.
 *
 * The native state stays ENDED until the audio thread applies a queued seek, so "ENDED" alone cannot
 * tell a finished song from one that a queued seek is about to restart. Both flags below describe
 * such a seek. They are set only while native reads ENDED and dropped only by native itself: any
 * reading that is not ENDED, or an end count different from the one play() saw (a restart that ended
 * again within one tick; every call here carries both readings, the poll delivers them on every tick,
 * not only on changes). Nothing depends on the order of polls and calls.
 *
 * A reading can still be missed (ENDED -> playing -> ENDED between two ticks), so a flag may outlive
 * the seek it stands for. play() therefore trusts a user seek only when no play() has been waiting
 * since (nothing can have played and ended again), and trusts it once: every other play() at ENDED
 * queues its own rewind, so play() at ENDED always has a seek that restarts the song.
 */
internal class MrPlayState {
    private var seekAtEnd = false    // the user seeked: the next play() resumes there, no rewind
    private var playPending = false  // play() waits for a seek to leave ENDED: not a (new) end yet
    private var pendingEnds = 0      // native end count when that play() was pressed

    fun onSeek(nativeState: Int, ends: Int = 0) {
        observe(nativeState, ends)
        if (nativeState == STATE_ENDED) seekAtEnd = true
    }

    fun onUnload() = clear()

    /**
     * A load answered with [error] (null = loaded). True = abandon audio focus. A load refused for
     * `recording` touched nothing: the old song keeps its focus and its seek state. [nativeState]
     * PLAYING after a load means a play() already arrived for the new song: its focus stays.
     */
    fun onLoadResult(error: String?, nativeState: Int): Boolean {
        if (error == "recording") return false
        clear()
        return nativeState != STATE_PLAYING
    }

    /** True when play() must queue a seek to 0 first. Call only when play() goes ahead. */
    fun onPlay(nativeState: Int, ends: Int = 0): Boolean {
        observe(nativeState, ends)
        if (nativeState != STATE_ENDED) return false
        val rewind = !seekAtEnd || playPending
        seekAtEnd = false
        playPending = true
        pendingEnds = ends
        return rewind
    }

    /** Every poll tick, with the current native state. True = abandon audio focus (idempotent). */
    fun onPoll(nativeState: Int, ends: Int = 0): Boolean {
        observe(nativeState, ends)
        return nativeState == STATE_ERROR || (nativeState == STATE_ENDED && !playPending)
    }

    // [ends] is native's end count. A restart that played and ended again between two ticks leaves the
    // state ENDED all along, but the count moved past the one play() saw: that is a real end.
    private fun observe(nativeState: Int, ends: Int) {
        if (nativeState != STATE_ENDED || (playPending && ends != pendingEnds)) clear()
    }

    private fun clear() {
        seekAtEnd = false
        playPending = false
    }

    companion object {
        const val STATE_NONE = 0
        const val STATE_PLAYING = 2
        const val STATE_ENDED = 3
        const val STATE_ERROR = 4
    }
}
