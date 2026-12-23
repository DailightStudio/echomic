package com.dailightstudio.echomic

import android.content.Context
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.net.Uri
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.ByteOrder

/** Pull source of interleaved float PCM. [PcmDecoder] is the real one; tests can fake it. */
interface PcmSource : AutoCloseable {
    val sampleRate: Int
    val channels: Int

    /** 0 when the container does not say. */
    val durationUs: Long

    /** Fills [dst] with whole interleaved frames; returns the frame count, 0 at end of stream. */
    fun read(dst: FloatArray): Int

    fun seekTo(us: Long)

    /**
     * For a seek by decoding (see [MrTransport]): puts the decoder on a frame it has read before in order from
     * the start, usually within a second before [frame] and 12 s at most ([SampleIndex.DROP_MAX_US]), found by the
     * bytes of the file and not by the container's timeline ([SampleIndex]). Returns that frame, counted from the
     * start of the file: the next [read] starts there. 0 when it went back to the start instead (the decoder's
     * extractor was moved and did not land where the search had). -1, and nothing was moved, when it knows no
     * such place (also where the seeks of the container do not tell it): the decoder goes on from where it is.
     * [from]: the frame it is on now, -1 when that is not known; a place that is not past it, on the way to a
     * [frame] ahead, is none.
     */
    fun resumeAt(frame: Long, from: Long): Long = -1

    /**
     * Has the source keep what [resumeAt] goes by, from the sample it is on (right after the open, or after a
     * [seekTo] 0). Only the MR transport asks: whoever reads a file once, in order, pays nothing for it.
     */
    fun keepCheckpoints() {}

    /**
     * Before a [seekTo] made while the length of the file is not known: has a source with checkpoints leave an
     * extractor where the read from the start got to, for [resumeAt] to read on with or compare with. Only the MR
     * transport asks.
     */
    fun keepWitness() {}

    /** Whether [keepCheckpoints] was called: a source that was not asked holds nothing of the kind. */
    val hasCheckpoints: Boolean get() = false

    /**
     * After [resumeAt]: what was read since is not what follows that place in the file, so the place was another
     * (a part of the file that is there twice, byte for byte). The frames counted from it are wrong.
     */
    val astray: Boolean get() = false
}

/**
 * Streaming decoder for a local audio file: `MediaExtractor` on the first audio track (mime audio/xxx) feeding a
 * synchronous `MediaCodec`, output converted to interleaved float. Chunked, never holds the file.
 * Shared by the MR transport (plan_grow_109 M4), the peaks pass and file echo (F2). Only the transport seeks by
 * decoding, so only its decoder keeps the checkpoints of that ([keepCheckpoints]).
 *
 * Not thread safe: one thread owns the instance. The constructor blocks until the first output
 * buffer (so the real [sampleRate] / [channels] are known) and throws [IOException] when the file
 * cannot be decoded. A rate or channel change after the first frame was returned is an error
 * ([IOException] from [read]); before that it is accepted (implicit-SBR HE-AAC / HE-AACv2 PS on some
 * vendor codecs announce the real format only after an empty first buffer).
 */
class PcmDecoder private constructor(private val attach: (MediaExtractor) -> Unit) : PcmSource {
    constructor(path: String) : this({ it.setDataSource(path) })

    /** A picked `content://` document (file echo): no copy into app storage. */
    constructor(context: Context, uri: Uri) : this({ it.setDataSource(context, uri, null) })

    override var sampleRate = 0
        private set
    override var channels = 0
        private set
    override var durationUs = 0L
        private set

    private var extractor = MediaExtractor()  // the one the codec is fed from: after resumeAt or keepWitness, maybe another
    private var codec: MediaCodec? = null
    private val info = MediaCodec.BufferInfo()

    private var floatPcm = false
    private var bytesPerFrame = 0
    private var inputDone = false
    private var outputDone = false
    private var pcmReturned = false  // read() has handed out at least one frame

    // Output buffer currently being consumed by read().
    private var curIdx = -1
    private var curBuf: ByteBuffer? = null

    // After seekTo: drop decoded frames before this time (the codec restarts at a sync frame).
    private var seekTargetUs = -1L
    private var skipFrames = 0L

    // After resumeAt: the frame (counted from the start of the file) to hand out first.
    private var resumeFrame = -1L
    private var maxInput = 0
    private var scratch: ByteBuffer? = null
    private var track = -1
    private val extractors = arrayListOf(extractor)  // every one opened, for close()

    // The index of what was fed to the codec, and a second extractor on the same file, opened by the first
    // [resumeAt] or [keepWitness] (the place is looked for with this one, so the decoder's own stays where it is until the place is
    // found, and then stays there as the witness while the probe becomes the decoder's: see [Checkpoints]).
    // Only when asked for: [keepCheckpoints].
    private val checkpoints = Checkpoints(ExCursor(extractor)) { openProbe() }

