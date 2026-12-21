#ifndef ECHOMIC_AFC_H
#define ECHOMIC_AFC_H

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>

// Time-domain NLMS acoustic feedback canceller (speaker mode, mono only).
// Models the speaker -> mic path from the exact samples sent to the speaker (pushReference) and
// subtracts the estimate from the mic at the very start of the chain. No lookahead, no added latency.
// The estimate window covers reference lags [D, D + kTaps): D is the bulk loop delay in samples
// (mic sample n is predicted from reference samples n-D-kTaps+1 .. n-D).
// Realtime: fixed arrays only, no allocation/locks/logging. All state is audio-thread only except
// subtract_. prepare() / setDelaySamples() are control-thread calls made while the stream is stopped.
inline constexpr bool kAfcSubtractDefault = true;

class FeedbackCanceller {
public:
    static constexpr int kTaps = 512;
    static constexpr int kRing = 16384;         // reference ring, 341 ms at 48 kHz
    static constexpr int kMaxFrames = 4096;     // longer blocks pass through untouched
    static constexpr int kMaxDelay = kRing - kTaps - 1;
    static constexpr int kDefaultDelayMs = 40;
    static constexpr int kShareChunks = 100;    // fbShareDb window: 100 blocks of 10 ms

    void prepare(float sampleRate, int channels) {
        active_ = (channels == 1);
        sr_ = sampleRate;
        chunkLen_ = std::max(1, static_cast<int>(sampleRate / 100.0f));
        delay_ = static_cast<int>(kDefaultDelayMs * sampleRate / 1000.0f);
        reset();
    }

    void setDelaySamples(int d) { delay_ = std::min(std::max(d, 1), kMaxDelay); }
    void setMu(float mu) { mu_ = mu; }
    void setLeak(float leak) { leak_ = leak; }
    void setSubtract(bool on) { subtract_.store(on, std::memory_order_relaxed); }

    // Samples actually sent to the speaker. Call after the chain has produced the block.
    void pushReference(const float* out, int frames) {
        if (!active_) return;
        for (int i = 0; i < frames; ++i) {
            const float v = std::isfinite(out[i]) ? out[i] : 0.f;
            ref_[wpos_] = ref_[wpos_ + kRing] = v;
            if (++wpos_ == kRing) wpos_ = 0;
        }
        total_ += frames;
    }

    // mic: the block about to enter the chain. Replaced in place by mic - estimate (when subtracting).
    void process(float* mic, int frames) {
        if (!active_ || frames <= 0 || frames > kMaxFrames) return;
        const bool sub = subtract_.load(std::memory_order_relaxed);
        const int D = std::min(std::max(delay_, frames), kMaxDelay);
        // reference stream index of mic sample j is (total_ + j - D); window ends there.
        int64_t m = total_ - D;
        double energy = windowEnergy(m);
        const float mu = mu_, leak = leak_;
        float* w = w_;
        for (int j = 0; j < frames; ++j, ++m) {
            const float* x = window(m);
            float y = dot(w, x);
            const float in = mic[j];
            float e = in - y;
            if (!std::isfinite(e) || !std::isfinite(energy)) {  // NaN/Inf from mic or state: reset, never emit
                std::memset(w_, 0, sizeof(w_));
                energy = windowEnergy(m + 1);  // the loop expects the energy of the next window
                if (sub) mic[j] = std::isfinite(in) ? in : 0.f;
                continue;
            }
            shareMic_ += static_cast<double>(in) * in;
            shareEst_ += static_cast<double>(y) * y;
            if (++chunkN_ == chunkLen_) endChunk();
            if (energy >= kTaps * kFreezePow) {
                const float g = mu * e / (static_cast<float>(energy) + kDelta);
                for (int k = 0; k < kTaps; ++k) w[k] = w[k] * leak + g * x[k];
            }
            if (sub) mic[j] = e;
            // slide the window by one reference sample
            const float xn = ref_at(m + 1), xo = ref_at(m + 1 - kTaps);
            energy += static_cast<double>(xn) * xn - static_cast<double>(xo) * xo;
            if (energy < 0.0) energy = 0.0;
        }
    }

