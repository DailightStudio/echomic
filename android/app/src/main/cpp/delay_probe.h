#ifndef ECHOMIC_DELAY_PROBE_H
#define ECHOMIC_DELAY_PROBE_H

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdlib>
#include <vector>

/**
 * Measures the round trip of a Bluetooth speaker: five quiet chirps go out, the
 * raw mic is captured, and a matched filter finds how many render frames later
 * each chirp came back.
 *
 *   600 ms lead-in (voice muted), chirps 700, 770, 730 and 810 ms apart (uneven,
 *   so periodic music is rejected), 680 ms after the last start.
 *
 * The five matched-filter curves, each scaled to its own peak, are summed. The sum
 * is accepted only if its peak is at most 600 ms late and
 *   - 4 of the 5 single-chirp peaks lie within one 60 ms span,
 *   - 4 chirps reach 0.85 of their own peak within 0.5 ms of the summed peak,
 *   - nothing more than 60 ms away from it exceeds 0.6 of it.
 */
class DelayProbe {
public:
    enum State { kIdle, kRunning, kCaptured, kCancelled };

    // Control thread, while the stream is stopped and analyse() is not running. Allocates.
    void prepare(int sampleRate) {
        state_.store(kIdle);
        sampleRate_ = sampleRate;
        chirp_.assign(static_cast<size_t>(frames(kChirpMs)), 0.0f);
        const double seconds = kChirpMs / 1000.0;
        for (size_t i = 0; i < chirp_.size(); ++i) {
            const double t = static_cast<double>(i) / sampleRate_;
            const double hann = 0.5 - 0.5 * std::cos(kTwoPi * i / (chirp_.size() - 1));
            const double phase = kTwoPi * (kLowHz * t + (kHighHz - kLowHz) * t * t / (2 * seconds));
            chirp_[i] = static_cast<float>(kPeak * hann * std::sin(phase));
        }
        int ms = kLeadMs;
        for (int c = 0; c < kChirps; ++c) {
            start_[c] = frames(ms);
            if (c < kChirps - 1) ms += kGapMs[c];
        }
        end_ = start_[kChirps - 1] + frames(kTailMs);
        capture_.assign(static_cast<size_t>(end_ - start_[0]), 0.0f);
        lagCount_ = (frames(kGuardLagMs) - frames(kMinLagMs)) / kLagStep + 1;
        usableCount_ = (frames(kMaxLagMs) - frames(kMinLagMs)) / kLagStep + 1;
        curves_.assign(static_cast<size_t>(lagCount_) * (kChirps + 1), 0.0f);  // one per chirp + the sum
    }

    // Control thread, only while idle.
    void start() {
        if (chirp_.empty() || state_.load() != kIdle) return;
        run_.fetch_add(1);  // the audio thread rewinds its own position
        state_.store(kRunning, std::memory_order_release);
    }

    // Any thread.
    void cancel() {
        int expected = kRunning;
        if (state_.compare_exchange_strong(expected, kCancelled)) return;
        expected = kCaptured;
        state_.compare_exchange_strong(expected, kCancelled);
    }

    // Audio thread, no locks or allocation. mic = raw input before any processing, interleaved.
    // Adds the chirp to out (mono value to every channel). Returns the gain target for the voice.
    float process(const float* mic, float* out, int frameCount, int channels) {
        if (state_.load(std::memory_order_acquire) != kRunning) return 1.0f;
        const int run = run_.load(std::memory_order_relaxed);
        if (run != seenRun_) {
            seenRun_ = run;
            pos_ = 0;
        }
        const int chirpFrames = static_cast<int>(chirp_.size());
        for (int f = 0; f < frameCount && pos_ < end_; ++f, ++pos_) {
            for (int c = 0; c < kChirps; ++c) {
                const int n = pos_ - start_[c];
                if (n < 0 || n >= chirpFrames) continue;
                for (int ch = 0; ch < channels; ++ch) out[f * channels + ch] += chirp_[n];
            }
            if (pos_ >= start_[0]) {
                float sum = 0.0f;
                for (int ch = 0; ch < channels; ++ch) sum += mic[f * channels + ch];
                capture_[pos_ - start_[0]] = sum;
            }
        }
        if (pos_ < end_) return 0.0f;
        int expected = kRunning;
        state_.compare_exchange_strong(expected, kCaptured, std::memory_order_acq_rel);
        return 1.0f;
    }

    State state() const { return static_cast<State>(state_.load(std::memory_order_acquire)); }

