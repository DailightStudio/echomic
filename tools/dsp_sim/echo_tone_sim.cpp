// Echo tone (echo_effect.h setTone) check. Run: SRC=echo_tone_sim.cpp sh tools/dsp_sim/run.sh
// (run.sh builds to ./sim; to avoid clobbering a concurrent sim, build to another name with the same clang line.)
//  1. tone 0 is bit-exact with the pre-tone comb (reference copy below), mono + stereo.
//  2. |H| <= 1: impulse-response L1 norm and DC gain never exceed the plain comb's 1/(1-fb).
//  3. Each repeat is darker: high-band energy of the 3rd repeat drops with tone.
//  4. Dense rooms (copy of speaker_sim.cpp step-11 chain, karaoke 0.35/120 ms and cave 0.55/380 ms,
//     shift on, boost on): the howl boundary does not move down: msg(tone 1) >= msg(tone 0) - kTol
//     in every cell, and the median msg(tone 1) - msg(tone 0) >= 0. kTol = 0.5 dB is two bisection
//     steps (resolution 0.234 dB). A point test "stable at msg(0)" is not used: the closed loop with
//     the shifter is not monotonic in L, so a single L can flip either way. Tone 0.5 is compared with
//     the same rule but kTolMid = 1.0 dB (4 bisection steps): probing tone 0.4/0.5/0.6 showed 1-2 of 18
//     cells dipping 0.5-0.94 dB at a different cell for each tone (fb 0.35, seeds 1/3), i.e. loop
//     non-monotonicity noise, not a systematic shift; tone 1 keeps the strict 0.5 dB.
//  5. Silence decay: impulse then 80 s of zeros, tone 0.5 and 1, fb 0.35 and 0.95: the last block is
//     exactly 0 and has no subnormals (the one-pole state used to stall at a subnormal and circulate).
//  6. setTone/setDelayMs survive a later prepare() (restart race): tone and delay set before prepare()
//     are honoured, and the delay follows the new sample rate.
// Exit code != 0 if any gate fails.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstdarg>
#include <cstring>
#include <vector>
#include "compressor.h"
#include "echo_effect.h"
#include "eq5band.h"
#include "feedback_suppressor.h"
#include "frequency_shifter.h"
#include "high_pass_filter.h"
#include "noise_gate.h"
#include "reverb.h"

static const int SR = 48000, BLOCK = 192;
static const float kSpeakerMaxGain = 2.0f, kSpeakerMasterCap = 0.7f;
static const double HOWL_DB = -30.0;
static const float kTol = 0.5f, kTolMid = 1.0f;
static int g_fail = 0;
static void gate(int n, const char* name, bool ok, const char* fmt = "", ...) {
    printf("gate %d %s: %s", n, name, ok ? "PASS" : "FAIL");
    if (fmt[0]) { va_list a; va_start(a, fmt); printf(" ("); vprintf(fmt, a); printf(")"); va_end(a); }
    puts(""); if (!ok) ++g_fail;
}

// Pre-tone EchoEffect::process, verbatim logic (delay >= 20 ms path), for the bit-exact check.
struct RefEcho {
    std::vector<float> buf; int ch, maxF, w = 0, dF; float fb;
    RefEcho(int ch_, float delayMs, float fb_) : ch(ch_), fb(fb_) {
        maxF = (int)((EchoEffect::kMaxDelayMs / 1000.f) * SR) + 1; buf.assign((size_t)maxF * ch, 0.f);
        dF = (int)((delayMs / 1000.f) * SR);
    }
    void process(float* s, int n, float gain) {
        for (int f = 0; f < n; ++f) {
            int r = w - dF; if (r < 0) r += maxF;
            for (int c = 0; c < ch; ++c) {
                size_t i = (size_t)f * ch + c;
                float wet = s[i] * gain + buf[(size_t)r * ch + c] * fb;
                buf[(size_t)w * ch + c] = wet; s[i] = wet;
            }
            if (++w >= maxF) w = 0;
        }
    }
};

static unsigned rng = 777;
static float noise() { rng = rng * 1664525u + 1013904223u; return ((rng >> 8) / 8388608.f - 1.f); }

static void bitExact() {
    int bad = 0, runs = 0;
    for (int ch : {1, 2}) for (float d : {120.f, 380.f}) for (float fb : {0.35f, 0.95f}) for (float gain : {1.f, 2.f}) {
        EchoEffect e; e.prepare(SR, ch); e.setDelayMs(d); e.setFeedback(fb); e.setTone(0.f);
        RefEcho r(ch, d, fb);
        for (int blk = 0; blk < 400; ++blk) {
            const int n = (blk % 3 == 0) ? 192 : (blk % 3 == 1 ? 97 : 480);
            std::vector<float> a(n * ch), b;
            for (auto& x : a) x = 0.3f * noise();
            b = a; e.process(a.data(), n, gain); r.process(b.data(), n, gain);
            if (memcmp(a.data(), b.data(), a.size() * sizeof(float)) != 0) { ++bad; break; }
        }
        ++runs;
    }
    gate(1, "tone 0 bit-exact with plain comb", bad == 0, "%d runs, %d mismatched", runs, bad);
}

