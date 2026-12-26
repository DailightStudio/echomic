#ifndef ECHOMIC_MR_PLAYER_H
#define ECHOMIC_MR_PLAYER_H

// In-engine MR (accompaniment) player (plan_grow_109 steps M1/M3; the Android engine mixes it in runDsp).
//
// Threads:
//   control   prepare / load / unload / setPlaying / setVolume / setRecordDelayFrames (any one thread
//             at a time; they take ctlMtx_, never used on the audio thread).
//   producer  (decoder) freeFrames / pushInterleaved / beginSeek / markEnd. One thread. load() and
//             unload() must not overlap with the producer pushing (stop the decoder, load, restart).
//   audio     render (the only writer of the history and of all playback state).
//   tap       readAt / mixRecord (single reader of the history, e.g. the iOS tap thread).
//
// Everything the audio thread owns is changed by the other threads only through two seqlocks
// (ctlGen_ for prepare/load/unload, gen_ for seeks), so render never blocks, allocates or logs.
// One-shot events (flush on load/unload, history clear on prepare) are generation counters, not
// flags: any number of prepare()/load()/unload() calls between two audio blocks each take effect
// (the audio thread applies the newest flush point once, and the history clear once).
// Contract: prepare() runs while the streams are stopped; load()/unload() run with the producer
// stopped. A prepare() is the stream restart marker: the new stream starts from silence, so the first
// block after it is exact zeros (gain 0, last output 0; no declick from the old stream's last sample,
// which the new stream never played) and a playing MR fades in from 0 over 5 ms, whatever the fade
// state was when the stream stopped. A session stopped before its fade-out rendered never leaks MR
// into the next one, and a restart never steps up to the MR level.
// load()/unload()/beginSeek() hand the whole ring back to the producer at once. A block that began
// before that call may still be reading the ring while the producer overwrites it: that one chunk
// (<= kHistGuard frames) can play garbled old-position samples, the next chunk applies the new state.
// Likewise such a block that reaches the end of song A cannot clear playing_/ended_ of a newer load
// (it checks the flush generation), except for the few instructions between that check and its store.
// Nor is such an end one of what a beginSeek() started: the ends counted and the generation of the
// last seek are one atomic word (endTag_), and the audio thread counts an end with one compare-exchange
// that fails once a newer seek is in the word. So an end is counted before the seek (endCount() read
// after beginSeek() has it, and the seek goes from "ended", paused, as any seek after the end does) or
// it is not counted and does not touch ended_/playing_: never an end after the seek that the seek's
// own audio did not reach.
// The resampler table is double buffered: while the audio thread is running, issue at most
// one publish that re-plans it (a load/prepare with a new rate pair) per audio block; with the
// streams stopped any number is fine.
//
// Position bookkeeping: the ring is indexed by an absolute, ever increasing stream index (head_).
// A seek or load starts a new segment at idxBase_ (= head_ when it was issued); file frame of ring
// index i is posBase_ + (i - idxBase_). Samples below idxBase_ are zeros to the resampler.

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <memory>
#include <mutex>

#include "compressor.h"

#ifndef MR_TEST_ON_END
#define MR_TEST_ON_END(self) ((void)0)  // sim hook: runs inside render() when the end of track is reached
#endif

class MrPlayer {
public:
    static constexpr int kRingFrames = 1 << 17;   // file-rate mono ring
    static constexpr int kHistFrames = 1 << 17;   // stream-rate mono history
    static constexpr int kHistGuard = 4096;       // newest block may overwrite this much of the oldest
    static constexpr int kMaxTaps = 72;           // 2 * ceil(16 zero crossings at 2x downsampling)
    static constexpr int kPhases = 256;
    static constexpr double kBeta = 6.5;          // Kaiser shape; 6.0-6.7 is a plateau (23 kHz at 48->44.1 < -66 dB)
    static constexpr double kCutoff = 0.46;       // of min(fileRate, streamRate)
    static constexpr int kMaxRecDelayFrames = kHistFrames - 2 * kHistGuard;
    static constexpr int kRecFade = 256;          // frames of the D crossfade in mixRecord (~5 ms)
    static constexpr int kStateNone = 0, kStatePaused = 1, kStatePlaying = 2, kStateEnded = 3;
    static constexpr int kStateError = 4;         // loaded, but unplayable at the current stream rate
    static constexpr int kLoadOk = 0, kLoadUnsupportedRate = 1, kLoadBadArgs = 2;

