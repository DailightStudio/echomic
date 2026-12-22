// MrPlayer (android/app/src/main/cpp/mr_player.h) gates, plan_grow_109 step M1.
// Run: build with the NDK clang to its own binary (not run.sh's shared ./sim), push, run on an emulator:
//   clang++ --target=x86_64-linux-android30 -O2 -std=c++17 -static-libstdc++ -I ../../android/app/src/main/cpp mr_sim.cpp -o mr_sim
//
//  1. Equal rates, volume 1: output byte-identical to the input (after the 5 ms start fade-in).
//  2. 1 kHz at 44.1->48, 48->44.1, 22.05->48: THD+N <= -70 dB. 18 kHz at 44.1->48 within 1 dB.
//     23 kHz at 48->44.1 <= -60 dB.
//  3. 600 s at 44.1->48 consumes 600*44100 +-1 file frames; positionMs error <= 1 ms.
//  4. Seek: no old-position sample after the apply block, new position exact, max step <= 0.01.
//  5. Pause/resume: no step > 0.01, position frozen while paused.
//  6. Producer stall: zeros, underrun counted, no position jump > one block on resume.
//  7. readAt(t - D) equals the render output D frames earlier for D in {0, 1, 480, 14400}; out-of-window zeros.
//  8. Two-thread stress, 60 s sim time, random chunk sizes / seeks / block sizes: ramp never reorders.
//  9. CPU per 192-frame block at 44.1->48 (reported).
// 10. play A -> stop -> load B (stopped) -> prepare -> play: only B, from its start, exact position
//     (0 or 3 paused blocks between load and play, identity and resampled); freeFrames() is the whole
//     ring right after load while stopped.
// 11. same after A ENDED (the end must not stick to B).
// 12. end of track: state Ended, position == length, zeros afterwards.
// 13. prepare() that makes the file unsupported (96 kHz file playing, stopped before the fade-out rendered):
//     returns false, state Error, from block 0 only the declick of the last output, then zeros, position
//     frozen; recovers on a good rate.
// 14. load (twice) right after a seek that the audio thread has not applied yet: the newest file plays from 0.
// 15. playing, setPlaying(false) without a render, prepare(): the first block after the restart is the
//     declick of the last output then zeros, position frozen (44.1->48 and 48->48), also across a rate change.
// 16. full ring, streams stopped, beginSeek: freeFrames() > 0 (whole ring) and the position is the target
//     at once; the producer refills and the next play starts at the target.
// 17. a block in flight from before load() reaches the end of A: the user's load + setPlaying(true) survive.
// 18. engine branch loaded()||rendering(): unload fade plays out; after a stream restart (prepare) the first new
//     sample is measured against 0 (silence), not against the old stream's last sample.
// 19. recording delay D: frozen while recording (no discontinuity), crossfaded outside (max step within the
//     sine bound); master-gain ramp in mixRecord matches the live scaling.
// 20. D retargeted while a crossfade is still running: click-free, settles on the last D.
// 21. a block in flight from before beginSeek() reaches the end of what the seek left: no end is counted
//     after the seek, the state is not Ended, playback goes on at the new position; the end of what the
//     seek started is counted, and so is the end of a file loaded after it.
// Exit code != 0 if any gate fails.
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <memory>
#include <mutex>
#include <thread>
#include <vector>
class MrPlayer;
static void (*g_endHook)(MrPlayer*) = nullptr;     // gates 17, 21: runs inside render() at the end of track
#define MR_TEST_ON_END(self) do { if (g_endHook) g_endHook(self); } while (0)
#include "mr_player.h"

static const double PI = 3.14159265358979323846;
static int g_fail = 0;
static void gate(const char* n, const char* name, bool ok, const char* fmt = "", ...) {
    printf("gate %s %s: %s", n, name, ok ? "PASS" : "FAIL");
    if (fmt[0]) { va_list a; va_start(a, fmt); printf(" ("); vprintf(fmt, a); printf(")"); va_end(a); }
    puts(""); if (!ok) ++g_fail;
}

typedef std::function<float(int64_t)> Gen;

static uint32_t g_rng = 12345;
static uint32_t rnd() { g_rng = g_rng * 1664525u + 1013904223u; return g_rng >> 8; }

// Rig: one player, a generator for the file, a producer cursor.
struct Rig {
    std::unique_ptr<MrPlayer> p{new MrPlayer};
    int fr, sr;
    int64_t next = 0, limit;
    int64_t t = 0;  // stream time
    Gen gen;
    Rig(int fr_, int sr_, Gen g, int64_t lim, bool loadIt = true) : fr(fr_), sr(sr_), limit(lim), gen(g) {
        p->prepare(sr);
        if (loadIt) p->load(fr, lim);
    }
    void fill() {  // producer: push as much as fits
        std::vector<float> tmp(4096);
        for (;;) {
            int n = (int)std::min<int64_t>(std::min(p->freeFrames(), 4096), limit - next);
            if (n <= 0) break;
            for (int i = 0; i < n; ++i) tmp[i] = gen(next + i);
            int k = p->pushInterleaved(tmp.data(), n, 1);
            next += k;
            if (k < n) break;
        }
    }
    void block(std::vector<float>& out, int n) {  // fill, render n frames, append
        fill();
        size_t o = out.size();
        out.resize(o + n);
        p->render(out.data() + o, n, 1, t);
        t += n;
    }
};

// Triangle test signal: positive tri in the first half of the file, negative in the second.
static const int64_t kHalf = 240000;
static double triReal(double n) {
    double ph = std::fmod(n, 4000.0) / 4000.0;
    return 0.1 + 0.8 * (1.0 - std::fabs(2.0 * ph - 1.0));
}
static float signalF(int64_t n) { return (float)(n < kHalf ? triReal((double)n) : -triReal((double)n)); }
static double signalR(double n) { return n < (double)kHalf ? triReal(n) : -triReal(n); }

static float maxStep(const std::vector<float>& y, size_t a, size_t b) {
    float m = 0;
    for (size_t i = std::max<size_t>(a, 1); i < b && i < y.size(); ++i) m = std::max(m, std::fabs(y[i] - y[i - 1]));
    return m;
}

// ---- gate 1 ------------------------------------------------------------------------------------
static void gate1() {
    const int N = 20000;
    std::vector<float> in(N);
    for (int i = 0; i < N; ++i) in[i] = ((int)(rnd() % 20000) - 10000) / 11111.0f;
    Rig r(48000, 48000, [&](int64_t n) { return in[(size_t)n]; }, N);
    r.p->setVolume(1.0f);
    r.p->setPlaying(true);
    std::vector<float> out;
    for (int b = 0; b < 100; ++b) r.block(out, 192);
    const int from = 300, to = 19200;
    bool same = std::memcmp(out.data() + from, in.data() + from, (size_t)(to - from) * sizeof(float)) == 0;
    gate("1", "equal rates byte-identical", same, "%d samples after the fade-in", to - from);
}