// Impulse response of the echo at the given tone (mono, 6 s).
static std::vector<float> impulse(float tone, float delayMs, float fb) {
    EchoEffect e; e.prepare(SR, 1); e.setDelayMs(delayMs); e.setFeedback(fb); e.setTone(tone);
    std::vector<float> h(6 * SR, 0.f); h[0] = 1.f;
    for (size_t i = 0; i < h.size(); i += BLOCK) e.process(&h[i], (int)std::min<size_t>(BLOCK, h.size() - i), 1.f);
    return h;
}

static void bounds() {
    double worstL1 = 0, worstPeak = 0, worstDc = 0; bool fin = true;
    for (float tone : {0.25f, 0.5f, 1.f}) for (float fb : {0.35f, 0.55f, 0.8f, 0.95f}) for (float d : {30.f, 120.f, 380.f, 500.f}) {
        std::vector<float> h = impulse(tone, d, fb);
        double l1 = 0, pk = 0; for (float x : h) { l1 += fabs(x); pk = std::max(pk, (double)fabs(x)); fin = fin && std::isfinite(x); }
        const double bound = 1.0 / (1.0 - fb);
        worstL1 = std::max(worstL1, l1 / bound); worstPeak = std::max(worstPeak, pk);
        EchoEffect e; e.prepare(SR, 1); e.setDelayMs(d); e.setFeedback(fb); e.setTone(tone);
        std::vector<float> dc(40 * SR, 1.f);                                   // steady state, constant input
        for (size_t i = 0; i < dc.size(); i += BLOCK) e.process(&dc[i], (int)std::min<size_t>(BLOCK, dc.size() - i), 1.f);
        worstDc = std::max(worstDc, (double)dc.back() / bound);
    }
    gate(2, "|H|<=1: L1 <= 1/(1-fb), peak <= 1, DC gain == comb", fin && worstL1 <= 1.0 + 1e-4 && worstPeak <= 1.0 + 1e-6 && worstDc <= 1.0 + 1e-3,
         "worst L1/bound %.5f, peak %.5f, DC/bound %.5f", worstL1, worstPeak, worstDc);
}

static void silenceDecay() {
    int bad = 0, runs = 0; long sub = 0, nonzero = 0;
    for (float tone : {0.5f, 1.f}) for (float fb : {0.35f, 0.95f}) {
        EchoEffect e; e.prepare(SR, 1); e.setDelayMs(120.f); e.setFeedback(fb); e.setTone(tone);
        std::vector<float> b(BLOCK, 0.f); b[0] = 1.f;
        e.process(b.data(), BLOCK, 1.f);
        for (int k = 0; k < 80 * SR / BLOCK; ++k) {
            std::fill(b.begin(), b.end(), 0.f);
            e.process(b.data(), BLOCK, 1.f);
        }
        long s = 0, nz = 0;
        for (float x : b) { if (std::fpclassify(x) == FP_SUBNORMAL) ++s; if (x != 0.f) ++nz; }
        sub += s; nonzero += nz; if (s || nz) ++bad; ++runs;
    }
    gate(5, "silence decay: exact 0, no subnormals after 80 s", bad == 0, "%d runs, %d bad, %ld subnormal, %ld nonzero in last block", runs, bad, sub, nonzero);
}

static void survivesPrepare() {
    // tone set before a (re)prepare must not be overwritten; delay must follow the new rate.
    EchoEffect a; a.prepare(SR, 1); a.setDelayMs(120.f); a.setFeedback(0.6f); a.setTone(1.f); a.prepare(SR, 1);
    std::vector<float> ha(6 * SR, 0.f); ha[0] = 1.f;
    for (size_t i = 0; i < ha.size(); i += BLOCK) a.process(&ha[i], (int)std::min<size_t>(BLOCK, ha.size() - i), 1.f);
    std::vector<float> ref = impulse(1.f, 120.f, 0.6f);
    const bool toneKept = memcmp(ha.data(), ref.data(), ha.size() * sizeof(float)) == 0;
    EchoEffect b; b.prepare(SR, 1); b.setDelayMs(120.f); b.setFeedback(0.6f); b.prepare(44100, 1);
    std::vector<float> hb(44100, 0.f); hb[0] = 1.f; b.process(hb.data(), 44100, 1.f);
    const int want = (int)((120.f / 1000.f) * 44100);
    const bool delayOk = hb[want] > 0.5f && hb[SR / 1000 * 120] == 0.f;
    gate(6, "tone and delay survive prepare()", toneKept && delayOk, "tone kept %d, delay at %d samples %d", (int)toneKept, want, (int)delayOk);
}

