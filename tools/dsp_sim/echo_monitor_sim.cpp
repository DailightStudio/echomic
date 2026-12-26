// Checks of the Bluetooth "echo only" monitor (echo_monitor.h): open loop (1-8), closed loop (9-13).
// Run: SRC=echo_monitor_sim.cpp sh tools/dsp_sim/run.sh   (CI builds it with the host clang++)
// Gates 1-8 run mono and stereo, block sizes 192, 97 and 480.
//  1. Disabled: correction is all zero bits (also for a block over maxBlockFrames).
//  2. A = 0: repeats() equals EchoEffect output minus its dry input within 1e-6, tone 0 and 0.7.
//  3. Impulse: repeats leave at k*D - A to the sample.
//  4. Unusable L: A = 0. Large L: A = min(500, D). Moves under 10 ms are ignored.
//  5. Android chain (echo, EQ, reverb): chain + EQ(correction) == EQ(rep) + reverb wet.
//     5a without the EQs <= -120 dB; 5b with them at most 3 dB above the EQ's own superposition floor.
//  6. Never silent: 0/0/0 keeps k = 1, every other preset reaches k = 0, autotune hold returns to 1.
//  7. No clicks: largest second difference of the correction <= 3x its steady-state value.
//  8. Silence after an impulse, 80 s: last block exactly zero, no subnormals.
// Gates 9-13 put a Bluetooth speaker in the loop (copy of speaker_sim.cpp: no AEC, master 1.0, gain 1
// and 2, mono, block 192, round trip L = one block + room delay): the app's chain alone ("today") or
// with the monitor added before its own limiter ("echo only"). Stable = 8-10 s output <= -30 dBFS
// after 2 s of singing. They run in up to 4 forked processes.
// The maximum stable loop level of a cell is the mean over several melodies: with one melody it is a
// lottery (today's chain alone spreads by up to 5.9 dB per cell over 8 melodies).
// Short run (default, CI): 8 cells, 4 melodies. Full run (SIM_FULL=1, about 35 minutes): gate 9 on all
// 576 cells (468 distinct) with 8 melodies, gates 12a and 13 on the 96 cells with the cap on and L 200,
// and gate 12b.
//  9. Maximum stable level: echo only >= today - 1.0 dB in every cell, median difference >= 0.
// 10. Loop level +6 dB (at least 6 dB above every limit of feedback 0.8, reverb 1.0, cap off):
//     output finite and <= 0.98.
// 11. Impulse arrivals: exact L -> only k*D; true L 60 ms longer -> D + 60; A = 0 -> D + L.
// 12. Mode toggled. a: chains fed one recorded mic signal, so that only the toggle differs: second
//     difference around each toggle <= 3x the steady chains; control: with the monitor's filters run
//     only while active it must exceed 3x. b (full only): toggled every 2 s in the closed loop at 3 dB
//     below the limit, no more howls than in the steady modes.
// 13. Mode fallen back to full voice: on the same mic signal bit-identical to today within 250 ms.
// Exit code != 0 if any gate fails.
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <new>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>
#include <vector>
#ifdef __SSE__
#include <xmmintrin.h>
#endif
#include "compressor.h"
#include "echo_effect.h"
#include "echo_monitor.h"
#include "eq5band.h"
#include "feedback_suppressor.h"
#include "frequency_shifter.h"
#include "high_pass_filter.h"
#include "noise_gate.h"
#include "reverb.h"

static const int SR = 48000, MAXB = 480;
static const int kBlocks[] = {192, 97, 480};
static int g_fail = 0;
static void gate(int n, const char* name, bool ok, const char* fmt = "", ...) {
    printf("gate %d %s: %s", n, name, ok ? "PASS" : "FAIL");
    if (fmt[0]) { va_list a; va_start(a, fmt); printf(" ("); vprintf(fmt, a); printf(")"); va_end(a); }
    puts(""); if (!ok) ++g_fail;
}

static unsigned rng = 777;
static float noise() { rng = rng * 1664525u + 1013904223u; return ((rng >> 8) / 8388608.f - 1.f); }

struct Cfg {
    float delay = 220.f, fb = 0.35f, tone = 0.f, reverb = 0.25f, dry = 1.f;
    double L = 0.0;
    bool on = true, hold = false;
};
static void apply(EchoMonitor& m, const Cfg& c) {
    m.setDelayMs(c.delay); m.setFeedback(c.fb); m.setTone(c.tone); m.setReverbMix(c.reverb);
    m.setDryGain(c.dry); m.setRoundTripMs(c.L); m.setEnabled(c.on); m.setAutotuneHold(c.hold);
}

static void disabled() {
    long bad = 0, samples = 0; bool act = false;
    for (int ch : {1, 2}) for (int bl : kBlocks) {
        EchoMonitor m; m.prepare(SR, ch, MAXB);
        Cfg c; c.on = false; c.fb = 0.8f; c.reverb = 1.f; c.L = 150; apply(m, c);
        std::vector<float> in(bl * ch), out(bl * ch), zero(bl * ch, 0.f);
        for (int b = 0; b < SR / bl; ++b) {
            for (auto& x : in) x = 0.3f * noise();
            std::fill(out.begin(), out.end(), 1.f);
            m.capture(in.data(), bl, 2.f);
            m.correction(in.data(), out.data(), bl, 0.7f);
            act = act || m.active();
            if (memcmp(out.data(), zero.data(), out.size() * sizeof(float)) != 0) ++bad;
            samples += (long)out.size();
        }
        // Over maxBlockFrames: zeros, nothing read out of bounds (even while enabled).
        m.setEnabled(true);
        std::vector<float> big((MAXB + 1) * ch, 0.3f), bo(big.size(), 1.f), bz(big.size(), 0.f);
        m.capture(big.data(), MAXB + 1, 1.f);
        m.correction(big.data(), bo.data(), MAXB + 1, 1.f);
        if (memcmp(bo.data(), bz.data(), bo.size() * sizeof(float)) != 0) ++bad;
    }
    gate(1, "disabled: correction is all zero bits", bad == 0 && !act,
         "%ld samples, %ld bad blocks, active() ever true %d", samples, bad, (int)act);
}

static void matchesEcho() {
    double worst = 0; int runs = 0;
    for (int ch : {1, 2}) for (int bl : kBlocks) for (float tone : {0.f, 0.7f})
    for (float fb : {0.35f, 0.8f}) for (float d : {120.f, 380.f}) for (float gain : {1.f, 2.f}) {
        EchoEffect e; e.prepare(SR, ch); e.setDelayMs(d); e.setFeedback(fb); e.setTone(tone);
        EchoMonitor m; m.prepare(SR, ch, MAXB);
        Cfg c; c.delay = d; c.fb = fb; c.tone = tone; c.L = 0; apply(m, c);
        std::vector<float> in(bl * ch), out;
        for (int b = 0; b < 2 * SR / bl; ++b) {
            for (auto& x : in) x = 0.3f * noise();
            out = in;
            e.process(out.data(), bl, gain);
            m.capture(in.data(), bl, gain);
            for (size_t i = 0; i < in.size(); ++i)
                worst = std::max(worst, (double)std::fabs(m.repeats()[i] - (out[i] - in[i] * gain)));
        }
        ++runs;
    }
    gate(2, "A = 0: rep == EchoEffect output - dry input", worst <= 1e-6, "%d runs, worst |diff| %.3g", runs, worst);
}