    // 10*log10(sum(estimate^2) / sum(mic^2)) over the last 100 blocks of 10 ms. -120 when inactive
    // or when the mic carries no signal (no evidence).
    float fbShareDb() const {
        if (!active_ || sumMic_ < chunkLen_ * kShareChunks * 1e-9) return -120.f;
        return static_cast<float>(10.0 * std::log10((sumEst_ + 1e-20) / (sumMic_ + 1e-20)));
    }

    bool active() const { return active_; }

private:
    static constexpr float kDefaultMu = 0.005f;
    static constexpr float kDefaultLeak = 1.0f - 1e-6f;
    static constexpr float kDelta = 1e-6f * kTaps;
    static constexpr double kFreezePow = 1e-7;  // -70 dBFS power per tap

    void reset() {
        std::memset(ref_, 0, sizeof(ref_));
        std::memset(w_, 0, sizeof(w_));
        std::memset(chunkMic_, 0, sizeof(chunkMic_));
        std::memset(chunkEst_, 0, sizeof(chunkEst_));
        wpos_ = 0; total_ = 0; chunkN_ = 0; chunkIdx_ = 0;
        shareMic_ = shareEst_ = sumMic_ = sumEst_ = 0.0;
    }

    float ref_at(int64_t idx) const {  // idx is a stream index; valid for [total_-kRing, total_)
        int64_t p = idx % kRing; if (p < 0) p += kRing;
        return ref_[p];
    }
    const float* window(int64_t newest) const {  // kTaps contiguous samples ending at 'newest'
        int64_t p = (newest - kTaps + 1) % kRing; if (p < 0) p += kRing;
        return ref_ + p;
    }
    double windowEnergy(int64_t newest) const {
        const float* x = window(newest);
        double e = 0;
        for (int k = 0; k < kTaps; ++k) e += static_cast<double>(x[k]) * x[k];
        return e;
    }
    static float dot(const float* a, const float* b) {
        float s0 = 0, s1 = 0, s2 = 0, s3 = 0;
        for (int k = 0; k < kTaps; k += 4) {
            s0 += a[k] * b[k]; s1 += a[k + 1] * b[k + 1]; s2 += a[k + 2] * b[k + 2]; s3 += a[k + 3] * b[k + 3];
        }
        return (s0 + s1) + (s2 + s3);
    }
    void endChunk() {
        sumMic_ += shareMic_ - chunkMic_[chunkIdx_]; sumEst_ += shareEst_ - chunkEst_[chunkIdx_];
        chunkMic_[chunkIdx_] = shareMic_; chunkEst_[chunkIdx_] = shareEst_;
        if (++chunkIdx_ == kShareChunks) chunkIdx_ = 0;
        shareMic_ = shareEst_ = 0.0; chunkN_ = 0;
        if (sumMic_ < 0.0) sumMic_ = 0.0;
        if (sumEst_ < 0.0) sumEst_ = 0.0;
    }

    bool active_{false};
    float sr_{48000.f};
    int chunkLen_{480};
    int delay_{1920};
    float mu_{kDefaultMu}, leak_{kDefaultLeak};
    std::atomic<bool> subtract_{kAfcSubtractDefault};

    float ref_[2 * kRing]{};  // mirrored ring: sample s lives at s % kRing and s % kRing + kRing
    float w_[kTaps]{};        // w_[k] pairs with window()[k], oldest reference first
    int wpos_{0};
    int64_t total_{0};        // reference samples pushed so far

    double chunkMic_[kShareChunks]{}, chunkEst_[kShareChunks]{};
    double shareMic_{0}, shareEst_{0}, sumMic_{0}, sumEst_{0};
    int chunkN_{0}, chunkIdx_{0};
};

#endif  // ECHOMIC_AFC_H