    MrPlayer()
        : ring_(new float[kRingFrames]()), hist_(new float[kHistFrames]()) {
        tab_[0].reset(new float[(kPhases + 1) * kMaxTaps]());
        tab_[1].reset(new float[(kPhases + 1) * kMaxTaps]());
        setStreamParams(48000);
        recLimiter_.prepare(48000);
    }

    // ---- control thread ---------------------------------------------------------------------
    // Re-plans the resampler for the new stream rate, clears the history, keeps ring and position.
    // Returns false when a loaded file is now above 2x the stream rate: the player outputs silence and
    // state() reports kStateError until a prepare() with a usable rate (or a new load/unload).
    bool prepare(int streamRate) {
        if (streamRate < 8000 || streamRate > 384000) return false;
        std::lock_guard<std::mutex> lk(ctlMtx_);
        ctlSr_ = streamRate;
        recLimiter_.prepare(streamRate);
        return publish(false, true);
    }

    // Resets position/ring segment/underruns and starts a new file. Returns kLoadUnsupportedRate
    // when the file rate is above 2x the stream rate (the player is left unloaded).
    int load(int fileRate, int64_t durationFrames) {
        if (fileRate < 8000 || fileRate > 384000 || durationFrames < 0) return kLoadBadArgs;
        std::lock_guard<std::mutex> lk(ctlMtx_);
        ctlFr_ = fileRate;
        fileRate_.store(fileRate, std::memory_order_relaxed);
        ctlLoaded_ = !(ctlSr_ > 0 && fileRate > 2 * ctlSr_);
        durationFrames_.store(durationFrames, std::memory_order_relaxed);
        durationMs_.store(durationFrames * 1000 / fileRate, std::memory_order_relaxed);
        playing_.store(false, std::memory_order_relaxed);
        ended_.store(false, std::memory_order_relaxed);
        underruns_.store(0, std::memory_order_relaxed);
        posFrames_.store(0, std::memory_order_relaxed);
        posMs_.store(0, std::memory_order_relaxed);
        loaded_.store(ctlLoaded_, std::memory_order_relaxed);
        const bool ok = publish(true, false);
        releaseRing();
        return (ctlLoaded_ && ok) ? kLoadOk : kLoadUnsupportedRate;
    }

    void unload() {
        std::lock_guard<std::mutex> lk(ctlMtx_);
        ctlLoaded_ = false;
        playing_.store(false, std::memory_order_relaxed);
        ended_.store(false, std::memory_order_relaxed);
        loaded_.store(false, std::memory_order_relaxed);
        posFrames_.store(0, std::memory_order_relaxed);
        posMs_.store(0, std::memory_order_relaxed);
        durationMs_.store(0, std::memory_order_relaxed);
        fileRate_.store(0, std::memory_order_relaxed);
        publish(true, false);
        releaseRing();
    }

    void setPlaying(bool p) { playing_.store(p, std::memory_order_relaxed); }
    void setVolume(float v) {
        if (!std::isfinite(v)) return;
        volume_.store(std::min(std::max(v, 0.0f), 1.0f), std::memory_order_relaxed);
    }
    // D for mixRecord. frozen = a recording is running: D must not move under it (a changed read
    // position is a skip/repeat in the file), so the call is ignored and false is returned; the caller
    // retries once the recording ended. Outside a recording the change is crossfaded by mixRecord.
    bool setRecordDelayFrames(int d, bool frozen = false) {
        if (frozen) return false;
        recDelay_.store(std::min(std::max(d, 0), kMaxRecDelayFrames), std::memory_order_relaxed);
        return true;
    }

    // ---- producer (decoder) thread ----------------------------------------------------------
    int freeFrames() const {
        int64_t used = head_.load(std::memory_order_relaxed) - tail_.load(std::memory_order_acquire);
        int64_t fr = kRingFrames - used;
        return (int)std::min<int64_t>(std::max<int64_t>(fr, 0), kRingFrames);
    }