    private inner class ExCursor(val ex: MediaExtractor) : SampleCursor {
        override fun seekTo(us: Long) = ex.seekTo(us, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
        override fun timeUs() = ex.sampleTime
        override fun hash(): Int {
            val b = scratch ?: ByteBuffer.allocateDirect(maxOf(maxInput, 1 shl 16)).also { scratch = it }
            return SampleIndex.hashOf(b, maxOf(ex.readSampleData(b, 0), 0))
        }
        override fun advance() { ex.advance() }
        override fun release() {
            // Off the list first: close() releases what is on it, and not twice.
            if (extractors.remove(ex)) try { ex.release() } catch (e: Exception) { }
        }
    }

    private fun openProbe(): SampleCursor {
        val ex = MediaExtractor()
        try {
            attach(ex)
            ex.selectTrack(track)
        } catch (e: Exception) {
            ex.release()
            throw e
        }
        extractors += ex
        return ExCursor(ex)
    }

    init {
        try {
            open(attach)
        } catch (t: Throwable) {
            close()
            throw if (t is IOException) t else IOException(t.message ?: "decoder open failed", t)
        }
    }

    private fun open(attach: (MediaExtractor) -> Unit) {
        attach(extractor)
        var mime: String? = null
        var fmt: MediaFormat? = null
        for (i in 0 until extractor.trackCount) {
            val f = extractor.getTrackFormat(i)
            val m = f.getString(MediaFormat.KEY_MIME)
            if (m != null && m.startsWith("audio/")) {
                extractor.selectTrack(i)
                track = i
                mime = m
                fmt = f
                break
            }
        }
        if (mime == null || fmt == null) throw IOException("no audio track")
        if (fmt.containsKey(MediaFormat.KEY_DURATION)) {
            durationUs = try { fmt.getLong(MediaFormat.KEY_DURATION) } catch (e: Exception) { 0L }
        }
        if (fmt.containsKey(MediaFormat.KEY_MAX_INPUT_SIZE)) {
            maxInput = try { fmt.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE) } catch (e: Exception) { 0 }
        }
        val c = MediaCodec.createDecoderByType(mime)
        codec = c
        c.configure(fmt, null, null, 0)
        c.start()
        // The output format (real rate / channels, e.g. after HE-AAC SBR) is known once the first
        // buffer arrives; that buffer stays held for the first read().
        if (!fetch()) throw IOException("no audio decoded")
    }

    override fun read(dst: FloatArray): Int {
        val ch = channels
        val maxFrames = dst.size / ch
        var n = 0
        while (n < maxFrames) {
            if (!fetch()) break
            val buf = curBuf!!
            val avail = buf.remaining() / bytesPerFrame
            if (avail == 0) {  // trailing partial frame
                buf.position(buf.limit())
                continue
            }
            val take = minOf(avail, maxFrames - n)
            var o = n * ch
            if (floatPcm) {
                for (i in 0 until take * ch) dst[o++] = buf.getFloat()
            } else {
                for (i in 0 until take * ch) dst[o++] = buf.getShort() * (1f / 32768f)
            }
            n += take
            pcmReturned = true
        }
        return n
    }