static void darker() {
    // High band energy (first difference as a cheap >~ 4 kHz proxy) of the 3rd repeat, normalised by its total energy.
    auto hfRatio = [](float tone) {
        std::vector<float> h = impulse(tone, 100.f, 0.6f);
        const int d = 100 * SR / 1000; double hf = 0, tot = 0;
        for (int i = 3 * d - 4; i < 3 * d + 600; ++i) { double x = h[i], dx = h[i] - h[i - 1]; tot += x * x; hf += dx * dx; }
        return hf / (tot + 1e-30);
    };
    double r0 = hfRatio(0.f), r1 = hfRatio(1.f), rm = hfRatio(0.5f);
    gate(3, "repeats get darker with tone", r1 < 0.5 * r0 && rm < r0 && r1 < rm, "hf ratio tone0 %.4f tone.5 %.4f tone1 %.4f", r0, rm, r1);
}

// ---- dense-room howl check (copy of speaker_sim.cpp step-11 chain, no taps) ----
struct Voice {
    double ph = 0, t = 0; float amp; double vib;
    Voice(float a, double v) : amp(a), vib(v) {}
    float next() {
        t += 1.0 / SR;
        static const double notes[] = {220, 247, 262, 294, 330, 294, 262, 247};
        double f = notes[(int)(t / 0.5) % 8] * (1 + vib * sin(2 * M_PI * 5.5 * t));
        ph += 2 * M_PI * f / SR;
        double s = 0; for (int h = 1; h <= 8; ++h) s += sin(h * ph) / h;
        return (float)(amp * s / 1.5 * (0.5 - 0.5 * cos(2 * M_PI * fmod(t, 0.5) / 0.5)));
    }
};
struct Res { double b0, a1, a2, y1 = 0, y2 = 0;
    explicit Res(float fr) { double r = 0.97, th = 2 * M_PI * fr / SR; a1 = -2*r*cos(th); a2 = r*r;
        b0 = (1 - r) * sqrt(1 - 2*r*cos(2*th) + r*r); double peak = b0 / ((1-r)*sqrt(1-2*r*cos(2*th)+r*r)); b0 /= peak; }
    double push(double x) { double y = b0*x - a1*y1 - a2*y2; y2 = y1; y1 = y; return y; } };
