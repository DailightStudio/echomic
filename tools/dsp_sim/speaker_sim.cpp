// Speaker-path baseline: closed-loop howl matrix on main's chain, reachable settings only.
// Run: SRC=speaker_sim.cpp sh tools/dsp_sim/run.sh | tr -d '\r' > tools/dsp_sim/speaker_baseline.txt
// Chain = AudioEngine::runDsp in speaker (AEC) mode, mono, tuner idle: effective gain <= 2.0
// (kSpeakerMaxGain), master x0.7 (kSpeakerMasterCap), echo feedback 0.35 (karaoke, 120 ms) or
// 0.55 (cave, 380 ms), shifter on/off. AEC itself is NOT simulated, so results are conservative.
// Loop level L is the nominal small-signal loop gain in dB with boost makeup and master
// normalised out (same convention as howl_sim/fn.cpp), so L is comparable across configs.
// "howl" = 8-10 s output above -30 dBFS (post limiter). "pin" = share of 10 ms blocks in the
// 8-10 s tail whose pre-limiter rms is >= -12 dBFS. No FeedbackSuppressor detector API is used.
// After the legacy matrix + no-path block (byte-identical to the committed baseline) come the
// step-11 sections: CPU timing, dense-room max stable gain, disturbance check, pitch probe.
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <functional>
#include <memory>
#include <vector>
#include "compressor.h"
#include "echo_effect.h"
#include "eq5band.h"
#include "feedback_suppressor.h"
#include "frequency_shifter.h"
#include "high_pass_filter.h"
#include "noise_gate.h"
#include "pitch_corrector.h"
#include "reverb.h"

static const int SR = 48000, BLOCK = 192;
static const float kSpeakerMaxGain = 2.0f, kSpeakerMasterCap = 0.7f;  // audio_engine.h:172-173
static const int PIN_WIN = SR / 100;                                  // 10 ms
static const double PIN_DB = -12.0, HOWL_DB = -30.0;

struct Cfg { bool shift; bool boost; bool cave; };  // boost: gain = kSpeakerMaxGain, else bypass

struct Chain {
    HighPassFilter hpf; NoiseGate gate; Compressor comp; EchoEffect echo;
    FeedbackSuppressor sup; FrequencyShifter fs; EQ5Band eq; ReverbEffect rev;
    Cfg cfg; bool noSup;
    // Optional extension points; with none set the output is identical to the legacy chain.
    // pre: first stage (before hpf). post: after comp.limit, i.e. exactly what is sent to the speaker.
    // tunerTap: monitor-only PitchCorrector where tuner_ sits (after comp, before echo).
    // outTap: monitor-only PitchCorrector on the final output (what the singer hears).
    std::function<void(float*, int)> pre, post;
    PitchCorrector *tunerTap = nullptr, *outTap = nullptr;
    // pinned-block accounting (pre-limiter, post master)
    double winPow = 0; int winN = 0; long pinBlocks = 0, totBlocks = 0; bool measure = false;
    Chain(Cfg c, bool bypass) : cfg(c), noSup(bypass) {
        hpf.prepare(SR); gate.prepare(SR); comp.prepare(SR); echo.prepare(SR, 1);
        sup.prepare(SR, 1); fs.prepare(SR); eq.prepare(SR); rev.prepare(SR);
        echo.setDelayMs(c.cave ? 380 : 120);
        echo.setFeedback(c.cave ? .55f : .35f);
        rev.setWet(c.cave ? .45f : .25f);
        gate.setThresholdDb(-40.f); fs.enabled.store(c.shift);
        for (int i = 0; i < 5; ++i) eq.setBandGain(i, 0.f);
    }
    void run(float* b, int n) {
        if (pre) pre(b, n);
        hpf.process(b, n, 1); gate.process(b, n, 1);
        if (cfg.boost) comp.process(b, n, 1, true);
        if (tunerTap) tunerTap->process(b, n, 1);
        echo.process(b, n, cfg.boost ? kSpeakerMaxGain : 1.f);
        if (!noSup) sup.process(b, n, 1);
        fs.process(b, n, 1); eq.process(b, n, 1); rev.process(b, n, 1);
        for (int i = 0; i < n; ++i) b[i] *= kSpeakerMasterCap;
        if (measure) for (int i = 0; i < n; ++i) {
            winPow += (double)b[i] * b[i];
            if (++winN == PIN_WIN) {
                ++totBlocks;
                if (10 * log10(winPow / PIN_WIN + 1e-20) >= 2 * PIN_DB) ++pinBlocks;  // rms >= -12 dBFS
                winPow = 0; winN = 0;
            }
        }
        comp.limit(b, n);
        if (post) post(b, n);
        if (outTap) outTap->process(b, n, 1);
    }
    double pin() const { return totBlocks ? (double)pinBlocks / totBlocks : 0; }
};