// Sends one impulse (frame 0, every channel) and compares repeats() with impulses at k*D - A, k >= 1.
// Returns the number of wrong samples. first/second get the frames of the first two repeats.
static long impulseRun(float delayMs, double L, int wantA, int ch, int bl, int* first, int* second, int* advMs) {
    const float fb = 0.5f;
    EchoMonitor m; m.prepare(SR, ch, MAXB);
    Cfg c; c.delay = delayMs; c.fb = fb; c.L = 200; apply(m, c);
    m.setRoundTripMs(L);  // on top of a usable value, so an unusable one has to replace it
    const int D = (int)((delayMs / 1000.f) * SR);
    long wrong = 0; int seen = 0;
    std::vector<float> in(bl * ch);
    for (int t = 0; t < 2 * SR; t += bl) {
        std::fill(in.begin(), in.end(), 0.f);
        if (t == 0) for (int i = 0; i < ch; ++i) in[i] = 1.f;
        m.capture(in.data(), bl, 1.f);
        for (int f = 0; f < bl; ++f) {
            const int n = t + f + wantA;
            const float want = (n % D == 0 && n / D >= 1) ? powf(fb, (float)(n / D)) : 0.f;
            for (int i = 0; i < ch; ++i) {
                const float got = m.repeats()[f * ch + i];
                if (want == 0.f ? got != 0.f : std::fabs(got - want) > 1e-6f * want) ++wrong;
            }
            if (m.repeats()[f * ch] != 0.f) { if (seen == 0) *first = t + f; else if (seen == 1) *second = t + f; ++seen; }
        }
    }
    *advMs = m.advanceMs();
    return wrong;
}

static void arrivals() {
    long wrong = 0;
    struct Case { float D; double L; int A; } cases[] = {{300, 150, 7200}, {300, 200, 9600}, {300, 300, 14400}, {120, 200, 5760}};
    for (const Case& k : cases) {
        int first = -1, second = -1, adv = 0;
        for (int ch : {1, 2}) for (int bl : kBlocks) wrong += impulseRun(k.D, k.L, k.A, ch, bl, &first, &second, &adv);
        printf("  D %3.0f L %3.0f: repeats leave at %d, %d samples (%.1f, %.1f ms), A %d ms\n", k.D, k.L, first, second,
               first * 1000.0 / SR, second * 1000.0 / SR, adv);
    }
    gate(3, "repeats leave at k*D - A to the sample", wrong == 0, "%ld wrong samples", wrong);
}

static void unusable() {
    long wrong = 0; int badAdv = 0;
    const double bad[] = {0.0, -1.0, std::numeric_limits<double>::quiet_NaN(), std::numeric_limits<double>::infinity()};
    int first = -1, second = -1, adv = 0;
    for (int ch : {1, 2}) for (int bl : kBlocks) {
        for (double L : bad) { wrong += impulseRun(300, L, 0, ch, bl, &first, &second, &adv); if (adv != 0) ++badAdv; }
        wrong += impulseRun(300, 9999, 14400, ch, bl, &first, &second, &adv); if (adv != 300) ++badAdv;
        wrong += impulseRun(500, 9999, 24000, ch, bl, &first, &second, &adv); if (adv != 500) ++badAdv;
    }
    // Hysteresis: from 200, a 9 ms move is ignored, 11 ms is taken.
    EchoMonitor m; m.prepare(SR, 1, MAXB);
    Cfg c; c.delay = 400; apply(m, c);
    std::vector<float> z(MAXB, 0.f);
    auto advAfter = [&](double L) { m.setRoundTripMs(L); for (int i = 0; i < 10; ++i) m.capture(z.data(), MAXB, 1.f); return m.advanceMs(); };
    const int a0 = advAfter(200), a1 = advAfter(209), a2 = advAfter(211), a3 = advAfter(202), a4 = advAfter(201);
    const bool hyst = a0 == 200 && a1 == 200 && a2 == 211 && a3 == 211 && a4 == 201;
    gate(4, "unusable L gives A = 0, large L gives min(500, D), moves < 10 ms ignored", wrong == 0 && badAdv == 0 && hyst,
         "%ld wrong samples, %d wrong advanceMs; L 200,209,211,202,201 -> A %d,%d,%d,%d,%d", wrong, badAdv, a0, a1, a2, a3, a4);
}

// The chain the correction is designed for: echo -> (master) -> EQ -> reverb, correction through a
// second identical EQ. L = 0 compares against repeats computed from EchoEffect itself.
// Returns the worst residual in dB. withEq false leaves all three EQs out. With the EQs, floorDb gets
// the worst EQ(x) + EQ(y - x) - EQ(y) on the same signals (no monitor code in it) and excessDb the
// largest amount by which a run's residual is above that run's floor.
static double chainResidual(bool withEq, int* runs, double* floorDb = nullptr, double* excessDb = nullptr) {
    double worst = -1e9; *runs = 0;
    if (floorDb) { *floorDb = -1e9; *excessDb = -1e9; }
    static const float kEq[5] = {4.f, -3.f, 2.f, -5.f, 3.f};
    for (int ch : {1, 2}) for (int bl : kBlocks) for (double L : {0.0, 150.0}) for (float rev : {0.25f, 0.6f}) for (float master : {1.f, 0.7f}) {
        const float delay = 220.f, fb = 0.55f, tone = 0.7f, gain = 2.f;
        EchoEffect e; e.prepare(SR, ch); e.setDelayMs(delay); e.setFeedback(fb); e.setTone(tone);
        EchoMonitor m; m.prepare(SR, ch, MAXB);
        Cfg c; c.delay = delay; c.fb = fb; c.tone = tone; c.reverb = rev; c.L = L; apply(m, c);
        EQ5Band eq, eqMon, eqRef; ReverbEffect rv;
        for (EQ5Band* q : {&eq, &eqMon, &eqRef}) { q->prepare(SR); for (int i = 0; i < 5; ++i) q->setBandGain(i, kEq[i]); }
        rv.prepare(SR); rv.setWet(rev);
        EQ5Band sx, sd, sy;  // the floor: x = full, y = rep
        for (EQ5Band* q : {&sx, &sd, &sy}) { q->prepare(SR); for (int i = 0; i < 5; ++i) q->setBandGain(i, kEq[i]); }
        std::vector<float> x, dx, y; double floorErr = 0;
        std::vector<float> in(bl * ch), full, chain, eqd, corr(bl * ch), ref(bl * ch);
        double err = 0, sig = 0;
        for (int t = 0; t < 3 * SR; t += bl) {
            for (auto& x : in) x = 0.1f * noise();
            full = in;
            e.process(full.data(), bl, gain);
            for (size_t i = 0; i < full.size(); ++i) ref[i] = (full[i] - in[i] * gain) * master;
            for (auto& x : full) x *= master;
            m.capture(in.data(), bl, gain);
            m.correction(full.data(), corr.data(), bl, master);
            if (L != 0.0) for (size_t i = 0; i < ref.size(); ++i) ref[i] = m.repeats()[i] * master;
            chain = full;
            if (floorDb) {
                x = full; y = ref; dx = ref;
                for (size_t i = 0; i < dx.size(); ++i) dx[i] -= full[i];
                sx.process(x.data(), bl, ch); sd.process(dx.data(), bl, ch); sy.process(y.data(), bl, ch);
            }
            if (withEq) eq.process(chain.data(), bl, ch);
            eqd = chain;
            rv.process(chain.data(), bl, ch);
            if (withEq) { eqMon.process(corr.data(), bl, ch); eqRef.process(ref.data(), bl, ch); }
            if (t < SR / 2) continue;  // k ramp and filter settling
            for (size_t i = 0; i < chain.size(); ++i) {
                const double want = ref[i] + (double)(chain[i] - eqd[i]);
                const double d = (double)chain[i] + corr[i] - want;
                err += d * d; sig += want * want;
                if (floorDb) { const double s = (double)x[i] + dx[i] - y[i]; floorErr += s * s; }
            }
        }
        const double errDb = 10 * log10((err + 1e-30) / (sig + 1e-30));
        worst = std::max(worst, errDb);
        if (floorDb) {
            const double f = 10 * log10((floorErr + 1e-30) / (sig + 1e-30));
            *floorDb = std::max(*floorDb, f); *excessDb = std::max(*excessDb, errDb - f);
        }
        ++*runs;
    }
    return worst;
}