// ---- gate 2 ------------------------------------------------------------------------------------
// Renders `secs` of a sine through fr->sr and returns the stream-rate output.
static std::vector<float> runTone(int fr, int sr, double freq, float amp, double secs) {
    const int64_t total = (int64_t)(secs * fr) + 4000;
    Rig r(fr, sr, [&](int64_t n) { return (float)(amp * std::sin(2.0 * PI * freq * (double)n / fr)); }, total);
    r.p->setPlaying(true);
    std::vector<float> out;
    const int64_t want = (int64_t)(secs * sr);
    while ((int64_t)out.size() < want) r.block(out, 192);
    return out;
}
// Fit a sine at freq over [skip, skip + sr) (one second: integer cycles) -> amplitude and residual dB.
static void fitTone(const std::vector<float>& y, int sr, double freq, size_t skip, double& amp, double& residDb) {
    const size_t N = (size_t)sr;
    double sa = 0, sb = 0;
    for (size_t i = 0; i < N; ++i) {
        double ph = 2.0 * PI * freq * (double)(skip + i) / sr;
        sa += y[skip + i] * std::sin(ph); sb += y[skip + i] * std::cos(ph);
    }
    sa *= 2.0 / N; sb *= 2.0 / N;
    amp = std::sqrt(sa * sa + sb * sb);
    double er = 0;
    for (size_t i = 0; i < N; ++i) {
        double ph = 2.0 * PI * freq * (double)(skip + i) / sr;
        double e = y[skip + i] - sa * std::sin(ph) - sb * std::cos(ph);
        er += e * e;
    }
    double rms = std::sqrt(er / N), sig = amp / std::sqrt(2.0);
    residDb = 20.0 * std::log10(std::max(rms, 1e-20) / sig);
}
static void gate2() {
    struct C { int fr, sr; } cs[3] = {{44100, 48000}, {48000, 44100}, {22050, 48000}};
    for (auto c : cs) {
        auto y = runTone(c.fr, c.sr, 1000.0, 0.5f, 1.3);
        double amp, db; fitTone(y, c.sr, 1000.0, 4800, amp, db);
        char nm[64]; snprintf(nm, sizeof nm, "1 kHz THD+N %d->%d", c.fr, c.sr);
        gate("2a", nm, db <= -70.0, "%.1f dB, level %.3f dB", db, 20 * std::log10(amp / 0.5));
    }
    {
        auto y = runTone(44100, 48000, 18000.0, 0.5f, 1.3);
        double amp, db; fitTone(y, 48000, 18000.0, 4800, amp, db);
        double lvl = 20 * std::log10(amp / 0.5);
        gate("2b", "18 kHz 44.1->48 within 1 dB", std::fabs(lvl) <= 1.0, "%.2f dB", lvl);
    }
    {
        auto y = runTone(48000, 44100, 23000.0, 0.5f, 1.3);
        double e = 0; size_t n = 44100;
        for (size_t i = 0; i < n; ++i) e += (double)y[4800 + i] * y[4800 + i];
        double db = 20 * std::log10(std::sqrt(e / n) / (0.5 / std::sqrt(2.0)) + 1e-20);
        gate("2c", "23 kHz 48->44.1 rejected", db <= -60.0, "%.1f dB", db);
    }
}

// ---- gate 3 ------------------------------------------------------------------------------------
static void gate3() {
    const int64_t secs = 600, fr = 44100, sr = 48000;
    const int64_t totalIn = secs * fr, totalOut = secs * sr;
    std::vector<float> pat(4410);
    for (size_t i = 0; i < pat.size(); ++i) pat[i] = (float)(0.3 * std::sin(2 * PI * 1000.0 * i / fr));
    Rig r(fr, sr, [&](int64_t n) { return pat[(size_t)(n % 4410)]; }, totalIn + 100000);
    r.p->setPlaying(true);
    std::vector<float> out;
    int64_t worstMs = 0, rendered = 0;
    while (rendered < totalOut) {
        out.clear();
        int n = (int)std::min<int64_t>(960, totalOut - rendered);
        r.block(out, n);
        rendered += n;
        int64_t elapsedMs = rendered * 1000 / sr;  // position is at the next output sample
        worstMs = std::max<int64_t>(worstMs, std::llabs(r.p->positionMs() - elapsedMs));
    }
    int64_t consumed = r.p->positionFrames();
    gate("3", "600 s 44.1->48 consumes exactly 26460000", consumed == totalIn && worstMs <= 1,
         "consumed %lld (delta %lld), worst positionMs error %lld ms", (long long)consumed,
         (long long)(consumed - totalIn), (long long)worstMs);
}

// ---- gate 4 ------------------------------------------------------------------------------------
static bool seekCase(int fr, int sr, int blk, const char* label, float& worstStep, double& worstErr) {
    const int64_t P1 = 100000, P2 = 300000;
    Rig r(fr, sr, signalF, 1000000);
    r.p->beginSeek(P1);
    r.next = P1;
    r.p->setPlaying(true);
    std::vector<float> out;
    r.block(out, blk);                       // applies the first seek
    for (int i = 0; i < 40; ++i) r.block(out, blk);
    const size_t seekAt = out.size();
    const float lastOld = out.back();
    r.p->beginSeek(P2);
    r.next = P2;
    // The producer cannot push into the old, full ring until the consumer applies the seek.
    std::vector<float> o2(blk);
    r.p->render(o2.data(), blk, 1, r.t);     // apply block (nothing new pushed yet: ramp only)
    r.t += blk;
    out.insert(out.end(), o2.begin(), o2.end());
    while (out.size() < seekAt + 4000) r.block(out, blk);
    const int fade = (int)(0.005 * sr + 0.5);
    bool ok = true;
    // (a) first `fade` samples after the seek: the declick ramp from the last old sample, never above it.
    for (int k = 0; k < fade; ++k) {
        float y = out[seekAt + k];
        if (!(y <= lastOld + 1e-6f && y >= -1e-6f)) ok = false;
        if (k > 0 && y > out[seekAt + k - 1] + 1e-7f) ok = false;
    }
    // (b) afterwards the new (negative) region only: any old (positive) sample would be a leak.
    for (size_t k = seekAt + fade; k < out.size(); ++k) if (out[k] > 1e-6f) ok = false;
    // (c) new position exact after the fade-in: out[seekAt + fade + m] = f(P2 + m*fr/sr)
    worstErr = 0;
    const double ratio = (double)fr / sr;
    for (int m = fade + 20; m < 3000; ++m)
        worstErr = std::max(worstErr, std::fabs((double)out[seekAt + fade + m] - signalR((double)P2 + m * ratio)));
    const double tol = (fr == sr) ? 1e-6 : 1.5e-3;
    if (worstErr > tol) ok = false;
    worstStep = maxStep(out, seekAt - 1, seekAt + 4000);
    if (worstStep > 0.01f) ok = false;
    printf("   seek %s: leak/ramp ok=%d step %.5f err %.2e (tol %.0e)\n", label, ok, worstStep, worstErr, tol);
    return ok;
}
static void gate4() {
    float s1, s2, s3; double e1, e2, e3;
    bool a = seekCase(48000, 48000, 192, "48->48 blk192", s1, e1);
    bool b = seekCase(44100, 48000, 192, "44.1->48 blk192", s2, e2);
    bool c = seekCase(44100, 48000, 96, "44.1->48 blk96", s3, e3);
    gate("4", "seek: no old samples, exact, step <= 0.01", a && b && c, "max step %.5f", std::max(s1, std::max(s2, s3)));
}

