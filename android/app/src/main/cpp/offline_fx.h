#ifndef ECHOMIC_OFFLINE_FX_H
#define ECHOMIC_OFFLINE_FX_H

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "compressor.h"
#include "echo_effect.h"
#include "reverb.h"

/**
 * Offline "add echo to a file" chain, shared by Android (F2) and iOS (F3).
 *
 * Chain, in this order: Echo (with tone) -> Reverb -> limiter. No gain, boost,
 * EQ or gate: the input is a decoded file, not a microphone. The same
 * EchoEffect / ReverbEffect / Compressor::limit objects as the live engine run
 * here, so the file sounds like the live preset (iOS live uses Apple's reverb
 * instead; accepted).
 *
 * Usage (control thread, any chunk size, interleaved float PCM at the file's
 * own sample rate, already downmixed to 1..kMaxChannels channels by the caller):
 *   fx.prepare(sr, ch, delayMs, feedback, tone, reverbMix);
 *   while (decode(buf, n)) { fx.process(buf, n); wav.write(buf, n); }
 *   for (int n; (n = fx.processTail(buf, chunk)) > 0;) wav.write(buf, n);
 * Output does not depend on the chunk size. process() must not be called after the
 * first processTail().
 *
 * The tail is measured, not estimated: the first processTail() keeps rendering zero
 * input until the output has stayed below -60 dBFS for a hold window, then trims to
 * kTailFadeMs after the last audible sample. Sustained in-phase input builds the echo
 * up to 1/(1-fb) and the reverb combs up to ~6x, so a bound computed from a single
 * impulse would cut the tail while it is still loud.
 */
class OfflineFx {
public:
    static constexpr int kMaxChannels = 2;
    static constexpr int kMinSampleRate = 8000;
    static constexpr int kMaxSampleRate = 192000;
    static constexpr float kMaxTailSeconds = 8.0f;
    static constexpr float kTailFadeMs = 50.0f;
    // When the cap ends the tail the fade scales with the level left: from kTailFadeMs
    // (at -60 dBFS) up to kCapFadeMaxMs (at kCapFadeFullLevel or louder).
    static constexpr float kCapFadeMaxMs = 500.0f;
    static constexpr float kCapFadeFullLevel = 0.1f;
    static constexpr float kTailThreshold = 1e-3f;  // -60 dBFS
    static constexpr float kTailMinHoldMs = 300.0f;
    // Input is clamped to [-1, 1] (a decoded file cannot legitimately exceed it).
    static constexpr float kInputLimit = 1.0f;

    // Returns false (and leaves the object unusable) on an invalid sample rate or
    // channel count (1..kMaxChannels; callers downmix). Non-finite parameters count
    // as 0; the rest are clamped by EchoEffect / ReverbEffect exactly as in the live engine.
    bool prepare(int sampleRate, int channels, float delayMs, float feedback,
                 float tone, float reverbMix) {
        ready_ = false;
        if (sampleRate < kMinSampleRate || sampleRate > kMaxSampleRate) return false;
        if (channels < 1 || channels > kMaxChannels) return false;
        sampleRate_ = sampleRate;
        channels_ = channels;
        delayMs = finiteOr0(delayMs);
        feedback = finiteOr0(feedback);
        tone = finiteOr0(tone);
        reverbMix = finiteOr0(reverbMix);

        echo_.prepare(sampleRate, channels);
        echo_.reset();
        echo_.setDelayMs(delayMs);
        echo_.setFeedback(feedback);
        echo_.setTone(tone);
        reverb_.prepare(sampleRate);
        reverb_.reset();
        reverb_.setWet(reverbMix);
        comp_.prepare(sampleRate);
        comp_.reset();

        holdFrames_ = static_cast<int>(
            std::max(std::min(std::max(delayMs, 0.0f), EchoEffect::kMaxDelayMs), kTailMinHoldMs) *
            0.001f * static_cast<float>(sampleRate));
        tail_.clear();
        tailBuilt_ = false;
        tailPos_ = 0;
        ready_ = true;
        return true;
    }