    // Downmixes (sum / ch) into the ring; returns the number of frames taken. Non-finite -> 0.
    int pushInterleaved(const float* data, int frames, int ch) {
        if (!data || frames <= 0 || ch <= 0) return 0;
        const int n = std::min(frames, freeFrames());
        int64_t h = head_.load(std::memory_order_relaxed);
        const float inv = 1.0f / (float)ch;
        for (int i = 0; i < n; ++i) {
            float s = 0.0f;
            for (int c = 0; c < ch; ++c) {
                float x = data[(size_t)i * ch + c];
                s += std::isfinite(x) ? x : 0.0f;
            }
            ring_[(h + i) & (kRingFrames - 1)] = (ch == 1) ? s : s * inv;
        }
        head_.store(h + n, std::memory_order_release);
        return n;
    }

    // After this the producer pushes data for the new position. The consumer drops everything pushed
    // before the call, so the whole ring is free at once and positionFrames() reports the new position
    // right away (also while the streams are stopped and no block runs); the next block applies it.
    void beginSeek(int64_t fileFrame) {
        const int64_t target = fileFrame < 0 ? 0 : fileFrame;
        uint32_t g = gen_.load(std::memory_order_relaxed);
        // First of all: from here on a block that has not applied this seek counts no end (see endTag_).
        uint64_t tag = endTag_.load(std::memory_order_relaxed);
        while (!endTag_.compare_exchange_weak(tag, ((uint64_t)(g + 2) << 32) | (uint32_t)tag,
                                              std::memory_order_relaxed)) {
        }
        gen_.store(g + 1, std::memory_order_relaxed);
        std::atomic_thread_fence(std::memory_order_release);
        flushAt_.store(head_.load(std::memory_order_relaxed), std::memory_order_relaxed);
        seekPos_.store(target, std::memory_order_relaxed);
        gen_.store(g + 2, std::memory_order_release);
        const int fr = fileRate_.load(std::memory_order_relaxed);
        if (loaded_.load(std::memory_order_relaxed) && fr > 0) {
            posFrames_.store(target, std::memory_order_relaxed);
            posMs_.store(target * 1000 / fr, std::memory_order_relaxed);
        }
        releaseRing();
    }

    void markEnd() {
        // release: a reader that sees this end position also sees the gen_ bump of the seek before it
        endAt_.store(head_.load(std::memory_order_relaxed), std::memory_order_release);
        endGen_.store(gen_.load(std::memory_order_relaxed), std::memory_order_release);
    }

    // ---- audio thread -----------------------------------------------------------------------
    // Overwrites out (interleaved, ch channels) with MR * volume * fade and appends the mono block
    // to the history at absolute stream time t (frames since the stream started).
    void render(float* out, int frames, int ch, int64_t t) {
        if (!out || ch <= 0) return;
        while (frames > 0) {
            const int n = std::min(frames, kHistGuard);
            renderChunk(out, n, ch, t);
            out += (size_t)n * ch;
            t += n;
            frames -= n;
        }
    }

    // ---- tap / recording thread -------------------------------------------------------------
    // out = history [t0, t0 + frames), mono copied to every channel; outside the written window zeros.
    void readAt(float* out, int frames, int ch, int64_t t0) const {
        int64_t lo, hi;
        window(lo, hi);
        for (int f = 0; f < frames; ++f) {
            const int64_t tt = t0 + f;
            const float v = (tt >= lo && tt < hi) ? hist_[tt & (kHistFrames - 1)] : 0.0f;
            for (int c = 0; c < ch; ++c) out[(size_t)f * ch + c] = v;
        }
    }

