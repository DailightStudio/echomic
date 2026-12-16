// FeedbackSuppressor howl counter + overflow duck (feedback_suppressor.h) regression:
//   1 detects     : closed loop at 2500 Hz, sing 2 s then silence. With the suppressor off the run must
//                   howl (precondition). With it on, howlEvents() >= 1 within 2 s of the howl onset and
//                   the tail (8-10 s) is < -20 dBFS. Shifter off, and shifter on at a loop gain where the
//                   sup-off + shift run still howls (found by scanning, not assumed).
//   2 multi-res   : rooms {2000,3000} and {2200,3100}: events >= 1
//   3 no false fire: no loop, 6 s each of the sim.cpp voice set and a speech-like source, shifter on/off:
//                   howlEvents() == 0 and isDucking() never true
//   4 sub-threshold: loop at -12 dB, singing 10 s: events == 0
// Also prints sim.cpp-style stage dB for the voice set so coloration can be compared before/after.
// Run: SRC=howl_sim.cpp sh tools/dsp_sim/run.sh
#include <cmath>
#include <cstdio>
#include <cstdarg>
#include <cstdlib>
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
static int g_fail = 0;
static void report(bool ok, const char* tag, const char* fmt, ...) {
    char buf[256]; va_list ap; va_start(ap, fmt); vsnprintf(buf, sizeof buf, fmt, ap); va_end(ap);
    printf("%s %-12s %s\n", ok ? "PASS" : "FAIL", tag, buf);
    if (!ok) ++g_fail;
}

static bool g_noSup = false;
struct Chain {   // == AudioEngine::runDsp, mono, fresh-install defaults (copy of sim.cpp)
    HighPassFilter hpf; NoiseGate gate; Compressor comp; EchoEffect echo;
    FeedbackSuppressor sup; FrequencyShifter fs; EQ5Band eq; ReverbEffect rev;
    bool boost; float gain, master; bool noSup = g_noSup;
    Chain(bool boost_, float gain_, float delayMs, float fb, float wet, bool shift,
          float gateDb = -40.f) : boost(boost_), gain(gain_), master(1.f) {
        hpf.prepare(SR); gate.prepare(SR); comp.prepare(SR); echo.prepare(SR, 1);
        sup.prepare(SR, 1); fs.prepare(SR); eq.prepare(SR); rev.prepare(SR);
        echo.setDelayMs(delayMs); echo.setFeedback(fb); rev.setWet(wet);
        gate.setThresholdDb(gateDb); fs.enabled.store(shift);
        for (int i = 0; i < 5; ++i) eq.setBandGain(i, 0.f);
    }
    void run(float* b, int n) {
        hpf.process(b, n, 1); gate.process(b, n, 1);
        if (boost) comp.process(b, n, 1, true);
        echo.process(b, n, boost ? gain : 1.f);
        if (!noSup) sup.process(b, n, 1); fs.process(b, n, 1); eq.process(b, n, 1);
        rev.process(b, n, 1);
        if (master < 0.9999f) for (int i = 0; i < n; ++i) b[i] *= master;
        comp.limit(b, n);
    }
};
static Chain defChain(bool shift) { return Chain(false, 2.f, 120, .35f, .25f, shift); }

// Sung vowel (copy of sim.cpp Voice).
struct Voice {
    double ph = 0, t = 0; float amp; double vib = 0.01; bool melody = false;
    explicit Voice(float a, double vib_ = 0.01, bool melody_ = false) : amp(a), vib(vib_), melody(melody_) {}
    float next() {
        t += 1.0 / SR;
        static const double notes[] = {220, 247, 262, 294, 330, 294, 262, 247};
        double base = melody ? notes[(int)(t / 0.5) % 8] : 220;
        double f = base * (1 + vib * sin(2 * M_PI * 5.5 * t));
        ph += 2 * M_PI * f / SR;
        double s = 0; for (int h = 1; h <= 8; ++h) s += sin(h * ph) / h;
        double env = 0.5 - 0.5 * cos(2 * M_PI * fmod(t, 0.5) / 0.5);  // 2 syll/s
        return (float)(amp * s / 1.5 * env);
    }
};

// Speech-like: f0 glides 100-180 Hz (once per syllable), 8 harmonics, 4 syllables/s.
struct Speech {
    double ph = 0, t = 0; float amp;
    explicit Speech(float a) : amp(a) {}
    float next() {
        t += 1.0 / SR;
        double syl = fmod(t, 0.25) / 0.25;
        double f = 100 + 80 * syl;
        ph += 2 * M_PI * f / SR;
        double s = 0; for (int h = 1; h <= 8; ++h) s += sin(h * ph) / h;
        double env = sin(M_PI * syl); env *= env;
        return (float)(amp * s / 1.5 * env);
    }
};