    override fun seekTo(us: Long) {
        val c = codec ?: throw IOException("closed")
        val t = maxOf(us, 0L)
        extractor.seekTo(t, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
        checkpoints.seeked(t)
        restart(c)
        seekTargetUs = t
    }

    // The samples the codec has had already are not hashed again: the index starts after them.
    override fun keepCheckpoints() = checkpoints.keep()

    override fun keepWitness() {
        checkpoints.holdWitness()
        extractor = (checkpoints.main as ExCursor).ex
    }

    override val hasCheckpoints: Boolean get() = checkpoints.hasCheckpoints

    override val astray: Boolean get() = checkpoints.astray

    override fun resumeAt(frame: Long, from: Long): Long {
        val c = codec ?: throw IOException("closed")
        val at = checkpoints.resume(frame, sampleRate, from)
        extractor = (checkpoints.main as ExCursor).ex
        if (at == SampleIndex.NOT_KNOWN) return -1
        if (at < 0) {
            // LOST: the extractor that was to be put on the place (the decoder's, or the probe where the decoder's
            // stays at the end of the index, see SampleIndex.witness) is not on the sample the probe found, or
            // failed. The decoder's may have been moved, so from 0, for a target ahead of the decoder too. A retry
            // would land in the same place (the same seek on the same file), so there is none.
            seekTo(0)
            return 0
        }
        restart(c)
        resumeFrame = at
        return at
    }

    // The extractor was moved: nothing the codec holds or has handed out counts any more.
    private fun restart(c: MediaCodec) {
        // flush() invalidates every outstanding buffer index: drop the held one without releasing.
        curIdx = -1
        curBuf = null
        c.flush()
        inputDone = false
        outputDone = false
        seekTargetUs = -1
        resumeFrame = -1
        skipFrames = 0
    }

    override fun close() {
        val c = codec
        codec = null
        curIdx = -1
        curBuf = null
        if (c != null) {
            try { c.stop() } catch (e: Exception) { }
            try { c.release() } catch (e: Exception) { }
        }
        for (ex in extractors) try { ex.release() } catch (e: Exception) { }
        extractors.clear()
    }

    // Makes curBuf hold at least one byte of PCM; false at end of stream.
    private fun fetch(): Boolean {
        val c = codec ?: throw IOException("closed")
        var idle = 0
        while (true) {
            val cur = curBuf
            if (cur != null && cur.hasRemaining()) return true
            if (curIdx >= 0) {
                c.releaseOutputBuffer(curIdx, false)
                curIdx = -1
                curBuf = null
            }
            if (outputDone) return false
            feedInput(c)
            val idx = c.dequeueOutputBuffer(info, DEQUEUE_TIMEOUT_US)
            when {
                idx >= 0 -> {
                    idle = 0
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) outputDone = true
                    if (sampleRate == 0) applyFormat(c.outputFormat)
                    val buf = c.getOutputBuffer(idx)
                    if (buf == null || info.size <= 0) {
                        c.releaseOutputBuffer(idx, false)
                        continue
                    }
                    buf.position(info.offset)
                    buf.limit(info.offset + info.size)
                    buf.order(ByteOrder.nativeOrder())
                    if (seekTargetUs >= 0) {
                        val d = seekTargetUs - info.presentationTimeUs
                        skipFrames = if (d > 0) d * sampleRate / 1_000_000L else 0L
                        seekTargetUs = -1
                    }
                    if (resumeFrame >= 0) {
                        skipFrames = maxOf(resumeFrame - SampleIndex.frameOf(info.presentationTimeUs, sampleRate), 0L)
                        resumeFrame = -1
                    }
                    if (skipFrames > 0) {
                        val drop = minOf(skipFrames, (info.size / bytesPerFrame).toLong())
                        buf.position(buf.position() + (drop * bytesPerFrame).toInt())
                        skipFrames -= drop
                    }
                    curIdx = idx
                    curBuf = buf
                }
                idx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> applyFormat(c.outputFormat)
                idx == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                    if (++idle > MAX_IDLE_TRIES) throw IOException("decoder stalled")
                }
                // INFO_OUTPUT_BUFFERS_CHANGED (deprecated): nothing to do.
            }
        }
    }

    private fun feedInput(c: MediaCodec) {
        if (inputDone) return
        repeat(FEED_PER_PASS) {
            val i = c.dequeueInputBuffer(0)
            if (i < 0) return
            val buf = c.getInputBuffer(i) ?: return
            val n = extractor.readSampleData(buf, 0)
            if (n < 0) {
                c.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                inputDone = true
                return
            }
            // The time is the extractor's, or after resumeAt that of the read from the start (see SampleIndex).
            val t = extractor.sampleTime
            c.queueInputBuffer(i, 0, n, checkpoints.fed(buf, n, t), 0)
            extractor.advance()
        }
    }

    private fun applyFormat(f: MediaFormat) {
        val rate = f.getInteger(MediaFormat.KEY_SAMPLE_RATE)
        val ch = f.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
        // KEY_PCM_ENCODING ("pcm-encoding", API 24): absent means 16-bit.
        val enc = if (f.containsKey(PCM_ENCODING_KEY)) f.getInteger(PCM_ENCODING_KEY) else ENCODING_PCM_16BIT
        if (rate <= 0 || ch <= 0) throw IOException("bad output format")
        if (enc != ENCODING_PCM_16BIT && enc != ENCODING_PCM_FLOAT) throw IOException("unsupported PCM encoding $enc")
        if (!formatChangeAllowed(sampleRate, channels, rate, ch, pcmReturned)) {
            throw IOException("output format changed mid-stream")
        }
        sampleRate = rate
        channels = ch
        floatPcm = enc == ENCODING_PCM_FLOAT
        bytesPerFrame = ch * (if (floatPcm) 4 else 2)
    }

    private companion object {
        const val DEQUEUE_TIMEOUT_US = 10_000L
        const val MAX_IDLE_TRIES = 500  // ~5 s without any output
        const val FEED_PER_PASS = 4
        const val PCM_ENCODING_KEY = "pcm-encoding"
        const val ENCODING_PCM_16BIT = 2  // android.media.AudioFormat
        const val ENCODING_PCM_FLOAT = 4
    }
}

/** The output format may change until the first PCM frame has been handed out ([curRate] 0 = none yet). */
internal fun formatChangeAllowed(curRate: Int, curCh: Int, rate: Int, ch: Int, pcmReturned: Boolean): Boolean =
    curRate == 0 || !pcmReturned || (rate == curRate && ch == curCh)