    // In place, interleaved, `frames` frames. Not-ready or frames <= 0 is a no-op.
    void process(float* buf, int frames) {
        if (!ready_ || frames <= 0) return;
        const int n = frames * channels_;
        for (int i = 0; i < n; ++i) {
            const float x = buf[i];
            // NaN (bad decoder) -> 0, +-inf and out-of-range -> +-kInputLimit.
            buf[i] = x != x ? 0.0f : std::min(std::max(x, -kInputLimit), kInputLimit);
        }
        echo_.process(buf, frames, 1.0f);
        reverb_.process(buf, frames, channels_);
        comp_.limit(buf, n);
    }

    // Writes up to maxFrames of the echo/reverb tail (what rings on after the last input
    // frame) into buf, returns the frames written, 0 when the tail is done. The first call
    // renders the whole tail (at most kMaxTailSeconds, kept in memory). It ends
    // kTailFadeMs after the output last exceeded -60 dBFS, with a fade to silence; if
    // the cap ended it while still loud the fade is longer (see kCapFadeMaxMs).
    int processTail(float* buf, int maxFrames) {
        if (!ready_ || maxFrames <= 0) return 0;
        if (!tailBuilt_) buildTail();
        const int left = static_cast<int>(tail_.size() / channels_) - tailPos_;
        const int n = std::min(maxFrames, left);
        if (n <= 0) return 0;
        std::copy(tail_.begin() + static_cast<size_t>(tailPos_) * channels_,
                  tail_.begin() + static_cast<size_t>(tailPos_ + n) * channels_, buf);
        tailPos_ += n;
        return n;
    }

private:
    static float finiteOr0(float v) { return std::isfinite(v) ? v : 0.0f; }

    void buildTail() {
        tailBuilt_ = true;
        const int cap = static_cast<int>(kMaxTailSeconds * static_cast<float>(sampleRate_));
        const size_t ch = static_cast<size_t>(channels_);
        constexpr int kChunk = 4096;
        int frames = 0;
        int quietFrom = 0;  // first frame after the last one above the threshold
        while (frames < cap && frames - quietFrom < holdFrames_) {
            const int n = std::min(kChunk, cap - frames);
            tail_.resize(static_cast<size_t>(frames + n) * ch, 0.0f);
            float* p = tail_.data() + static_cast<size_t>(frames) * ch;
            process(p, n);
            for (int f = 0; f < n; ++f)
                for (size_t c = 0; c < ch; ++c)
                    if (std::fabs(p[f * ch + c]) > kTailThreshold) quietFrom = frames + f + 1;
            frames += n;
        }
        const bool capped = frames - quietFrom < holdFrames_;
        const float sr = static_cast<float>(sampleRate_);
        int end, fadeMs;
        if (capped) {
            end = frames;
            float level = 0.0f;  // peak over the last 100 ms before the cut
            for (int f = std::max(0, end - static_cast<int>(0.1f * sr)); f < end; ++f)
                for (size_t c = 0; c < ch; ++c) level = std::max(level, std::fabs(tail_[f * ch + c]));
            fadeMs = static_cast<int>(std::min(std::max(kCapFadeMaxMs * level / kCapFadeFullLevel,
                                                        kTailFadeMs), kCapFadeMaxMs));
        } else {
            // Nothing audible at all (quietFrom == 0) -> no tail.
            end = quietFrom == 0 ? 0 : std::min(frames, quietFrom + static_cast<int>(kTailFadeMs * 0.001f * sr));
            fadeMs = static_cast<int>(kTailFadeMs);
        }
        tail_.resize(static_cast<size_t>(end) * ch);
        const int fade = std::min(end, static_cast<int>(static_cast<float>(fadeMs) * 0.001f * sr));
        for (int f = end - fade; f < end; ++f) {
            const float g = static_cast<float>(end - f) / static_cast<float>(fade + 1);
            for (size_t c = 0; c < ch; ++c) tail_[f * ch + c] *= g;
        }
    }

    EchoEffect echo_;
    ReverbEffect reverb_;
    Compressor comp_;
    int sampleRate_ = 48000;
    int channels_ = 1;
    int holdFrames_ = 0;
    std::vector<float> tail_;  // interleaved, built on the first processTail()
    bool tailBuilt_ = false;
    int tailPos_ = 0;
    bool ready_ = false;
};

/**
 * Minimal 16-bit PCM WAV writer, 1..OfflineFx::kMaxChannels channels. Not realtime,
 * no threads: the caller (a render worker) owns it. Writes to exactly the path given; callers pass a temporary
 * path outside the recordings directory and move the file only after close()
 * returned true. Any I/O error (disk full, bad path) is sticky and reported by
 * write()/close() returning false; the caller then deletes the file.
 * A WavWriter destroyed without close() closes the file but leaves the header
 * unpatched (the caller deletes it).
 */