static float db(double x) { return 20 * log10(x + 1e-12); }

// Sung vowel (copy of howl_sim/sim.cpp Voice), melody variant.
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

// Acoustic loop (copy of rooms.cpp): output -> 2-pole resonance(s) -> delay -> mic.
struct Res { double b0, a1, a2, y1 = 0, y2 = 0;
    explicit Res(float fr) { double r = 0.97, th = 2 * M_PI * fr / SR; a1 = -2*r*cos(th); a2 = r*r;
        b0 = (1 - r) * sqrt(1 - 2*r*cos(2*th) + r*r); double peak = b0 / ((1-r)*sqrt(1-2*r*cos(2*th)+r*r)); b0 /= peak; }
    double push(double x) { double y = b0*x - a1*y1 - a2*y2; y2 = y1; y1 = y; return y; } };
struct Room {
    std::vector<float> dl; int w = 0, d; float g; std::vector<Res> res;
    Room(float loopDb, const std::vector<float>& frs, float delayMs) {
        d = (int)(delayMs * SR / 1000); dl.assign(d + 1, 0); g = powf(10, loopDb / 20);
        for (float f : frs) res.emplace_back(f);
    }
    float push(float out) { double y = 0; for (auto& r : res) y += r.push(out);
        dl[w] = (float)(g * y); w = (w + 1) % (d + 1); return dl[w]; }
};

static unsigned rng = 777;
static float noise() { rng = rng * 1664525u + 1013904223u; return ((rng >> 8) / 8388608.f - 1.f); }

struct Out { double tailDb, pin; bool howl() const { return tailDb > HOWL_DB; } };

// Builds the hooks of a Chain; loopDelayFrames = room delay + the one-block prevOut lag.
using Setup = std::function<void(Chain&, int loopDelayFrames)>;
static double g_runNs = 0; static long g_runBlocks = 0;  // Chain::run time on the legacy matrix (main chain only)

// mode 0: sing 2 s then stop; mode 1: no singing, only a -65 dBFS mic noise floor (howl_noise.cpp).
static Out loop(Cfg cfg, bool bypass, const std::vector<float>& frs, float loopDb, int mode,
                const Setup& setup = nullptr) {
    Chain c(cfg, bypass);
    if (setup) setup(c, 30 * SR / 1000 + BLOCK);
    Room room(loopDb, frs, 30);
    Voice voice(0.1f, 0.02);
    std::vector<float> b(BLOCK), prevOut(BLOCK, 0);
    double tail = 0; rng = 777;
    const int end = 10 * SR;
    for (int k = 0; k < end / BLOCK; ++k) {
        const int frame = k * BLOCK;
        const bool sing = mode == 0 && frame < SR * 2;
        for (int i = 0; i < BLOCK; ++i)
            b[i] = (sing ? voice.next() : 0.f) + room.push(prevOut[i]) + (mode == 1 ? 0.00055f * noise() : 0.f);
        c.measure = frame >= 8 * SR;
        const auto t0 = std::chrono::steady_clock::now();
        c.run(b.data(), BLOCK);
        if (!bypass) {
            g_runNs += std::chrono::duration<double, std::nano>(std::chrono::steady_clock::now() - t0).count();
            ++g_runBlocks;
        }
        prevOut = b;
        if (frame >= 8 * SR) for (float x : b) tail += (double)x * x;
    }
    return {db(sqrt(tail / (2.0 * SR))), c.pin()};
}