static float db(double x) { return 20 * log10(x + 1e-12); }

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

struct Run {
    float hotAt = -1;      // first time the output stays >= -6 dBFS for 0.3 s (sim.cpp definition)
    float eventAt = -1;    // first time howlEvents() >= 1
    float tailDb = -240;   // output rms in 8-10 s
    unsigned events = 0;
    bool everDuck = false;
};

// Voice sings for `singSec` (<0 = the whole run), loop through `frs` at `loopDb`; loopDb > 50 = no loop.
static Run closedLoop(Chain c, const std::vector<float>& frs, float loopDb, float singSec, float totalSec = 10) {
    Room room(loopDb > 50 ? -200.f : loopDb, loopDb > 50 ? std::vector<float>{1000.f} : frs, 30);
    Voice v(0.1f, 0.02, true);
    std::vector<float> b(BLOCK), prevOut(BLOCK, 0);
    Run r; double win = 0, tail = 0; int wn = 0; long tn = 0; float hot = 0;
    const int total = (int)(SR * totalSec / BLOCK);
    for (int k = 0; k < total; ++k) {
        float t = (float)k * BLOCK / SR;
        bool sing = singSec < 0 || t < singSec;
        for (int i = 0; i < BLOCK; ++i) b[i] = (sing ? v.next() : 0.f) + room.push(prevOut[i]);
        c.run(b.data(), BLOCK); prevOut = b;
        if (!c.noSup) {
            if (r.eventAt < 0 && c.sup.howlEvents() >= 1) r.eventAt = t + (float)BLOCK / SR;
            if (c.sup.isDucking()) r.everDuck = true;
        }
        for (float x : b) { win += x * x; ++wn; }
        if (wn >= SR / 10) {
            float rl = db(sqrt(win / wn)); win = 0; wn = 0;
            if (rl > -6) { hot += 0.1f; if (r.hotAt < 0 && hot >= 0.3f) r.hotAt = t; } else hot = 0;
        }
        if (t > 8) for (float x : b) { tail += x * x; ++tn; }
    }
    r.tailDb = tn ? db(sqrt(tail / tn)) : -240;
    r.events = c.sup.howlEvents();
    return r;
}

template <class Src>
static Run noLoop(bool shift, Src src, float seconds = 6) {
    Chain c = defChain(shift); std::vector<float> b(BLOCK); Run r;
    const int total = (int)(SR * seconds / BLOCK);
    for (int k = 0; k < total; ++k) {
        for (auto& x : b) x = src.next();
        c.run(b.data(), BLOCK);
        if (c.sup.isDucking()) r.everDuck = true;
    }
    r.events = c.sup.howlEvents();
    return r;
}

// Same stage table as sim.cpp stages(): per-stage power change for the voice, to compare before/after.
static void stages(float voicePeak, double vib = 0.01, bool melody = false) {
    Chain c(false, 2.f, 120, .35f, .25f, false);
    Voice v(voicePeak, vib, melody); std::vector<float> b(BLOCK);
    const char* names[] = {"input","hpf","gate","echo","suppressor","freqshift","eq","reverb","limiter"};
    double acc[9] = {0};
    for (int k = 0; k < SR * 6 / BLOCK; ++k) {
        for (auto& x : b) x = v.next();
        bool m = k > SR / BLOCK;
        auto add = [&](int s) { if (m) for (float x : b) acc[s] += x * x; };
        add(0); c.hpf.process(b.data(), BLOCK, 1); add(1);
        c.gate.process(b.data(), BLOCK, 1); add(2);
        c.echo.process(b.data(), BLOCK, 1.f); add(3);
        c.sup.process(b.data(), BLOCK, 1); add(4);
        c.fs.process(b.data(), BLOCK, 1); add(5);
        c.eq.process(b.data(), BLOCK, 1); add(6);
        c.rev.process(b.data(), BLOCK, 1); add(7);
        c.comp.limit(b.data(), BLOCK); add(8);
    }
    printf("stages (peak %.2f vib %.0f%% melody %d):", voicePeak, vib * 100, melody);
    for (int s = 1; s < 9; ++s) printf(" %s %+.1f", names[s], 10 * log10(acc[s] / acc[s - 1]));
    putchar(10);
}