    // voice += gain * history at (t - D), then the recording limiter. gain ramps linearly g0 -> g1 over
    // the block (the engine's master volume, the same ramp the live MR gets). A D that changed since the
    // last call is reached by a kRecFade-frame crossfade of the old and the new read position. A change
    // that arrives mid-fade waits (the newest D wins) until the running fade has finished: restarting
    // from the old target would jump from the partial blend. Single reader.
    void mixRecord(float* voice, int frames, int ch, int64_t t, float g0 = 1.0f, float g1 = 1.0f) {
        if (frames <= 0) return;
        const int want = recDelay_.load(std::memory_order_relaxed);
        if (recTo_ < 0) {
            recFrom_ = recTo_ = want;
        } else if (want != recTo_ && recFadePos_ >= kRecFade) {
            recFrom_ = recTo_;
            recTo_ = want;
            recFadePos_ = 0;
        }
        int64_t lo, hi;
        window(lo, hi);
        const float dg = (g1 - g0) / (float)frames;
        for (int f = 0; f < frames; ++f) {
            const int64_t tn = t - recTo_ + f;
            float v = (tn >= lo && tn < hi) ? hist_[tn & (kHistFrames - 1)] : 0.0f;
            if (recFadePos_ < kRecFade) {
                const int64_t to = t - recFrom_ + f;
                const float vo = (to >= lo && to < hi) ? hist_[to & (kHistFrames - 1)] : 0.0f;
                ++recFadePos_;
                v = vo + (v - vo) * ((float)recFadePos_ * (1.0f / (float)kRecFade));
            }
            v *= g0 + dg * (float)(f + 1);
            for (int c = 0; c < ch; ++c) voice[(size_t)f * ch + c] += v;
        }
        recLimiter_.limit(voice, frames * ch);
    }

    // Tap thread, in place of mixRecord for a block without a stream time: the recording limiter alone.
    void limitRecord(float* voice, int samples) { recLimiter_.limit(voice, samples); }

    // ---- any thread -------------------------------------------------------------------------
    bool loaded() const { return loaded_.load(std::memory_order_relaxed); }
    // True while render() can still produce a nonzero sample: a file is loaded, or a fade/declick
    // after unload()/stream restart has not finished. The engine mixes the MR whenever
    // loaded() || rendering(), so unload() never cuts a sounding MR off with a click.
    bool rendering() const { return rendering_.load(std::memory_order_relaxed); }
    int64_t positionMs() const { return posMs_.load(std::memory_order_relaxed); }
    int64_t positionFrames() const { return posFrames_.load(std::memory_order_relaxed); }
    int64_t durationMs() const { return durationMs_.load(std::memory_order_relaxed); }
    uint32_t underruns() const { return underruns_.load(std::memory_order_relaxed); }
    // Counts every time the audio thread reached the end of a song (state() turning kStateEnded);
    // never reset. A reader that saw kStateEnded earlier tells a new end from the old one by it.
    // Read after beginSeek() returned, it holds every end of what that seek left: one counted later is
    // an end of what the seek started.
    uint32_t endCount() const { return (uint32_t)endTag_.load(std::memory_order_relaxed); }
    int state() const {
        if (!loaded_.load(std::memory_order_relaxed)) return kStateNone;
        if (unsupp_.load(std::memory_order_relaxed)) return kStateError;
        if (ended_.load(std::memory_order_relaxed)) return kStateEnded;
        return playing_.load(std::memory_order_relaxed) ? kStatePlaying : kStatePaused;
    }

private:
    static_assert(std::atomic<int64_t>::is_always_lock_free, "int64 atomics must be lock free");
    static_assert(std::atomic<uint32_t>::is_always_lock_free, "uint32 atomics must be lock free");
    static_assert(std::atomic<float>::is_always_lock_free, "float atomics must be lock free");
    static_assert(std::atomic<uint64_t>::is_always_lock_free, "uint64 atomics must be lock free");

    static constexpr int kTailKeep = 40;  // ring history kept for the kernel (>= kMaxTaps / 2)
    enum { kFetchOk = 0, kFetchUnder = 1, kFetchEnd = 2 };

    // ---- resampler table (control thread) ----------------------------------------------------
    static double besselI0(double x) {
        double sum = 1.0, term = 1.0;
        const double q = 0.25 * x * x;
        for (int k = 1; k < 60; ++k) {
            term *= q / ((double)k * k);
            sum += term;
            if (term < 1e-14 * sum) break;
        }
        return sum;
    }

