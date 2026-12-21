package com.dailightstudio.echomic

import java.io.File
import java.io.IOException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** JVM tests for the file-echo render flow with a fake decoder and a fake native sink. */
class FileEchoRenderTest {
    @get:Rule val folder = TemporaryFolder()

    private class FakeSource(
        val totalFrames: Int,
        override val sampleRate: Int = 1000,
        override val channels: Int = 2,
        val failAfterFrames: Int = -1,
        val reportDuration: Boolean = true,
        val onRead: () -> Unit = {},
    ) : PcmSource {
        override val durationUs = if (reportDuration) totalFrames * 1_000_000L / sampleRate else 0L
        var given = 0
        var closed = false
        override fun read(dst: FloatArray): Int {
            onRead()
            if (failAfterFrames in 0..given) throw IOException("decode error")
            val n = minOf(dst.size / channels, totalFrames - given)
            for (i in 0 until n * channels) dst[i] = 0.5f
            given += n
            return n
        }
        override fun seekTo(us: Long) {}
        override fun close() { closed = true }
    }

    private class FakeSink(
        val tmp: File,
        val sr: Int,
        val ch: Int,
        val failFeedAt: Int = -1,
        val finishOk: Boolean = true,
    ) : EchoSink {
        var frames = 0L
        var feeds = 0
        var released = false
        var finished = false
        init { tmp.writeText("partial") }  // the native writer creates the file at open
        override fun feed(buf: FloatArray, frames: Int): Boolean {
            if (feeds++ == failFeedAt) return false
            this.frames += frames
            return true
        }
        override fun finish(): Boolean {
            finished = true
            if (finishOk) tmp.writeText("complete")
            return finishOk
        }
        override fun release() { released = true }
    }

    private val tmp get() = File(folder.root, "cache/echo_render.tmp").also { it.parentFile!!.mkdirs() }
    private val dest get() = File(folder.root, "recordings")

    private fun run(
        src: FakeSource,
        maxSeconds: Int = 600,
        failFeedAt: Int = -1,
        finishOk: Boolean = true,
        cancelled: () -> Boolean = { false },
        progress: MutableList<Double> = mutableListOf(),
        sinks: MutableList<FakeSink> = mutableListOf(),
        rename: (File, File) -> Boolean = { a, b -> a.renameTo(b) },
        stem: String = "echo_song",
    ): FileEchoOutcome =
        FileEchoRender.render(
            openSource = { src },
            openSink = { t, sr, ch -> FakeSink(t, sr, ch, failFeedAt, finishOk).also { sinks += it } },
            tmp = tmp,
            destDir = dest,
            stem = stem,
            maxSeconds = maxSeconds,
            isCancelled = cancelled,
            onProgress = { progress += it },
            rename = rename,
        )

    @Test fun done_movesTempIntoRecordingsAndLeavesNoTemp() {
        val src = FakeSource(5000)
        val sinks = mutableListOf<FakeSink>()
        val out = run(src, sinks = sinks)
        assertEquals("done", out.code)
        val f = File(out.path!!)
        assertEquals(File(dest, "echo_song.wav").absolutePath, f.absolutePath)
        assertEquals("complete", f.readText())
        assertFalse(tmp.exists())
        assertEquals(5000L, sinks[0].frames)
        assertTrue(sinks[0].finished && sinks[0].released && src.closed)
    }

    @Test fun tempIsNotVisibleInRecordingsBeforeFinish() {
        var listedWhileRendering: List<String>? = null
        val src = FakeSource(5000, onRead = { listedWhileRendering = dest.list()?.toList() ?: emptyList() })
        run(src)
        assertEquals(emptyList<String>(), listedWhileRendering)
    }

    @Test fun maxSecondsCapsTheInput() {
        val src = FakeSource(totalFrames = 10_000, sampleRate = 1000)  // 10 s of input
        val sinks = mutableListOf<FakeSink>()
        assertEquals("done", run(src, maxSeconds = 2, sinks = sinks).code)
        assertEquals(2000L, sinks[0].frames)
    }

