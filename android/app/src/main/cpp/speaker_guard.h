#pragma once
// Speaker-mode fallback howl guard (plan 108 step 15F, used when no feedback canceller ships).
// Two parts, both fixed-size and realtime-safe (no allocation, locks or syscalls in process()):
//   LoneToneDetector - "is the output dominated by one steady lone tone?" (1024-point FFT test)
//   SpeakerGuard     - broadband gain trim, -4 dB steps to a -12 dB floor, acts only when the output is
//                      pinned hot for most of the last second AND the detector confirms a lone tone.
// Wiring (steps 16/17, speaker mode only, after the master gain and before the limiter):
//     det_.process(buf, numFrames);
//     guard_.process(buf, numFrames, channels, det_.evidenceDb());
// Not wired into the app yet; exercised by tools/dsp_sim/speaker_sim.cpp.
#include <atomic>
#include <cmath>
#include <cstdint>

// ---------------------------------------------------------------------------------------------
class LoneToneDetector {
public:
    static constexpr int kN = 1024;
    static constexpr int kBins = kN / 2;
    static constexpr float kMinRmsDbfs = -45.f;     // frames quieter than this are skipped
    static constexpr float kPeakOverBandDb = 20.f;  // peak power over the mean band power (peak +-2 bins excluded)
    // Sim-tuned from the plan's 12 dB / 300 ms: a held note through the cave echo comb passes a 12 dB test, and a
    // howl drifting through the 8 Hz shifter rarely keeps one bin for 300 ms (tools/dsp_sim/speaker_baseline.txt).
    static constexpr float kHarmonicDb = 20.f;      // 0.5x, 1.5x, 2x positions must be this far below the peak
    static constexpr float kMinHz = 150.f, kMaxHz = 8000.f;
    static constexpr float kHoldSec = 0.1f;         // same bin (+-1) as the previous frame, for this long
    static constexpr float kNoEvidenceDb = -120.f;

    // Control thread. Mono only (as the canceller was); ch != 1 leaves the detector inactive.
    void prepare(float sr, int ch) {
        active_ = (ch == 1) && sr >= 16000.f;
        sr_ = sr;
        if (!active_) { reset(); return; }
        const double pi = 3.14159265358979323846;
        for (int i = 0; i < kN; ++i) hann_[i] = (float)(0.5 - 0.5 * std::cos(2.0 * pi * i / kN));
        for (int i = 0; i < kBins; ++i) { cos_[i] = (float)std::cos(2.0 * pi * i / kN); sin_[i] = (float)-std::sin(2.0 * pi * i / kN); }
        int bits = 0; while ((1 << bits) < kN) ++bits;
        for (int i = 0; i < kN; ++i) {
            int r = 0; for (int b = 0; b < bits; ++b) if (i & (1 << b)) r |= 1 << (bits - 1 - b);
            rev_[i] = (int16_t)r;
        }
        loBin_ = (int)std::ceil(kMinHz * kN / sr);
        hiBin_ = (int)std::floor(kMaxHz * kN / sr);
        if (hiBin_ > kBins - 1) hiBin_ = kBins - 1;
        if (loBin_ < 3) loBin_ = 3;
        needFrames_ = (int)std::ceil(holdSec_ * sr / kN);
        reset();
    }
    // Control thread, before prepare(). Optional looser thresholds (defaults = the constants above, the guard's).
    void tune(float minRmsDb, float peakOverBandDb, float harmonicDb, float holdSec) {
        minRmsDb_ = minRmsDb; peakOverBandDb_ = peakOverBandDb; harmonicDb_ = harmonicDb; holdSec_ = holdSec;
    }
    // Ring-out (plan 109 S-R) variant: a false hit only lowers the measured volume, so it is looser than the guard's.
    // Sim-tuned in tools/dsp_sim/speaker_sim.cpp (ringout section); call before prepare().
    static constexpr float kRoMinRmsDbfs = -55.f, kRoPeakOverBandDb = 12.f, kRoHarmonicDb = 20.f, kRoHoldSec = 0.05f;
    void tuneRingOut() { tune(kRoMinRmsDbfs, kRoPeakOverBandDb, kRoHarmonicDb, kRoHoldSec); }
    void reset() { fill_ = 0; run_ = 0; lastBin_ = -100; evidence_ = kNoEvidenceDb; }