static void fullChain() {
    // The repo's float EQ5Band is not linear down to the level of the chain without it: EQ(y) + EQ(x - y)
    // differs from EQ(x) by about -70 dB with no monitor code at all. So the correction is checked
    // exactly without the EQs (5a) and against that round-off floor with them (5b).
    int runs = 0; double floorDb = 0, excess = 0;
    const double bare = chainResidual(false, &runs);
    gate(5, "a: without EQs, chain + correction == rep + reverb wet", bare <= -120.0, "%d runs, worst residual %.1f dB", runs, bare);
    const double eqd = chainResidual(true, &runs, &floorDb, &excess);
    gate(5, "b: with EQs, no worse than the EQ's superposition floor + 3 dB", excess <= 3.0,
         "%d runs, worst residual %.1f dB, worst floor %.1f dB, worst residual - floor %+.2f dB", runs, eqd, floorDb, excess);
}

// k, read back through the output: with d = 1, master 0 and full = 1 the correction is -(1 - k).
// Returns k at the end of `ms`; lo/hi (if given) widen to the k range seen.
static float runK(EchoMonitor& m, int ch, int bl, int ms, float* lo = nullptr, float* hi = nullptr) {
    std::vector<float> one(bl * ch, 1.f), out(bl * ch);
    float k = 1.f;
    for (int t = 0; t < ms * SR / 1000; t += bl) {
        m.capture(one.data(), bl, 1.f);
        m.correction(one.data(), out.data(), bl, 0.f);
        for (float x : out) { k = 1.f + x; if (lo) *lo = std::min(*lo, k); if (hi) *hi = std::max(*hi, k); }
    }
    return k;
}

static void neverSilent() {
    struct P { const char* name; float d, fb, rev; } presets[] = {  // home_screen.dart _kPresets
        {"karaoke", 120, .35f, .25f}, {"hall", 220, .25f, .6f}, {"cave", 380, .55f, .45f},
        {"vintage", 300, .45f, .25f}, {"tunnel", 420, .5f, .7f}, {"space", 500, .3f, .85f}};
    bool dryOk = true, presetsOk = true, holdOk = true, edgeOk = true;
    float worstPreset = 0.f, mid = -1.f, mid44 = 1.f;
    for (int ch : {1, 2}) for (int bl : kBlocks) {
        {   // 원음: 0/0/0
            EchoMonitor m; m.prepare(SR, ch, MAXB);
            Cfg c; c.delay = 0; c.fb = 0; c.reverb = 0; c.L = 150; apply(m, c);
            float lo = 1.f;
            runK(m, ch, bl, 500, &lo);
            dryOk = dryOk && lo == 1.f && !m.active();
        }
        for (const P& p : presets) {
            EchoMonitor m; m.prepare(SR, ch, MAXB);
            Cfg c; c.delay = p.d; c.fb = p.fb; c.reverb = p.rev; c.L = 150; apply(m, c);
            const float k = runK(m, ch, bl, 200);
            worstPreset = std::max(worstPreset, k);
            presetsOk = presetsOk && k == 0.f && m.active();
            m.setAutotuneHold(true);
            holdOk = holdOk && runK(m, ch, bl, 50) == 1.f && m.active();   // still active within 200 ms
            runK(m, ch, bl, 300);
            holdOk = holdOk && !m.active();
            m.setAutotuneHold(false);
            holdOk = holdOk && runK(m, ch, bl, 200) == 0.f;
        }
        {   // the thresholds, and an echo too short to be one does not count as wet
            EchoMonitor m; m.prepare(SR, ch, MAXB);
            Cfg c; c.delay = 220; c.fb = 0; c.reverb = 0.10f; apply(m, c);
            edgeOk = edgeOk && runK(m, ch, bl, 200) == 1.f;
            m.setReverbMix(0.15f); mid = runK(m, ch, bl, 200);
            edgeOk = edgeOk && std::fabs(mid - 0.5f) < 1e-3f;
            m.setReverbMix(0.20f);
            mid44 = runK(m, ch, bl, 200);
            edgeOk = edgeOk && mid44 == 0.f;
            m.setReverbMix(0.f); m.setFeedback(0.35f); m.setDelayMs(10.f);
            edgeOk = edgeOk && runK(m, ch, bl, 200) == 1.f;
        }
    }
    gate(6, "never silent", dryOk && presetsOk && holdOk && edgeOk,
         "0/0/0 keeps k=1 %d; 6 presets k max %.3f; hold returns to 1 %d; wet .10/.15/.20 -> k 1/%.3f/%.3f",
         (int)dryOk, worstPreset, (int)holdOk, mid, mid44);
}

// Largest second difference of the correction from frame `from` on, with the settings switching
// between `a` and `b` at irregular times (b == a: steady state). The input is a 220 Hz sine, and
// `full` is that dry sine: every step measured here comes from the monitor, not from the main echo
// (which jumps on a delay or feedback change today).
static double maxD2(const Cfg& a, const Cfg& b, int ch, int bl, int from, int frames) {
    static const int kGapMs[] = {503, 337, 10, 701, 5, 251, 997, 43, 15, 619};
    EchoMonitor m; m.prepare(SR, ch, MAXB); apply(m, a);
    std::vector<float> in(bl * ch), out(bl * ch), p1(ch, 0.f), p2(ch, 0.f);
    double worst = 0; int gap = 0, next = from; bool isB = false;
    for (int t = 0; t < frames; t += bl) {
        if (t >= next) {
            if (t > from) isB = !isB; else isB = true;
            apply(m, isB ? b : a);
            next = t + kGapMs[gap++ % 10] * SR / 1000;
        }
        for (int f = 0; f < bl; ++f) {
            const float s = 0.2f * (float)sin(2 * M_PI * 220.0 * (t + f) / SR);
            for (int c = 0; c < ch; ++c) in[f * ch + c] = s;
        }
        m.capture(in.data(), bl, 1.f);
        m.correction(in.data(), out.data(), bl, 1.f);
        for (int f = 0; f < bl; ++f) for (int c = 0; c < ch; ++c) {
            const float x = out[f * ch + c];
            if (t + f >= from) worst = std::max(worst, (double)std::fabs(x - 2 * p1[c] + p2[c]));
            p2[c] = p1[c]; p1[c] = x;
        }
    }
    return worst;
}

