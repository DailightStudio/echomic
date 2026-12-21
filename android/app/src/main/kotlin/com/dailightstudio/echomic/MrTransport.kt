package com.dailightstudio.echomic

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/** The native MR calls the transport needs (JNI in the plugin; a fake in tests). */
interface MrNative {
    /** 0 ok, 1 file rate above 2x the stream rate (left unloaded), 2 bad arguments. */
    fun load(fileRate: Int, durationMs: Long): Int
    fun unload()
    fun setPlaying(on: Boolean)
    fun setVolume(v: Float)
    fun beginSeek(ms: Long)
    fun freeFrames(): Int
    fun isRunning(): Boolean

    /** [buf] is a direct buffer in native byte order holding [frames] interleaved float frames. */
    fun push(buf: ByteBuffer, frames: Int, ch: Int): Int
    fun markEnd()
    fun positionMs(): Long
    fun state(): Int

    /** Song ends the audio thread has reached so far (wraps). */
    fun endCount(): Int
}

/**
 * MR decode thread (`mr-decode`, plan_grow_109 M4): the only producer of the native ring.
 *
 * Everything that touches the decoder or the ring runs on that one thread, in order, through a
 * command queue (load / unload / seek / stop). `load` is a command too: stop the old decoder (so
 * no push can follow), `MrNative.load` (resets the ring, `freeFrames()` is full), open the new
 * decoder, then decode. Decoding never waits on the ring: with less than [CHUNK_FRAMES] free the
 * thread sleeps on the queue (so a command wakes it at once; idle and not playing: a long sleep). The initial prefill is just the first
 * loop passes, and the load result is delivered right after the open, not after the prefill.
 *
 * Length: the container's is an estimate (an MP3's Xing header can say twice, or less than, what the file
 * holds, and the extractor's seek only maps time onto bytes from that same claim, so no seek can check it).
 * The load answers with it at once, as provisional. The length is the number of frames decoded from the start
 * to the end of the file, from whichever gets there first: the peaks pass ([setDuration]) or this thread
 * ([onDuration]). [durationMs], and with it the seek clamp, is that value from then on.
 *
 * Callbacks (`done`, [onDuration], [onError]) run on the decode thread; the caller marshals to its own thread.
 *
 * Ownership: the native player is process wide and a stalled old thread can outlive its engine. Each
 * transport takes a generation when its thread starts; every native call is made under [LOCK] only
 * while that generation is still the newest (a newer transport started, or [shutdown] gave up
 * waiting). A superseded thread silently stops: no push, unload or callback can reach the new owner.
 */