// Lowest loop gain (1 dB grid) at which the suppressor-off chain howls at 2500 Hz, or 99.
static float lowestHowlLoop(bool shift) {
    for (float L = -12; L <= 12.01f; L += 1.f) {
        g_noSup = true; Run r = closedLoop(defChain(shift), {2500}, L, 2); g_noSup = false;
        if (r.hotAt >= 0) return L;
    }
    return 99;
}

// `must`: the loop is one where the suppressor alone (before the duck existed) still howled, so the
// duck has to engage: assert events >= 1 within 2 s of the sup-off onset. Otherwise the notches
// contain the howl by themselves and the counter may stay 0 (INFO only); the tail is always asserted.
static void detects(const char* tag, bool shift, float L, bool must) {
    g_noSup = true; Run off = closedLoop(defChain(shift), {2500}, L, 2); g_noSup = false;
    report(off.hotAt >= 0, tag, "precondition: sup off, L %+.0f dB howls from %.1f s", L, off.hotAt);
    Run on = closedLoop(defChain(shift), {2500}, L, 2);
    float lat = on.eventAt < 0 ? 99 : on.eventAt - std::max(off.hotAt, 0.f);
    if (must) report(on.eventAt >= 0 && lat <= 2.f, tag, "L %+.0f: first event at %.2f s (%.2f s after onset, need <= 2), events %u", L,
                     on.eventAt, lat, on.events);
    else printf("INFO %-12s L %+.0f: notches alone contain it, events %u, ducked %d\n", tag, L, on.events, on.everDuck);
    report(on.tailDb < -20, tag, "L %+.0f: tail %.1f dBFS (need < -20), ducked %d", L, on.tailDb, on.everDuck);
}
int main() {
    stages(0.25f); stages(0.25f, 0.03); stages(0.25f, 0.01, true); stages(0.25f, 0.03, true); stages(0.03f, 0.02, true);

    float lOff = lowestHowlLoop(false), lOn = lowestHowlLoop(true);
    printf("INFO lowest howling loop gain, sup off: shift off %+.0f dB, shift on %+.0f dB\n", lOff, lOn);
    if (lOff < 99) { detects("detect-off", false, lOff, false); detects("detect-off+3", false, lOff + 3, false); detects("detect-off+7", false, lOff + 7, true); }
    else report(false, "detect-off", "sup-off run never howls up to +12 dB");
    if (lOn < 99) { detects("detect-on", true, lOn, true); detects("detect-on+3", true, lOn + 3, true); }
    else report(false, "detect-on", "sup-off + shift run never howls up to +12 dB");

    const std::vector<std::vector<float>> rooms = {{2000, 3000}, {2200, 3100}};
    for (const auto& frs : rooms) {
        for (float L : {-2.f, 0.f}) {
            g_noSup = true; Run off = closedLoop(defChain(false), frs, L, 2); g_noSup = false;
            Run on = closedLoop(defChain(false), frs, L, 2);
            report(off.hotAt >= 0 && on.events >= 1, "multi-res",
                   "{%.0f,%.0f} L %+.0f: sup-off howl at %.1f s, events %u (need >= 1), tail %.1f dBFS",
                   frs[0], frs[1], L, off.hotAt, on.events, on.tailDb);
        }
    }

    for (bool shift : {false, true}) {
        const float peaks[] = {0.25f, 0.03f};
        for (float pk : peaks) {
            for (double vib : {0.01, 0.03}) {
                Run r = noLoop(shift, Voice(pk, vib, true));
                report(r.events == 0 && !r.everDuck, "no-false", "voice peak %.2f vib %.0f%% shift %d: events %u duck %d",
                       pk, vib * 100, shift, r.events, r.everDuck);
            }
        }
        Run r = noLoop(shift, Speech(0.25f));
        report(r.events == 0 && !r.everDuck, "no-false", "speech-like shift %d: events %u duck %d", shift, r.events, r.everDuck);
        Run q = noLoop(shift, Speech(0.03f));
        report(q.events == 0 && !q.everDuck, "no-false", "speech-like (quiet) shift %d: events %u duck %d", shift, q.events, q.everDuck);
    }

    for (bool shift : {false, true}) {
        Run r = closedLoop(defChain(shift), {2500}, -12, -1);
        report(r.events == 0 && !r.everDuck, "sub-thresh", "L -12 dB, singing 10 s, shift %d: events %u duck %d", shift, r.events, r.everDuck);
    }

    printf(g_fail ? "%d FAILED\n" : "ALL PASS\n", g_fail);
    return g_fail ? 1 : 0;
}