// No acoustic path: legitimate loud/steady sources at speaker settings. Pinned share here is the
// false-positive budget for a pre-limiter-pinning guard (should be ~0 for ordinary singing).
static void noPath(const char* name, Cfg cfg, std::function<float(double)> src, double seconds) {
    Chain c(cfg, false); c.measure = true;
    std::vector<float> b(BLOCK); double peak = 0;
    for (int k = 0; k < (int)(SR * seconds / BLOCK); ++k) {
        for (int i = 0; i < BLOCK; ++i) b[i] = src((double)(k * BLOCK + i) / SR);
        c.run(b.data(), BLOCK);
        for (float x : b) peak = std::max(peak, (double)fabsf(x));
    }
    printf("nopath %-24s %-6s boost %d shift %d | pin %5.1f%% | out peak %6.1f dBFS\n",
           name, cfg.cave ? "cave" : "karaok", cfg.boost, cfg.shift, 100 * c.pin(), db(peak));
}


// ---------------------------------------------------------------------------------------------
// Step 11: dense rooms, stable-gain search, pitch probe, CPU timing.
// ---------------------------------------------------------------------------------------------
static const int RIR_TAPS = 2048;
struct Dist { bool clip = false, path = false, jump = false; };  // soft clip / path change 5 s / delay jump 6 s

// Seeded RIR: direct path 1.0 at tap 0, noise tail from tap 24 with T60 = 0.15 s, tail energy
// normalised to 1.0 (direct-to-reverberant ratio 0 dB, a hard case; the 2048-tap window truncates the tail).
static std::vector<float> makeRir(unsigned seed) {
    std::vector<float> h(RIR_TAPS, 0.f);
    unsigned st = seed * 2654435761u + 12345u;
    double e = 0;
    for (int n = 24; n < RIR_TAPS; ++n) {
        st = st * 1664525u + 1013904223u;
        h[n] = ((st >> 8) / 8388608.f - 1.f) * (float)exp(-6.9078 * (n - 24) / (0.15 * SR));
        e += (double)h[n] * h[n];
    }
    for (int n = 24; n < RIR_TAPS; ++n) h[n] = (float)(h[n] / sqrt(e));
    h[0] = 1.f;
    return h;
}

// output -> [soft clip] -> RIR (2048 taps) -> Res(2500) transducer peak -> bulk delay D -> mic.
struct DenseRoom {
    std::vector<float> rr[2], hist, dl; int w = 0, dw = 0, d, S; float g; Res res; Dist dist; long t = 0;
    DenseRoom(unsigned seed, int delayMs, float loopDb, Dist ds) : res(2500.f), dist(ds) {
        for (int k = 0; k < 2; ++k) {                     // rr = reversed RIR so the dot product is contiguous
            std::vector<float> h = makeRir(seed + 10 * k);
            rr[k].assign(h.rbegin(), h.rend());
        }
        hist.assign(2 * RIR_TAPS, 0.f);
        d = delayMs * SR / 1000; S = d + 240 + 1; dl.assign(S, 0.f); g = powf(10, loopDb / 20);
    }
    float conv(const std::vector<float>& r) const {       // sum_j rr[j] * (last RIR_TAPS samples, oldest first)
        const float* x = &hist[w + 1]; const float* c = r.data();
        float a0 = 0, a1 = 0, a2 = 0, a3 = 0;
        for (int j = 0; j < RIR_TAPS; j += 4) { a0 += c[j] * x[j]; a1 += c[j+1] * x[j+1]; a2 += c[j+2] * x[j+2]; a3 += c[j+3] * x[j+3]; }
        return (a0 + a1) + (a2 + a3);
    }
    float push(float out) {
        if (dist.clip) out = tanhf(1.5f * out) / tanhf(1.5f);
        w = (w + 1) % RIR_TAPS; hist[w] = hist[w + RIR_TAPS] = out;
        // after the write the newest sample is hist[w + RIR_TAPS]; window oldest..newest = hist[w+1 .. w+RIR_TAPS]
        float y = conv(rr[0]);
        if (dist.path && t > 5L * SR) {                     // linear crossfade to the second RIR over 1 s
            float a = std::min(1.f, (float)(t - 5L * SR) / SR);
            y = (1 - a) * y + a * conv(rr[1]);
        }
        if (dist.jump && t == 6L * SR) d += 240;            // one burst: the delay tap jumps back 240 frames
        ++t;
        dl[dw] = (float)(g * res.push(y));
        float r = dl[(dw - d + S) % S]; dw = (dw + 1) % S; return r;
    }
};

struct DenseSpec { unsigned seed; int delayMs; };
// Probe: a held note sung for 3 s; records lastDetectedHz of the tuner-position tap and of the output tap.
struct Probe { double f0; PitchCorrector tuner, out; std::vector<float> tuneHz, outHz; };

