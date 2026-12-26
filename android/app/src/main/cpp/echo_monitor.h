#ifndef ECHOMIC_ECHO_MONITOR_H
#define ECHOMIC_ECHO_MONITOR_H

#include <algorithm>
#include <atomic>
#include <cmath>
#include <vector>

#include "echo_effect.h"  // kMaxDelayMs, kMinAudibleDelayMs, kToneOffBelow

/**
 * "Hear only the echo and reverb" on a Bluetooth output. The existing chain is
 * not changed: everything in it before the limiter is linear, so one extra
 * signal is added just before the live limiter (through its own copy of the EQ):
 *
 *   correction = (1 - k) * d * (rep * master - full)
 *
 *   full  the voice after the frequency shifter (dry + repeats)
 *   rep   the repeats only, read early by A = min(round trip, delay)
 *   d     dry gain of the reverb stage
 *   k     1 = full voice (correction exactly 0), 0 = dry voice removed
 *
 * capture() runs a copy of EchoEffect's loop on the same input and fills
 * repeats(); correction() then builds the signal for that same block.
 */
class EchoMonitor {
public:
    // Control thread, while the stream is stopped. Allocates.
    void prepare(int sampleRate, int channels, int maxBlockFrames) {
        sampleRate_ = sampleRate;
        channels_ = channels < 1 ? 1 : channels;
        maxBlock_ = maxBlockFrames < 0 ? 0 : maxBlockFrames;
        maxFrames_ = static_cast<int>((EchoEffect::kMaxDelayMs / 1000.0f) * sampleRate_) + 1;
        buffer_.assign(static_cast<size_t>(maxFrames_) * channels_, 0.0f);
        lp_.assign(static_cast<size_t>(channels_), 0.0f);
        lpRep_.assign(static_cast<size_t>(channels_), 0.0f);
        rep_.assign(static_cast<size_t>(maxBlock_) * channels_, 0.0f);
        cut_.assign(static_cast<size_t>(maxBlock_), 0.0f);
        rampStep_ = 1.0f / (kRampMs * 0.001f * static_cast<float>(sampleRate_));
        fadeFrames_ = std::max(1, sampleRate_ * kFadeMs / 1000);
        holdFrames_ = sampleRate_ * kHoldMs / 1000;
        coefTone_ = -1.0f;
        reset();
    }

    void reset() {
        std::fill(buffer_.begin(), buffer_.end(), 0.0f);
        std::fill(lp_.begin(), lp_.end(), 0.0f);
        std::fill(lpRep_.begin(), lpRep_.end(), 0.0f);
        std::fill(rep_.begin(), rep_.end(), 0.0f);
        std::fill(cut_.begin(), cut_.end(), 0.0f);
        writeIndex_ = 0;
        toDelay_ = -1;  // the first block takes the read positions, fb_ and dry_ without a ramp
        fadePos_ = fadeFrames_;
        fb_ = dry_ = -1.0f;
        k_ = 1.0f;
        idle_ = holdFrames_;
        advanceMs_.store(0);
    }

    // ---- any thread, atomics only -----------------------------------------------------------
    void setDelayMs(float delayMs) {
        if (delayMs < 0.0f) delayMs = 0.0f;
        if (delayMs > EchoEffect::kMaxDelayMs) delayMs = EchoEffect::kMaxDelayMs;
        delayMs_.store(delayMs);
    }
    void setFeedback(float feedback) {
        if (feedback < 0.0f) feedback = 0.0f;
        if (feedback > 0.95f) feedback = 0.95f;
        feedback_.store(feedback);
    }
    void setTone(float tone) {
        if (!(tone > 0.0f)) tone = 0.0f;  // also catches NaN
        if (tone > 1.0f) tone = 1.0f;
        tone_.store(tone);
    }
    void setReverbMix(float mix) { reverbMix_.store(unit(mix)); }
    void setDryGain(float d) { dryGain_.store(unit(d)); }
    void setEnabled(bool on) { enabled_.store(on); }
    void setAutotuneHold(bool held) { hold_.store(held); }
    // Unusable (not finite, <= 0) reads as 0 = no advance. Smaller moves than 10 ms are ignored.
    void setRoundTripMs(double ms) {
        if (!std::isfinite(ms) || ms <= 0.0) ms = 0.0;
        if (ms > EchoEffect::kMaxDelayMs) ms = EchoEffect::kMaxDelayMs;
        if (ms > 0.0 && std::fabs(ms - roundTripMs_.load()) < kRoundTripMoveMs) return;
        roundTripMs_.store(ms);
    }