    // Windowed-sinc polyphase table: 16 zero crossings per side at the cutoff, 257 phases (the last
    // is the first shifted by one tap), each phase normalised to unit DC gain. Returns the half width
    // H (taps = 2H), or 0 when the ratio is out of range.
    static int planTable(int fileRate, int streamRate, float* tab) {
        const double fcIn = kCutoff * (double)std::min(fileRate, streamRate) / (double)fileRate;
        const double L = 8.0 / fcIn;  // 16 zero crossings of sinc(2 fcIn d)
        const int H = (int)std::ceil(L);
        if (2 * H > kMaxTaps) return 0;
        const double pi = 3.14159265358979323846;
        const double i0b = besselI0(kBeta);
        for (int p = 0; p <= kPhases; ++p) {
            const double fr = (double)p / kPhases;
            double c[kMaxTaps];
            double sum = 0.0;
            for (int j = 0; j < 2 * H; ++j) {
                const double d = j - (H - 1) - fr;
                const double x = 2.0 * fcIn * d;
                const double s = std::fabs(x) < 1e-12 ? 1.0 : std::sin(pi * x) / (pi * x);
                const double r = d / L;
                const double w = std::fabs(r) < 1.0 ? besselI0(kBeta * std::sqrt(1.0 - r * r)) / i0b : 0.0;
                c[j] = 2.0 * fcIn * s * w;
                sum += c[j];
            }
            for (int j = 0; j < kMaxTaps; ++j)
                tab[p * kMaxTaps + j] = (j < 2 * H) ? (float)(c[j] / sum) : 0.0f;
        }
        return H;
    }

    // Publishes the control state to the audio thread (ctlMtx_ held).
    bool publish(bool flush, bool histClear) {
        bool ok = true;
        int tab = ctlTab_, H = ctlH_;
        const bool ready = ctlLoaded_ && ctlFr_ > 0 && ctlSr_ > 0;
        if (ready && ctlFr_ > 2 * ctlSr_) {
            ok = false;
        } else if (ready && ctlFr_ != ctlSr_) {
            const int t = 1 - ctlTab_;
            H = planTable(ctlFr_, ctlSr_, tab_[t].get());
            if (H == 0) ok = false;
            else tab = t;
        }
        const uint32_t g = ctlGen_.load(std::memory_order_relaxed);
        ctlGen_.store(g + 1, std::memory_order_relaxed);
        std::atomic_thread_fence(std::memory_order_release);
        cfLoaded_.store(ctlLoaded_, std::memory_order_relaxed);
        cfUnsupp_.store(!ok, std::memory_order_relaxed);
        cfFr_.store(ctlFr_, std::memory_order_relaxed);
        cfSr_.store(ctlSr_, std::memory_order_relaxed);
        cfTab_.store(tab, std::memory_order_relaxed);
        cfH_.store(H, std::memory_order_relaxed);
        if (flush) {  // the flush point and generation move together; prepare() leaves them alone
            cfFlushAt_.store(head_.load(std::memory_order_relaxed), std::memory_order_relaxed);
            cfSeekGen_.store(gen_.load(std::memory_order_acquire) & ~1u, std::memory_order_relaxed);
            cfFlushGen_.store(cfFlushGen_.load(std::memory_order_relaxed) + 1, std::memory_order_relaxed);
            endGen_.store(~0u, std::memory_order_release);
        }
        if (histClear) cfHistGen_.store(cfHistGen_.load(std::memory_order_relaxed) + 1, std::memory_order_relaxed);
        ctlGen_.store(g + 2, std::memory_order_release);
        ctlTab_ = tab;
        ctlH_ = H;
        unsupp_.store(!ok, std::memory_order_relaxed);
        return ok;
    }

    // load()/unload()/beginSeek(): everything pushed so far is dead, so give the producer the whole
    // ring now instead of when the next block runs. A block still in flight may store an older tail
    // afterwards; that only makes freeFrames() smaller (safe).
    void releaseRing() {
        tail_.store(head_.load(std::memory_order_relaxed), std::memory_order_release);
    }

    // ---- audio-thread side --------------------------------------------------------------------
    void setStreamParams(int sr) {
        cSr_ = sr;
        fadeN_ = std::max(1, (int)(0.005 * sr + 0.5));
        fadeStep_ = 1.0f / (float)fadeN_;
        volCoef_ = 1.0f - std::exp(-1.0f / (0.02f * (float)sr));
    }

    void startDeclick() {
        declickStart_ = lastOut_;
        declick_ = lastOut_ != 0.0f ? fadeN_ : 0;
        g_ = 0.0f;
    }

    // A new stream starts from silence: nothing of the old stream's last sample is carried over (that
    // would step the new stream up to it), the player just fades in from 0 when it is playing.
    void startSilent() {
        lastOut_ = 0.0f;
        declickStart_ = 0.0f;
        declick_ = 0;
        g_ = 0.0f;
    }