static const int RIR_TAPS = 2048;
static std::vector<float> makeRir(unsigned seed) {
    std::vector<float> h(RIR_TAPS, 0.f); unsigned st = seed * 2654435761u + 12345u; double e = 0;
    for (int n = 24; n < RIR_TAPS; ++n) {
        st = st * 1664525u + 1013904223u;
        h[n] = ((st >> 8) / 8388608.f - 1.f) * (float)exp(-6.9078 * (n - 24) / (0.15 * SR)); e += (double)h[n] * h[n];
    }
    for (int n = 24; n < RIR_TAPS; ++n) h[n] = (float)(h[n] / sqrt(e));
    h[0] = 1.f; return h;
}
struct DenseRoom {
    std::vector<float> rr, hist, dl; int w = 0, dw = 0, d, S; float g; Res res;
    DenseRoom(unsigned seed, int delayMs, float loopDb) : res(2500.f) {
        std::vector<float> h = makeRir(seed); rr.assign(h.rbegin(), h.rend());
        hist.assign(2 * RIR_TAPS, 0.f); d = delayMs * SR / 1000; S = d + 240 + 1; dl.assign(S, 0.f); g = powf(10, loopDb / 20);
    }
    float push(float out) {
        w = (w + 1) % RIR_TAPS; hist[w] = hist[w + RIR_TAPS] = out;
        const float* x = &hist[w + 1]; const float* c = rr.data();
        float a0 = 0, a1 = 0, a2 = 0, a3 = 0;
        for (int j = 0; j < RIR_TAPS; j += 4) { a0 += c[j]*x[j]; a1 += c[j+1]*x[j+1]; a2 += c[j+2]*x[j+2]; a3 += c[j+3]*x[j+3]; }
        dl[dw] = (float)(g * res.push((a0 + a1) + (a2 + a3)));
        float r = dl[(dw - d + S) % S]; dw = (dw + 1) % S; return r;
    }
};
struct Chain {
    HighPassFilter hpf; NoiseGate gt; Compressor comp; EchoEffect echo; FeedbackSuppressor sup; FrequencyShifter fs; EQ5Band eq; ReverbEffect rev;
    Chain(bool cave, float tone) {
        hpf.prepare(SR); gt.prepare(SR); comp.prepare(SR); echo.prepare(SR, 1); sup.prepare(SR, 1); fs.prepare(SR); eq.prepare(SR); rev.prepare(SR);
        echo.setDelayMs(cave ? 380 : 120); echo.setFeedback(cave ? .55f : .35f); echo.setTone(tone); rev.setWet(cave ? .45f : .25f);
        gt.setThresholdDb(-40.f); fs.enabled.store(true); for (int i = 0; i < 5; ++i) eq.setBandGain(i, 0.f);
    }
    void run(float* b, int n) {
        hpf.process(b, n, 1); gt.process(b, n, 1); comp.process(b, n, 1, true);
        echo.process(b, n, kSpeakerMaxGain); sup.process(b, n, 1); fs.process(b, n, 1); eq.process(b, n, 1); rev.process(b, n, 1);
        for (int i = 0; i < n; ++i) b[i] *= kSpeakerMasterCap;
        comp.limit(b, n);
    }
};
static float db(double x) { return 20 * log10(x + 1e-12); }
static double denseLoop(bool cave, float tone, unsigned seed, int D, float L, int mode) {
    Chain c(cave, tone);
    DenseRoom room(seed, D, L - (12.f + 20.f * log10f(kSpeakerMaxGain)) - 20.f * log10f(kSpeakerMasterCap));
    Voice voice(0.1f, 0.02); std::vector<float> b(BLOCK), prev(BLOCK, 0); double tail = 0; rng = 777;
    for (int k = 0; k < 10 * SR / BLOCK; ++k) {
        const int frame = k * BLOCK; const bool sing = mode == 0 && frame < SR * 2;
        for (int i = 0; i < BLOCK; ++i) b[i] = (sing ? voice.next() : 0.f) + room.push(prev[i]) + (mode == 1 ? 0.00055f * noise() : 0.f);
        c.run(b.data(), BLOCK); prev = b;
        if (frame >= 8 * SR) for (float x : b) tail += (double)x * x;
    }
    return db(sqrt(tail / (2.0 * SR)));
}
static bool stable(bool cave, float tone, unsigned seed, int D, float L) {
    for (int mode : {0, 1}) if (denseLoop(cave, tone, seed, D, L, mode) > HOWL_DB) return false;
    return true;
}
static float msg(bool cave, float tone, unsigned seed, int D) {
    float lo = -10.f, hi = 20.f;
    if (stable(cave, tone, seed, D, hi)) return hi;
    for (int it = 0; it < 7; ++it) { float mid = 0.5f * (lo + hi); if (stable(cave, tone, seed, D, mid)) lo = mid; else hi = mid; }
    return lo;
}
static void rooms() {
    puts("\n# dense rooms, shift on, boost on: msg (dB) tone 0 vs tone 0.5 and tone 1");
    int cells = 0, newHowl = 0; double worstDelta = 1e9; std::vector<double> deltas;
    for (bool cave : {false, true}) for (unsigned seed : {1u, 2u, 3u}) for (int D : {20, 60, 150}) {
        float m0 = msg(cave, 0.f, seed, D), mh = msg(cave, 0.5f, seed, D), m1 = msg(cave, 1.f, seed, D);
        const bool okh = mh >= m0 - kTolMid, ok1 = m1 >= m0 - kTol;
        deltas.push_back(mh - m0); deltas.push_back(m1 - m0);
        cells += 2; if (!okh) ++newHowl; if (!ok1) ++newHowl;
        worstDelta = std::min(worstDelta, (double)std::min(mh - m0, m1 - m0));
        printf("fb %s seed %u D %3d | msg tone0 %+6.2f tone.5 %+6.2f (%+5.2f) tone1 %+6.2f (%+5.2f) | msg >= tone0 - tol: tone.5 (1.0 dB) %s tone1 (0.5 dB) %s\n",
               cave ? "0.55" : "0.35", seed, D, m0, mh, mh - m0, m1, m1 - m0, okh ? "ok" : "LOWER", ok1 ? "ok" : "LOWER");
        fflush(stdout);
    }
    std::sort(deltas.begin(), deltas.end()); const double med = 0.5 * (deltas[deltas.size() / 2] + deltas[(deltas.size() - 1) / 2]);
    gate(4, "tone 0.5 and 1 do not lower the howl boundary", newHowl == 0 && med >= 0.0, "%d cells (tone 0.5 and 1 vs 0), %d lower than tol (0.5 dB tone 1, 1.0 dB tone 0.5), median msg(tone)-msg(0) %+.2f dB, worst %+.2f dB", cells, newHowl, med, worstDelta);
}

int main() {
    bitExact(); bounds(); darker(); silenceDecay(); survivesPrepare(); rooms();
    puts(g_fail ? "SOME GATES FAILED" : "ALL PASS");
    return g_fail ? 1 : 0;
}