static float loopDbFor(float L, bool boost) {
    return L - (boost ? 12.f + 20.f * log10f(kSpeakerMaxGain) : 0.f) - 20.f * log10f(kSpeakerMasterCap);
}

// mode 0: sing 2 s then stop; mode 1: -65 dBFS mic noise floor only (as legacy loop()). With a probe: hold the note 3 s.
static double denseLoop(Cfg cfg, const Setup& setup, DenseSpec sp, float L, int mode, Dist dist, Probe* probe = nullptr) {
    Chain c(cfg, false);
    DenseRoom room(sp.seed, sp.delayMs, loopDbFor(L, cfg.boost), dist);
    if (setup) setup(c, sp.delayMs * SR / 1000 + BLOCK);
    if (probe) { probe->tuner.prepare(SR, 1); probe->out.prepare(SR, 1);
                 probe->tuner.setMonitor(true); probe->out.setMonitor(true);
                 c.tunerTap = &probe->tuner; c.outTap = &probe->out; }
    Voice voice(0.1f, 0.02);
    double ph = 0;
    std::vector<float> b(BLOCK), prevOut(BLOCK, 0);
    double tail = 0; rng = 777;
    const int end = (probe ? 3 : 10) * SR;
    for (int k = 0; k < end / BLOCK; ++k) {
        const int frame = k * BLOCK;
        const bool sing = probe || (mode == 0 && frame < SR * 2);
        for (int i = 0; i < BLOCK; ++i) {
            float v = 0.f;
            if (probe) { ph += 2 * M_PI * probe->f0 / SR; double s = 0; for (int h = 1; h <= 8; ++h) s += sin(h * ph) / h; v = (float)(0.1 * s / 1.5); }
            else if (sing) v = voice.next();
            b[i] = v + room.push(prevOut[i]) + (mode == 1 ? 0.00055f * noise() : 0.f);
        }
        c.run(b.data(), BLOCK);
        prevOut = b;
        if (probe && frame >= SR / 2) { probe->tuneHz.push_back(probe->tuner.lastDetectedHz()); probe->outHz.push_back(probe->out.lastDetectedHz()); }
        if (!probe && frame >= 8 * SR) for (float x : b) tail += (double)x * x;
    }
    return probe ? 0.0 : db(sqrt(tail / (2.0 * SR)));
}

static bool denseStable(Cfg cfg, const Setup& setup, DenseSpec sp, float L, Dist dist) {
    for (int mode : {0, 1}) if (denseLoop(cfg, setup, sp, L, mode, dist) > HOWL_DB) return false;
    return true;
}
// Highest L in [-10, +20] dB (bisection to 30/2^7 = 0.234 dB) where modes 0 and 1 both end <= -30 dBFS.
// Returns +20 if stable at the top, -10 if nothing below is stable.
static float msg(Cfg cfg, const Setup& setup, DenseSpec sp, Dist dist = Dist()) {
    float lo = -10.f, hi = 20.f;
    if (denseStable(cfg, setup, sp, hi, dist)) return hi;
    for (int it = 0; it < 7; ++it) {
        float mid = 0.5f * (lo + hi);
        if (denseStable(cfg, setup, sp, mid, dist)) lo = mid; else hi = mid;
    }
    return lo;
}

static double median(std::vector<double> v) {
    if (v.empty()) return NAN;
    std::sort(v.begin(), v.end()); size_t n = v.size();
    return n % 2 ? v[n / 2] : 0.5 * (v[n / 2 - 1] + v[n / 2]);
}
static double centsMedian(const std::vector<float>& hz, double f0, double* voicedPct) {
    std::vector<double> e; for (float h : hz) if (h > 0) e.push_back(fabs(1200 * log2(h / f0)));
    *voicedPct = hz.empty() ? 0 : 100.0 * e.size() / hz.size();
    return median(e);
}