    // ---- audio thread, no locks or allocation -----------------------------------------------
    // Call for every block, active or not, with the echo's input and gain.
    void capture(const float* preEcho, int frames, float gain) {
        if (maxFrames_ <= 0 || frames <= 0) return;
        if (frames > maxBlock_) {
            std::fill(rep_.begin(), rep_.end(), 0.0f);
            return;
        }
        const float delayMs = delayMs_.load();
        const bool bypass = delayMs < EchoEffect::kMinAudibleDelayMs;
        const int delay = std::clamp(static_cast<int>((delayMs / 1000.0f) * sampleRate_), 1, maxFrames_ - 1);
        const int advance = std::min(static_cast<int>(roundTripMs_.load() * sampleRate_ / 1000.0), delay);
        // Below kMinAudibleDelayMs the read positions stay where they are: only the feedback fades out.
        if (toDelay_ < 0) {
            fromDelay_ = toDelay_ = delay;
            fromRep_ = toRep_ = delay - advance;
        } else if (!bypass && fadePos_ >= fadeFrames_ && (delay != toDelay_ || delay - advance != toRep_)) {
            fromDelay_ = toDelay_;
            fromRep_ = toRep_;
            toDelay_ = delay;
            toRep_ = delay - advance;
            fadePos_ = 0;
        }
        advanceMs_.store(static_cast<int>(std::lround((toDelay_ - toRep_) * 1000.0 / sampleRate_)));

        const float fbTarget = bypass ? 0.0f : feedback_.load();
        const float dryTarget = dryGain_.load();
        if (fb_ < 0.0f) fb_ = fbTarget;
        if (dry_ < 0.0f) dry_ = dryTarget;
        const float wet = std::max(fbTarget, reverbMix_.load());
        const float kTarget = enabled_.load() && !hold_.load()
                                  ? std::clamp((kWetNoDry - wet) / (kWetNoDry - kWetFullDry), 0.0f, 1.0f)
                                  : 1.0f;
        const float tone = tone_.load();
        const bool toneOn = tone >= EchoEffect::kToneOffBelow;
        if (toneOn && tone != coefTone_) updateToneCoef(tone);

        for (int f = 0; f < frames; ++f) {
            fb_ = toward(fb_, fbTarget, rampStep_);
            dry_ = toward(dry_, dryTarget, rampStep_);
            k_ = toward(k_, kTarget, rampStep_);
            cut_[f] = (1.0f - k_) * dry_;
            if (k_ < 1.0f) idle_ = 0;
            else if (idle_ < holdFrames_) ++idle_;

            const bool fading = fadePos_ < fadeFrames_;
            const float a = fading ? static_cast<float>(++fadePos_) / static_cast<float>(fadeFrames_) : 1.0f;
            const size_t writeBase = static_cast<size_t>(writeIndex_) * channels_;

            for (int ch = 0; ch < channels_; ++ch) {
                const size_t i = static_cast<size_t>(f) * channels_ + ch;
                float delayed = read(toDelay_, ch);
                if (fading) delayed = mix(read(fromDelay_, ch), delayed, a);
                float out = preEcho[i] * gain + lowPass(lp_[ch], delayed, toneOn) * fb_;
                if (std::fabs(out) < 1e-20f) out = 0.0f;  // no subnormals circulating, tone or not
                buffer_[writeBase + ch] = out;

                // Read after the write, so an advance of the whole delay is valid.
                float early = read(toRep_, ch);
                if (fading) early = mix(read(fromRep_, ch), early, a);
                rep_[i] = lowPass(lpRep_[ch], early, toneOn) * fb_;
            }

            if (++writeIndex_ >= maxFrames_) writeIndex_ = 0;
        }
    }

    // Interleaved repeats of the last capture(); may be processed in place.
    float* repeats() { return rep_.data(); }

