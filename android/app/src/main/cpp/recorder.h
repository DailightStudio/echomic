#ifndef ECHOMIC_RECORDER_H
#define ECHOMIC_RECORDER_H

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <sys/statvfs.h>
#include <thread>

// Records the final (post-limiter) output to a 16-bit PCM WAV file.
//
// Audio thread: push() copies the block into a lock-free SPSC float ring
// (no allocation, no locks, no logging); a full ring drops the whole block
// and bumps overruns(). Writer thread (owned here): every 20 ms drains the
// ring, clip-converts to int16 and fwrite()s; on exit patches the WAV header
// sizes and closes the file. start()/stop() are control-thread only (the
// engine calls them under its lifecycleLock_).
//
// Stop reasons: whatever stop() is given ("user"/"engine"), "cap" when
// maxSeconds is reached, "low_space" (see below), "no_space" when a write fails with ENOSPC/EDQUOT (disk
// full), "error" for any other write failure. A failure (no_space/error) found while the
// writer finishes (final drain, header patch, close) overrides user/cap/engine; the first
// failure stays. A take whose header could not be patched or whose file could not be
// closed is invalid: it is deleted and reports 0 ms.
//
// Low space: when start() is given minFreeBytes > 0, the writer thread (never the audio
// thread) asks the free space of the volume holding the file about once a second; below
// minFreeBytes it ends the run with "low_space" and finalizes normally. That is a clean save
// (valid file, kept), not a failure: the no_space/error paths above stay the last safety net.
class Recorder {
public:
    Recorder() : ring_(new float[kRingSize]) {}
    ~Recorder() { stop("engine"); }

    // Stop reason for a failed write: out of space (ENOSPC, or a quota) is told apart so the
    // app can say "storage full"; everything else is a plain "error".
    static const char *writeFailReason(int err) {
        return err == ENOSPC || err == EDQUOT ? "no_space" : "error";
    }

    // Free bytes on the volume holding `path`; negative when unknown (then nothing is stopped).
    using FreeBytesFn = std::function<int64_t(const std::string &path)>;

    static int64_t statvfsFreeBytes(const std::string &path) {
        struct statvfs s;
        if (statvfs(path.c_str(), &s) != 0) return -1;
        return static_cast<int64_t>(s.f_bavail) * static_cast<int64_t>(s.f_frsize);
    }

    // Tests: replace the free-space reading / its interval. Control thread, while not recording.
    void setFreeBytesFn(FreeBytesFn fn) { freeBytes_ = std::move(fn); }
    void setSpaceCheckInterval(std::chrono::milliseconds d) { spaceCheckInterval_ = d; }

    Recorder(const Recorder &) = delete;
    Recorder &operator=(const Recorder &) = delete;

    bool start(const char *path, int sampleRate, int channels, int maxSeconds,
               int64_t minFreeBytes = 0) {
        if (active_.load() || !path || sampleRate <= 0 || channels <= 0 || maxSeconds <= 0)
            return false;
        if (writer_.joinable()) writer_.join();  // previous run ended itself (cap/error)

        FILE *f = std::fopen(path, "wb");
        if (!f) return false;
        // Unbuffered: what fwrite reports written is what reached the file, so a full disk
        // can never leave counted-but-unwritten samples behind in a stdio buffer.
        if (std::setvbuf(f, nullptr, _IONBF, 0) != 0) {
            std::fclose(f);
            std::remove(path);
            return false;
        }
        uint8_t header[44] = {};
        if (std::fwrite(header, 1, sizeof(header), f) != sizeof(header)) {
            std::fclose(f);
            std::remove(path);
            return false;
        }

        {
            std::lock_guard<std::mutex> lock(infoLock_);
            path_ = path;
            reason_.clear();
        }
        file_ = f;
        sampleRate_ = sampleRate;
        channels_ = channels;
        maxSamples_ = static_cast<int64_t>(maxSeconds) * sampleRate * channels;
        minFreeBytes_ = minFreeBytes;
        spacePath_ = path;
        samplesWritten_.store(0);
        failReason_ = "error";
        overruns_.store(0);
        ended_.store(false);
        // Consumer owns tail_: discard anything a stale push left behind.
        tail_.store(head_.load(std::memory_order_acquire), std::memory_order_release);
        recording_.store(true, std::memory_order_release);
        active_.store(true, std::memory_order_release);
        writer_ = std::thread(&Recorder::writerLoop, this);
        return true;
    }