static double clickRatio(const Cfg& a, const Cfg& b) {
    double worst = 0;
    for (int ch : {1, 2}) for (int bl : kBlocks) {
        const double ref = std::max(maxD2(a, a, ch, bl, 10 * SR, 12 * SR), maxD2(b, b, ch, bl, 10 * SR, 12 * SR));
        worst = std::max(worst, maxD2(a, b, ch, bl, 6 * SR, 14 * SR) / (ref + 1e-30));
    }
    return worst;
}

static void noClicks() {
    Cfg base; base.L = 150;
    double worst = 0;
    auto report = [&](const char* name, double r) { printf("  %-34s ratio %.2f\n", name, r); fflush(stdout); worst = std::max(worst, r); };
    { Cfg b = base; b.on = false; report("toggle", clickRatio(base, b)); }
    { Cfg b = base; b.hold = true; report("autotune hold", clickRatio(base, b)); }
    // The second value of each pair is also shifted by quarter periods of the sine (1.14 ms), so the
    // jump is not only between positions that happen to be in phase.
    const double q = 1000.0 / 220.0 / 4.0;
    {
        Cfg a = base, b = base; a.delay = 120; b.delay = 480;
        report("D 120<->480", clickRatio(a, b));
        double r = 0;
        for (int i = 1; i < 4; ++i) { b.delay = (float)(480 - i * q); r = std::max(r, clickRatio(a, b)); }
        report("D 120<->480, other phases", r);
    }
    {
        Cfg a = base, b = base; a.delay = b.delay = 380; a.L = 150; b.L = 300;
        report("L 150<->300", clickRatio(a, b));
        double r = 0;
        for (int i = 1; i < 4; ++i) { b.L = 300 + i * q; r = std::max(r, clickRatio(a, b)); }
        report("L 150<->300, other phases", r);
    }
    { Cfg a = base, b = base; a.fb = 0.f; b.fb = 0.8f; report("feedback 0<->0.8", clickRatio(a, b)); }
    { Cfg a = base, b = base; a.fb = b.fb = 0.f; a.reverb = 0.05f; b.reverb = 0.25f; report("wet 0.05<->0.25 (no echo)", clickRatio(a, b)); }
    { Cfg a = base, b = base; a.fb = b.fb = 0.f; a.reverb = 0.12f; b.reverb = 0.18f; report("wet 0.12<->0.18 (no echo)", clickRatio(a, b)); }
    { Cfg a = base, b = base; a.fb = 0.05f; a.reverb = 0.f; b.fb = 0.35f; b.reverb = 0.f; report("wet 0.05<->0.35 (echo only)", clickRatio(a, b)); }
    { Cfg b = base; b.dry = 0.7f; report("dry gain 1<->0.7", clickRatio(base, b)); }
    gate(7, "no clicks: max second difference <= 3x steady state", worst <= 3.0, "worst ratio %.2f", worst);
}

static void silence() {
    long sub = 0, nonzero = 0; int runs = 0;
    for (int ch : {1, 2}) for (int bl : kBlocks) for (float tone : {0.f, 0.7f, 1.f}) for (float fb : {0.35f, 0.8f}) {
        EchoMonitor m; m.prepare(SR, ch, MAXB);
        Cfg c; c.delay = 120; c.fb = fb; c.tone = tone; c.L = 150; apply(m, c);
        std::vector<float> in(bl * ch, 0.f), out(bl * ch);
        for (int i = 0; i < ch; ++i) in[i] = 1.f;
        for (int t = 0; t < 80 * SR; t += bl) {
            m.capture(in.data(), bl, 1.f);
            m.correction(in.data(), out.data(), bl, 1.f);
            if (t == 0) std::fill(in.begin(), in.end(), 0.f);
        }
        for (int i = 0; i < bl * ch; ++i) for (float x : {m.repeats()[i], out[i]}) {
            if (std::fpclassify(x) == FP_SUBNORMAL) ++sub;
            if (x != 0.f) ++nonzero;
        }
        ++runs;
    }
    gate(8, "silence 80 s after an impulse: exact 0, no subnormals", sub == 0 && nonzero == 0,
         "%d runs, %ld subnormal, %ld nonzero in last block", runs, sub, nonzero);
}

// ---- gates 9-13: closed loop on a Bluetooth speaker ----------------------------------------
static const int BLOCK = 192;
static const double HOWL_DB = -30.0;
static const double kHowlEnergy = 2.0 * SR * pow(10.0, HOWL_DB / 10);  // of the last 2 s of a run
static const bool full = [] { const char* s = getenv("SIM_FULL"); return s && *s; }();
static const float kCapFeedback = 0.35f;  // kSpeakerMaxFeedback: the cap the mode forces on Bluetooth
static const float kMsgLo = -30.f, kMsgHi = 30.f, kStepDb = (kMsgHi - kMsgLo) / 256.f;  // 8 bisections
static const float kBoostDb = 12.f + 6.0206f;  // compressor makeup + gain 2

struct Setting { const char* name; float delay, fb, tone, reverb; };
static const Setting kSet[] = {  // home_screen.dart _kPresets without 원음, then the UI's maximum feedback
    {"karaoke", 120, .35f, 0.f, .25f}, {"hall", 220, .25f, 0.f, .6f}, {"cave", 380, .55f, 0.f, .45f},
    {"vintage", 300, .45f, .7f, .25f}, {"tunnel", 420, .5f, .9f, .7f}, {"space", 500, .3f, .35f, .85f},
    {"fb.8 rev0", 220, .8f, 0.f, 0.f}, {"fb.8 rev1", 220, .8f, 0.f, 1.f}};
static const double kLoopMs[] = {150, 200, 300};
static const std::vector<std::vector<float>> kRooms = {{2500}, {2200, 3100}, {700}};
static const char* const kRoomName[] = {"2500", "2200+3100", "700"};
static const int NSET = 8, NL = 3, NROOM = 3, NCELL = NSET * 2 * NL * 2 * 2 * NROOM;

