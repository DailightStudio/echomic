package com.dailightstudio.echomic

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** The Recordings folder check of file echo: a folder that cannot be made is no_space (full volume) or io_error. */
class RecordingFilesTest {
    @get:Rule val folder = TemporaryFolder()

    @Test
    fun anExistingOrMakeableFolderIsUsable() {
        val dir = File(folder.root, "recordings")
        assertNull(RecordingFiles.unusableReason(dir) { error("not asked") })
        assertTrue(dir.isDirectory)
        assertNull(RecordingFiles.unusableReason(dir) { error("not asked") })
    }

    @Test
    fun aFolderThatCannotBeMadeOnAFullVolumeIsNoSpace() {
        val blocker = folder.newFile("recordings")  // a file where the folder must go: mkdirs fails
        assertEquals("no_space", RecordingFiles.unusableReason(blocker) { true })
    }

    @Test
    fun aFolderThatCannotBeMadeOnAVolumeWithRoomIsIoError() {
        val blocker = folder.newFile("recordings")
        assertEquals("io_error", RecordingFiles.unusableReason(blocker) { false })
    }

    @Test
    fun aMissingFolderDoesNotThrowWhenAskingForSpace() {
        // StatFs on a missing path throws IllegalArgumentException; the check asks the nearest existing parent.
        // (JVM: android.jar stubs throw RuntimeException, so only the walk-up is exercised through unusableReason.)
        val missing = File(folder.root, "a/b/c")
        assertNull(RecordingFiles.unusableReason(missing) { error("not asked") })
        assertTrue(missing.isDirectory)
    }
}