// ---- gate 5 ------------------------------------------------------------------------------------
static void gate5() {
    bool ok = true; float worst = 0; int64_t frozenMax = 0;
    struct C { int fr, sr; } cs[2] = {{48000, 48000}, {44100, 48000}};
    for (auto c : cs) {
        Rig r(c.fr, c.sr, signalF, 200000);
        r.p->setPlaying(true);
        std::vector<float> out;
        for (int i = 0; i < 20; ++i) r.block(out, 192);
        for (int cycle = 0; cycle < 3; ++cycle) {
            r.p->setPlaying(false);
            for (int i = 0; i < 4; ++i) r.block(out, 192);   // fade-out (240) done within 2 blocks
            int64_t pos = r.p->positionFrames();
            size_t zs = out.size();
            for (int i = 0; i < 10; ++i) {
                r.block(out, 192);
                if (r.p->positionFrames() != pos) ok = false;
            }
            for (size_t k = zs; k < out.size(); ++k) if (out[k] != 0.0f) ok = false;
            frozenMax = std::max(frozenMax, pos);
            r.p->setPlaying(true);
            for (int i = 0; i < 10; ++i) r.block(out, 192);
            if (r.p->positionFrames() <= pos) ok = false;
        }
        float st = maxStep(out, 0, out.size());
        worst = std::max(worst, st);
        if (st > 0.01f) ok = false;
    }
    gate("5", "pause/resume click-free, position frozen", ok, "max step %.5f", worst);
}

// ---- gate 6 ------------------------------------------------------------------------------------
static void gate6() {
    bool ok = true; int64_t worstJump = 0; uint32_t under = 0;
    struct C { int fr, sr; } cs[2] = {{48000, 48000}, {44100, 48000}};
    for (auto c : cs) {
        int64_t caseJump = 0;
        Rig r(c.fr, c.sr, signalF, 100000);
        r.limit = 3000;                      // producer stalls after 3000 frames
        r.p->setPlaying(true);
        std::vector<float> out;
        std::vector<int64_t> pos;
        for (int i = 0; i < 60; ++i) { r.block(out, 192); pos.push_back(r.p->positionFrames()); }
        under = r.p->underruns();
        if (under == 0) ok = false;
        if (pos.back() > 3000) ok = false;
        // after the stall everything is exactly zero and the position is frozen
        size_t tailFrom = out.size() - 20 * 192;
        for (size_t k = tailFrom; k < out.size(); ++k) if (out[k] != 0.0f) ok = false;
        if (pos[pos.size() - 1] != pos[pos.size() - 20]) ok = false;
        int64_t before = pos.back();
        r.limit = 100000;                    // producer resumes
        for (int i = 0; i < 30; ++i) {
            r.block(out, 192);
            int64_t pp = r.p->positionFrames();
            int64_t jump = pp - before; before = pp;
            caseJump = std::max(caseJump, jump);
        }
        worstJump = std::max(worstJump, caseJump);
        if (caseJump > (int64_t)(192.0 * c.fr / c.sr + 2)) ok = false;
        if (r.p->positionFrames() <= pos.back()) ok = false;
    }
    gate("6", "producer stall: zeros, underrun counted, no jump", ok, "underruns %u, worst jump %lld frames/192-block",
         under, (long long)worstJump);
}

// ---- gate 7 ------------------------------------------------------------------------------------
static void gate7() {
    bool ok = true;
    const int fr = 44100, sr = 48000;
    Rig r(fr, sr, [&](int64_t n) { return (float)(0.5 * std::sin(2 * PI * 440.0 * (double)n / fr)); }, 1 << 30);
    r.p->setPlaying(true);
    std::vector<float> rec;
    const int sizes[3] = {96, 192, 1024};
    while (rec.size() < 200000) r.block(rec, sizes[rnd() % 3]);   // more than the history length
    const int64_t hi = (int64_t)rec.size();
    const int64_t lo = hi - (MrPlayer::kHistFrames - MrPlayer::kHistGuard);
    auto expect = [&](int64_t tt) -> float { return (tt >= lo && tt < hi) ? rec[(size_t)tt] : 0.0f; };
    const int Ds[4] = {0, 1, 480, 14400};
    std::vector<float> got(192 * 2), voice(192);
    int checked = 0;
    for (int D : Ds) {
        const int64_t t0 = hi - 192;                     // last rendered block
        r.p->readAt(got.data(), 192, 1, t0 - D);
        for (int i = 0; i < 192; ++i) if (got[i] != expect(t0 - D + i)) ok = false;
        // mixRecord path (voice silent, amplitude below the limiter threshold)
        r.p->setRecordDelayFrames(D);
        for (int k = 0; k < 3; ++k) {                    // let the D crossfade (256 frames) finish
            std::fill(voice.begin(), voice.end(), 0.0f);
            r.p->mixRecord(voice.data(), 192, 1, t0);
        }
        std::fill(voice.begin(), voice.end(), 0.0f);
        r.p->mixRecord(voice.data(), 192, 1, t0);
        for (int i = 0; i < 192; ++i) if (voice[i] != expect(t0 - D + i)) ok = false;
        checked += 2;
    }
    // stereo copy
    r.p->readAt(got.data(), 96, 2, hi - 96 - 480);
    for (int i = 0; i < 96; ++i) if (got[2 * i] != got[2 * i + 1] || got[2 * i] != expect(hi - 96 - 480 + i)) ok = false;
    // out of window: future, before the start, older than the history, straddling both edges
    int64_t probes[] = {hi, hi + 5000, -3000, lo - 5000, hi - 100, lo - 10, 0};
    for (int64_t t0 : probes) {
        r.p->readAt(got.data(), 192, 1, t0);
        for (int i = 0; i < 192; ++i) if (got[i] != expect(t0 + i)) ok = false;
    }
    r.p->readAt(got.data(), 192, 1, hi + 1);
    for (int i = 0; i < 192; ++i) if (got[i] != 0.0f) ok = false;
    gate("7", "readAt/mixRecord(t-D) matches render, out-of-window zeros", ok, "%d D checks, history %d frames",
         checked, MrPlayer::kHistFrames - MrPlayer::kHistGuard);
}

