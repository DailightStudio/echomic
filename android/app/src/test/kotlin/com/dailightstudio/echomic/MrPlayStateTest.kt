package com.dailightstudio.echomic

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** play()/seek/poll bookkeeping of MrController and the decoder's output-format rule (no Android needed). */
class MrPlayStateTest {
    private val ended = MrPlayState.STATE_ENDED
    private val playing = MrPlayState.STATE_PLAYING
    private val paused = 1

    @Test fun playAfterEndRewindsAndASecondTapStillHasASeek() {
        val s = MrPlayState()
        assertTrue(s.onPoll(ended))   // the end: focus goes
        assertTrue(s.onPlay(ended))
        // Double tap while the rewind is still queued: rewinding again is harmless, staying silent is not.
        assertTrue(s.onPlay(ended))
        assertFalse("a replay is waiting for its seek: keep the focus", s.onPoll(ended))
    }

    // Finding 1, scenario 1: a second play() with no state change in between (double tap).
    @Test fun doubleTapWhilePlayingStillEndsTheSong() {
        val s = MrPlayState()
        s.onSeek(paused)
        assertFalse(s.onPlay(paused))
        assertFalse(s.onPoll(playing))
        assertFalse(s.onPlay(playing))  // second tap, the poll sees no change
        assertFalse(s.onPoll(playing))
        assertTrue("the end must release the focus", s.onPoll(ended))
        assertTrue("and the next play must rewind", s.onPlay(ended))
    }

    // Finding 1, scenario 2: paused -> seek near the end -> play -> ended, all between two polls.
    @Test fun seekNearEndThenPlayEndingWithinOnePollIsARealEnd() {
        val s = MrPlayState()
        assertFalse(s.onPoll(paused))
        s.onSeek(paused)
        assertFalse(s.onPlay(paused))
        assertTrue("the end must release the focus", s.onPoll(ended))
        assertTrue("and the next play must rewind", s.onPlay(ended))
    }

    @Test fun seekAfterEndThenPlayDoesNotRewind() {
        val s = MrPlayState()
        assertTrue(s.onPoll(ended))
        s.onSeek(ended)  // native stays ENDED until the audio thread applies the seek
        assertTrue("nothing plays yet", s.onPoll(ended))
        assertFalse(s.onPlay(ended))
        assertFalse("the play waits for the seek", s.onPoll(ended))
        assertFalse(s.onPoll(playing))
        assertTrue("a later real end", s.onPoll(ended))
        assertTrue(s.onPlay(ended))
    }

    // The seek was applied, the rest played and ended again and no poll saw it: the stale seek flag
    // may cost the focus release, never the sound.
    @Test fun aSeekAfterEndIsHonouredByOnePlayOnly() {
        val s = MrPlayState()
        s.onSeek(ended)
        assertFalse(s.onPlay(ended))
        assertTrue(s.onPlay(ended))
        assertTrue(s.onPlay(ended))
    }

    @Test fun aSeekAfterAWaitingPlayDoesNotStopTheNextPlayFromRewinding() {
        val s = MrPlayState()
        assertTrue(s.onPlay(ended))
        s.onSeek(ended)
        assertTrue(s.onPlay(ended))
    }

    @Test fun seekConfirmedByNativeIsForgotten() {
        val s = MrPlayState()
        s.onSeek(ended)
        assertFalse(s.onPoll(paused))  // the audio thread applied it
        assertTrue(s.onPoll(ended))    // cannot happen while paused, but nothing may be left over
        assertTrue(s.onPlay(ended))
    }

    @Test fun replayBeforeThePollSawTheEndKeepsFocusUntilTheNextEnd() {
        val s = MrPlayState()
        assertFalse(s.onPoll(playing))
        assertTrue(s.onPlay(ended))  // the user replays before any poll saw the end
        assertFalse("stale ENDED must not abandon focus", s.onPoll(ended))
        assertFalse(s.onPoll(playing))
        assertTrue("a later real end does", s.onPoll(ended))
    }

    // Same, but the seek was applied before the next poll: PLAYING both times, no change to report.
    @Test fun replayConfirmedWithoutAStateChangeStillEnds() {
        val s = MrPlayState()
        assertFalse(s.onPoll(playing))
        assertTrue(s.onPlay(ended))
        assertFalse(s.onPoll(playing))
        assertTrue(s.onPoll(ended))
        assertTrue(s.onPlay(ended))
    }

    // Seek to ~the end, play: the restart plays a few ms and ends again before a poll sees anything but
    // ENDED. Native's end count moved on, so that is a real end: the focus must go.
    @Test fun restartThatEndedAgainWithinOnePollAbandonsFocus() {
        val s = MrPlayState()
        assertTrue(s.onPoll(ended, 1))
        s.onSeek(ended, 1)
        assertFalse(s.onPlay(ended, 1))
        assertFalse("the restart has not ended yet", s.onPoll(ended, 1))
        assertTrue("it ended again: no focus kept forever", s.onPoll(ended, 2))
        assertTrue("and the next play must rewind", s.onPlay(ended, 2))
    }

    @Test fun rewindThatEndedAgainWithinOnePollAbandonsFocus() {
        val s = MrPlayState()
        assertTrue(s.onPlay(ended, 1))
        assertFalse(s.onPoll(ended, 1))
        assertTrue(s.onPoll(ended, 2))
        assertTrue(s.onPlay(ended, 2))
    }

    @Test fun errorAbandonsAndOtherStatesDoNot() {
        val s = MrPlayState()
        assertTrue(s.onPoll(MrPlayState.STATE_ERROR))
        assertFalse(s.onPoll(paused))
        assertFalse(s.onPoll(MrPlayState.STATE_NONE))
        assertFalse(s.onPoll(playing))
    }

    // Finding 4: a load the decode thread refused (recording) leaves the old song as it was.
    @Test fun refusedLoadKeepsFocusAndSeekState() {
        val s = MrPlayState()
        s.onSeek(ended)
        assertFalse(s.onLoadResult("recording", ended))
        assertFalse("the seek of the old song still counts", s.onPlay(ended))
        assertFalse(s.onLoadResult("recording", playing))
    }

    @Test fun loadThatReplacedTheSongDropsFocusAndSeekState() {
        val s = MrPlayState()
        s.onSeek(ended)
        assertTrue(s.onLoadResult(null, paused))
        assertTrue(s.onPlay(ended))
        assertTrue("the old song is gone after a failed load too", s.onLoadResult("unreadable", MrPlayState.STATE_NONE))
        assertFalse("a play() for the new song arrived first: its focus stays", s.onLoadResult(null, playing))
    }

    @Test fun unloadClearsSeek() {
        val s = MrPlayState()
        s.onSeek(ended)
        s.onUnload()
        assertTrue(s.onPlay(ended))
    }

    @Test fun formatMayChangeOnlyBeforeFirstFrame() {
        assertTrue(formatChangeAllowed(0, 0, 24000, 1, false))      // first announcement
        assertTrue(formatChangeAllowed(24000, 1, 48000, 2, false))  // HE-AAC SBR/PS before any PCM
        assertTrue(formatChangeAllowed(48000, 2, 48000, 2, true))   // same format is fine
        assertFalse(formatChangeAllowed(24000, 1, 48000, 2, true))  // mid-stream change
        assertEquals(false, formatChangeAllowed(48000, 2, 48000, 1, true))
    }
}
