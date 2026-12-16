// Closed-loop regression for FeedbackSuppressor. Run with:
// SRC=howl_sim.cpp sh tools/dsp_sim/run.sh
// Use the same chain, sources and onset criterion as sim.cpp and the
// parallel resonances from rooms.cpp. See sim.cpp for stage coloration.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdarg>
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

struct Chain {   // == AudioEngine::runDsp, mono, fresh-install defaults (copy of sim.cpp)
    HighPassFilter hpf; NoiseGate gate; Compressor comp; EchoEffect echo;
    FeedbackSuppressor sup; FrequencyShifter fs; EQ5Band eq; ReverbEffect rev;
    bool noSup;
    Chain(bool shift, bool bypass = false) : noSup(bypass) {
        hpf.prepare(SR); gate.prepare(SR); comp.prepare(SR); echo.prepare(SR, 1);
        sup.prepare(SR, 1); fs.prepare(SR); eq.prepare(SR); rev.prepare(SR);
        echo.setDelayMs(120); echo.setFeedback(.35f); rev.setWet(.25f);
        gate.setThresholdDb(-40.f); fs.enabled.store(shift);
        for (int i = 0; i < 5; ++i) eq.setBandGain(i, 0.f);
    }
    void run(float* b, int n) {
        hpf.process(b, n, 1); gate.process(b, n, 1);
        echo.process(b, n, 1.f);
        if (!noSup) sup.process(b, n, 1);
        fs.process(b, n, 1); eq.process(b, n, 1);
        rev.process(b, n, 1);
        comp.limit(b, n);
    }
};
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
    float hotAt = -1, eventAt = -1, duckAt = -1;
    float tailDb = -240, voiceDb = -240;
    unsigned events = 0;

    void observe(const FeedbackSuppressor& sup, int block) {
        const float t = (float)(block + 1) * BLOCK / SR;
        events = sup.howlEvents();
        if (eventAt < 0 && events) eventAt = t;
        if (duckAt < 0 && sup.isDucking()) duckAt = t;
    }

    bool clean() const { return events == 0 && duckAt < 0; }
};

// Keep the silent tail measurement separate from the live signal check.
// With zero mic input a stable loop can decay all the way to digital zero.
// Repeat with the singer returning at 8 s, without resetting any DSP state.
static Run closedLoop(Chain c, const std::vector<float>& frs, float loopDb,
                      bool continuous = false, bool returnAtEight = false) {
    Room room(loopDb, frs, 30);
    Voice voice(0.1f, 0.02, true);
    std::vector<float> b(BLOCK), prevOut(BLOCK, 0);
    Run r;
    double win = 0, tail = 0, sung = 0;
    int hot = 0;
    for (int k = 0; k < SR * 10 / BLOCK; ++k) {
        int frame = k * BLOCK;
        bool sing = continuous || frame < SR * 2 || (returnAtEight && frame >= SR * 8);
        for (int i = 0; i < BLOCK; ++i)
            b[i] = (sing ? voice.next() : 0.f) + room.push(prevOut[i]);
        c.run(b.data(), BLOCK);
        prevOut = b;
        r.observe(c.sup, k);
        double power = 0;
        for (float x : b) power += x * x;
        if (frame < SR * 2) sung += power;
        if (frame >= SR * 8) tail += power;
        win += power;
        if ((frame + BLOCK) % (SR / 10) == 0) {
            hot = db(sqrt(win / (SR / 10))) > -6 ? hot + 1 : 0;
            if (hot == 3 && r.hotAt < 0) r.hotAt = (float)frame / SR;
            win = 0;
        }
    }
    r.tailDb = db(sqrt(tail / (2 * SR)));
    r.voiceDb = db(sqrt(sung / (2 * SR)));
    return r;
}

