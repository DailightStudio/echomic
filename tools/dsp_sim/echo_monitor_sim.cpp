// Open-loop checks of the Bluetooth "echo only" monitor (echo_monitor.h).
// Run: SRC=echo_monitor_sim.cpp sh tools/dsp_sim/run.sh   (CI builds it with the host clang++)
// Every gate runs mono and stereo, block sizes 192, 97 and 480.
//  1. Disabled: correction is all zero bits (also for a block over maxBlockFrames).
//  2. A = 0: repeats() equals EchoEffect output minus its dry input within 1e-6, tone 0 and 0.7.
//  3. Impulse: repeats leave at k*D - A to the sample.
//  4. Unusable L: A = 0. Large L: A = min(500, D). Moves under 10 ms are ignored.
//  5. Android chain (echo, EQ, reverb): chain + EQ(correction) == EQ(rep) + reverb wet.
//     5a without the EQs <= -120 dB; 5b with them at most 3 dB above the EQ's own superposition floor.
//  6. Never silent: 0/0/0 keeps k = 1, every other preset reaches k = 0, autotune hold returns to 1.
//  7. No clicks: largest second difference of the correction <= 3x its steady-state value.
//  8. Silence after an impulse, 80 s: last block exactly zero, no subnormals.
// Exit code != 0 if any gate fails.
#include <algorithm>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <limits>
#include <vector>
#include "echo_effect.h"
#include "echo_monitor.h"
#include "eq5band.h"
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

int main() {
    disabled(); matchesEcho(); arrivals(); unusable(); fullChain(); neverSilent(); noClicks(); silence();
    puts(g_fail ? "SOME GATES FAILED" : "ALL PASS");
    return g_fail ? 1 : 0;
}