struct Cell { int set, cap, l, shift, boost, room; };
static int cellIndex(const Cell& c) {
    return ((((c.set * 2 + c.cap) * NL + c.l) * 2 + c.shift) * 2 + c.boost) * NROOM + c.room;
}
static Cell cellAt(int i) {
    Cell c;
    c.room = i % NROOM; i /= NROOM; c.boost = i % 2; i /= 2; c.shift = i % 2; i /= 2;
    c.l = i % NL; i /= NL; c.cap = i % 2; c.set = i / 2;
    return c;
}
static Cfg cellCfg(const Cell& c) {
    const Setting& p = kSet[c.set];
    Cfg k; k.delay = p.delay; k.fb = c.cap ? std::min(p.fb, kCapFeedback) : p.fb;
    k.tone = p.tone; k.reverb = p.reverb; k.L = kLoopMs[c.l];
    return k;
}
// A capped cell whose feedback is under the cap anyway is the same run as the uncapped one.
static int canonical(int i) {
    Cell c = cellAt(i);
    if (c.cap && kSet[c.set].fb <= kCapFeedback) c.cap = 0;
    return cellIndex(c);
}
// Cap on (the mode forces it) and L 200.
static std::vector<int> capL200Cells() {
    std::vector<int> v;
    for (int i = 0; i < NCELL; ++i) { const Cell c = cellAt(i); if (c.cap && c.l == 1) v.push_back(i); }
    return v;
}
// The 8 of the short run: also room 2200+3100 and gain 1, one per setting, shifter on for every other one.
static std::vector<int> shortCells() {
    std::vector<int> v;
    for (int i : capL200Cells()) { const Cell c = cellAt(i); if (c.room == 1 && !c.boost && c.shift == c.set % 2) v.push_back(i); }
    return v;
}

// AudioEngine::runDsp on Bluetooth; with `monitor` the order is the one of plan step 7.
struct Chain {
    HighPassFilter hpf; NoiseGate ng; Compressor comp; EchoEffect echo;
    FeedbackSuppressor sup, monSup; FrequencyShifter fs, monFs; EQ5Band eq, eqMon; ReverbEffect rev;
    EchoMonitor mon;
    bool monitor, boost;
    bool filtersAlways = true;  // false only in the control of gate 12a
    std::vector<float> corr = std::vector<float>(BLOCK, 0.f);
    Chain(const Cfg& k, bool shift, bool boost_, bool monitor_) : monitor(monitor_), boost(boost_) {
        hpf.prepare(SR); ng.prepare(SR); comp.prepare(SR); echo.prepare(SR, 1); rev.prepare(SR);
        sup.prepare(SR, 1); monSup.prepare(SR, 1); fs.prepare(SR); monFs.prepare(SR);
        eq.prepare(SR); eqMon.prepare(SR); mon.prepare(SR, 1, BLOCK);
        echo.setDelayMs(k.delay); echo.setFeedback(k.fb); echo.setTone(k.tone); rev.setWet(k.reverb);
        ng.setThresholdDb(-40.f); fs.enabled.store(shift); monFs.enabled.store(shift);
        apply(mon, k);
    }
    void run(float* b, int n) {
        hpf.process(b, n, 1); ng.process(b, n, 1);
        if (boost) comp.process(b, n, 1, true);
        const float g = boost ? 2.f : 1.f;
        if (monitor) mon.capture(b, n, g);
        echo.process(b, n, g);
        sup.process(b, n, 1); fs.process(b, n, 1);
        const bool act = monitor && mon.active();
        std::fill(corr.begin(), corr.end(), 0.f);
        // Every block, active or not: run only while active, their frozen filter state clicks on the
        // next activation (gate 12a's control).
        if (monitor && (filtersAlways || act)) { monSup.process(mon.repeats(), n, 1); monFs.process(mon.repeats(), n, 1); }
        if (act) mon.correction(b, corr.data(), n, 1.f);
        eq.process(b, n, 1); rev.process(b, n, 1);
        if (act) {
            eqMon.process(corr.data(), n, 1);
            for (int i = 0; i < n; ++i) b[i] += corr[i];
        }
        comp.limit(b, n);
    }
};

// Sung vowel, acoustic loop: copies of speaker_sim.cpp. A room without resonators is a flat path.
struct Voice {
    double ph = 0, t = 0; float amp; double vib;
    Voice(float a, double vib_) : amp(a), vib(vib_) {}
    float next() {
        t += 1.0 / SR;
        static const double notes[] = {220, 247, 262, 294, 330, 294, 262, 247};
        double base = notes[(int)(t / 0.5) % 8];
        double f = base * (1 + vib * sin(2 * M_PI * 5.5 * t));
        ph += 2 * M_PI * f / SR;
        double s = 0; for (int h = 1; h <= 8; ++h) s += sin(h * ph) / h;
        double env = 0.5 - 0.5 * cos(2 * M_PI * fmod(t, 0.5) / 0.5);
        return (float)(amp * s / 1.5 * env);
    }
};
struct Res { double b0, a1, a2, y1 = 0, y2 = 0;
    explicit Res(float fr) { double r = 0.97, th = 2 * M_PI * fr / SR; a1 = -2*r*cos(th); a2 = r*r;
        b0 = (1 - r) * sqrt(1 - 2*r*cos(2*th) + r*r); double peak = b0 / ((1-r)*sqrt(1-2*r*cos(2*th)+r*r)); b0 /= peak; }
    double push(double x) { double y = b0*x - a1*y1 - a2*y2; y2 = y1; y1 = y; return y; } };
struct Room {
    std::vector<float> dl; int w = 0, d; float g; std::vector<Res> res;
    Room(float loopDb, const std::vector<float>& frs, double delayMs) {
        d = (int)(delayMs * SR / 1000); dl.assign(d + 1, 0); g = powf(10, loopDb / 20);
        for (float f : frs) res.emplace_back(f);
    }
    float push(float out) { double y = res.empty() ? out : 0; for (auto& r : res) y += r.push(out);
        dl[w] = (float)(g * y); w = (w + 1) % (d + 1); return dl[w]; }
};
static const double kBlockMs = BLOCK * 1000.0 / SR;

// A different melody per song: the voice starts elsewhere in the tune and in the vibrato.
static Voice singer(int song) { Voice v(0.1f, 0.02); v.t = 0.5 * song; v.ph = 0.7 * song; return v; }

enum Mode { TODAY, ECHO, NMODE };

// One 10 s run at loop level L (dB, boost makeup and gain normalised out): sing 2 s then stop.
// badOut (if given) counts non-finite or > 0.98 output samples and the run is never cut short.
static bool howls(const Cell& cell, Mode mode, float L, int song, long* badOut = nullptr) {
    const Cfg k = cellCfg(cell);
    Chain c(k, cell.shift != 0, cell.boost != 0, mode != TODAY);
    Room room(L - (cell.boost ? kBoostDb : 0.f), kRooms[cell.room], k.L - kBlockMs);
    Voice voice = singer(song);
    std::vector<float> b(BLOCK), prevOut(BLOCK, 0.f);
    double tail = 0;
    for (int n = 0; n < 10 * SR / BLOCK; ++n) {
        const int frame = n * BLOCK;
        for (int i = 0; i < BLOCK; ++i)
            b[i] = (frame < 2 * SR ? voice.next() : 0.f) + room.push(prevOut[i]);
        c.run(b.data(), BLOCK);
        prevOut = b;
        if (badOut) for (float x : b) if (!std::isfinite(x) || std::fabs(x) > 0.98f) ++*badOut;
        if (frame >= 8 * SR) for (float x : b) tail += (double)x * x;
        if (!badOut && tail > kHowlEnergy) return true;  // the tail energy only grows
    }
    return tail > kHowlEnergy;
}
static float maxStable(const Cell& c, Mode mode, int song) {
    float lo = kMsgLo, hi = kMsgHi;
    if (!howls(c, mode, hi, song)) return hi;
    for (int it = 0; it < 8; ++it) { const float mid = 0.5f * (lo + hi); if (howls(c, mode, mid, song)) hi = mid; else lo = mid; }
    return lo;
}