template <class Src>
static void noLoop(bool shift, Src src, const char* label, float peak, double vib = 0) {
    Chain c(shift);
    std::vector<float> b(BLOCK);
    Run r;
    for (int k = 0; k < SR * 6 / BLOCK; ++k) {
        for (auto& x : b) x = src.next();
        c.run(b.data(), BLOCK);
        r.observe(c.sup, k);
    }
    report(r.clean(), "no-loop", "%s peak %.2f vib %.0f%% shift %d: events %u duck %d",
           label, peak, vib * 100, shift, r.events, r.duckAt >= 0);
}

static void detects(bool shift, const std::vector<float>& frs, float gain) {
    Run off = closedLoop(Chain(shift, true), frs, gain);
    Run on = closedLoop(Chain(shift), frs, gain);
    Run live = closedLoop(Chain(shift), frs, gain, false, true);
    bool timely = off.hotAt >= 0 && on.events >= 1 && on.eventAt >= off.hotAt
                  && on.eventAt <= off.hotAt + 2 && on.duckAt >= on.eventAt;
    report(timely, "detect", "shift %d %.0f/%.0f Hz L %+.0f: bypass onset %.3f, event %.3f, duck %.3f s, events %u",
           shift, frs[0], frs.back(), gain, off.hotAt, on.eventAt, on.duckAt, on.events);
    report(on.tailDb < -20 && on.voiceDb > -40 && live.tailDb > -40 && live.tailDb < -20,
           "output", "voice %.1f, 8-10 s silent input %.1f, 8-10 s singing %.1f dBFS",
           on.voiceDb, on.tailDb, live.tailDb);
}

// A stream reopen clears the filters but must not reset the episode
// count or let a continuous tone bypass the five-second cooldown.
static void checkReopen() {
    FeedbackSuppressor sup;
    sup.prepare(SR, 1);
    float b[BLOCK];
    int first = -1, second = -1;
    bool preserved = false, ducked = false;
    for (int frame = 0; frame < SR * 22; frame += BLOCK) {
        for (int i = 0; i < BLOCK; ++i)
            b[i] = frame < SR * 6 ? (float)sin(2 * M_PI * 2500 * (frame + i) / SR) : 0.f;
        sup.process(b, BLOCK, 1);
        if (first < 0 && sup.howlEvents() == 1) {
            first = frame;
            sup.prepare(SR, 1);
            preserved = sup.howlEvents() == 1 && !sup.isDucking();
        }
        if (second < 0 && sup.howlEvents() >= 2) second = frame;
        if (sup.isDucking()) ducked = true;
    }
    report(preserved && second - first >= SR * 5 && sup.howlEvents() == 2,
           "reopen", "events %u, gap %.3f s", sup.howlEvents(), (second - first) / (double)SR);
    report(ducked && !sup.isDucking(), "release", "ducked %d, still ducking %d", ducked, sup.isDucking());
}

int main() {
    checkReopen();
    for (bool shift : {false, true}) {
        // Measure the bypass boundary. Exercise overflow above it, where
        // the original notch bank alone still lets feedback through.
        int first = -12;
        while (first <= 12 && closedLoop(Chain(shift, true), {2500}, first).hotAt < 0) ++first;
        report(first <= 12, "bypass", "shift %d first howling gain (1 dB grid) %+d dB", shift, first);
        // Add headroom above the measured threshold for the notches.
        if (first <= 12) detects(shift, {2500}, first + (shift ? 3 : 7));
        detects(shift, {2000, 3000}, shift ? 4 : 0);
        detects(shift, {2200, 3100}, shift ? 4 : 0);

        for (float peak : {0.25f, 0.03f}) {
            for (double vib : {0.01, 0.03}) {
                for (bool melody : {false, true})
                    noLoop(shift, Voice(peak, vib, melody), melody ? "melody" : "vowel", peak, vib);
            }
            noLoop(shift, Speech(peak), "speech", peak);
        }
        Run low = closedLoop(Chain(shift), {2500}, -12, true);
        report(low.clean(), "sub-thresh", "L -12 dB, singing 10 s, shift %d: events %u duck %d",
               shift, low.events, low.duckAt >= 0);
    }
    if (g_fail) printf("%d FAILED\n", g_fail);
    else puts("ALL PASS");
    return g_fail ? 1 : 0;
}