static void denseSections() {
    const unsigned seeds[] = {1, 2, 3};
    const int Ds[] = {20, 60, 150};
    const Setup mainChain = nullptr;  // main's chain: no hooks

    puts("\n# dense rooms: msg = max stable L (dB, small-signal convention) with modes 0 and 1 both <= -30 dBFS");
    puts("# RIR 2048 taps (direct 1.0, noise tail from tap 24, T60 0.15 s, tail energy = direct) -> Res(2500) -> delay D; floor -10, cap +20");
    puts("# chain: main (no hooks)");
    std::vector<double> allMsg;
    for (int cave = 0; cave < 2; ++cave) for (int shift = 0; shift < 2; ++shift) for (int boost = 0; boost < 2; ++boost) {
        Cfg cfg{(bool)shift, (bool)boost, (bool)cave};
        std::vector<double> cfgMsg;
        for (unsigned seed : seeds) {
            printf("dense fb %s shift %d boost %d seed %u |", cave ? "0.55" : "0.35", shift, boost, seed);
            for (int D : Ds) { float m = msg(cfg, mainChain, {seed, D}); cfgMsg.push_back(m); allMsg.push_back(m); printf(" D%-3d %+6.2f", D, m); }
            puts(""); fflush(stdout);
        }
        printf("dense fb %s shift %d boost %d MEDIAN %+6.2f dB\n", cave ? "0.55" : "0.35", shift, boost, median(cfgMsg));
    }
    printf("dense ALL cells %zu median msg(main) %+6.2f dB, min %+6.2f dB\n", allMsg.size(), median(allMsg),
           *std::min_element(allMsg.begin(), allMsg.end()));

    puts("\n# disturbance check (main, fb 0.35 shift 1 boost 1, seed 1, D 60): msg per disturbance");
    { Cfg cfg{true, true, false}; DenseSpec sp{1, 60};
      struct { const char* n; Dist d; } ds[] = {{"none", {}}, {"soft clip", {true, false, false}}, {"path change 5 s", {false, true, false}},
                                                {"delay jump 6 s", {false, false, true}}, {"all three", {true, true, true}}};
      for (auto& x : ds) { printf("dist %-16s msg %+6.2f dB\n", x.n, msg(cfg, mainChain, sp, x.d)); fflush(stdout); } }

    puts("\n# pitch probe (main, fb 0.35 shift 1 boost 1, D 60, L = msg(main) - 3 dB, held 8-harmonic note 3 s, median |cents| over 0.5-3 s of voiced frames)");
    puts("# tuner = tap where tuner_ sits (after comp, before echo); out = tap on the final output (what the singer hears)");
    puts("seed f0(Hz) msgMain(dB) | tuner |cents| voiced% | out |cents| voiced%");
    { Cfg cfg{true, true, false}; std::vector<double> allT, allO;
      for (unsigned seed : seeds) {
        DenseSpec sp{seed, 60}; float m = msg(cfg, mainChain, sp);
        for (double f0 : {196.0, 262.0, 392.0, 523.0}) {
            auto pr = std::make_unique<Probe>(); pr->f0 = f0;
            denseLoop(cfg, mainChain, sp, m - 3.f, 0, Dist(), pr.get());
            double vt, vo; double ct = centsMedian(pr->tuneHz, f0, &vt), co = centsMedian(pr->outHz, f0, &vo);
            if (!std::isnan(ct)) allT.push_back(ct); if (!std::isnan(co)) allO.push_back(co);
            printf("%u %6.0f %+6.2f | %7.1f %5.1f%% | %7.1f %5.1f%%\n", seed, f0, m, ct, vt, co, vo); fflush(stdout);
        }
      }
      printf("pitch MEDIAN over rows: tuner %.1f cents, out %.1f cents\n", median(allT), median(allO)); }
}