// ---- gate 8 ------------------------------------------------------------------------------------
static void gate8() {
    const float kU = 1.0f / 16777216.0f;     // ramp value of file frame n is (n+1) * 2^-24
    const int64_t kMaxFrame = 16000000;
    std::unique_ptr<MrPlayer> p(new MrPlayer);
    p->prepare(48000);
    p->load(48000, kMaxFrame);
    p->setPlaying(true);
    std::atomic<bool> stop{false};
    std::mutex lm;
    std::vector<int64_t> targets{0};
    std::atomic<int64_t> seeks{0};
    std::thread prod([&] {
        uint32_t s = 777;
        auto rn = [&] { s = s * 1664525u + 1013904223u; return s >> 8; };
        int64_t next = 0;
        auto last = std::chrono::steady_clock::now();
        std::vector<float> tmp(4096);
        while (!stop.load()) {
            auto now = std::chrono::steady_clock::now();
            if (std::chrono::duration_cast<std::chrono::microseconds>(now - last).count() > 300 + (int)(rn() % 4000)) {
                last = now;
                int64_t T = rn() % 10000000;
                { std::lock_guard<std::mutex> g(lm); targets.push_back(T); }
                p->beginSeek(T);
                next = T;
                seeks++;
            }
            int n = std::min(p->freeFrames(), 1 + (int)(rn() % 3000));
            n = (int)std::min<int64_t>(n, kMaxFrame - next);
            if (n <= 0) { std::this_thread::yield(); continue; }
            for (int i = 0; i < n; ++i) tmp[i] = (float)(next + i + 1) * kU;
            int k = p->pushInterleaved(tmp.data(), n, 1);
            next += k;
        }
    });
    struct Run { int64_t start, len; };
    std::vector<Run> runs;
    float prev = -1.0f; int64_t runStart = -1, runLen = 0;
    auto closeRun = [&] { if (runLen >= 64) runs.push_back({runStart, runLen}); runLen = 0; };
    const int sizes[3] = {96, 192, 1024};
    std::vector<float> out(1024);
    int64_t t = 0, frames60 = 60LL * 48000;
    auto t0 = std::chrono::steady_clock::now();
    bool timeout = false;
    while (t < frames60) {
        int n = sizes[rnd() % 3];
        uint32_t u0 = p->underruns();
        p->render(out.data(), n, 1, t);
        t += n;
        for (int i = 0; i < n; ++i) {
            float y = out[i];
            if (y > 0.0f && prev > 0.0f && y == prev + kU) {
                if (runLen == 0) { runStart = (int64_t)std::llround((double)prev * 16777216.0) - 1; runLen = 1; }
                ++runLen;
            } else if (runLen > 0 && y == 0.0f) {
                // underrun zeros inside a run: the run may continue after the gap
                continue;
            } else {
                closeRun();
            }
            if (y != 0.0f) prev = y;
        }
        if (p->underruns() != u0) std::this_thread::yield();
        if (std::chrono::duration_cast<std::chrono::seconds>(std::chrono::steady_clock::now() - t0).count() > 120) { timeout = true; break; }
    }
    closeRun();
    stop = true;
    prod.join();
    // Merge runs separated only by underrun zeros (start == previous end + 1); the rest are breaks.
    bool ok = !timeout;
    int breaks = 0, bad = 0;
    int64_t covered = 0;
    for (size_t i = 0; i < runs.size(); ++i) {
        covered += runs[i].len;
        bool cont = i > 0 && runs[i].start == runs[i - 1].start + runs[i - 1].len;
        if (cont) continue;
        ++breaks;
        bool explained = false;
        std::lock_guard<std::mutex> g(lm);
        for (int64_t T : targets) if (runs[i].start >= T && runs[i].start < T + 800) { explained = true; break; }
        if (!explained) ++bad;
    }
    if (bad) ok = false;
    if (runs.size() < 20 || covered < 100000) ok = false;
    gate("8", "two-thread stress, ramp never reorders", ok,
         "%lld seeks, %zu runs (%lld steady frames), %d segment starts, %d unexplained, underruns %u%s",
         (long long)seeks.load(), runs.size(), (long long)covered, breaks, bad, p->underruns(), timeout ? ", TIMEOUT" : "");
}

// ---- gate 9 ------------------------------------------------------------------------------------
static void gate9() {
    const int fr = 44100, sr = 48000;
    Rig r(fr, sr, [&](int64_t n) { return (float)(0.3 * std::sin(2 * PI * 1000.0 * (double)n / fr)); }, 1 << 30);
    r.p->setPlaying(true);
    std::vector<float> out(192);
    for (int i = 0; i < 200; ++i) { r.fill(); r.p->render(out.data(), 192, 1, r.t); r.t += 192; }
    const int blocks = 20000;
    std::vector<double> us; us.reserve(blocks);
    for (int i = 0; i < blocks; ++i) {
        if ((i & 63) == 0) r.fill();
        auto a = std::chrono::steady_clock::now();
        r.p->render(out.data(), 192, 1, r.t);
        auto b = std::chrono::steady_clock::now();
        r.t += 192;
        us.push_back(std::chrono::duration<double, std::micro>(b - a).count());
    }
    std::sort(us.begin(), us.end());
    double sum = 0; for (double v : us) sum += v;
    gate("9", "CPU per 192-frame block 44.1->48 (reported)", true, "mean %.1f us, p50 %.1f, p99 %.1f, max %.1f us; block budget 4000 us",
         sum / us.size(), us[us.size() / 2], us[us.size() * 99 / 100], us.back());
}


// ---- gates 10-14 -------------------------------------------------------------------------------
static float sigA(int64_t n) { return (float)(0.2 + 0.1 * triReal((double)n)); }          // always > 0.2
static float sigB(int64_t n) { return (float)-triReal((double)n); }                       // always < 0
static double sigBR(double n) { return -triReal(n); }

// B just started playing: out holds only B from its start (no A leak, exact values, exact position).
static bool checkB(const std::vector<float>& out, int fr, int sr, MrPlayer& p, const char* label) {
    const int fade = (int)(0.005 * sr + 0.5);
    const double ratio = (double)fr / sr;
    bool ok = true;
    for (size_t k = 0; k < out.size(); ++k) if (out[k] > 1e-6f) ok = false;   // any A sample is > 0.2
    double worst = 0;
    const size_t n = out.size();
    for (size_t m = fade + 20; m < n; ++m)
        worst = std::max(worst, std::fabs((double)out[m] - sigBR((double)m * ratio)));
    const double tol = (fr == sr) ? 1e-6 : 1.5e-3;
    if (worst > tol) ok = false;
    const int64_t expect = (int64_t)std::floor((double)n * ratio);
    const int64_t pos = p.positionFrames();
    if (std::llabs(pos - expect) > 2) ok = false;
    if (p.state() != MrPlayer::kStatePlaying) ok = false;
    printf("   %s: ok=%d err %.2e (tol %.0e) pos %lld expect %lld state %d\n", label, ok, worst, tol,
           (long long)pos, (long long)expect, p.state());
    return ok;
}