    void stop(const char *reason) {
        end(reason ? reason : "user");
        if (writer_.joinable()) writer_.join();
    }

    // Audio thread only.
    void push(const float *data, int samples) {
        if (samples <= 0 || !active_.load(std::memory_order_acquire)) return;
        const size_t n = static_cast<size_t>(samples);
        const size_t head = head_.load(std::memory_order_relaxed);
        const size_t tail = tail_.load(std::memory_order_acquire);
        if (n > kRingSize - (head - tail)) {
            overruns_.fetch_add(1, std::memory_order_relaxed);
            return;
        }
        for (size_t i = 0; i < n; ++i) ring_[(head + i) & kRingMask] = data[i];
        head_.store(head + n, std::memory_order_release);
    }

    // Flips false only after the final drain + header patch, and after the
    // reason is published: a reader that sees false sees the final
    // lastReason()/durationMs().
    bool isRecording() const { return recording_.load(std::memory_order_acquire); }
    int64_t durationMs() const {
        const int64_t frames = samplesWritten_.load() / (channels_ > 0 ? channels_ : 1);
        return sampleRate_ > 0 ? frames * 1000 / sampleRate_ : 0;
    }
    uint32_t overruns() const { return overruns_.load(); }
    std::string lastPath() {
        std::lock_guard<std::mutex> lock(infoLock_);
        return path_;
    }
    std::string lastReason() {
        std::lock_guard<std::mutex> lock(infoLock_);
        return reason_;
    }

private:
    static constexpr size_t kRingSize = size_t{1} << 18;
    static constexpr size_t kRingMask = kRingSize - 1;
    static constexpr size_t kChunk = 4096;

    static bool isFailure(const std::string &r) { return r == "no_space" || r == "error"; }

    // A failure reason is never replaced (so a late "user" cannot hide it); anything else is.
    void setReason(const char *r) {
        std::lock_guard<std::mutex> lock(infoLock_);
        if (!isFailure(reason_)) reason_ = r;
    }

    // Failure found by the writer thread: ends the run if nobody did yet and, if somebody
    // did (user stop, cap), still makes the failure the reason.
    void fail(const char *reason) {
        end(reason);
        setReason(reason);
    }

    // First caller (stop() or the writer's cap/error) wins: publishes its
    // reason, then signals the producer/writer via active_.
    void end(const char *reason) {
        if (ended_.exchange(true)) return;
        setReason(reason);
        active_.store(false, std::memory_order_release);
    }

    // Returns false on a write error.
    bool drain() {
        int16_t out[kChunk];
        size_t tail = tail_.load(std::memory_order_relaxed);
        const size_t head = head_.load(std::memory_order_acquire);
        while (tail != head) {
            const int64_t room = maxSamples_ - samplesWritten_.load(std::memory_order_relaxed);
            if (room <= 0) break;
            size_t n = std::min(head - tail, kChunk);
            if (static_cast<int64_t>(n) > room) n = static_cast<size_t>(room);
            for (size_t i = 0; i < n; ++i) {
                float s = ring_[(tail + i) & kRingMask];
                s = s > 1.0f ? 1.0f : (s < -1.0f ? -1.0f : s);
                out[i] = static_cast<int16_t>(s * 32767.0f);
            }
            const size_t w = std::fwrite(out, sizeof(int16_t), n, file_);
            const int err = errno;
            samplesWritten_.fetch_add(static_cast<int64_t>(w), std::memory_order_relaxed);
            if (w != n) {
                failReason_ = writeFailReason(err);
                tail_.store(head, std::memory_order_release);
                return false;
            }
            tail += n;
            tail_.store(tail, std::memory_order_release);
        }
        // Past the cap: discard whatever is left.
        if (samplesWritten_.load(std::memory_order_relaxed) >= maxSamples_)
            tail_.store(head, std::memory_order_release);
        return true;
    }