int main() {
    const std::vector<std::vector<float>> rooms = {{2500}, {2000, 3000}, {2200, 3100}, {1000}, {700}};
    const char* roomName[] = {"2500", "2000+3000", "2200+3100", "1000", "700"};
    const float Ls[] = {-2, 0, 2, 4, 6, 8, 10};
    // tally[fb][shift][boost] over cells whose suppressor-bypassed run howls
    int cells[2][2][2] = {}, byp[2][2][2] = {}, mainHowl[2][2][2] = {};
    double mainPinSum[2] = {0, 0}; int mainPinN[2] = {0, 0};

    puts("# rows: cells where the suppressor-bypassed run howls (tail > -30 dBFS)");
    puts("# mode0 = sing 2 s then stop; mode1 = -65 dBFS noise floor only; loop delay 30 ms; L in dB");
    puts("mode fb   shift boost room       L   | bypass tail  pin  | main tail   pin  | main_howl");
    for (int mode : {0, 1}) for (int cave = 0; cave < 2; ++cave) for (int shift = 0; shift < 2; ++shift)
    for (int boost = 0; boost < 2; ++boost) for (size_t ri = 0; ri < rooms.size(); ++ri) for (float L : Ls) {
        Cfg cfg{(bool)shift, (bool)boost, (bool)cave};
        const float boostDb = boost ? 12.f + 20.f * log10f(kSpeakerMaxGain) : 0.f;
        const float loopDb = L - boostDb - 20.f * log10f(kSpeakerMasterCap);
        ++cells[cave][shift][boost];
        Out off = loop(cfg, true, rooms[ri], loopDb, mode);
        if (!off.howl()) continue;
        Out on = loop(cfg, false, rooms[ri], loopDb, mode);
        ++byp[cave][shift][boost];
        if (on.howl()) ++mainHowl[cave][shift][boost];
        mainPinSum[cave] += on.pin; ++mainPinN[cave];
        printf("m%d   %s  %d     %d     %-9s %+3.0f | %7.1f %5.1f%% | %7.1f %5.1f%% | %s\n", mode,
               cave ? "0.55" : "0.35", shift, boost, roomName[ri], L, off.tailDb, 100 * off.pin,
               on.tailDb, 100 * on.pin, on.howl() ? "HOWL" : "-");
        fflush(stdout);
    }

    puts("\n# summary (modes 0+1 pooled): bypass-howl cells -> cells that still howl on main's chain");
    int tb[2] = {0, 0}, tm[2] = {0, 0}, tc[2] = {0, 0};
    for (int cave = 0; cave < 2; ++cave) for (int shift = 0; shift < 2; ++shift) for (int boost = 0; boost < 2; ++boost) {
        printf("fb %s shift %d boost %d: cells %3d bypass-howl %3d main-howl %3d\n", cave ? "0.55" : "0.35",
               shift, boost, cells[cave][shift][boost], byp[cave][shift][boost], mainHowl[cave][shift][boost]);
        tc[cave] += cells[cave][shift][boost]; tb[cave] += byp[cave][shift][boost]; tm[cave] += mainHowl[cave][shift][boost];
    }
    for (int cave = 0; cave < 2; ++cave)
        printf("TOTAL fb %s: cells %d bypass-howl %d main-howl %d | mean 8-10 s pin on main chain over bypass-howl cells %.1f%%\n",
               cave ? "0.55" : "0.35", tc[cave], tb[cave], tm[cave], mainPinN[cave] ? 100 * mainPinSum[cave] / mainPinN[cave] : 0.0);

    puts("\n# no acoustic path (false-positive budget for a pinning guard)");
    for (int cave = 0; cave < 2; ++cave) for (int boost = 0; boost < 2; ++boost) {
        Cfg cfg{false, (bool)boost, (bool)cave};
        { Voice v(0.25f, 0.03); noPath("voice peak .25", cfg, [&](double) mutable { return v.next(); }, 6); }
        { Voice v(0.8f, 0.03); noPath("voice peak .8 (loud)", cfg, [&](double) mutable { return v.next(); }, 6); }
        { double ph = 0; noPath("held 440 Hz -20 dBFS", cfg, [&](double) mutable { ph += 2 * M_PI * 440 / SR; return (float)(0.1 * sin(ph)); }, 6); }
        { double ph = 0; noPath("whistle 1.5k -23 dBFS", cfg, [&](double) mutable { ph += 2 * M_PI * 1500 / SR; return (float)(0.07 * sin(ph)); }, 6); }
        { double ph = 0; noPath("held 440 Hz -6 dBFS", cfg, [&](double) mutable { ph += 2 * M_PI * 440 / SR; return (float)(0.5 * sin(ph)); }, 6); }
    }

    // CPU: Chain::run on the legacy matrix, main chain only (x86_64 emulator, relative number; step 16 is the device gate).
    printf("\n# cpu (emulator-relative, not byte-stable): Chain::run main chain, legacy matrix, %ld blocks\n", g_runBlocks);
    printf("cpu main chain: %.2f us per %d-frame block\n", g_runBlocks ? g_runNs / g_runBlocks / 1000.0 : 0.0, BLOCK);
    fflush(stdout);

    denseSections();
    return 0;
}