// mode 0: stop mid-file; mode 1: let A end, then stop.
static bool swapCase(int mode, int frA, int frB, int sr, int pausedBlocks) {
    Rig r(frA, sr, sigA, mode ? 6000 : 400000);
    r.p->setPlaying(true);
    std::vector<float> out;
    int guard = 0;
    if (mode) {
        r.fill();
        r.p->markEnd();
        while (r.p->state() != MrPlayer::kStateEnded && guard++ < 400) r.block(out, 192);
        if (r.p->state() != MrPlayer::kStateEnded) return false;
    } else {
        for (int i = 0; i < 30; ++i) r.block(out, 192);
    }
    r.p->setPlaying(false);
    for (int i = 0; i < 4; ++i) r.block(out, 192);          // fade-out done, ring still holds A
    r.next = 0; r.limit = 400000; r.gen = sigB;             // producer stopped; start B
    bool ok = r.p->load(frB, 400000) == MrPlayer::kLoadOk;
    const int fa = r.p->freeFrames();
    if (fa != MrPlayer::kRingFrames) ok = false;
    r.p->prepare(sr);                                       // the call that used to erase the flush
    for (int i = 0; i < pausedBlocks; ++i) r.block(out, 192);
    out.clear();
    for (int i = 0; i < 40; ++i) r.block(out, 192);         // paused: zeros, ring refills with B
    for (float v : out) if (v != 0.0f) ok = false;
    if (r.p->state() != MrPlayer::kStatePaused) ok = false;
    r.p->setPlaying(true);
    out.clear();
    for (int i = 0; i < 40; ++i) r.block(out, 192);
    char nm[96];
    snprintf(nm, sizeof nm, "%s A %d -> B %d @%d, %d paused blocks, freeFrames %d", mode ? "ended" : "playing", frA, frB, sr,
             pausedBlocks, fa);
    return checkB(out, frB, sr, *r.p, nm) && ok;
}
static void gate10_11() {
    struct C { int a, b, sr; } cs[3] = {{48000, 48000, 48000}, {44100, 44100, 48000}, {48000, 44100, 48000}};
    for (int mode = 0; mode < 2; ++mode) {
        bool ok = true;
        for (auto c : cs)
            for (int pb : {0, 3}) ok = swapCase(mode, c.a, c.b, c.sr, pb) && ok;
        gate(mode ? "11" : "10", mode ? "A ended -> stop -> load B -> prepare -> play plays only B"
                                      : "A playing -> stop -> load B -> prepare -> play plays only B",
             ok, "6 cases, freeFrames == %d right after load", MrPlayer::kRingFrames);
    }
}

static void gate12() {
    bool ok = true; long long p1 = 0, p2 = 0;
    struct C { int fr, sr; } cs[2] = {{48000, 48000}, {44100, 48000}};
    for (auto c : cs) {
        const int64_t len = 20000;
        Rig r(c.fr, c.sr, signalF, len);
        r.p->setPlaying(true);
        r.fill();
        r.p->markEnd();
        std::vector<float> out;
        for (int i = 0; i < 130; ++i) r.block(out, 192);
        if (r.p->state() != MrPlayer::kStateEnded) ok = false;
        const int64_t pos = r.p->positionFrames();
        if (c.fr == c.sr ? pos != len : std::llabs(pos - len) > 2) { ok = false; puts("   pos"); }
        if (c.fr == c.sr) p1 = pos; else p2 = pos;
        if (r.p->positionMs() != pos * 1000 / c.fr) { ok = false; puts("   ms"); }
        for (size_t k = out.size() - 5 * 192; k < out.size(); ++k) if (out[k] != 0.0f) { ok = false; puts("   tail"); break; }
        // the resampler zero-pads past the last frame, so the last ~H output samples of a file that ends
        // at a non-zero level ring by a few percent; the end ramp itself is smooth
        if (maxStep(out, 0, out.size()) > 0.05f) ok = false;
        for (int i = 0; i < 5; ++i) r.block(out, 192);
        if (r.p->positionFrames() != pos || r.p->state() != MrPlayer::kStateEnded) ok = false;
    }
    gate("12", "end of track: state Ended, position == length, silence", ok, "pos %lld (48k), %lld (44.1k) of 20000", p1, p2);
}

// The first block after a stream restart that was stopped before its fade-out rendered: the new stream
// starts from silence, so every sample is exactly 0 (no declick from the old stream's last sample).
static bool restartSilent(const std::vector<float>& out, size_t from, const char* label) {
    bool ok = true;
    for (size_t k = from; k < out.size(); ++k) if (out[k] != 0.0f) ok = false;
    if (!ok) printf("   %s: not silent from the first new sample\n", label);
    return ok;
}

static void gate13() {
    bool ok = true;
    Rig r(96000, 48000, signalF, 1000000);                  // exactly 2x: supported
    r.p->setPlaying(true);
    std::vector<float> out;
    for (int i = 0; i < 20; ++i) r.block(out, 192);
    if (r.p->state() != MrPlayer::kStatePlaying) ok = false;
    const float last = out.back();
    const int64_t pos0 = r.p->positionFrames();
    r.p->setPlaying(false);                                 // stopped before the fade-out rendered
    const bool prep = r.p->prepare(44100);                  // 96000 > 2 * 44100: unsupported
    const size_t from = out.size();
    r.block(out, 192);                                      // block 0 after the restart
    if (r.p->positionFrames() != pos0) { ok = false; puts("   position moved in block 0"); }
    ok = restartSilent(out, from, "paused") && ok;
    r.p->setPlaying(true);
    for (int i = 0; i < 19; ++i) r.block(out, 192);
    const int st = r.p->state();
    if (prep || st != MrPlayer::kStateError) ok = false;
    ok = restartSilent(out, from, "play requested") && ok;
    if (last == 0.0f) ok = false;                           // the old stream really ended on a nonzero sample
    const int64_t pos = r.p->positionFrames();
    if (pos != pos0) ok = false;
    r.p->prepare(48000);                                    // back to a usable rate: recovers
    const int st2 = r.p->state();
    out.clear();
    for (int i = 0; i < 20; ++i) r.block(out, 192);
    float peak = 0; for (float v : out) peak = std::max(peak, std::fabs(v));
    if (st2 != MrPlayer::kStatePlaying || peak < 0.05f || r.p->positionFrames() <= pos) ok = false;
    gate("13", "prepare making file unsupported -> Error state, silence from block 0, frozen, recovers", ok,
         "prepare=%d state %d (Error=%d), after recovery state %d peak %.2f", (int)prep, st, MrPlayer::kStateError, st2, peak);
}