    // Audio thread. The buffer is not modified.
    void process(const float* buf, int frames) {
        if (!active_) return;
        for (int i = 0; i < frames; ++i) {
            const float x = buf[i];
            if (!std::isfinite(x)) { reset(); continue; }  // never let it into any state
            in_[fill_++] = x;
            if (fill_ == kN) { analyse(); fill_ = 0; }
        }
    }
    // 0 while a lone tone is confirmed, -120 otherwise. Same scale as a feedback share in dB.
    float evidenceDb() const { return evidence_; }
    int runFrames() const { return run_; }
    // Monotonic count of lone-tone confirmations (a run reaching the hold time; a tone that drifts out of its bin
    // and is confirmed again counts again). Any thread. Not reset by prepare()/reset() (Android re-prepares on every
    // stream reopen; the reader diffs it, like SpeakerGuard::events). Plan 109 step S-R ring-out reads it as "tone".
    uint32_t tones() const { return tones_.load(std::memory_order_relaxed); }

private:
    void analyse() {
        double e = 0; for (int i = 0; i < kN; ++i) e += (double)in_[i] * in_[i];
        if (!(10.0 * std::log10(e / kN + 1e-20) >= kMinRmsDbfs)) { clearRun(); return; }  // quiet (also catches NaN)
        for (int i = 0; i < kN; ++i) { re_[i] = in_[rev_[i]] * hann_[rev_[i]]; im_[i] = 0.f; }
        for (int len = 2; len <= kN; len <<= 1) {
            const int half = len >> 1, step = kN / len;
            for (int s = 0; s < kN; s += len)
                for (int k = 0; k < half; ++k) {
                    const float wr = cos_[k * step], wi = sin_[k * step];
                    const int a = s + k, b = a + half;
                    const float tr = re_[b] * wr - im_[b] * wi, ti = re_[b] * wi + im_[b] * wr;
                    re_[b] = re_[a] - tr; im_[b] = im_[a] - ti; re_[a] += tr; im_[a] += ti;
                }
        }
        for (int k = 0; k <= kBins; ++k) pw_[k] = re_[k] * re_[k] + im_[k] * im_[k];
        if (!lone()) clearRun();
    }
    bool lone() {
        if (hiBin_ <= loBin_ + 5) return false;
        int kp = loBin_;
        for (int k = loBin_; k <= hiBin_; ++k) if (pw_[k] > pw_[kp]) kp = k;
        const float pk = pw_[kp];
        if (!(pk > 0.f) || !std::isfinite(pk)) return false;
        double sum = 0; int cnt = 0;
        for (int k = loBin_; k <= hiBin_; ++k) if (k < kp - 2 || k > kp + 2) { sum += pw_[k]; ++cnt; }
        if (cnt == 0) return false;
        if (!((double)pk >= std::pow(10.0, peakOverBandDb_ / 10.0) * (sum / cnt))) return false;
        const float lim = pk * (float)std::pow(10.0, -harmonicDb_ / 10.0);
        const int centres[3] = {(kp + 1) / 2, (3 * kp + 1) / 2, 2 * kp};  // 0.5x, 1.5x, 2x
        for (int c : centres) {
            if (c > kBins) continue;                                      // outside the spectrum: passes
            const int a = c - 1 < 1 ? 1 : c - 1, b = c + 1 > kBins ? kBins : c + 1;
            for (int k = a; k <= b; ++k) if (pw_[k] > lim) return false;
        }
        if (run_ > 0 && std::abs(kp - lastBin_) <= 1) ++run_; else run_ = 1;  // same bin +-1 as the previous frame
        lastBin_ = kp;
        evidence_ = run_ >= needFrames_ ? 0.f : kNoEvidenceDb;
        if (run_ == needFrames_) tones_.store(tones_.load(std::memory_order_relaxed) + 1, std::memory_order_relaxed);
        return true;
    }
    void clearRun() { run_ = 0; lastBin_ = -100; evidence_ = kNoEvidenceDb; }