class WavWriter {
public:
    WavWriter() = default;
    WavWriter(const WavWriter&) = delete;
    WavWriter& operator=(const WavWriter&) = delete;
    ~WavWriter() { if (fp_) std::fclose(fp_); }

    bool open(const char* path, int sampleRate, int channels) {
        if (fp_ || !path || sampleRate < 1 || channels < 1 || channels > OfflineFx::kMaxChannels) return false;
        fp_ = std::fopen(path, "wb");
        if (!fp_) return false;
        sampleRate_ = sampleRate;
        channels_ = channels;
        dataBytes_ = 0;
        failed_ = false;
        uint8_t h[44] = {'R', 'I', 'F', 'F', 0, 0, 0, 0, 'W', 'A', 'V', 'E', 'f', 'm', 't', ' '};
        put32(h + 16, 16);
        put16(h + 20, 1);  // PCM
        put16(h + 22, static_cast<uint16_t>(channels));
        put32(h + 24, static_cast<uint32_t>(sampleRate));
        put32(h + 28, static_cast<uint32_t>(sampleRate) * channels * 2);
        put16(h + 32, static_cast<uint16_t>(channels * 2));
        put16(h + 34, 16);
        h[36] = 'd'; h[37] = 'a'; h[38] = 't'; h[39] = 'a';
        if (std::fwrite(h, 1, 44, fp_) != 44) failed_ = true;
        return !failed_;
    }

    // Interleaved float, clamped to [-1, 1], rounded to 16 bit.
    bool write(const float* buf, int frames) {
        if (!fp_ || failed_) return false;
        if (frames <= 0) return true;
        const size_t total = static_cast<size_t>(frames) * channels_;
        if (dataBytes_ + total * 2 > kMaxDataBytes) { failed_ = true; return false; }
        uint8_t out[8192];
        size_t i = 0;
        while (i < total) {
            const size_t n = std::min(total - i, sizeof(out) / 2);
            for (size_t k = 0; k < n; ++k) {
                float v = buf[i + k];
                v = v != v ? 0.0f : std::min(std::max(v, -1.0f), 1.0f);
                const int s = static_cast<int>(std::floor(v * 32767.0f + 0.5f));
                put16(out + 2 * k, static_cast<uint16_t>(static_cast<int16_t>(s)));
            }
            if (std::fwrite(out, 1, n * 2, fp_) != n * 2) { failed_ = true; return false; }
            dataBytes_ += n * 2;
            i += n;
        }
        return true;
    }

    // Patches the sizes into the header and closes. True only if every write and
    // the final flush succeeded.
    bool close() {
        if (!fp_) return false;
        bool ok = !failed_;
        if (ok) {
            uint8_t b[4];
            put32(b, static_cast<uint32_t>(36 + dataBytes_));
            ok = std::fflush(fp_) == 0 && std::fseek(fp_, 4, SEEK_SET) == 0 && std::fwrite(b, 1, 4, fp_) == 4;
            put32(b, static_cast<uint32_t>(dataBytes_));
            ok = ok && std::fseek(fp_, 40, SEEK_SET) == 0 && std::fwrite(b, 1, 4, fp_) == 4;
            ok = ok && std::fflush(fp_) == 0;
        }
        if (std::fclose(fp_) != 0) ok = false;
        fp_ = nullptr;
        return ok;
    }

    uint64_t framesWritten() const { return channels_ ? dataBytes_ / 2 / channels_ : 0; }

private:
    static constexpr uint64_t kMaxDataBytes = 0xFFFFFFFFull - 36;
    static void put16(uint8_t* p, uint16_t v) { p[0] = v & 0xFF; p[1] = v >> 8; }
    static void put32(uint8_t* p, uint32_t v) {
        p[0] = v & 0xFF; p[1] = (v >> 8) & 0xFF; p[2] = (v >> 16) & 0xFF; p[3] = v >> 24;
    }

    FILE* fp_ = nullptr;
    int sampleRate_ = 0;
    int channels_ = 0;
    uint64_t dataBytes_ = 0;
    bool failed_ = false;
};

#endif  // ECHOMIC_OFFLINE_FX_H