static void gate14() {
    bool ok = true;
    Rig r(48000, 48000, sigA, 400000);
    r.p->setPlaying(true);
    std::vector<float> out;
    for (int i = 0; i < 30; ++i) r.block(out, 192);
    r.p->setPlaying(false);
    for (int i = 0; i < 4; ++i) r.block(out, 192);
    r.p->beginSeek(150000);                                 // not applied yet ...
    r.p->load(44100, 400000);                               // ... load B, then C right away
    r.p->prepare(48000);
    r.p->load(48000, 400000);
    r.next = 0; r.limit = 400000; r.gen = sigB;
    const int fa = r.p->freeFrames();
    if (fa != MrPlayer::kRingFrames) ok = false;
    r.p->prepare(48000);
    r.p->setPlaying(true);
    out.clear();
    for (int i = 0; i < 40; ++i) r.block(out, 192);
    ok = checkB(out, 48000, 48000, *r.p, "seek pending, load, prepare, load, prepare, play") && ok;
    // a seek issued after the load still applies
    r.p->beginSeek(100000);
    r.next = 100000;
    out.clear();
    for (int i = 0; i < 40; ++i) r.block(out, 192);
    bool seekOk = r.p->positionFrames() > 100000 && r.p->positionFrames() < 100000 + 40 * 192 + 400;
    printf("   seek after load: pos %lld ok=%d\n", (long long)r.p->positionFrames(), seekOk);
    gate("14", "load after an unapplied seek / double load: newest file from 0, later seek still applies", ok && seekOk);
}

// Streams stopped before the fade-out rendered, then the next session starts (prepare): no MR leaks.
static bool restartCase(int fr, int sr1, int sr2, bool wantPlay) {
    Rig r(fr, sr1, signalF, 1000000);
    r.p->setPlaying(true);
    std::vector<float> out;
    for (int i = 0; i < 20; ++i) r.block(out, 192);
    const float last = out.back();
    const int64_t pos0 = r.p->positionFrames();
    r.p->setPlaying(false);                                 // no render: the fade-out never ran
    r.p->prepare(sr2);
    if (wantPlay) r.p->setPlaying(true);
    const int fade = (int)(0.005 * sr2 + 0.5);
    const size_t from = out.size();
    bool ok = true;
    for (int i = 0; i < 6; ++i) {
        r.block(out, 192);
        if (!wantPlay && r.p->positionFrames() != pos0) ok = false;
    }
    if (std::fabs(last) < 0.05f) ok = false;                // the old stream ended on a clearly nonzero sample
    if (!wantPlay) ok = restartSilent(out, from, "restart") && ok;
    else {                                                  // still playing across the restart: fade in from 0
        if (std::fabs(out[from]) > 0.01f) ok = false;       // first new sample vs 0, not vs the old last sample
        for (int k = 0; k < fade; ++k)                      // never above gain * |signal| (<= 0.9 + resampler ringing)
            if (std::fabs(out[from + k]) > (float)(k + 1) / (float)fade + 2e-2f) ok = false;
        if (r.p->positionFrames() <= pos0) ok = false;
    }
    if (maxStep(out, from + 1, out.size()) > 0.01f) ok = false;   // inside the new stream only
    printf("   %d -> %d @%d->%d %s: ok=%d pos %lld (was %lld)\n", fr, fr, sr1, sr2, wantPlay ? "still playing" : "paused", ok,
           (long long)r.p->positionFrames(), (long long)pos0);
    return ok;
}
static void gate15() {
    bool ok = true;
    ok = restartCase(44100, 48000, 48000, false) && ok;
    ok = restartCase(48000, 48000, 48000, false) && ok;
    ok = restartCase(44100, 48000, 44100, false) && ok;
    ok = restartCase(44100, 48000, 48000, true) && ok;
    gate("15", "stream stopped before the fade-out rendered: no MR in the next session, position frozen", ok);
}

static void gate16() {
    bool ok = true;
    for (int fr : {48000, 44100}) {
        Rig r(fr, 48000, signalF, 1000000);
        r.fill();
        if (r.p->freeFrames() != 0) ok = false;             // full ring, streams stopped (no block ever ran)
        r.p->beginSeek(250000);
        r.next = 250000;
        const int fa = r.p->freeFrames();
        const int64_t pos = r.p->positionFrames();
        if (fa != MrPlayer::kRingFrames || pos != 250000 || r.p->positionMs() != 250000LL * 1000 / fr) ok = false;
        r.p->beginSeek(-5);                                 // negative clamps to 0
        if (r.p->positionFrames() != 0) ok = false;
        r.next = 0;
        r.p->beginSeek(250000);
        r.next = 250000;
        r.fill();                                           // producer refills the whole ring at once
        if (r.p->freeFrames() != 0) ok = false;
        r.p->setPlaying(true);
        std::vector<float> out;
        for (int i = 0; i < 40; ++i) r.block(out, 192);
        const double ratio = (double)fr / 48000;
        double worst = 0;
        for (size_t m = 300; m < out.size(); ++m) worst = std::max(worst, std::fabs((double)out[m] - signalR(250000.0 + (double)m * ratio)));
        if (worst > (fr == 48000 ? 1e-6 : 1.5e-3)) ok = false;
        printf("   %d @48000: free after seek %d, pos %lld, err %.2e\n", fr, fa, (long long)pos, worst);
    }
    gate("16", "seek while stopped: ring released, position published at once", ok, "freeFrames == %d", MrPlayer::kRingFrames);
}

static void endHookLoadB(MrPlayer* p) {
    g_endHook = nullptr;                                    // one shot: the user acts while this block is in flight
    p->load(48000, 400000);
    p->setPlaying(true);
}
static void gate17() {
    bool ok = true;
    Rig r(48000, 48000, sigA, 6000);
    r.p->setPlaying(true);
    r.fill();
    r.p->markEnd();
    std::vector<float> out;
    g_endHook = endHookLoadB;
    int guard = 0;
    while (g_endHook && guard++ < 400) r.block(out, 192);   // A runs out inside a block; the hook loads B
    if (g_endHook) ok = false;
    r.next = 0; r.limit = 400000; r.gen = sigB;             // producer: B
    const int fa = r.p->freeFrames();
    out.clear();
    for (int i = 0; i < 41; ++i) {
        r.block(out, 192);
        if (i == 0 && r.p->state() == MrPlayer::kStateEnded) { ok = false; puts("   state Ended leaked into B"); }
    }
    // A's end ramp and B's declick take at most 2 fades; after that only B (always < 0) and it is playing
    bool leak = false; float lo = 0;
    for (size_t k = 480; k < out.size(); ++k) { if (out[k] > 1e-6f) leak = true; lo = std::min(lo, out[k]); }
    const int64_t pos = r.p->positionFrames();
    if (leak || lo > -0.01f || pos < 41 * 192 - 600 || r.p->state() != MrPlayer::kStatePlaying) ok = false;
    printf("   leak=%d min %.3f pos %lld state %d\n", (int)leak, lo, (long long)pos, r.p->state());
    gate("17", "end of A in flight during load + setPlaying(true): B keeps playing", ok, "freeFrames after load %d", fa);
}

