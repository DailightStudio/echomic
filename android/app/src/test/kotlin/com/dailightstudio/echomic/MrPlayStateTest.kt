package com.dailightstudio.echomic

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** play()/seek/poll bookkeeping of MrController and the decoder's output-format rule (no Android needed). */
class MrPlayStateTest {
    private val ended = MrPlayState.STATE_ENDED
    private val playing = 2

    @Test fun playAfterEndRewinds() {
        val s = MrPlayState()
        assertTrue(s.onPlay(ended))
        assertFalse("second tap must not rewind again", s.onPlay(ended))
    }

    @Test fun seekAfterEndThenPlayDoesNotRewind() {
        val s = MrPlayState()
        assertTrue(s.onStateChange(ended))  // poll saw the end (fresh)
        s.onSeek()                          // native state is still ENDED until the audio thread syncs
        assertFalse(s.onPlay(ended))
    }

    @Test fun nextNaturalEndRewindsAgainAfterEarlierSeek() {
        val s = MrPlayState()
        s.onSeek()
        assertFalse(s.onPlay(playing))
        assertFalse(s.onStateChange(playing))  // the poll sees PLAYING first
        assertTrue(s.onStateChange(ended))
        assertTrue(s.onPlay(ended))
    }

    @Test fun loadClearsSeek() {
        val s = MrPlayState()
        s.onSeek()
        s.onLoadOrUnload()
        assertTrue(s.onPlay(ended))
    }

    @Test fun staleEndedAfterQuickPlayKeepsFocus() {
        val s = MrPlayState()
        assertFalse(s.onStateChange(playing))
        s.onPlay(ended)  // user replays before the poll noticed the end
        assertFalse("stale ENDED must not abandon focus", s.onStateChange(ended))
        assertFalse(s.onStateChange(playing))
        assertTrue("a later real end does", s.onStateChange(ended))
    }

    @Test fun errorAbandonsAndOtherStatesDoNot() {
        val s = MrPlayState()
        assertTrue(s.onStateChange(MrPlayState.STATE_ERROR))
        assertFalse(s.onStateChange(1))
    }

    @Test fun formatMayChangeOnlyBeforeFirstFrame() {
        assertTrue(formatChangeAllowed(0, 0, 24000, 1, false))      // first announcement
        assertTrue(formatChangeAllowed(24000, 1, 48000, 2, false))  // HE-AAC SBR/PS before any PCM
        assertTrue(formatChangeAllowed(48000, 2, 48000, 2, true))   // same format is fine
        assertFalse(formatChangeAllowed(24000, 1, 48000, 2, true))  // mid-stream change
        assertEquals(false, formatChangeAllowed(48000, 2, 48000, 1, true))
    }
}
