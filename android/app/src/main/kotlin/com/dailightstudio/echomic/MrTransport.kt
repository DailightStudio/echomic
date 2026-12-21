package com.dailightstudio.echomic

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** The native MR calls the transport needs (JNI in the plugin; a fake in tests). */
interface MrNative {
    /** 0 ok, 1 file rate above 2x the stream rate (left unloaded), 2 bad arguments. */
    fun load(fileRate: Int, durationMs: Long): Int
    fun unload()
    fun setPlaying(on: Boolean)
    fun setVolume(v: Float)
    fun beginSeek(ms: Long)
    fun freeFrames(): Int

    /** [buf] is a direct buffer in native byte order holding [frames] interleaved float frames. */
    fun push(buf: ByteBuffer, frames: Int, ch: Int): Int
    fun markEnd()
    fun positionMs(): Long
    fun state(): Int
}

/**
 * MR decode thread (`mr-decode`, plan_grow_109 M4): the only producer of the native ring.
 *
 * Everything that touches the decoder or the ring runs on that one thread, in order, through a
 * command queue (load / unload / seek / stop). `load` is a command too: stop the old decoder (so
 * no push can follow), `MrNative.load` (resets the ring, `freeFrames()` is full), open the new
 * decoder, then decode. Decoding never waits on the ring: with less than [CHUNK_FRAMES] free the
 * thread sleeps on the queue (so a command wakes it at once). The initial prefill is just the first
 * loop passes, and the load result is delivered right after the open, not after the prefill.
 *
 * Callbacks (`done`, [onError]) run on the decode thread; the caller marshals to its own thread.
 */
class MrTransport(
    private val nat: MrNative,
    private val open: (String) -> PcmSource,
    private val onError: (code: String) -> Unit,
) {
    /** [error] null on success; else `unreadable`, `unsupportedRate` or `closed`. */
    class LoadResult(val error: String?, val durationMs: Long = 0, val sampleRate: Int = 0, val channels: Int = 0)

    private sealed interface Cmd
    private class Load(val path: String, val hintMs: Long, val done: (LoadResult) -> Unit) : Cmd
    private class Unload(val done: () -> Unit) : Cmd
    private class Seek(val ms: Long) : Cmd
    private object Stop : Cmd

    private val queue = LinkedBlockingQueue<Cmd>()
    private var thread: Thread? = null
    private var closed = false

    /** Duration of the loaded file, 0 when none. Written by the decode thread. */
    @Volatile
    var durationMs = 0L
        private set

    // ---- any thread ---------------------------------------------------------------------------
    fun load(path: String, durationHintMs: Long, done: (LoadResult) -> Unit) {
        if (!submit(Load(path, durationHintMs, done))) done(LoadResult("closed"))
    }

    fun unload(done: () -> Unit) {
        if (!submit(Unload(done))) done()
    }

    fun seek(ms: Long) {
        submit(Seek(ms))
    }

    /** Stops the thread (after the queued commands), closes the decoder and unloads the native side. */
    fun shutdown(joinMs: Long = 300) {
        val t: Thread?
        synchronized(this) {
            if (closed) return
            closed = true
            queue.add(Stop)
            t = thread
        }
        try { t?.join(joinMs) } catch (e: InterruptedException) { Thread.currentThread().interrupt() }
    }

    @Synchronized
    private fun submit(cmd: Cmd): Boolean {
        if (closed) return false
        if (thread == null) {
            thread = Thread({ run() }, "mr-decode").apply { isDaemon = true; start() }
        }
        queue.add(cmd)
        return true
    }

    // ---- mr-decode thread ---------------------------------------------------------------------
    private var source: PcmSource? = null
    private var eof = false
    private var failed = false
    private var backoff = false
    private var chunk = FloatArray(0)
    private var bb: ByteBuffer = ByteBuffer.allocateDirect(0)
    private var pendOff = 0     // frames of [chunk] not yet accepted by the ring
    private var pendFrames = 0
    private var pushStalls = 0

    private fun run() {
        try {
            android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_AUDIO)
        } catch (t: Throwable) {
            // Not on Android (JVM test) or refused: the default priority still works.
        }
        try {
            while (true) {
                val busy = source != null && !eof && !failed
                val cmd = when {
                    !busy -> queue.take()
                    !backoff && nat.freeFrames() >= CHUNK_FRAMES -> queue.poll()
                    else -> queue.poll(SLEEP_MS, TimeUnit.MILLISECONDS)
                }
                if (cmd != null) {
                    if (!handle(cmd)) break
                    continue
                }
                if (busy) {
                    backoff = false
                    if (nat.freeFrames() >= CHUNK_FRAMES) pump()
                }
            }
        } catch (e: InterruptedException) {
            // shutting down
        } finally {
            closeSource()
            // Anything still queued (only possible after an interrupt) must not leave a caller hanging.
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
                nat.unload()
                cmd.done()
            }
            is Seek -> doSeek(cmd.ms)
            Stop -> {
                closeSource()
                durationMs = 0
                nat.unload()
                return false
            }
        }
        return true
    }

    private fun doLoad(cmd: Load) {
        closeSource()  // no push can follow from here on
        durationMs = 0
        val src = try {
            open(cmd.path)
        } catch (e: Exception) {
            nat.unload()  // the old song is gone; do not leave it loaded without a producer
            cmd.done(LoadResult("unreadable"))
            return
        }
        val dur = if (src.durationUs > 0) src.durationUs / 1000 else cmd.hintMs
        val rc = if (dur > 0) nat.load(src.sampleRate, dur) else 2
        if (rc != 0) {
            src.close()
            nat.unload()
            cmd.done(LoadResult(if (rc == 1) "unsupportedRate" else "unreadable"))
            return
        }
        source = src
        eof = false
        failed = false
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
        nat.beginSeek(target)
        pendOff = 0
        pendFrames = 0
        pushStalls = 0
        eof = false
        failed = false
    }

    // One chunk: decode (unless a previous partial push is pending) and push.
    private fun pump() {
        val src = source ?: return
        val ch = src.channels
        try {
            if (pendFrames == 0) {
                val n = src.read(chunk)
                if (n <= 0) {
                    nat.markEnd()
                    eof = true
                    return
                }
                pendOff = 0
                pendFrames = n
            }
            bb.clear()
            bb.asFloatBuffer().put(chunk, pendOff * ch, pendFrames * ch)
            val taken = nat.push(bb, pendFrames, ch)
            if (taken > 0) {
                pendOff += taken
                pendFrames -= taken
                pushStalls = 0
            } else {
                backoff = true
                if (++pushStalls > MAX_PUSH_STALLS) fail()
            }
        } catch (e: Exception) {
            fail()
        }
    }

    private fun fail() {
        failed = true
        nat.setPlaying(false)
        onError("unreadable")
    }

    private fun closeSource() {
        val s = source
        source = null
        pendOff = 0
        pendFrames = 0
        try { s?.close() } catch (e: Exception) { }
    }

    companion object {
        const val CHUNK_FRAMES = 4096
        private const val SLEEP_MS = 20L
        private const val MAX_PUSH_STALLS = 100  // ~2 s of the ring refusing a push it reported room for
    }
}