// ---- gate 18 (M3): the engine mixes while loaded() || rendering() ------------------------------
// runDsp keeps the MR branch until the fade/declick after unload() has played out, then drops to the
// original no-MR path. Dropping it on !loaded() alone would cut the fade and click.
static void gate18() {
    bool ok = true;
    // (a) a player that never loaded is idle, also after a rendered block
    {
        MrPlayer p; p.prepare(48000);
        float b[192];
        p.render(b, 192, 1, 0);
        if (p.loaded() || p.rendering()) { ok = false; puts("   idle player not idle"); }
    }
    // (b)/(c): unload while sounding, with the stream running (b) and stopped before the fade (c)
    for (int mode = 0; mode < 2; ++mode) {
        Rig r(48000, 48000, sigA, 100000);
        r.p->setPlaying(true);
        std::vector<float> out;
        for (int i = 0; i < 30; ++i) r.block(out, 192);
        const float before = out.back();
        r.p->unload();
        if (mode == 1) r.p->prepare(48000);                 // stream stopped and restarted
        std::vector<float> tail;
        int activeBlocks = 0;
        while ((r.p->loaded() || r.p->rendering()) && activeBlocks < 10) {
            tail.resize(tail.size() + 192);
            r.p->render(tail.data() + tail.size() - 192, 192, 1, r.t);
            r.t += 192;
            ++activeBlocks;
        }
        // running: the unload fade continues from the last sample. Restarted: the new stream starts from
        // silence, the first new sample is measured against 0 (not against the old stream's last sample).
        const float ref = mode ? 0.0f : before;
        float worst = std::fabs(tail.empty() ? 1.0f : tail[0] - ref);
        for (size_t i = 1; i < tail.size(); ++i) worst = std::max(worst, std::fabs(tail[i] - tail[i - 1]));
        std::vector<float> after(192);
        r.p->render(after.data(), 192, 1, r.t);             // what a bypassed engine would no longer render
        float mx = 0; for (float v : after) mx = std::max(mx, std::fabs(v));
        const bool good = before > 0.2f && activeBlocks >= 1 && activeBlocks <= 3 && worst <= 0.01f &&
                          tail.back() == 0.0f && mx == 0.0f && !r.p->rendering() && r.p->state() == MrPlayer::kStateNone;
        printf("   %s: last %.3f, %d active block(s), max step %.5f, silent afterwards %d\n",
               mode ? "stream restarted" : "running", before, activeBlocks, worst, (int)(mx == 0.0f));
        if (!good) ok = false;
    }
    // (d) blocks skipped while idle: the history window restarts at the next render, the gap reads as zeros
    {
        Rig r(48000, 48000, sigA, 100000);
        r.p->setPlaying(true);
        std::vector<float> out;
        for (int i = 0; i < 10; ++i) r.block(out, 192);
        r.p->unload();
        while (r.p->loaded() || r.p->rendering()) { r.p->render(out.data(), 192, 1, r.t); r.t += 192; }
        const int64_t gapStart = r.t;
        r.t += 20000;                                       // idle blocks: the engine never calls render
        r.p->load(48000, 100000);
        r.p->setPlaying(true);
        r.next = 0;
        std::vector<float> o2;
        for (int i = 0; i < 10; ++i) r.block(o2, 192);
        std::vector<float> gap(192, 1.0f);
        r.p->readAt(gap.data(), 192, 1, gapStart + 5000);
        float mg = 0; for (float v : gap) mg = std::max(mg, std::fabs(v));
        std::vector<float> live(192, 0.0f);
        r.p->readAt(live.data(), 192, 1, r.t - 192);
        bool same = true;
        for (int i = 0; i < 192; ++i) if (live[i] != o2[o2.size() - 192 + i]) same = false;
        if (mg != 0.0f || !same) { ok = false; printf("   gap max %.3f, history matches render %d\n", mg, (int)same); }
    }
    gate("18", "engine branch loaded()||rendering(): unload fade plays out, then idle; idle gaps read as zeros", ok);
}

// ---- gate 19 (M3 review): recording delay D ---------------------------------------------------
// The engine freezes D while a recording runs (setRecordDelayFrames(d, frozen = true) is refused) and
// otherwise moves it through mixRecord's crossfade. The recording of a sine must have no step above the
// sine's own max step (plus the crossfade's own slope), the naive jump must clearly exceed it.
static void gate19() {
    bool ok = true;
    const int sr = 48000;
    const double amp = 0.5, f0 = 440.0;
    const float sineMax = (float)(amp * 2.0 * PI * f0 / sr);
    Rig r(sr, sr, [&](int64_t n) { return (float)(amp * std::sin(2.0 * PI * f0 * (double)n / sr)); }, 1 << 30);
    r.p->setPlaying(true);
    r.p->setRecordDelayFrames(480);
    std::vector<float> live, rec;           // live[t] = MR output at stream time t, rec[t] = recorded MR
    auto step = [&](float g0, float g1) {
        std::vector<float> v(192, 0.0f);
        const int64_t t0 = r.t;
        r.block(live, 192);
        r.p->mixRecord(v.data(), 192, 1, t0, g0, g1);
        rec.insert(rec.end(), v.begin(), v.end());
    };
    auto expectAt = [&](int64_t tt, int D) -> float { return (tt - D >= 0) ? live[(size_t)(tt - D)] : 0.0f; };
    for (int i = 0; i < 40; ++i) step(1.0f, 1.0f);
    // (a) recording running: the change is refused, the recording stays at D = 480 without a discontinuity
    const size_t a0 = rec.size();
    const bool refused = !r.p->setRecordDelayFrames(1237, true);
    for (int i = 0; i < 30; ++i) step(1.0f, 1.0f);
    float stepA = maxStep(rec, a0, rec.size());
    bool exactA = true;
    for (size_t k = a0; k < rec.size(); ++k) if (std::fabs(rec[k] - expectAt((int64_t)k, 480)) > 1e-6f) exactA = false;
    if (!refused || !exactA || stepA > sineMax * 1.02f) ok = false;
    // negative control: switching the read position at once (what an unfrozen D does) is far above the bound
    float naive = 0;
    for (size_t k = a0; k < a0 + 192; ++k) naive = std::max(naive, std::fabs(expectAt((int64_t)k, 1237) - expectAt((int64_t)k - 1, 480)));
    if (naive < 3.0f * sineMax) ok = false;
    // (b) not recording: D moves through the crossfade, max step within the sine bound (+ crossfade slope)
    const size_t b0 = rec.size();
    const bool applied = r.p->setRecordDelayFrames(1237, false);
    for (int i = 0; i < 30; ++i) step(1.0f, 1.0f);
    float stepB = maxStep(rec, b0, rec.size());
    const float boundB = sineMax + 2.0f * (float)amp / MrPlayer::kRecFade + 1e-4f;
    bool settled = true;                     // after the crossfade the read position is exactly t - 1237
    for (size_t k = b0 + MrPlayer::kRecFade + 1; k < rec.size(); ++k)
        if (std::fabs(rec[k] - expectAt((int64_t)k, 1237)) > 1e-6f) settled = false;
    if (!applied || !settled || stepB > boundB) ok = false;
    // (c) master gain ramp across a block: g0 -> g1 linear, continuous with the neighbours
    const size_t c0 = rec.size();
    step(1.0f, 0.5f);
    step(0.5f, 0.5f);
    bool gainOk = true;
    for (int f = 0; f < 192; ++f)
        if (std::fabs(rec[c0 + f] - expectAt((int64_t)(c0 + f), 1237) * (1.0f - 0.5f * (float)(f + 1) / 192.0f)) > 1e-6f) gainOk = false;
    for (int f = 0; f < 192; ++f)
        if (std::fabs(rec[c0 + 192 + f] - 0.5f * expectAt((int64_t)(c0 + 192 + f), 1237)) > 1e-6f) gainOk = false;
    if (!gainOk || maxStep(rec, c0 - 1, rec.size()) > sineMax * 1.02f) ok = false;
    printf("   frozen: refused=%d exact=%d step %.5f | crossfade: step %.5f (bound %.5f), settled=%d | naive jump %.4f | sine max %.5f | gain ramp ok=%d\n",
           (int)refused, (int)exactA, stepA, stepB, boundB, (int)settled, naive, sineMax, (int)gainOk);
    gate("19", "recording D: frozen while recording, crossfaded outside, master ramp", ok);
}