    void syncCtl() {
        const uint32_t g1 = ctlGen_.load(std::memory_order_acquire);
        if ((g1 & 1) || g1 == seenCtl_) return;
        const bool loaded = cfLoaded_.load(std::memory_order_relaxed);
        const bool unsupp = cfUnsupp_.load(std::memory_order_relaxed);
        const int fr = cfFr_.load(std::memory_order_relaxed);
        const int sr = cfSr_.load(std::memory_order_relaxed);
        const int tab = cfTab_.load(std::memory_order_relaxed);
        const int H = cfH_.load(std::memory_order_relaxed);
        const int64_t flushAt = cfFlushAt_.load(std::memory_order_relaxed);
        const uint32_t flushGen = cfFlushGen_.load(std::memory_order_relaxed);
        const uint32_t histGen = cfHistGen_.load(std::memory_order_relaxed);
        const uint32_t seekGen = cfSeekGen_.load(std::memory_order_relaxed);
        std::atomic_thread_fence(std::memory_order_acquire);
        if (ctlGen_.load(std::memory_order_relaxed) != g1) return;  // retry next call
        seenCtl_ = g1;
        if (sr > 0 && sr != cSr_) setStreamParams(sr);
        cLoaded_ = loaded;
        cUnsupp_ = unsupp;
        cFr_ = fr;
        cIdentity_ = (fr == sr);
        if (!cIdentity_ && fr > 0 && sr > 0 && !unsupp) {
            tabUse_ = tab;
            H_ = H;
            // exact rational step fr/sr in 32.32: floor plus a Bresenham remainder (no long-term drift)
            const uint64_t num = (uint64_t)fr << 32;
            step_ = num / (uint64_t)sr;
            stepRem_ = num % (uint64_t)sr;
            stepDen_ = (uint64_t)sr;
            errAcc_ = 0;
        }
        if (flushGen != seenFlush_) {  // newest flush point wins; older ones are covered by it
            seenFlush_ = flushGen;
            rp_ = flushAt;
            frac_ = 0;
            errAcc_ = 0;
            idxBase_ = flushAt;
            posBase_ = 0;
            cEnded_ = false;
            ended_.store(false, std::memory_order_relaxed);
            posFrames_.store(0, std::memory_order_relaxed);
            posMs_.store(0, std::memory_order_relaxed);
            seenSeek_ = seekGen;  // seeks issued before the load are void; later ones stay pending
            startDeclick();
        }
        if (histGen != seenHist_) {
            seenHist_ = histGen;
            startSilent();  // stream restart: silence, then fade in from 0 (no declick from the old stream)
            histLo_.store(0, std::memory_order_relaxed);
            histHi_.store(0, std::memory_order_release);
        }
    }

    void syncSeek() {
        const uint32_t g1 = gen_.load(std::memory_order_acquire);
        if ((g1 & 1) || g1 == seenSeek_) return;
        const int64_t fa = flushAt_.load(std::memory_order_relaxed);
        const int64_t sp = seekPos_.load(std::memory_order_relaxed);
        std::atomic_thread_fence(std::memory_order_acquire);
        if (gen_.load(std::memory_order_relaxed) != g1) return;  // retry
        seenSeek_ = g1;
        rp_ = fa;
        frac_ = 0;
        errAcc_ = 0;
        idxBase_ = fa;
        posBase_ = sp;
        cEnded_ = false;
        ended_.store(false, std::memory_order_relaxed);
        startDeclick();
    }

    int fetch(float& s) {
        if (cIdentity_) {
            if (rp_ >= h_) return e_ >= 0 ? kFetchEnd : kFetchUnder;
            s = ring_[rp_ & (kRingFrames - 1)];
            ++rp_;
            return kFetchOk;
        }
        if (e_ >= 0 && rp_ >= e_) return kFetchEnd;
        if (e_ < 0 && rp_ + H_ >= h_) return kFetchUnder;
        const int nT = 2 * H_;
        const int64_t base = rp_ - (H_ - 1);
        float x[kMaxTaps];
        if (base >= idxBase_ && rp_ + H_ < h_) {
            for (int j = 0; j < nT; ++j) x[j] = ring_[(base + j) & (kRingFrames - 1)];
        } else {
            for (int j = 0; j < nT; ++j) {
                const int64_t idx = base + j;
                x[j] = (idx < idxBase_ || idx >= h_) ? 0.0f : ring_[idx & (kRingFrames - 1)];
            }
        }
        const float* c0 = tab_[tabUse_].get() + (size_t)(frac_ >> 24) * kMaxTaps;
        const float* c1 = c0 + kMaxTaps;
        const float w = (float)(frac_ & 0xFFFFFFu) * (1.0f / 16777216.0f);
        float acc = 0.0f;
        for (int j = 0; j < nT; ++j) acc += (c0[j] + w * (c1[j] - c0[j])) * x[j];
        s = acc;
        uint64_t tt = (uint64_t)frac_ + step_;
        errAcc_ += stepRem_;
        if (errAcc_ >= stepDen_) { errAcc_ -= stepDen_; ++tt; }
        rp_ += (int64_t)(tt >> 32);
        frac_ = (uint32_t)tt;
        return kFetchOk;
    }