    @Test fun capOffByOneChunkBoundary() {
        // The cap is not a multiple of the chunk size: the last chunk is cut, not dropped or overshot.
        val src = FakeSource(totalFrames = 20_000, sampleRate = 3000)
        val sinks = mutableListOf<FakeSink>()
        run(src, maxSeconds = 3, sinks = sinks)
        assertEquals(9000L, sinks[0].frames)
    }

    @Test fun shortFileIsRenderedWhole() {
        val sinks = mutableListOf<FakeSink>()
        run(FakeSource(300), sinks = sinks)
        assertEquals(300L, sinks[0].frames)
    }

    @Test fun maxSecondsIsClamped() {
        assertEquals(1, FileEchoRender.clampSeconds(0))
        assertEquals(1, FileEchoRender.clampSeconds(-5))
        assertEquals(60, FileEchoRender.clampSeconds(60))
        assertEquals(600, FileEchoRender.clampSeconds(100000))
    }

    @Test fun progressIsMonotoneBelowOneAndOnlyOnPercentChange() {
        val p = mutableListOf<Double>()
        run(FakeSource(100_000, sampleRate = 100_000), progress = p)
        assertTrue(p.isNotEmpty())
        assertEquals(p.sorted(), p)
        assertEquals(p.distinct(), p)
        assertTrue(p.all { it in 0.0..0.99 })
        assertEquals(0.99, p.last(), 1e-9)
    }

    @Test fun progressUsesTheCapAsTotalWhenTheFileIsLonger() {
        val p = mutableListOf<Double>()
        run(FakeSource(100_000, sampleRate = 1000), maxSeconds = 10, progress = p)
        assertEquals(0.99, p.last(), 1e-9)  // reached 100% of the 10 s, not 10% of 100 s
    }

    @Test fun unknownDurationStillProgressesWithoutExceedingTheCap() {
        val p = mutableListOf<Double>()
        run(FakeSource(2000, reportDuration = false), maxSeconds = 4, progress = p)
        assertTrue(p.isNotEmpty() && p.all { it < 1.0 })
    }

    @Test fun cancelDeletesTempAndCreatesNothing() {
        var reads = 0
        val src = FakeSource(1_000_000, onRead = { reads++ })
        val sinks = mutableListOf<FakeSink>()
        val out = run(src, sinks = sinks, cancelled = { reads >= 3 })
        assertEquals("cancelled", out.code)
        assertNull(out.path)
        assertFalse(tmp.exists())
        assertEquals(emptyList<String>(), dest.list()?.toList() ?: emptyList<String>())
        assertFalse(sinks[0].finished)
        assertTrue(sinks[0].released && src.closed)
    }

    @Test fun cancelAfterFinishStillDeletesTemp() {
        val sinks = mutableListOf<FakeSink>()
        val out = run(FakeSource(100), sinks = sinks, cancelled = { sinks.firstOrNull()?.finished == true })
        assertEquals("cancelled", out.code)
        assertFalse(tmp.exists())
        assertEquals(emptyList<String>(), dest.list()?.toList() ?: emptyList<String>())
    }

    @Test fun readErrorIsUnreadableAndDeletesTemp() {
        val src = FakeSource(10_000, failAfterFrames = 4096)
        val out = run(src)
        assertEquals("unreadable", out.code)
        assertFalse(tmp.exists())
        assertTrue(src.closed)
    }

    @Test fun emptyDecodeIsUnreadable() {
        val out = run(FakeSource(0))
        assertEquals("unreadable", out.code)
        assertFalse(tmp.exists())
    }

    @Test fun openFailureIsUnreadable() {
        val out = FileEchoRender.render(
            openSource = { throw IOException("DRM") },
            openSink = { _, _, _ -> error("not reached") },
            tmp = tmp, destDir = dest, stem = "echo_x", maxSeconds = 60,
            isCancelled = { false }, onProgress = {},
        )
        assertEquals("unreadable", out.code)
    }

    @Test fun staleTempIsRemovedAtStart() {
        tmp.writeText("leftover")
        val out = FileEchoRender.render(
            openSource = { throw IOException("x") },
            openSink = { _, _, _ -> null },
            tmp = tmp, destDir = dest, stem = "echo_x", maxSeconds = 60,
            isCancelled = { false }, onProgress = {},
        )
        assertEquals("unreadable", out.code)
        assertFalse(tmp.exists())
    }