    bool active_ = false;
    float minRmsDb_ = kMinRmsDbfs, peakOverBandDb_ = kPeakOverBandDb, harmonicDb_ = kHarmonicDb, holdSec_ = kHoldSec;
    float sr_ = 48000.f;
    int loBin_ = 4, hiBin_ = 511, needFrames_ = 15;
    int fill_ = 0, run_ = 0, lastBin_ = -100;
    float evidence_ = kNoEvidenceDb;
    std::atomic<uint32_t> tones_{0};
    float in_[kN] = {}, re_[kN] = {}, im_[kN] = {}, hann_[kN] = {}, pw_[kBins + 1] = {};
    float cos_[kBins] = {}, sin_[kBins] = {};
    int16_t rev_[kN] = {};
};

// ---------------------------------------------------------------------------------------------
class SpeakerGuard {
public:
    static constexpr float kHotDbfs = -12.f;        // a 10 ms block is hot at or above this rms
    static constexpr float kHotFraction = 0.5f;     // of the last 100 blocks (1 s)
    static constexpr float kColdFraction = 0.2f;
    static constexpr float kLoopShareDb = -6.f;     // evidence needed to trim; release needs 6 dB below it
    static constexpr float kStepDb = 4.f, kFloorDb = -12.f, kCeilingMarginDb = 2.f;
    static constexpr int kRing = 100;
    static constexpr int kStepHoldBlocks = 100;     // at least 1 s between two trim steps
    static constexpr int kReleaseAfterBlocks = 300; // 3 s clean, then +1 dB every 2 s up to the ceiling
    static constexpr int kReleaseEveryBlocks = 200;
    static constexpr int kCeilingRelaxBlocks = 400; // the ceiling relaxes +1 dB per 4 s clean
    static constexpr double kEventSpacingSec = 5.0;
    static constexpr float kAttackSec = 0.02f, kReleaseSec = 0.3f;

    // Control thread. Does NOT reset events (Android re-prepares on every stream reopen and Dart diffs the
    // count) nor the event spacing clock.
    void prepare(float sr, int /*ch*/) {
        sr_ = sr; blockLen_ = (int)(sr / 100.f); if (blockLen_ < 1) blockLen_ = 1;
        atk_ = 1.f - std::exp(-1.f / (kAttackSec * sr)); rel_ = 1.f - std::exp(-1.f / (kReleaseSec * sr));
        reset();
    }
    void reset() {
        for (int i = 0; i < kRing; ++i) hot_[i] = 0;
        ringPos_ = 0; hotCount_ = 0; blkFill_ = 0; blkSum_ = 0;
        targetDb_ = 0.f; ceilDb_ = 0.f; targetLin_ = 1.f; gain_ = 1.f;
        holdBlocks_ = 0; cleanBlocks_ = 0; trimDbOut_.store(0.f, std::memory_order_relaxed);
    }