    // Worker thread, only in kCaptured. Milliseconds, or -1 when rejected.
    double analyse() const {
        if (state() != kCaptured) return -1.0;
        const int minLag = frames(kMinLagMs);
        const int clusterFrames = frames(kClusterMs);
        const auto curve = [&](int c) { return curves_.data() + static_cast<size_t>(c) * lagCount_; };

        // Curves run past the usable range, so that a return too late to use is seen for what it is.
        // A chirp with no peak has no lag and stays out of every sum.
        int lag[kChirps];
        bool use[kChirps];
        int heard = 0;
        for (int c = 0; c < kChirps; ++c) {
            float* r = curve(c);
            const int base = start_[c] - start_[0] + minLag;
            float peak = 0.0f;
            lag[c] = kNoLag;
            for (int i = 0; i < lagCount_; ++i) {
                r[i] = match(base + i * kLagStep);
                if (r[i] > peak) {
                    peak = r[i];
                    lag[c] = i * kLagStep;
                }
            }
            use[c] = lag[c] != kNoLag;
            if (!use[c]) continue;
            ++heard;
            for (int i = 0; i < lagCount_; ++i) r[i] /= peak;
        }
        if (heard < kMinAgreeing) return -1.0;

        float* sum = curve(kChirps);
        const auto addUp = [&] {
            std::fill(sum, sum + lagCount_, 0.0f);
            for (int c = 0; c < kChirps; ++c) {
                if (!use[c]) continue;
                const float* r = curve(c);
                for (int i = 0; i < lagCount_; ++i) sum[i] += r[i];
            }
        };
        addUp();
        const int p = static_cast<int>(std::max_element(sum, sum + lagCount_) - sum);
        if (p >= usableCount_) return -1.0;

        // Cluster: the single chirps point at roughly the same place.
        int sorted[kChirps];
        std::copy(lag, lag + kChirps, sorted);
        std::sort(sorted, sorted + kChirps);
        bool clustered = false;
        for (int i = 0; i + kMinAgreeing <= kChirps; ++i)
            clustered = clustered || (sorted[i] != kNoLag && sorted[i + kMinAgreeing - 1] - sorted[i] <= clusterFrames);
        if (!clustered) return -1.0;

        // Support: the chirps are strong at the summed peak itself.
        const int window = static_cast<int>(sampleRate_ * kSupportMs / 1000.0) / kLagStep;
        float support[kChirps] = {};
        int supporting = 0;
        for (int c = 0; c < kChirps; ++c) {
            if (!use[c]) continue;
            const float* r = curve(c);
            for (int i = std::max(0, p - window); i <= std::min(lagCount_ - 1, p + window); ++i)
                support[c] = std::max(support[c], r[i]);
            if (support[c] >= kSupport) ++supporting;
        }
        if (supporting < kMinAgreeing) return -1.0;

        // Uniqueness: no second place that could be the answer as well.
        for (int i = 0; i < lagCount_; ++i) {
            if (std::abs(i - p) * kLagStep > clusterFrames && !(sum[i] <= kUnique * sum[p])) return -1.0;
        }

        // Sum again without the chirp with the least support, and take the earliest
        // strong lag: the largest one alone can be a reflection.
        use[std::min_element(support, support + kChirps) - support] = false;
        addUp();
        const float strong = kFirstArrival * *std::max_element(sum, sum + lagCount_);
        for (int i = 0; i < lagCount_; ++i) {
            if (sum[i] >= strong) return (minLag + i * kLagStep) * 1000.0 / sampleRate_;
        }
        return -1.0;
    }

    // Control thread.
    void finish() { state_.store(kIdle, std::memory_order_release); }

private:
    static constexpr int kChirps = 5;
    static constexpr int kChirpMs = 80;
    static constexpr double kLowHz = 700.0, kHighHz = 3500.0, kPeak = 0.1;
    static constexpr double kTwoPi = 6.283185307179586;
    static constexpr int kLeadMs = 600, kTailMs = 680;
    static constexpr int kGapMs[kChirps - 1] = {700, 770, 730, 810};
    static constexpr int kMinLagMs = 20, kMaxLagMs = 600, kGuardLagMs = 640;
    static constexpr int kLagStep = 4;
    static constexpr int kMinAgreeing = kChirps - 1;
    static constexpr int kClusterMs = 60;
    static constexpr float kSupport = 0.85f, kUnique = 0.6f, kFirstArrival = 0.6f;
    static constexpr double kSupportMs = 0.5;
    static constexpr int kNoLag = -1000000;

    int frames(int ms) const { return static_cast<int>(static_cast<long long>(sampleRate_) * ms / 1000); }

    // |correlation| of the chirp with the capture at `at`; past the end of the capture counts as zero.
    float match(int at) const {
        const int n = std::min(static_cast<int>(chirp_.size()), static_cast<int>(capture_.size()) - at);
        const float* a = chirp_.data();
        const float* b = capture_.data() + at;
        float sum = 0.0f;
        {
#pragma clang fp reassociate(on)  // lets the sum be vectorised
            for (int i = 0; i < n; ++i) sum += a[i] * b[i];
        }
        return std::fabs(sum);
    }

    std::atomic<int> state_{kIdle};
    std::atomic<int> run_{0};
    int sampleRate_ = 0;
    int start_[kChirps] = {};
    int end_ = 0, lagCount_ = 0, usableCount_ = 0;
    std::vector<float> chirp_, capture_;
    mutable std::vector<float> curves_;  // analyse() only
    int pos_ = 0, seenRun_ = 0;          // audio thread only
};

#endif  // ECHOMIC_DELAY_PROBE_H
