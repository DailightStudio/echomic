// Speaker-path baseline: closed-loop howl matrix on main's chain, reachable settings only.
// Run: SRC=speaker_sim.cpp sh tools/dsp_sim/run.sh | tr -d '\r' > tools/dsp_sim/speaker_baseline.txt
// Chain = AudioEngine::runDsp in speaker (AEC) mode, mono, tuner idle: effective gain <= 2.0
// (kSpeakerMaxGain), master x0.7 (kSpeakerMasterCap), echo feedback 0.35 (karaoke, 120 ms) or
// 0.55 (cave, 380 ms), shifter on/off. AEC itself is NOT simulated, so results are conservative.
// Loop level L is the nominal small-signal loop gain in dB with boost makeup and master
// normalised out (same convention as howl_sim/fn.cpp), so L is comparable across configs.
// "howl" = 8-10 s output above -30 dBFS (post limiter). "pin" = share of 10 ms blocks in the
// 8-10 s tail whose pre-limiter rms is >= -12 dBFS. No FeedbackSuppressor detector API is used.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <functional>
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
static const float kSpeakerMaxGain = 2.0f, kSpeakerMasterCap = 0.7f;  // audio_engine.h:172-173
static const int PIN_WIN = SR / 100;                                  // 10 ms
static const double PIN_DB = -12.0, HOWL_DB = -30.0;

struct Cfg { bool shift; bool boost; bool cave; };  // boost: gain = kSpeakerMaxGain, else bypass

struct Chain {
    HighPassFilter hpf; NoiseGate gate; Compressor comp; EchoEffect echo;
    FeedbackSuppressor sup; FrequencyShifter fs; EQ5Band eq; ReverbEffect rev;
    Cfg cfg; bool noSup;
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
        hpf.process(b, n, 1); gate.process(b, n, 1);
        if (cfg.boost) comp.process(b, n, 1, true);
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

// mode 0: sing 2 s then stop; mode 1: no singing, only a -65 dBFS mic noise floor (howl_noise.cpp).
static Out loop(Cfg cfg, bool bypass, const std::vector<float>& frs, float loopDb, int mode) {
    Chain c(cfg, bypass);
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
        c.run(b.data(), BLOCK);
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
    return 0;
}