    // Audio thread. In place over frames*ch interleaved samples.
    void process(float* buf, int frames, int ch, float evidenceDb) {
        if (ch < 1) return;
        for (int f = 0; f < frames; ++f) {
            float* p = buf + (size_t)f * ch;
            for (int c = 0; c < ch; ++c) blkSum_ += (double)p[c] * p[c];     // pre-trim energy; NaN poisons only this block
            if (gain_ != 1.f || targetLin_ != 1.f) {
                gain_ += (targetLin_ - gain_) * (targetLin_ < gain_ ? atk_ : rel_);
                if (targetLin_ == 1.f && gain_ > 0.9999f) gain_ = 1.f;
                for (int c = 0; c < ch; ++c) p[c] *= gain_;
            }
            if (++blkFill_ >= blockLen_) { onBlock(blkSum_ / ((double)blkFill_ * ch), evidenceDb); blkFill_ = 0; blkSum_ = 0; }
        }
        sinceEventSec_ += frames / (double)sr_;
        trimDbOut_.store(gain_ == 1.f ? 0.f : 20.f * std::log10(gain_), std::memory_order_relaxed);
    }

    uint32_t events() const { return events_.load(std::memory_order_relaxed); }
    float trimDb() const { return trimDbOut_.load(std::memory_order_relaxed); }  // <= 0, smoothed
    float targetDb() const { return targetDb_; }

private:
    void onBlock(double meanSq, float evidenceDb) {
        const bool hot = std::isfinite(meanSq) && meanSq >= kHotPower;       // non-finite counts as cold
        hotCount_ += (int)hot - (int)hot_[ringPos_];
        hot_[ringPos_] = hot ? 1 : 0; ringPos_ = (ringPos_ + 1) % kRing;
        const float frac = (float)hotCount_ / kRing;
        const bool loop = evidenceDb >= kLoopShareDb;                        // false for NaN
        const bool calm = !(evidenceDb >= kLoopShareDb - 6.f);
        if (holdBlocks_ > 0) --holdBlocks_;
        if (frac >= kHotFraction && loop) {
            cleanBlocks_ = 0;
            if (holdBlocks_ == 0 && targetDb_ > kFloorDb + 0.01f) {
                targetDb_ = std::fmax(kFloorDb, targetDb_ - kStepDb);
                ceilDb_ = std::fmin(0.f, targetDb_ + kCeilingMarginDb);
                targetLin_ = std::pow(10.f, targetDb_ / 20.f);
                holdBlocks_ = kStepHoldBlocks;
                if (sinceEventSec_ >= kEventSpacingSec) {
                    events_.store(events_.load(std::memory_order_relaxed) + 1, std::memory_order_relaxed);
                    sinceEventSec_ = 0;
                }
            }
        } else if (frac < kColdFraction && calm) {
            ++cleanBlocks_;
            if (cleanBlocks_ >= kReleaseAfterBlocks && (cleanBlocks_ - kReleaseAfterBlocks) % kReleaseEveryBlocks == 0 && targetDb_ < ceilDb_) {
                targetDb_ = std::fmin(ceilDb_, targetDb_ + 1.f);
                targetLin_ = targetDb_ >= -0.001f ? 1.f : std::pow(10.f, targetDb_ / 20.f);
                if (targetDb_ >= -0.001f) targetDb_ = 0.f;
            }
            if (cleanBlocks_ % kCeilingRelaxBlocks == 0 && ceilDb_ < 0.f) ceilDb_ = std::fmin(0.f, ceilDb_ + 1.f);
        } else {
            cleanBlocks_ = 0;
        }
    }

    static constexpr double kHotPower = 0.06309573444801933;  // 10^(kHotDbfs / 10)
    float sr_ = 48000.f, atk_ = 0.001f, rel_ = 0.0001f;
    int blockLen_ = 480, blkFill_ = 0, ringPos_ = 0, hotCount_ = 0, holdBlocks_ = 0, cleanBlocks_ = 0;
    double blkSum_ = 0;
    uint8_t hot_[kRing] = {};
    float targetDb_ = 0.f, ceilDb_ = 0.f, targetLin_ = 1.f, gain_ = 1.f;
    double sinceEventSec_ = 1e9;
    std::atomic<uint32_t> events_{0};
    std::atomic<float> trimDbOut_{0.f};
};