// Runs job(i, out + i * width) for i < n in up to 4 processes; results come back in shared memory.
template <class Job>
static std::vector<double> parallel(int n, int width, Job job) {
    static_assert(ATOMIC_INT_LOCK_FREE == 2, "the job counter is shared between processes");
    const size_t bytes = sizeof(double) * ((size_t)n * width + 1);
    void* mem = mmap(nullptr, bytes, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    if (mem == MAP_FAILED) { perror("mmap"); exit(2); }
    std::atomic<int>* next = new (mem) std::atomic<int>(0);
    double* out = static_cast<double*>(mem) + 1;
    const int procs = (int)std::max(1L, std::min(4L, sysconf(_SC_NPROCESSORS_ONLN)));
    fflush(stdout);
    for (int p = 0; p < procs; ++p) {
        const pid_t pid = fork();
        if (pid < 0) { perror("fork"); exit(2); }
        if (pid == 0) {
#ifdef __SSE__
            _mm_setcsr(_mm_getcsr() | 0x8040);  // flush subnormals in the decayed tails (speed only; gate 8 runs without)
#endif
            for (int i; (i = next->fetch_add(1)) < n;) job(i, out + (size_t)i * width);
            _exit(0);
        }
    }
    for (int p = 0; p < procs; ++p) {
        int status = 0;
        if (wait(&status) < 0 || !WIFEXITED(status) || WEXITSTATUS(status) != 0) { puts("a worker process failed"); exit(2); }
    }
    std::vector<double> v(out, out + (size_t)n * width);
    munmap(mem, bytes);
    return v;
}

static double median(std::vector<double> v) {
    std::sort(v.begin(), v.end());
    const size_t n = v.size();
    return n % 2 ? v[n / 2] : 0.5 * (v[n / 2 - 1] + v[n / 2]);
}

// Per cell index, the maximum stable loop level (mean over the melodies) of today and echo only.
// Only the cells gate 9 ran are filled.
struct Limits {
    std::vector<double> today = std::vector<double>(NCELL), echo = std::vector<double>(NCELL);
    float level(int i) const { return (float)std::min(today[i], echo[i]); }  // what gates 12 start from
};

static void printTable(const Limits& lim) {
    printf("# rooms %s / %s / %s; echo - today per room\n", kRoomName[0], kRoomName[1], kRoomName[2]);
    puts("setting   cap   L shift gain |            today            |          echo only          |       echo - today");
    for (int i = 0; i < NCELL; i += NROOM) {
        const Cell c = cellAt(i);
        printf("%-9s %-3s %3.0f %5s %4d |", kSet[c.set].name, c.cap ? "on" : "off", kLoopMs[c.l], c.shift ? "on" : "off", c.boost + 1);
        for (int r = 0; r < NROOM; ++r) printf(" %+8.2f", lim.today[i + r]);
        printf("  |");
        for (int r = 0; r < NROOM; ++r) printf(" %+8.2f", lim.echo[i + r]);
        printf("  |");
        for (int r = 0; r < NROOM; ++r) printf(" %+8.2f", lim.echo[i + r] - lim.today[i + r]);
        puts("");
    }
}

static Limits stableGains() {
    std::vector<int> cells;
    if (!full) cells = shortCells();
    else for (int i = 0; i < NCELL; ++i) if (canonical(i) == i) cells.push_back(i);
    const int songs = full ? 8 : 4;
    const std::vector<double> r = parallel((int)cells.size() * songs * NMODE, 1, [&](int j, double* out) {
        *out = maxStable(cellAt(cells[j / (songs * NMODE)]), (Mode)(j % NMODE), j / NMODE % songs);
    });
    Limits lim;
    std::vector<double> diff, halves;  // halves: today, first half of the melodies - second half
    int atBound = 0;
    for (size_t u = 0; u < cells.size(); ++u) {
        double t = 0, e = 0, half = 0;
        for (int s = 0; s < songs; ++s) {
            const double a = r[(u * songs + s) * NMODE + TODAY], b = r[(u * songs + s) * NMODE + ECHO];
            t += a / songs; e += b / songs;
            half += (s < songs / 2 ? a : -a) / (songs / 2);
            atBound += (a <= kMsgLo || a >= kMsgHi) + (b <= kMsgLo || b >= kMsgHi);
        }
        lim.today[cells[u]] = t; lim.echo[cells[u]] = e;
        diff.push_back(e - t); halves.push_back(half);
    }
    printf("\n# gate 9: maximum stable loop level (dB, boost makeup and gain normalised out), mean of %d melodies, step %.3f dB\n",
           songs, kStepDb);
    auto below = [](const std::vector<double>& v) { return (int)std::count_if(v.begin(), v.end(), [](double x) { return x < -1.0; }); };
    auto lowest = [](const std::vector<double>& v) { return *std::min_element(v.begin(), v.end()); };
    if (full) {
        for (int i = 0; i < NCELL; ++i) { lim.today[i] = lim.today[canonical(i)]; lim.echo[i] = lim.echo[canonical(i)]; }
        printTable(lim);
        std::vector<double> capped;  // what the owner gets: mode on (cap forced) against today without cap
        for (int i = 0; i < NCELL; ++i) {
            Cell c = cellAt(i);
            if (c.cap) continue;
            c.cap = 1;
            capped.push_back(lim.echo[cellIndex(c)] - lim.today[i]);
        }
        printf("  info: today, melodies 0-3 - melodies 4-7: worst %+.2f dB, %d of %zu cells below -1.0 dB\n",
               lowest(halves), below(halves), halves.size());
        printf("  info: mode on with cap - today without cap: worst %+.2f dB, median %+.2f dB (%zu cells)\n",
               lowest(capped), median(capped), capped.size());
    } else {
        for (int i : cells) printf("  %-9s shift %-3s today %+7.2f  echo only %+7.2f  diff %+.2f\n", kSet[cellAt(i).set].name,
                                   cellAt(i).shift ? "on" : "off", lim.today[i], lim.echo[i], lim.echo[i] - lim.today[i]);
    }
    const double med = median(diff);
    gate(9, "echo only >= today - 1.0 dB in every cell, median difference >= 0", below(diff) == 0 && med >= 0.0,
         "%zu cells x %d melodies, %d below -1.0 dB, worst %+.2f dB, median %+.2f dB, %d single limits at the search bound",
         cells.size(), songs, below(diff), lowest(diff), med, atBound);
    return lim;
}

static void overdriven() {
    std::vector<int> cells;
    for (int i = 0; i < NCELL; ++i) { const Cell c = cellAt(i); if (c.set == NSET - 1 && !c.cap) cells.push_back(i); }
    const std::vector<double> r = parallel((int)cells.size(), 2, [&](int j, double* out) {
        long bad = 0;
        out[1] = howls(cellAt(cells[j]), ECHO, 6.f, 0, &bad) ? 1 : 0;
        out[0] = (double)bad;
    });
    double bad = 0; int howling = 0;
    for (size_t j = 0; j < cells.size(); ++j) { bad += r[2 * j]; howling += (int)r[2 * j + 1]; }
    gate(10, "loop level +6 dB: output finite and <= 0.98", bad == 0,
         "%zu cells, %d of them howling, %.0f bad samples", cells.size(), howling, bad);
}

// Times (ms after the impulse) of what the listener hears: one peak per cluster, clusters 20 ms apart.
static std::vector<double> heardAt(double reportedL, double trueL) {
    Cfg k; k.delay = 300; k.fb = 0.35f; k.reverb = 0.f; k.L = reportedL;
    Chain c(k, false, false, true);
    Room room(-12.f, {}, trueL - kBlockMs);
    const int t0 = SR, end = t0 + 2 * SR;
    std::vector<float> b(BLOCK), prevOut(BLOCK, 0.f), heard;
    for (int t = 0; t < end; t += BLOCK) {
        for (int i = 0; i < BLOCK; ++i) {
            const float back = room.push(prevOut[i]);
            heard.push_back(back);
            b[i] = (t + i == t0 ? 0.9f : 0.f) + back;
        }
        c.run(b.data(), BLOCK);
        prevOut = b;
    }
    float top = 0;
    for (float x : heard) top = std::max(top, std::fabs(x));
    std::vector<double> at;
    int last = -SR, peakAt = 0; float peak = 0;
    for (int t = 0; t < (int)heard.size(); ++t) {
        const float a = std::fabs(heard[t]);
        if (a <= 1e-3f * top) continue;
        if (t - last > SR / 50) { if (peak > 0) at.push_back((peakAt - t0) * 1000.0 / SR); peak = 0; }
        if (a > peak) { peak = a; peakAt = t; }
        last = t;
    }
    if (peak > 0) at.push_back((peakAt - t0) * 1000.0 / SR);
    return at;
}

static void heardTimes() {
    const double D = 300, L = 200, tol = 2.0;
    const std::vector<double> exact = heardAt(L, L), longer = heardAt(L, L + 60), none = heardAt(0, L);
    auto show = [](const char* name, const std::vector<double>& v) {
        printf("  %-28s heard at", name); for (double t : v) printf(" %.1f", t); puts(" ms");
    };
    puts("");
    show("exact L 200", exact); show("true L 260, reported 200", longer); show("A = 0 (L unknown), true 200", none);
    bool onlyMultiples = exact.size() >= 3;
    for (size_t i = 0; i < exact.size(); ++i) onlyMultiples = onlyMultiples && std::fabs(exact[i] - D * (double)(i + 1)) <= tol;
    const bool late = !longer.empty() && std::fabs(longer[0] - (D + 60)) <= tol;
    const bool unadvanced = !none.empty() && std::fabs(none[0] - (D + L)) <= tol;
    gate(11, "arrivals: k*D with exact L, D + 60 when L is 60 ms short, D + L with A = 0", onlyMultiples && late && unadvanced,
         "exact only k*D %d, D+60 %d, D+L %d", (int)onlyMultiples, (int)late, (int)unadvanced);
}

// ---- gates 12a and 13: chains fed one recorded mic signal -----------------------------------
// The mic signal of a closed loop, 14 s of which the first 10 are sung: a melody with the mode on,
// or a 220 Hz sine (faded out over 50 ms) with it off.
static std::vector<float> micOf(const Cell& cell, bool sine, float L) {
    const Cfg k = cellCfg(cell);
    Chain c(k, cell.shift != 0, cell.boost != 0, true);
    c.mon.setEnabled(!sine);
    Room room(L - (cell.boost ? kBoostDb : 0.f), kRooms[cell.room], k.L - kBlockMs);
    Voice voice = singer(0);
    std::vector<float> b(BLOCK), prevOut(BLOCK, 0.f), mic;
    for (int t = 0; t < 14 * SR; t += BLOCK) {
        for (int i = 0; i < BLOCK; ++i) {
            const int f = t + i;
            float v = 0.f;
            if (f < 10 * SR) {
                const float fade = std::min(1.f, (10 * SR - f) / (0.05f * SR));
                v = sine ? 0.1f * fade * (float)sin(2 * M_PI * 220.0 * f / SR) : voice.next();
            }
            b[i] = v + room.push(prevOut[i]);
        }
        mic.insert(mic.end(), b.begin(), b.end());
        c.run(b.data(), BLOCK);
        prevOut = b;
    }
    return mic;
}

// ACTIVE_ONLY: toggled, with the monitor's filters run only while active. HELD: on, autotune held at 3 s.
enum Replay { OFF, ON, TOGGLED, ACTIVE_ONLY, HELD };
static const int kFirstToggle = (int)(1.37 * SR), kToggleGap = (int)(1.03 * SR);
struct Trace { std::vector<float> corr, out; };
static Trace replay(const Cell& cell, const std::vector<float>& mic, Replay mode) {
    static const float kEq[5] = {6.f, -4.f, 5.f, -6.f, 8.f};
    Chain c(cellCfg(cell), cell.shift != 0, cell.boost != 0, true);
    c.mon.setEnabled(mode == ON || mode == HELD);
    c.filtersAlways = mode != ACTIVE_ONLY;
    for (int i = 0; i < 5; ++i) { c.eq.setBandGain(i, kEq[i]); c.eqMon.setBandGain(i, kEq[i]); }
    Trace tr;
    std::vector<float> b(BLOCK);
    bool on = false;
    int next = kFirstToggle;
    for (int t = 0; t + BLOCK <= (int)mic.size(); t += BLOCK) {
        if ((mode == TOGGLED || mode == ACTIVE_ONLY) && t >= next) { on = !on; c.mon.setEnabled(on); next += kToggleGap; }
        if (mode == HELD && t >= 3 * SR) c.mon.setAutotuneHold(true);
        std::copy(mic.begin() + t, mic.begin() + t + BLOCK, b.begin());
        c.run(b.data(), BLOCK);
        tr.corr.insert(tr.corr.end(), c.corr.begin(), c.corr.end());
        tr.out.insert(tr.out.end(), b.begin(), b.end());
    }
    return tr;
}

static double d2In(const std::vector<float>& v, int from, int to) {
    double w = 0;
    for (int i = std::max(from, 2); i < to && i < (int)v.size(); ++i) w = std::max(w, (double)std::fabs(v[i] - 2 * v[i - 1] + v[i - 2]));
    return w;
}
static double peakIn(const std::vector<float>& v, int from, int to) {
    double w = 0;
    for (int i = std::max(from, 0); i < to && i < (int)v.size(); ++i) w = std::max(w, (double)std::fabs(v[i]));
    return w;
}
// Worst ratio of largest second differences, 50 ms before to 250 ms after each toggle: the correction
// against the always-on chain, the output against the larger of on and off. Silent windows are skipped.
static double toggleRatio(const Trace& off, const Trace& on, const Trace& tg, int* windows) {
    double worst = 0;
    *windows = 0;
    for (int q = kFirstToggle; q < (int)tg.out.size(); q += kToggleGap) {
        const int from = q - SR / 20, to = q + SR / 4;
        if (std::max(peakIn(off.out, from, to), peakIn(on.out, from, to)) < 0.001) continue;
        ++*windows;
        worst = std::max({worst, d2In(tg.corr, from, to) / (d2In(on.corr, from, to) + 1e-9),
                          d2In(tg.out, from, to) / std::max(d2In(off.out, from, to), d2In(on.out, from, to))});
    }
    return worst;
}

static void sameMic(const Limits& lim) {
    const std::vector<int> cells = full ? capL200Cells() : shortCells();
    enum { TOGGLE, CONTROL, WINDOWS, SAME_FROM, DIFF_BEFORE, NOUT };
    const std::vector<double> r = parallel((int)cells.size() * 2, NOUT, [&](int j, double* out) {
        const Cell cell = cellAt(cells[j / 2]);
        const std::vector<float> mic = micOf(cell, j % 2 != 0, lim.level(cells[j / 2]) - 3.f);
        const Trace off = replay(cell, mic, OFF), on = replay(cell, mic, ON), held = replay(cell, mic, HELD);
        int windows = 0, controlWindows = 0;
        out[TOGGLE] = toggleRatio(off, on, replay(cell, mic, TOGGLED), &windows);
        out[CONTROL] = toggleRatio(off, on, replay(cell, mic, ACTIVE_ONLY), &controlWindows);
        out[WINDOWS] = windows;
        int last = -1;
        double before = 0;
        for (int i = 0; i < (int)off.out.size(); ++i) {
            if (memcmp(&off.out[i], &held.out[i], sizeof(float)) != 0) last = i;
            if (i < 3 * SR) before = std::max(before, (double)std::fabs(off.out[i] - held.out[i]));
        }
        out[SAME_FROM] = (last + 1 - 3 * SR) * 1000.0 / SR;  // ms after the hold
        out[DIFF_BEFORE] = before;
    });
    const int runs = (int)cells.size() * 2;
    double toggle[2] = {0, 0}, control[2] = {0, 0}, sameFrom = -1e9, windows = 0;
    int controlOver = 0, neverDiffered = 0;
    puts("");
    for (int j = 0; j < runs; ++j) {
        const double* o = &r[(size_t)j * NOUT];
        const int s = j % 2;
        toggle[s] = std::max(toggle[s], o[TOGGLE]); control[s] = std::max(control[s], o[CONTROL]);
        sameFrom = std::max(sameFrom, o[SAME_FROM]); windows += o[WINDOWS];
        if (o[CONTROL] > 3.0) ++controlOver;
        if (o[DIFF_BEFORE] <= 0) ++neverDiffered;
        if (o[TOGGLE] > 3.0 || o[SAME_FROM] > 250 || o[DIFF_BEFORE] <= 0) {
            const Cell c = cellAt(cells[j / 2]);
            printf("  failing: %s shift %d gain %d room %s %s: ratio %.2f, same from %.1f ms, diff before %.3g\n",
                   kSet[c.set].name, c.shift, c.boost + 1, kRoomName[c.room], s ? "220 Hz" : "melody",
                   o[TOGGLE], o[SAME_FROM], o[DIFF_BEFORE]);
        }
    }
    for (int s : {0, 1}) printf("  %-10s worst second-difference ratio around a toggle %.2f, filters only while active %.2f\n",
                                s ? "220 Hz" : "melody", toggle[s], control[s]);
    const double worst = std::max(toggle[0], toggle[1]), ctl = std::max(control[0], control[1]);
    gate(12, "a: no click on a toggle (same mic signal), and the control does click", worst <= 3.0 && ctl > 3.0 && windows > 0,
         "%d runs, %.0f windows, worst ratio %.2f; control worst %.2f, %d runs over 3x", runs, windows, worst, ctl, controlOver);
    gate(13, "full voice again: bit-identical to today on the same mic signal", neverDiffered == 0 && sameFrom <= 250,
         "%d runs, %d that never differed before the hold, identical from %.1f ms after it at the latest",
         runs, neverDiffered, sameFrom);
}

// ---- gate 12b: howls with the mode toggled in the closed loop -------------------------------
// 18 s: sing 10 s, then silence; howl = 16-18 s above HOWL_DB. mode 0: always off, 1: always on,
// 2: toggled every 2 s from 1.37 s on.
static bool howlsToggled(const Cell& cell, float L, int mode, int song) {
    const Cfg k = cellCfg(cell);
    Chain c(k, cell.shift != 0, cell.boost != 0, true);
    c.mon.setEnabled(mode != 0);
    Room room(L - (cell.boost ? kBoostDb : 0.f), kRooms[cell.room], k.L - kBlockMs);
    Voice voice = singer(song);
    std::vector<float> b(BLOCK), prevOut(BLOCK, 0.f);
    double tail = 0;
    bool on = mode != 0;
    int next = kFirstToggle;
    for (int t = 0; t < 18 * SR; t += BLOCK) {
        if (mode == 2 && t >= next) { on = !on; c.mon.setEnabled(on); next += 2 * SR; }
        for (int i = 0; i < BLOCK; ++i)
            b[i] = (t + i < 10 * SR ? voice.next() : 0.f) + room.push(prevOut[i]);
        c.run(b.data(), BLOCK);
        prevOut = b;
        if (t >= 16 * SR) for (float x : b) tail += (double)x * x;
    }
    return tail > kHowlEnergy;
}

static void toggledHowls(const Limits& lim) {
    const std::vector<int> cells = capL200Cells();
    const int songs = 8, runs = (int)cells.size() * songs;
    const std::vector<double> r = parallel(runs, 3, [&](int j, double* out) {
        const int i = cells[j / songs];
        for (int m = 0; m < 3; ++m) out[m] = howlsToggled(cellAt(i), lim.level(i) - 3.f, m, j % songs) ? 1 : 0;
    });
    int n[3] = {0, 0, 0};
    for (int j = 0; j < runs * 3; ++j) n[j % 3] += (int)r[j];
    puts("");
    gate(12, "b: toggled every 2 s, no more howls than in the steady modes", n[2] <= std::max(n[0], n[1]),
         "%d runs per mode, howls: off %d, on %d, toggled %d", runs, n[0], n[1], n[2]);
}

static void closedLoop() {
    const auto t0 = std::chrono::steady_clock::now();
    auto sec = [&] { return std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count(); };
    printf("\n# closed loop, %s run\n", full ? "full" : "short");
    const Limits lim = stableGains();
    printf("  (%.0f s)\n", sec());
    overdriven();
    heardTimes();
    printf("  (%.0f s)\n", sec());
    sameMic(lim);
    printf("  (%.0f s)\n", sec());
    if (full) toggledHowls(lim);
    printf("  (closed loop %.0f s)\n", sec());
}

int main() {
    disabled(); matchesEcho(); arrivals(); unusable(); fullChain(); neverSilent(); noClicks(); silence();
    closedLoop();
    puts(g_fail ? "SOME GATES FAILED" : "ALL PASS");
    return g_fail ? 1 : 0;
}