    void renderChunk(float* out, int n, int ch, int64_t t) {
        // Consistent snapshot of (generation, head, end): see the notes at the top.
        bool ok = false;
        for (int a = 0; a < 3 && !ok; ++a) {
            syncCtl();
            syncSeek();
            const int64_t h = head_.load(std::memory_order_acquire);
            const uint32_t eg = endGen_.load(std::memory_order_acquire);
            const int64_t e = (eg == seenSeek_) ? endAt_.load(std::memory_order_acquire) : -1;
            const uint32_t g = gen_.load(std::memory_order_acquire);
            if (g == seenSeek_ || g == seenSeek_ + 1) {  // +1: a seek is being set up, nothing new pushed yet
                e_ = e;
                h_ = e >= 0 ? e : h;
                ok = true;
            }
        }
        if (!ok) { e_ = -1; h_ = rp_; }

        const bool ready = cLoaded_ && !cUnsupp_ && cFr_ > 0 && cSr_ > 0;
        const bool wantPlay = ready && !cEnded_ && playing_.load(std::memory_order_relaxed);
        const float volT = volume_.load(std::memory_order_relaxed);
        bool under = false;

        int64_t hlo = histHi_.load(std::memory_order_relaxed);
        if (t != hlo) histLo_.store(t, std::memory_order_relaxed);

        for (int f = 0; f < n; ++f) {
            vol_ += (volT - vol_) * volCoef_;
            if (std::fabs(volT - vol_) < 1e-6f) vol_ = volT;
            float v;
            if (declick_ > 0) {
                --declick_;
                v = declickStart_ * ((float)declick_ * fadeStep_);
            } else {
                const float target = (wantPlay && !cEnded_) ? 1.0f : 0.0f;
                if (g_ < target) { g_ += fadeStep_; if (g_ > 1.0f) g_ = 1.0f; }
                else if (g_ > target) { g_ -= fadeStep_; if (g_ < 0.0f) g_ = 0.0f; }
                float s = 0.0f;
                if (g_ > 0.0f) {
                    const int r = fetch(s);
                    if (r == kFetchUnder) {
                        under = true;
                        s = 0.0f;
                    } else if (r == kFetchEnd) {
                        s = 0.0f;
                        cEnded_ = true;
                        MR_TEST_ON_END(this);
                        // a load() published since this block started owns ended_/playing_ now
                        if (cfFlushGen_.load(std::memory_order_relaxed) == seenFlush_) {
                            // and so does a beginSeek() this block has not applied: the end is counted
                            // while the seek this block plays is still the last one, or not at all
                            // (one attempt: it fails only when a seek got in, and then it is not to count)
                            uint64_t tag = endTag_.load(std::memory_order_relaxed);
                            if ((uint32_t)(tag >> 32) == seenSeek_ &&
                                endTag_.compare_exchange_strong(tag, (tag & ~0xFFFFFFFFull) | (uint32_t)((uint32_t)tag + 1),
                                                                std::memory_order_relaxed)) {
                                ended_.store(true, std::memory_order_relaxed);
                                playing_.store(false, std::memory_order_relaxed);
                            }
                        }
                        startDeclick();
                    }
                }
                v = s * g_ * vol_;
                if (!std::isfinite(v)) v = 0.0f;
                if (cEnded_ && declick_ > 0) {  // the sample that hit the end is the first ramp sample
                    --declick_;
                    v = declickStart_ * ((float)declick_ * fadeStep_);
                }
            }
            lastOut_ = v;
            hist_[(t + f) & (kHistFrames - 1)] = v;
            for (int c = 0; c < ch; ++c) out[(size_t)f * ch + c] = v;
        }
        if (under) underruns_.fetch_add(1, std::memory_order_relaxed);
        histHi_.store(t + n, std::memory_order_release);
        rendering_.store(cLoaded_ || declick_ > 0 || g_ > 0.0f || lastOut_ != 0.0f, std::memory_order_relaxed);
        tail_.store(rp_ - kTailKeep, std::memory_order_release);
        if (cLoaded_ && cFr_ > 0) {
            const int64_t pf = posBase_ + (rp_ - idxBase_);
            posFrames_.store(pf, std::memory_order_relaxed);
            posMs_.store(pf * 1000 / cFr_, std::memory_order_relaxed);
        }
    }