    // full, out: interleaved, the block given to the last capture().
    void correction(const float* full, float* out, int frames, float master) {
        if (frames <= 0) return;
        if (frames > maxBlock_) {
            std::fill(out, out + static_cast<size_t>(frames) * channels_, 0.0f);
            return;
        }
        for (int f = 0; f < frames; ++f) {
            const float cut = cut_[f];
            for (int ch = 0; ch < channels_; ++ch) {
                const size_t i = static_cast<size_t>(f) * channels_ + ch;
                out[i] = cut == 0.0f ? 0.0f : cut * (rep_[i] * master - full[i]);
            }
        }
    }

    // True while the correction can be nonzero, and 200 ms more so the filters after it ring out.
    bool active() const { return idle_ < holdFrames_; }
    // A in use, for logging. Any thread.
    int advanceMs() const { return advanceMs_.load(); }

private:
    // The dry voice is fully kept up to this wet amount and fully removed from the second one.
    static constexpr float kWetFullDry = 0.10f;
    static constexpr float kWetNoDry = 0.20f;
    static constexpr float kRampMs = 30.0f;  // k, feedback and d move at most 1.0 per this time
    static constexpr int kFadeMs = 20;       // crossfade between old and new read positions
    static constexpr int kHoldMs = 200;
    static constexpr double kRoundTripMoveMs = 10.0;

    static float unit(float v) { return v > 0.0f ? std::min(v, 1.0f) : 0.0f; }  // NaN -> 0
    static float toward(float cur, float target, float step) {
        return cur < target ? std::min(cur + step, target) : std::max(cur - step, target);
    }
    static float mix(float from, float to, float a) { return from + (to - from) * a; }

    float read(int back, int ch) const {
        int i = writeIndex_ - back;
        if (i < 0) i += maxFrames_;
        return buffer_[static_cast<size_t>(i) * channels_ + ch];
    }
    float lowPass(float& state, float x, bool on) const {
        if (!on) return state = x;  // keep the state current so enabling tone does not click
        state += toneCoef_ * (x - state);
        if (std::fabs(state) < 1e-20f) state = 0.0f;
        return state;
    }
    // Same curve as EchoEffect::updateToneCoef.
    void updateToneCoef(float tone) {
        float fc = 18000.0f * std::pow(10.0f, -tone);
        const float maxFc = 0.45f * static_cast<float>(sampleRate_);
        if (fc > maxFc) fc = maxFc;
        toneCoef_ = 1.0f - std::exp(-6.2831853f * fc / static_cast<float>(sampleRate_));
        coefTone_ = tone;
    }

    std::vector<float> buffer_;      // the echo's output, as EchoEffect keeps it
    std::vector<float> lp_, lpRep_;  // per-channel low-pass state of the loop and of the early read
    std::vector<float> rep_;         // interleaved, one block
    std::vector<float> cut_;         // (1 - k) * d per frame of the block
    int sampleRate_ = 48000;
    int channels_ = 1;
    int maxBlock_ = 0;
    int maxFrames_ = 0;
    int writeIndex_ = 0;
    int fromDelay_ = 1, toDelay_ = -1;  // loop read position, frames behind the write
    int fromRep_ = 0, toRep_ = 0;       // early read position (delay - advance)
    int fadePos_ = 0, fadeFrames_ = 1;
    int idle_ = 0, holdFrames_ = 0;     // frames since k returned to 1
    float rampStep_ = 1.0f;
    float fb_ = -1.0f, dry_ = -1.0f, k_ = 1.0f;
    float toneCoef_ = 1.0f, coefTone_ = -1.0f;

    std::atomic<float> delayMs_{150.0f};
    std::atomic<float> feedback_{0.3f};
    std::atomic<float> tone_{0.0f};
    std::atomic<float> reverbMix_{0.0f};
    std::atomic<float> dryGain_{1.0f};
    std::atomic<double> roundTripMs_{0.0};
    std::atomic<bool> enabled_{false};
    std::atomic<bool> hold_{false};
    std::atomic<int> advanceMs_{0};
};

#endif  // ECHOMIC_ECHO_MONITOR_H