// ---- gate 20 (M3 re-review): D retargeted while a crossfade is still running -------------------
// 440 Hz sine, D 480 -> 1237, then 64 frames later (the 256-frame fade is only 1/4 done) 1237 -> 2000.
// The recording must stay click-free: max step within 1.2x the sine's own max step, and it settles
// exactly on D = 2000. (Restarting the fade from the old target jumps by up to a quarter of the
// difference between the two read positions.)
static void gate20() {
    const int sr = 48000;
    const double amp = 0.5, f0 = 440.0;
    const float sineMax = (float)(amp * 2.0 * PI * f0 / sr);
    Rig r(sr, sr, [&](int64_t n) { return (float)(amp * std::sin(2.0 * PI * f0 * (double)n / sr)); }, 1 << 30);
    r.p->setPlaying(true);
    r.p->setRecordDelayFrames(480);
    std::vector<float> live, rec;
    auto step = [&]() {
        std::vector<float> v(64, 0.0f);
        const int64_t t0 = r.t;
        r.block(live, 64);
        r.p->mixRecord(v.data(), 64, 1, t0);
        rec.insert(rec.end(), v.begin(), v.end());
    };
    for (int i = 0; i < 120; ++i) step();
    const size_t b0 = rec.size();
    r.p->setRecordDelayFrames(1237);
    step();
    r.p->setRecordDelayFrames(2000);
    for (int i = 0; i < 30; ++i) step();
    const float st = maxStep(rec, b0 - 1, rec.size());
    bool settled = true;
    for (size_t k = b0 + 2 * MrPlayer::kRecFade + 64; k < rec.size(); ++k)
        if (std::fabs(rec[k] - live[k - 2000]) > 1e-6f) settled = false;
    const bool ok = st <= sineMax * 1.2f && settled;
    gate("20", "D retargeted mid-crossfade: click-free, settles on the last D", ok,
         "max step %.5f vs sine %.5f (%.2fx), settled=%d", st, sineMax, st / sineMax, (int)settled);
}

// ---- gate 21 (waveform round 8, item 6): the end of what a seek left, reached after the seek ----
// The transports read endCount() right after beginSeek(): an end counted later is an end of what the
// seek started (the song is over: a new length is not a reason to seek again, "ended" goes to the UI).
// A block that began before the seek and runs into the end of the old audio after it must not count.
static uint32_t g_endsAtSeek = 0;
static void endHookSeek(MrPlayer* p) {
    g_endHook = nullptr;                                    // one shot: the producer seeks while this block is in flight
    p->beginSeek(20000);
    g_endsAtSeek = p->endCount();
}
static void gate21() {
    bool ok = true;
    const int64_t len = 2 * kHalf;                          // signalF: > 0 in the first half, < 0 in the second
    Rig r(48000, 48000, signalF, len);
    r.p->setPlaying(true);
    std::vector<float> out;
    for (int i = 0; i < 10; ++i) r.block(out, 192);
    r.p->beginSeek(len - 6000);                             // the last 6000 frames, then the end
    r.next = len - 6000;
    r.fill();
    r.p->markEnd();
    g_endsAtSeek = 99;
    g_endHook = endHookSeek;
    int guard = 0;
    while (g_endHook && guard++ < 400) r.block(out, 192);   // they run out inside a block; the hook seeks to 20000
    if (g_endHook) ok = false;
    g_endHook = nullptr;
    const uint32_t counted = r.p->endCount();
    const int stateAfter = r.p->state();
    r.next = 20000;                                         // producer: the audio of the new position
    out.clear();
    bool endedSeen = false;
    for (int i = 0; i < 41; ++i) {
        r.block(out, 192);
        if (r.p->state() != MrPlayer::kStatePlaying) endedSeen = true;
    }
    // the end ramp of the old audio and the declick of the seek take at most 2 fades; then only the new
    // position (always > 0), and it is playing
    bool leak = false; float hi = 0;
    for (size_t k = 480; k < out.size(); ++k) { if (out[k] < -1e-6f) leak = true; hi = std::max(hi, out[k]); }
    const int64_t pos = r.p->positionFrames();
    if (g_endsAtSeek != 0 || counted != 0 || r.p->endCount() != 0 || stateAfter == MrPlayer::kStateEnded || endedSeen) ok = false;
    if (leak || hi < 0.01f || pos < 20000 + 41 * 192 - 600 || pos > 20000 + 41 * 192) ok = false;
    printf("   in flight: ends at seek %u, after %u, state %d, leak=%d max %.3f pos %lld\n",
           g_endsAtSeek, r.p->endCount(), stateAfter, (int)leak, hi, (long long)pos);
    // the end of what a seek started is counted, once
    r.p->beginSeek(len - 6000);
    r.next = len - 6000;
    r.fill();
    r.p->markEnd();
    for (int i = 0; i < 60; ++i) r.block(out, 192);
    const uint32_t afterSeek = r.p->endCount();
    if (afterSeek != 1 || r.p->state() != MrPlayer::kStateEnded || r.p->positionFrames() != len) ok = false;
    // and so is the end of a file loaded after the seeks (the load takes the seek generation over)
    r.p->load(48000, 6000);
    r.p->setPlaying(true);
    r.next = 0; r.limit = 6000; r.gen = sigA;
    r.fill();
    r.p->markEnd();
    for (int i = 0; i < 60; ++i) r.block(out, 192);
    const uint32_t afterLoad = r.p->endCount();
    if (afterLoad != 2 || r.p->state() != MrPlayer::kStateEnded) ok = false;
    gate("21", "end of the old audio in flight during beginSeek: not counted, the new position plays", ok,
         "ends: %u after the seek's own end, %u after a load's", afterSeek, afterLoad);
}

int main() {
    gate1(); gate2(); gate3(); gate4(); gate5(); gate6(); gate7(); gate8(); gate9();
    gate10_11(); gate12(); gate13(); gate14(); gate15(); gate16(); gate17(); gate18(); gate19(); gate20();
    gate21();
    printf(g_fail ? "FAILED: %d gate(s)\n" : "ALL PASS\n", g_fail);
    return g_fail ? 1 : 0;
}
