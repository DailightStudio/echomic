#ifndef ECHOMIC_ECHO_EFFECT_H
#define ECHOMIC_ECHO_EFFECT_H

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <vector>

/**
 * Circular-buffer based echo.
 *
 * For every input sample:
 *   delayed = buffer[readPos]
 *   out     = in * gain + delayed * feedback
 *   buffer[writePos] = out          // store the wet output so it feeds back
 *
 * The buffer is sized for the maximum delay (500 ms) so that changing the
 * delay at runtime never reallocates on the audio thread.
 *
 * Tone (0..1): a one-pole low-pass on `delayed` before it is fed back, so each
 * repeat is darker than the last. tone 0 is an exact bypass (bit-identical to
 * the plain comb); tone 1 puts the corner at about 1.8 kHz. The filter has DC
 * gain 1 and |H| <= 1, so the loop gain never exceeds the plain comb's.
 */
class EchoEffect {
public:
    EchoEffect() = default;

    // Allocate the delay line. Called from the control thread before the
    // stream starts (not on the audio callback).
    void prepare(int sampleRate, int channelCount) {
        sampleRate_ = sampleRate;
        channelCount_ = channelCount < 1 ? 1 : channelCount;
        const int maxFrames = static_cast<int>((kMaxDelayMs / 1000.0f) * sampleRate_) + 1;
        buffer_.assign(static_cast<size_t>(maxFrames) * channelCount_, 0.0f);
        maxFrames_ = maxFrames;
        writeIndex_ = 0;
        lp_.assign(static_cast<size_t>(channelCount_), 0.0f);
        coefTone_ = -1.0f;  // force the audio side to recompute the tone coefficient for the new rate
    }

    void setDelayMs(float delayMs) {
        if (delayMs < 0.0f) delayMs = 0.0f;
        if (delayMs > kMaxDelayMs) delayMs = kMaxDelayMs;
        delayMs_.store(delayMs);  // frames are derived on the audio side (sampleRate_ is not atomic)
    }

    void setFeedback(float feedback) {
        if (feedback < 0.0f) feedback = 0.0f;
        if (feedback > 0.95f) feedback = 0.95f;  // keep the loop stable
        feedback_.store(feedback);
    }

    // 0 = off (exact bypass), 1 = darkest (corner ~1.8 kHz). Stores only the
    // atomic value; process() derives the coefficient (see updateToneCoef).
    void setTone(float tone) {
        if (!(tone > 0.0f)) tone = 0.0f;  // also catches NaN
        if (tone > 1.0f) tone = 1.0f;
        tone_.store(tone);
    }

    void reset() {
        std::fill(buffer_.begin(), buffer_.end(), 0.0f);
        std::fill(lp_.begin(), lp_.end(), 0.0f);
        writeIndex_ = 0;
    }

    /**
     * Processes interleaved float samples in place.
     * gain is applied to the dry signal; the delayed (wet) signal is mixed in
     * at the current feedback amount.
     *
     * Delays below kMinAudibleDelayMs read as a comb-filter/flange artifact
     * rather than a perceivable echo, so below that threshold the delayed
     * feedback path is bypassed (pure gain pass-through) while still keeping
     * the delay buffer "live" (written, not read) so re-engaging is instant
     * once the delay is raised back above the threshold.
     */
    void process(float *samples, int numFrames, float gain) {
        if (maxFrames_ <= 0) return;
        const int channels = channelCount_;
        const bool bypass = delayMs_.load() < kMinAudibleDelayMs;
        int delayFrames = static_cast<int>((delayMs_.load() / 1000.0f) * sampleRate_);
        if (delayFrames < 1) delayFrames = 1;
        if (delayFrames >= maxFrames_) delayFrames = maxFrames_ - 1;
        const float feedback = bypass ? 0.0f : feedback_.load();
        const float tone = tone_.load();
        const bool toneOn = tone >= kToneOffBelow;
        if (toneOn && tone != coefTone_) updateToneCoef(tone);
        const float toneA = toneCoef_;

        for (int frame = 0; frame < numFrames; ++frame) {
            int readIndex = writeIndex_ - delayFrames;
            if (readIndex < 0) readIndex += maxFrames_;

            const size_t writeBase = static_cast<size_t>(writeIndex_) * channels;
            const size_t readBase = static_cast<size_t>(readIndex) * channels;

            for (int ch = 0; ch < channels; ++ch) {
                const size_t idx = static_cast<size_t>(frame) * channels + ch;
                const float dry = samples[idx] * gain;
                float delayed = bypass ? 0.0f : buffer_[readBase + ch];
                if (toneOn) {
                    float &lp = lp_[ch];
                    lp += toneA * (delayed - lp);
                    // In silence lp would otherwise decay into subnormals and circulate
                    // through the feedback forever (slow denormal arithmetic).
                    if (std::fabs(lp) < 1e-20f) lp = 0.0f;
                    delayed = lp;
                } else {
                    lp_[ch] = delayed;  // keep the state current so enabling tone does not click
                }
                const float wet = dry + delayed * feedback;
                buffer_[writeBase + ch] = wet;
                samples[idx] = wet;
            }

            if (++writeIndex_ >= maxFrames_) writeIndex_ = 0;
        }
    }

    static constexpr float kMaxDelayMs = 500.0f;
    // Below this, "echo" is off: the delay/feedback path is bypassed.
    static constexpr float kMinAudibleDelayMs = 20.0f;
    // Tone below this is treated as 0 (exact bypass).
    static constexpr float kToneOffBelow = 0.001f;

private:
    // Audio-thread only (and prepare(), while the stream is stopped). Corner is
    // 18 kHz * 10^-t clamped below Nyquist; a = 1 - exp(-2*pi*fc/sr). Runs only
    // when tone changes, never per sample.
    void updateToneCoef(float tone) {
        float fc = 18000.0f * std::pow(10.0f, -tone);
        const float maxFc = 0.45f * static_cast<float>(sampleRate_);
        if (fc > maxFc) fc = maxFc;
        toneCoef_ = 1.0f - std::exp(-6.2831853f * fc / static_cast<float>(sampleRate_));
        coefTone_ = tone;
    }

    std::vector<float> buffer_;
    std::vector<float> lp_;  // per-channel low-pass state, sized in prepare()
    int sampleRate_ = 48000;
    int channelCount_ = 1;
    int maxFrames_ = 0;
    int writeIndex_ = 0;

    std::atomic<float> delayMs_{150.0f};
    std::atomic<float> feedback_{0.3f};
    std::atomic<float> tone_{0.0f};
    float toneCoef_ = 1.0f;   // audio-thread state
    float coefTone_ = -1.0f;  // tone value toneCoef_ was computed for
};

#endif  // ECHOMIC_ECHO_EFFECT_H