    @Test fun sinkOpenFailureAndWriteFailureDeleteTemp() {
        val noSink = FileEchoRender.render(
            openSource = { FakeSource(100) },
            openSink = { t, _, _ -> t.writeText("x"); null },
            tmp = tmp, destDir = dest, stem = "echo_x", maxSeconds = 60,
            isCancelled = { false }, onProgress = {},
        )
        assertEquals("write_failed", noSink.code)
        assertFalse(tmp.exists())

        assertEquals("write_failed", run(FakeSource(20_000), failFeedAt = 1).code)
        assertFalse(tmp.exists())
        assertEquals("write_failed", run(FakeSource(100), finishOk = false).code)
        assertFalse(tmp.exists())
        assertEquals(emptyList<String>(), dest.list()?.toList() ?: emptyList<String>())
    }

    @Test fun surroundIsDownmixedToMono() {
        val sinks = mutableListOf<FakeSink>()
        run(FakeSource(100, channels = 6), sinks = sinks)
        assertEquals(1, sinks[0].ch)
        assertEquals(100L, sinks[0].frames)
        assertEquals(2, FileEchoRender.outChannels(2))
        assertEquals(1, FileEchoRender.outChannels(1))
        assertEquals(1, FileEchoRender.outChannels(8))
        val dst = FloatArray(2)
        FileEchoRender.downmixToMono(floatArrayOf(1f, 0f, 0f, 1f, 1f, 1f, 0f, 0f, 0f, 0f, 0f, 3f), dst, 2, 6)
        assertEquals(4f / 6f, dst[0], 1e-6f)
        assertEquals(0.5f, dst[1], 1e-6f)
    }

    @Test fun existingNameGetsNumberedSuffix() {
        dest.mkdirs()
        File(dest, "echo_song.wav").writeText("old")
        File(dest, "echo_song_2.wav").writeText("old")
        val out = run(FakeSource(100))
        assertEquals("echo_song_3.wav", File(out.path!!).name)
        assertEquals("old", File(dest, "echo_song.wav").readText())
    }

    @Test fun failedRenameFallsBackToCopyViaPart() {
        var renames = 0
        val out = run(FakeSource(100), rename = { a, b -> renames++; if (b.name.endsWith(".part")) a.renameTo(b) else false })
        assertEquals("done", out.code)
        assertEquals(1, renames)
        assertEquals("complete", File(out.path!!).readText())
        assertEquals(listOf("echo_song.wav"), dest.list()!!.toList())
        assertFalse(tmp.exists())
    }

    @Test fun outputStem() {
        assertEquals("echo_My Song", FileEchoRender.outputStem("My Song.mp3"))
        assertEquals("echo_a.b", FileEchoRender.outputStem("a.b.m4a"))
        assertEquals("echo_audio", FileEchoRender.outputStem(null))
        assertEquals("echo_audio", FileEchoRender.outputStem(""))
        assertEquals("echo_audio", FileEchoRender.outputStem("???.wav"))
        assertEquals("echo_x y", FileEchoRender.outputStem("../x:y.wav"))
        assertEquals("echo_노래 연습", FileEchoRender.outputStem("노래 연습.m4a"))
        assertEquals("echo_" + "a".repeat(60), FileEchoRender.outputStem("a".repeat(100) + ".mp3"))
        assertNotNull(FileEchoRender.outputStem("a\u0000b\n.wav"))
        assertEquals("echo_a b", FileEchoRender.outputStem("a\u0000b\n.wav"))
    }

    @Test fun uniqueFileMatchesLiveRecordingScheme() {
        val d = folder.newFolder("rec")
        assertEquals("20260101_000000.wav", RecordingFiles.uniqueFile(d, "20260101_000000").name)
        File(d, "20260101_000000.wav").writeText("")
        assertEquals("20260101_000000_2.wav", RecordingFiles.uniqueFile(d, "20260101_000000").name)
    }
}