class MrTransport(
    private val nat: MrNative,
    private val open: (String) -> PcmSource,
    private val ringFrames: Int = RING_FRAMES,
    private val onDuration: (ms: Long) -> Unit = {},
    private val onError: (code: String) -> Unit,
) {
    /** [error] null on success; else `unreadable`, `unsupportedRate` or `closed`. [durationMs] is the container's. */
    class LoadResult(val error: String?, val durationMs: Long = 0, val sampleRate: Int = 0, val channels: Int = 0)

    private sealed interface Cmd
    private class Load(
        val path: String,
        val hintMs: Long,
        val allowed: () -> Boolean,
        val done: (LoadResult) -> Unit,
    ) : Cmd
    private class Unload(val done: () -> Unit) : Cmd
    private class Seek(val ms: Long) : Cmd
    private class SetDuration(val path: String, val ms: Long) : Cmd
    private object Stop : Cmd
    private object Wake : Cmd

    private val queue = LinkedBlockingQueue<Cmd>()
    private var thread: Thread? = null
    private var closed = false

    @Volatile
    private var myGen = 0

    /** Duration of the loaded file (the container's until the decoded one is known), 0 when none. Written by the decode thread. */
    @Volatile
    var durationMs = 0L
        private set

    // ---- any thread ---------------------------------------------------------------------------
    /** [allowed] is re-checked on the decode thread right before the load; false -> error `recording`. */
    fun load(path: String, durationHintMs: Long, allowed: () -> Boolean = { true }, done: (LoadResult) -> Unit) {
        if (!submit(Load(path, durationHintMs, allowed, done))) done(LoadResult("closed"))
    }

    fun unload(done: () -> Unit) {
        if (!submit(Unload(done))) done()
    }

    fun seek(ms: Long) {
        submit(Seek(ms))
    }

    /**
     * The decoded length of [path], counted by a whole sequential decode elsewhere (the peaks pass). Ignored
     * unless [path] is the file that is loaded when the decode thread gets to it.
     */
    fun setDuration(path: String, ms: Long) {
        synchronized(this) { if (!closed && thread != null) queue.add(SetDuration(path, ms)) }
    }

    /** Wakes an idle decode thread (the ring was full and nothing was playing): call after play. */
    fun wake() {
        synchronized(this) { if (!closed && thread != null) queue.add(Wake) }
    }

    /**
     * Stops the thread (after the queued commands), closes the decoder and unloads the native side.
     * A thread that does not finish within [joinMs] is revoked: it never touches the native side again,
     * so the unload it can no longer do is done here.
     */
    fun shutdown(joinMs: Long = 300) {
        val t: Thread?
        synchronized(this) {
            if (closed) return
            closed = true
            queue.add(Stop)
            t = thread
        }
        try { t?.join(joinMs) } catch (e: InterruptedException) { Thread.currentThread().interrupt() }
        if (t != null && t.isAlive) synchronized(LOCK) {
            // Still the owner (no newer transport took over, which would load over it anyway). Under
            // LOCK no native call of the stuck thread is running, and after the bump none can start.
            if (generation.get() == myGen) {
                generation.incrementAndGet()
                durationMs = 0
                nat.setPlaying(false)
                nat.unload()
            }
        }
    }

    @Synchronized
    private fun submit(cmd: Cmd): Boolean {
        if (closed) return false
        if (thread == null) {
            synchronized(LOCK) { myGen = generation.incrementAndGet() }
            thread = Thread({ run() }, "mr-decode").apply { isDaemon = true; start() }
        }
        queue.add(cmd)
        return true
    }

    // ---- mr-decode thread ---------------------------------------------------------------------
    private fun current() = generation.get() == myGen

    private inline fun <T> own(stale: T, f: () -> T): T =
        synchronized(LOCK) { if (generation.get() == myGen) f() else stale }

    /** Every native call of the decode thread goes through here (see the ownership note above). */
    private val n = object : MrNative {
        override fun load(fileRate: Int, durationMs: Long) = own(2) { nat.load(fileRate, durationMs) }
        override fun unload() = own(Unit) { nat.unload() }
        override fun setPlaying(on: Boolean) = own(Unit) { nat.setPlaying(on) }
        override fun setVolume(v: Float) = own(Unit) { nat.setVolume(v) }
        override fun beginSeek(ms: Long) = own(Unit) { nat.beginSeek(ms) }
        override fun freeFrames() = own(0) { nat.freeFrames() }
        override fun isRunning() = own(false) { nat.isRunning() }
        override fun push(buf: ByteBuffer, frames: Int, ch: Int) = own(0) { nat.push(buf, frames, ch) }
        override fun markEnd() = own(Unit) { nat.markEnd() }
        override fun positionMs() = own(0L) { nat.positionMs() }
        override fun state() = own(0) { nat.state() }
        override fun endCount() = own(0) { nat.endCount() }
    }

    private var source: PcmSource? = null
    private var path: String? = null  // of [source]
    // Frames read since the start of the file; -1 after a seek to anywhere else (the decoder's position is
    // then only what the container's seek map says it is, so the count would not be a length).
    private var counted = 0L
    private var endKnown = false  // [durationMs] is a decoded length, no longer the container's
    private var eof = false
    private var backoff = false
    private var chunk = FloatArray(0)
    private var bb: ByteBuffer = ByteBuffer.allocateDirect(0)
    private var pendOff = 0     // frames of [chunk] not yet accepted by the ring
    private var pendFrames = 0
    private var pushStalls = 0

    // After load/beginSeek the whole ring is handed back at once ([ringFrames] free), but an audio block
    // that began before may still be reading the old data at the old tail while the new writes (which
    // start at the old head) alias it. Until the audio thread stores a tail (any block that finishes
    // after the handover: freeFrames() then differs from the ring minus the pushes), only [guardLimit]
    // frames may be pushed: the ring minus the old content (at least [SEEK_RESERVE_FRAMES]).
    private var guardOn = false
    private var guardLimit = 0
    private var guardPushed = 0

    private fun armGuard(freeBefore: Int) {
        val limit = ringFrames - maxOf(ringFrames - freeBefore, SEEK_RESERVE_FRAMES)
        // A guard still armed (no block finished since: the free count is exactly what our pushes left)
        // keeps protecting the original content: [freeBefore] no longer counts it, so the new limit
        // alone would be looser. Only a stored tail lets go.
        val stillArmed = guardOn && freeBefore == ringFrames - guardPushed
        guardLimit = if (stillArmed) minOf(guardLimit, limit) else limit
        guardPushed = 0
        // Not running: no audio block can be in flight. Running and already below the full ring: a
        // block stored its tail between the handover and this read, room() sees that and disarms.
        guardOn = n.isRunning()
    }

    /** Frames the producer may push now. */
    private fun room(): Int {
        val free = n.freeFrames()
        if (!guardOn) return free
        if (free != ringFrames - guardPushed) {  // a block finished after the handover
            guardOn = false
            return free
        }
        return maxOf(0, guardLimit - guardPushed)
    }

    private fun run() {
        try {
            android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_AUDIO)
        } catch (t: Throwable) {
            // Not on Android (JVM test) or refused: the default priority still works.
        }
        try {
            while (current()) {
                val busy = source != null && !eof
                val r = if (busy) room() else 0
                val cmd = when {
                    !busy -> queue.take()
                    !backoff && r >= CHUNK_FRAMES -> queue.poll()
                    // No room: consumption is imminent only while playing; otherwise sleep long,
                    // play/seek/load wake the thread (a guard that is still armed just leaves the
                    // reserve unfilled until then).
                    n.state() == STATE_PLAYING -> queue.poll(SLEEP_MS, TimeUnit.MILLISECONDS)
                    else -> queue.poll(IDLE_MS, TimeUnit.MILLISECONDS)
                }
                if (cmd != null) {
                    if (!current()) {  // superseded while waiting: answered below, nothing is touched
                        queue.add(cmd)
                        break
                    }
                    if (!handle(cmd)) break
                    continue
                }
                if (busy) {
                    backoff = false
                    if (room() >= CHUNK_FRAMES) pump()
                }
            }
        } catch (e: InterruptedException) {
            // shutting down
        } finally {
            closeSource()
            durationMs = 0
            // The thread is gone for good (stopped, interrupted, or superseded by another transport's
            // generation): refuse later commands first, then answer whatever is still queued, so no
            // caller is left hanging.
            synchronized(this) { closed = true }
            while (true) {
                when (val c = queue.poll() ?: break) {
                    is Load -> c.done(LoadResult("closed"))
                    is Unload -> c.done()
                    else -> {}
                }
            }
        }
    }

    // False = stop the thread.
    private fun handle(cmd: Cmd): Boolean {
        when (cmd) {
            is Load -> doLoad(cmd)
            is Unload -> {
                closeSource()
                durationMs = 0
                n.unload()
                cmd.done()
            }
            is Seek -> doSeek(cmd.ms)
            is SetDuration -> if (source != null && cmd.path == path && cmd.ms > 0) {
                endKnown = true
                durationMs = cmd.ms
            }
            Wake -> {}
            Stop -> {
                closeSource()
                durationMs = 0
                n.unload()
                return false
            }
        }
        return true
    }

    private fun doLoad(cmd: Load) {
        // Checked here, not only where the call arrived: a recording may have started in between.
        // Nothing is touched, the current song keeps playing.
        if (!cmd.allowed()) {
            cmd.done(LoadResult("recording"))
            return
        }
        closeSource()  // no push can follow from here on
        durationMs = 0
        val src = try {
            open(cmd.path)
        } catch (e: Exception) {
            n.unload()  // the old song is gone; do not leave it loaded without a producer
            cmd.done(LoadResult("unreadable"))
            return
        }
        // Provisional (see the class doc): nothing is decoded to answer the load.
        val dur = if (src.durationUs > 0) src.durationUs / 1000 else cmd.hintMs
        val freeBefore = n.freeFrames()
        val rc = if (dur > 0) n.load(src.sampleRate, dur) else 2
        if (rc != 0) {
            src.close()
            n.unload()
            cmd.done(LoadResult(if (rc == 1) "unsupportedRate" else "unreadable"))
            return
        }
        armGuard(freeBefore)
        source = src
        path = cmd.path
        counted = 0
        endKnown = false
        eof = false
        backoff = false
        pendOff = 0
        pendFrames = 0
        pushStalls = 0
        chunk = FloatArray(CHUNK_FRAMES * src.channels)
        bb = ByteBuffer.allocateDirect(CHUNK_FRAMES * src.channels * 4).order(ByteOrder.nativeOrder())
        durationMs = dur
        cmd.done(LoadResult(null, dur, src.sampleRate, src.channels))
    }

    private fun doSeek(ms: Long) {
        val src = source ?: return
        val dur = durationMs
        val target = if (dur > 0) ms.coerceIn(0, dur) else maxOf(ms, 0)
        try {
            src.seekTo(target * 1000)
        } catch (e: Exception) {
            fail()
            return
        }
        val freeBefore = n.freeFrames()
        n.beginSeek(target)
        armGuard(freeBefore)
        pendOff = 0
        pendFrames = 0
        pushStalls = 0
        counted = if (target == 0L) 0 else -1
        eof = false
    }

    // One chunk: decode (unless a previous partial push is pending) and push.
    private fun pump() {
        val src = source ?: return
        val ch = src.channels
        try {
            if (pendFrames == 0) {
                val got = src.read(chunk)
                if (got <= 0) {
                    // The whole file went through the decoder, start to end: that count is its length.
                    if (counted > 0 && !endKnown) {
                        endKnown = true
                        val ms = counted * 1000 / src.sampleRate
                        durationMs = ms
                        if (current()) onDuration(ms)
                    }
                    n.markEnd()
                    eof = true
                    return
                }
                if (counted >= 0) counted += got
                pendOff = 0
                pendFrames = got
            }
            bb.clear()
            bb.asFloatBuffer().put(chunk, pendOff * ch, pendFrames * ch)
            val taken = n.push(bb, pendFrames, ch)
            if (taken > 0) {
                pendOff += taken
                pendFrames -= taken
                pushStalls = 0
                if (guardOn) guardPushed += taken
            } else {
                backoff = true
                if (++pushStalls > MAX_PUSH_STALLS) fail()
            }
        } catch (e: Exception) {
            fail()
        }
    }

    // A broken decoder is not recoverable (later seeks would flush an errored codec and re-emit the
    // error): drop it and unload natively, so the state reads "none" and play is refused.
    private fun fail() {
        closeSource()
        durationMs = 0
        n.setPlaying(false)
        n.unload()
        if (current()) onError("unreadable")
    }

    private fun closeSource() {
        val s = source
        source = null
        path = null
        pendOff = 0
        pendFrames = 0
        try { s?.close() } catch (e: Exception) { }
    }

    companion object {
        const val CHUNK_FRAMES = 4096

        internal const val STATE_PLAYING = 2

        /**
         * Frames to keep unwritten after a load/seek while a block may still be in flight: one block
         * (mr_player.h kHistGuard = 4096 stream frames, up to 2x as many file frames) + kTailKeep (40)
         * + kMaxTaps (72) of resampler look-around. Mirrors mr_player.h; keep in sync.
         */
        internal const val SEEK_RESERVE_FRAMES = 2 * 4096 + 40 + 72

        /** mr_player.h kRingFrames: what freeFrames() reports right after a load/beginSeek. Keep in sync. */
        internal const val RING_FRAMES = 1 shl 17
        internal const val IDLE_MS = 1000L
        private const val SLEEP_MS = 20L
        private const val MAX_PUSH_STALLS = 100  // ~2 s of the ring refusing a push it reported room for

        // Process wide: the native MR player is one object, so is its owner.
        private val LOCK = Any()
        private val generation = AtomicInteger()
    }
}