    void writerLoop() {
        bool ok = true;
        auto nextSpaceCheck = std::chrono::steady_clock::now() + spaceCheckInterval_;
        while (active_.load(std::memory_order_acquire)) {
            std::this_thread::sleep_for(std::chrono::milliseconds(20));
            if (!drain()) { ok = false; fail(failReason_); break; }
            if (samplesWritten_.load() >= maxSamples_) { end("cap"); break; }
            if (minFreeBytes_ > 0) {
                const auto now = std::chrono::steady_clock::now();
                if (now >= nextSpaceCheck) {
                    nextSpaceCheck = now + spaceCheckInterval_;
                    const int64_t free = freeBytes_(spacePath_);
                    if (free >= 0 && free < minFreeBytes_) { end("low_space"); break; }
                }
            }
        }
        // Whatever arrived before active_ flipped; a failure here overrides user/cap.
        if (ok && !drain()) fail(failReason_);
        finalize();
        recording_.store(false, std::memory_order_release);
    }

    static void put32(uint8_t *p, uint32_t v) {
        p[0] = v & 0xFF; p[1] = (v >> 8) & 0xFF; p[2] = (v >> 16) & 0xFF; p[3] = (v >> 24) & 0xFF;
    }
    static void put16(uint8_t *p, uint16_t v) { p[0] = v & 0xFF; p[1] = (v >> 8) & 0xFF; }

    void finalize() {
        // Whole frames only (a short write can end inside one).
        const int64_t frames = samplesWritten_.load() / channels_;
        const uint32_t dataBytes =
            static_cast<uint32_t>(frames * channels_ * static_cast<int64_t>(sizeof(int16_t)));
        uint8_t h[44];
        std::memcpy(h, "RIFF", 4);
        put32(h + 4, 36 + dataBytes);
        std::memcpy(h + 8, "WAVEfmt ", 8);
        put32(h + 16, 16);                                   // fmt chunk size
        put16(h + 20, 1);                                    // PCM
        put16(h + 22, static_cast<uint16_t>(channels_));
        put32(h + 24, static_cast<uint32_t>(sampleRate_));
        put32(h + 28, static_cast<uint32_t>(sampleRate_ * channels_ * 2));  // byte rate
        put16(h + 32, static_cast<uint16_t>(channels_ * 2));               // block align
        put16(h + 34, 16);                                   // bits per sample
        std::memcpy(h + 36, "data", 4);
        put32(h + 40, dataBytes);
        int err = 0;
        if (std::fseek(file_, 0, SEEK_SET) != 0 || std::fwrite(h, 1, sizeof(h), file_) != sizeof(h) ||
            std::fflush(file_) != 0)
            err = errno ? errno : EIO;
        if (std::fclose(file_) != 0 && !err) err = errno ? errno : EIO;
        file_ = nullptr;
        if (err) {
            // No valid header or a failed close: the file is not a WAV a player can open.
            fail(writeFailReason(err));
            samplesWritten_.store(0);
            std::remove(lastPath().c_str());
        }
    }

    std::unique_ptr<float[]> ring_;
    std::atomic<size_t> head_{0};  // producer (audio thread)
    std::atomic<size_t> tail_{0};  // consumer (writer thread)
    std::atomic<bool> active_{false};     // producer gate / writer loop condition
    std::atomic<bool> ended_{true};       // end() claimed; true while idle
    std::atomic<bool> recording_{false};  // public state; false after finalize
    std::atomic<int64_t> samplesWritten_{0};
    std::atomic<uint32_t> overruns_{0};

    std::thread writer_;
    FILE *file_ = nullptr;
    int sampleRate_ = 0;
    int channels_ = 0;
    int64_t maxSamples_ = 0;
    const char *failReason_ = "error";  // writer thread only: reason for a failed write
    int64_t minFreeBytes_ = 0;          // 0: no low-space stop
    std::string spacePath_;             // set before the writer starts, read by it only
    FreeBytesFn freeBytes_ = &Recorder::statvfsFreeBytes;
    std::chrono::milliseconds spaceCheckInterval_{1000};

    std::mutex infoLock_;
    std::string path_;
    std::string reason_;
};

#endif  // ECHOMIC_RECORDER_H