    void window(int64_t& lo, int64_t& hi) const {
        hi = histHi_.load(std::memory_order_acquire);
        lo = std::max<int64_t>(histLo_.load(std::memory_order_relaxed), hi - (kHistFrames - kHistGuard));
    }

    // ---- data -------------------------------------------------------------------------------
    std::unique_ptr<float[]> ring_, hist_;
    std::unique_ptr<float[]> tab_[2];
    Compressor recLimiter_;

    // producer -> consumer
    std::atomic<int64_t> head_{0}, tail_{0};
    std::atomic<uint32_t> gen_{0};
    std::atomic<int64_t> flushAt_{0}, seekPos_{0};
    std::atomic<int64_t> endAt_{-1};
    std::atomic<uint32_t> endGen_{~0u};

    // control -> consumer (seqlock ctlGen_)
    std::atomic<uint32_t> ctlGen_{0};
    std::atomic<bool> cfLoaded_{false}, cfUnsupp_{false};
    std::atomic<int> cfFr_{0}, cfSr_{0}, cfTab_{0}, cfH_{0};
    std::atomic<int64_t> cfFlushAt_{0};
    std::atomic<uint32_t> cfFlushGen_{0}, cfHistGen_{0}, cfSeekGen_{0};  // one-shot events: counters
    std::mutex ctlMtx_;
    int ctlFr_ = 0, ctlSr_ = 0, ctlTab_ = 0, ctlH_ = 0;
    bool ctlLoaded_ = false;

    // control atomics read by the audio thread
    std::atomic<bool> playing_{false};
    std::atomic<float> volume_{1.0f};
    std::atomic<int> recDelay_{0};
    // mixRecord (single reader) crossfade state: -1 = no call yet
    int recFrom_ = 0, recTo_ = -1, recFadePos_ = kRecFade;

    // consumer -> everyone
    std::atomic<bool> loaded_{false}, ended_{false}, unsupp_{false}, rendering_{false};
    std::atomic<int64_t> posFrames_{0}, posMs_{0}, durationFrames_{0}, durationMs_{0};
    std::atomic<int> fileRate_{0};
    std::atomic<uint32_t> underruns_{0};
    // High half: gen_ of the last beginSeek() (set before the seek is published). Low half: the ends
    // counted. One word, so that counting an end and "no seek since the one this block plays" are one step.
    std::atomic<uint64_t> endTag_{0};
    std::atomic<int64_t> histLo_{0}, histHi_{0};

    // consumer-owned
    uint32_t seenCtl_ = 0, seenSeek_ = 0, seenFlush_ = 0, seenHist_ = 0;
    bool cLoaded_ = false, cUnsupp_ = false, cIdentity_ = false, cEnded_ = false;
    int cFr_ = 0, cSr_ = 0, tabUse_ = 0, H_ = 0, fadeN_ = 240, declick_ = 0;
    uint64_t step_ = 0, stepRem_ = 0, stepDen_ = 1, errAcc_ = 0;
    uint32_t frac_ = 0;
    int64_t rp_ = 0, idxBase_ = 0, posBase_ = 0, h_ = 0, e_ = -1;
    float g_ = 0.0f, vol_ = 1.0f, fadeStep_ = 1.0f / 240.0f, volCoef_ = 0.0f;
    float lastOut_ = 0.0f, declickStart_ = 0.0f;
};

#endif  // ECHOMIC_MR_PLAYER_H
