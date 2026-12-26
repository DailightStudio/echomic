// Checks of the Bluetooth round-trip measurement (delay_probe.h).
// Run: SRC=delay_probe_sim.cpp sh tools/dsp_sim/run.sh   (CI builds it with the host clang++)
// Each run is one whole measurement: probe -> loop (delay, gain, reflections) + background -> probe.
// 44.1 and 48 kHz, block sizes 192, 97 and 480, SEEDS runs per cell, in up to 4 forked processes.
// Level = chirp rms at the mic (direct path) over background rms. L = true round trip.
//  1. Clean path, L 30-590 ms, mono and stereo: always accepted, error <= 2 ms.
//  2. Level -12 dB (white noise, singing, chords with drums): >= 95% accepted, none > 10 ms wrong.
//  3. As 2 with six reflections 2-60 ms late, gains up to +-0.9: >= 90% accepted, <= 1% wrong.
//  4. No path, the three backgrounds and digital silence (1200 runs each): 0 accepted.
//  5. First chirp lost: >= 95% accepted. First two lost: never wrong.
//  6. L 620-1200 ms, clean and at -12 dB: 0 accepted.
//  7. Output is exactly the five chirps (zero elsewhere, peak <= 0.1, no NaN); cancel() works.
//  8. Time of one analyse() (printed).
//  9. L 601-760 ms with reflections, clean and at -12 dB (1200 runs each): at most 3 of 4800 accepted.
// 10. A chirp cut by cancel() is ramped to zero over 5 ms, also when finish() and start() follow at once.
// 11. cancel() during analyse() ends it: median wait under 10 ms.
// Exit code != 0 if any gate fails.
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <limits>
#include <new>
#include <random>
#include <sys/mman.h>
#include <sys/wait.h>
#include <thread>
#include <time.h>
#include <unistd.h>
#include <vector>
#include "delay_probe.h"

static const int kRates[] = {44100, 48000};
static const int kBlocks[] = {192, 97, 480};
static const int SEEDS = 200;

static int g_fail = 0;
static void gate(int n, const char* name, bool ok, const char* fmt = "", ...) {
    printf("gate %d %s: %s", n, name, ok ? "PASS" : "FAIL");
    if (fmt[0]) { va_list a; va_start(a, fmt); printf(" ("); vprintf(fmt, a); printf(")"); va_end(a); }
    puts(""); if (!ok) ++g_fail;
}

enum Bg { kSilence = -1, kWhite, kSinging, kMusic, kBgCount };
static const char* kBgName[] = {"white", "singing", "music"};
static const double kBgSeconds = 30.0;
static std::vector<float> g_bg[2][kBgCount];  // per rate, unit rms

static void unitRms(std::vector<float>& v) {
    double e = 0;
    for (float x : v) e += (double)x * x;
    const float s = (float)(1.0 / std::sqrt(e / v.size()));
    for (float& x : v) x *= s;
}

static void makeBackgrounds(int ri) {
    const int sr = kRates[ri];
    const size_t n = (size_t)(kBgSeconds * sr);
    std::mt19937 rng(1234 + ri);
    std::uniform_real_distribution<float> u(-1.f, 1.f), u01(0.f, 1.f);
    const double tau = 6.283185307179586;

    g_bg[ri][kWhite].resize(n);
    for (float& x : g_bg[ri][kWhite]) x = u(rng);

    // Singing: random notes of 0.25-0.8 s, 14 harmonics, vibrato, a short breath between notes.
    std::vector<float>& v = g_bg[ri][kSinging];
    v.assign(n, 0.f);
    static const double notes[] = {196, 220, 247, 262, 294, 330, 349, 392, 440};
    for (size_t at = 0; at < n;) {
        const size_t len = (size_t)((0.25 + 0.55 * u01(rng)) * sr);
        const double f0 = notes[rng() % 9];
        double ph = 0;
        for (size_t i = 0; i < len && at + i < n; ++i) {
            ph += tau * f0 * (1 + 0.012 * std::sin(tau * 5.5 * i / sr)) / sr;
            double s = 0;
            for (int h = 1; h <= 14; ++h) s += std::sin(h * ph) / h;
            v[at + i] = (float)(s * std::min(1.0, 8.0 * std::sin(0.5 * tau * i / len)));
        }
        at += len + (size_t)(0.08 * u01(rng) * sr);
    }

    // Chords with drums, 120 bpm: a new chord every bar, kick 1 and 3, snare 2 and 4, hat on eighths.
    std::vector<float>& m = g_bg[ri][kMusic];
    m.assign(n, 0.f);
    static const double chords[4][4] = {
        {130.8, 261.6, 329.6, 392.0}, {98.0, 246.9, 293.7, 392.0}, {110.0, 261.6, 329.6, 440.0}, {87.3, 261.6, 349.2, 440.0}};
    const size_t bar = (size_t)sr * 2, beat = (size_t)sr / 2, eighth = (size_t)sr / 4;
    float prev = 0.f;
    for (size_t i = 0; i < n; ++i) {
        const double t = (double)i / sr;
        double s = 0;
        for (double f : chords[(i / bar) % 4])
            for (int h = 1; h <= 6; ++h) s += std::sin(tau * f * h * t) / (h * h);
        const double tb = (double)(i % beat) / sr, te = (double)(i % eighth) / sr;
        const float w = u(rng);
        if ((i / beat) % 2 == 0) s += 3.0 * std::sin(tau * (50 * tb + 70 * 0.03 * (1 - std::exp(-tb / 0.03)))) * std::exp(-tb / 0.12);
        else s += (1.6 * w + std::sin(tau * 190 * tb)) * std::exp(-tb / 0.07);
        s += 0.9 * (w - prev) * std::exp(-te / 0.015);
        prev = w;
        m[i] = (float)s;
    }
    for (int b = 0; b < kBgCount; ++b) unitRms(g_bg[ri][b]);
}

// Rms of one chirp as delay_probe.h emits it: Hann-windowed sine, peak 0.1.
static const double kChirpRms = 0.1 * std::sqrt(0.375 * 0.5);
static const int kStartMs[] = {600, 1300, 2070, 2800, 3610}, kEndMs = 4290, kChirpMs = 80, kFadeMs = 5;
static int msToFrames(int sr, int ms) { return (int)((long long)sr * ms / 1000); }

struct Trial {
    int ri, block, channels, bg;
    bool path, reflections;
    int lost;               // this many chirps, from the first, never reach the mic
    double minMs, maxMs;    // range of L
    uint32_t seed;
};
struct Res { double est, truth; };

static Res run(const Trial& t) {
    const int sr = kRates[t.ri];
    std::mt19937 rng(t.seed);
    std::uniform_real_distribution<double> u01(0.0, 1.0);
    double L = t.minMs + (t.maxMs - t.minMs) * u01(rng);
    if (t.seed % 1000 == 0) L = t.minMs;  // the ends of the range are always tried
    if (t.seed % 1000 == 1) L = t.maxMs;
    const int delay = (int)std::lround(L * sr / 1000.0);
    const double g = (rng() & 1 ? -1.0 : 1.0) * std::pow(10.0, -u01(rng));  // 0 to -20 dB, either polarity

    struct Tap { int d; float g; };
    std::vector<Tap> taps;
    if (t.path) {
        taps.push_back({delay, (float)g});
        if (t.reflections)
            for (int i = 0; i < 6; ++i) {
                const int late = (int)std::lround((2 + 58 * u01(rng)) * sr / 1000.0);
                taps.push_back({delay + late, (float)(g * 0.9 * (2 * u01(rng) - 1))});
            }
    }
    const float bgGain = t.bg == kSilence ? 0.f : (float)(kChirpRms * std::fabs(g) * std::pow(10.0, 12.0 / 20));
    const float* bg = t.bg == kSilence ? nullptr : g_bg[t.ri][t.bg].data();

    DelayProbe p;
    p.prepare(sr);
    p.start();
    const int total = msToFrames(sr, kEndMs) + t.block;
    const int lostEnd = t.lost ? msToFrames(sr, kStartMs[t.lost - 1] + kChirpMs) : 0;
    const size_t off = bg ? rng() % (g_bg[t.ri][0].size() - total) : 0;
    std::vector<float> sent((size_t)total, 0.f), mic((size_t)t.block * t.channels), out(mic.size());
    for (int pos = 0; p.state() == DelayProbe::kRunning && pos + t.block <= total; pos += t.block) {
        for (int f = 0; f < t.block; ++f) {
            const int n = pos + f;
            float s = bg ? bgGain * bg[off + n] : 0.f;
            for (const Tap& k : taps)  // every delay is at least 30 ms, so those frames are already sent
                if (n >= k.d && n - k.d >= lostEnd) s += k.g * sent[n - k.d];
            for (int c = 0; c < t.channels; ++c) mic[f * t.channels + c] = s;
        }
        std::fill(out.begin(), out.end(), 0.f);
        p.process(mic.data(), out.data(), t.block, t.channels);
        for (int f = 0; f < t.block; ++f) sent[pos + f] = out[f * t.channels];
    }
    Res r{p.analyse(), delay * 1000.0 / sr};
    if (p.state() != DelayProbe::kCaptured) { puts("a probe run did not finish"); _exit(3); }
    return r;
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
            for (int i; (i = next->fetch_add(1)) < n;) job(i, out + (size_t)i * width);
            fflush(stdout);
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

struct Tally {
    int runs = 0, accepted = 0, wrong = 0;  // wrong: accepted and more than 10 ms off
    double maxErr = 0;
    void add(const Res& r) {
        ++runs;
        if (r.est < 0) return;
        ++accepted;
        const double e = std::fabs(r.est - r.truth);
        maxErr = std::max(maxErr, e);
        if (e > 10) ++wrong;
    }
    void add(const Tally& t) {
        runs += t.runs; accepted += t.accepted; wrong += t.wrong; maxErr = std::max(maxErr, t.maxErr);
    }
    double pct(int k) const { return runs ? 100.0 * k / runs : 0; }
};

// SEEDS runs of `shape` in every rate x block cell; one Tally per cell, printed, in rate-major order.
static std::vector<Tally> cells(const char* label, Trial shape, int seeds = SEEDS) {
    static uint32_t base = 0;
    base += 1000000;
    std::vector<Trial> trials;
    for (int ri = 0; ri < 2; ++ri)
        for (int bi = 0; bi < 3; ++bi)
            for (int s = 0; s < seeds; ++s) {
                Trial t = shape;
                t.ri = ri; t.block = kBlocks[bi];
                if (shape.channels == 0) t.channels = 1 + s % 2;
                t.seed = base + (uint32_t)(ri * 3 + bi) * 1000 + s;
                trials.push_back(t);
            }
    const std::vector<double> v = parallel((int)trials.size(), 2, [&](int i, double* out) {
        const Res r = run(trials[i]);
        out[0] = r.est; out[1] = r.truth;
    });
    std::vector<Tally> out(6);
    for (size_t i = 0; i < trials.size(); ++i) out[i / seeds].add(Res{v[2 * i], v[2 * i + 1]});
    for (int ri = 0; ri < 2; ++ri) {
        printf("  %-28s %5d Hz", label, kRates[ri]);
        for (int bi = 0; bi < 3; ++bi) {
            const Tally& t = out[ri * 3 + bi];
            printf(" | blk %3d: %5.1f%% acc %d wrong %.2f ms max", kBlocks[bi], t.pct(t.accepted), t.wrong, t.maxErr);
        }
        puts("");
    }
    return out;
}

static Trial shape(int bg, bool path = true, bool reflections = false, int lost = 0, double minMs = 30, double maxMs = 590) {
    return Trial{0, 0, 1, bg, path, reflections, lost, minMs, maxMs, 0};
}

static void cleanPath() {
    Trial s = shape(kSilence);
    s.channels = 0;  // mono and stereo by turns
    Tally all;
    for (const Tally& t : cells("clean", s)) all.add(t);
    gate(1, "clean path: always accepted, error <= 2 ms", all.accepted == all.runs && all.maxErr <= 2.0,
         "%d/%d accepted, max error %.3f ms", all.accepted, all.runs, all.maxErr);
}

static void noisy(int n, bool reflections, double minAccept, double maxWrongPct) {
    bool ok = true;
    Tally all;
    double worstAcc = 100, worstWrong = 0;
    for (int bg = 0; bg < kBgCount; ++bg) {
        char label[64];
        snprintf(label, sizeof label, "%s%s", kBgName[bg], reflections ? " + reflections" : "");
        for (const Tally& t : cells(label, shape(bg, true, reflections))) {
            all.add(t);
            worstAcc = std::min(worstAcc, t.pct(t.accepted));
            worstWrong = std::max(worstWrong, t.pct(t.wrong));
            ok = ok && t.pct(t.accepted) >= minAccept && t.pct(t.wrong) <= maxWrongPct;
        }
    }
    gate(n, reflections ? "-12 dB with reflections: >= 90% accepted, <= 1% wrong"
                        : "-12 dB: >= 95% accepted, none > 10 ms wrong",
         ok, "%d runs, %.1f%% accepted, %d wrong; worst cell %.1f%% accepted, %.2f%% wrong",
         all.runs, all.pct(all.accepted), all.wrong, worstAcc, worstWrong);
}

static void noPath() {
    Tally all;
    for (int bg = kSilence; bg < kBgCount; ++bg) {
        char label[64];
        snprintf(label, sizeof label, "no path, %s", bg == kSilence ? "silence" : kBgName[bg]);
        for (const Tally& t : cells(label, shape(bg, false))) all.add(t);
    }
    gate(4, "no acoustic path: 0 accepted", all.accepted == 0, "%d of %d accepted", all.accepted, all.runs);
}

static void lostChirps() {
    bool ok = true;
    Tally one, two;
    for (int lost = 1; lost <= 2; ++lost)
        for (int bg = 0; bg < kBgCount; ++bg) {
            char label[64];
            snprintf(label, sizeof label, "%d lost, %s", lost, kBgName[bg]);
            for (const Tally& t : cells(label, shape(bg, true, false, lost))) {
                (lost == 1 ? one : two).add(t);
                ok = ok && (lost == 1 ? t.pct(t.accepted) >= 95 : t.wrong == 0);
            }
        }
    gate(5, "lost chirps: one -> >= 95% accepted, two -> never wrong", ok,
         "one: %.1f%% accepted, %d wrong; two: %d/%d accepted, %d wrong",
         one.pct(one.accepted), one.wrong, two.accepted, two.runs, two.wrong);
}

static void tooLate() {
    Tally all;
    for (int bg = kSilence; bg < kBgCount; ++bg) {
        char label[64];
        snprintf(label, sizeof label, "L 620-1200, %s", bg == kSilence ? "clean" : kBgName[bg]);
        for (const Tally& t : cells(label, shape(bg, true, false, 0, 620, 1200))) all.add(t);
    }
    gate(6, "L 620-1200 ms: 0 accepted", all.accepted == 0, "%d of %d accepted", all.accepted, all.runs);
}

// Just past the usable range a reflection can fall inside it; gate 6 has none and cannot see that.
static void tooLateReflections() {
    Tally all;
    for (int bg = kSilence; bg < kBgCount; ++bg) {
        char label[64];
        snprintf(label, sizeof label, "L 601-760 + refl, %s", bg == kSilence ? "clean" : kBgName[bg]);
        for (const Tally& t : cells(label, shape(bg, true, true, 0, 601, 760))) all.add(t);
    }
    gate(9, "L 601-760 ms with reflections: at most 3 of 4800 accepted", all.runs == 4800 && all.accepted <= 3,
         "%d of %d accepted, %d of them > 10 ms wrong", all.accepted, all.runs, all.wrong);
}

static void output() {
    long bad = 0;
    float peak = 0;
    for (int sr : kRates)
        for (int bl : kBlocks)
            for (int ch : {1, 2}) {
                DelayProbe p;
                p.prepare(sr);
                const int end = msToFrames(sr, kEndMs), chirp = msToFrames(sr, kChirpMs);
                std::vector<float> mic((size_t)bl * ch, 0.01f), out(mic.size());
                // One whole measurement: non-zero only inside the chirps, same value on every channel.
                p.start();
                int sounding[5] = {};
                for (int pos = 0; pos < end + 4 * bl; pos += bl) {
                    std::fill(out.begin(), out.end(), 0.f);
                    const float gain = p.process(mic.data(), out.data(), bl, ch);
                    if (gain != (pos + bl >= end ? 1.f : 0.f)) ++bad;
                    for (int f = 0; f < bl; ++f) {
                        const float x = out[f * ch];
                        int in = -1;
                        for (int c = 0; c < 5; ++c) {
                            const int n = pos + f - msToFrames(sr, kStartMs[c]);
                            if (n >= 0 && n < chirp) in = c;
                        }
                        if (!std::isfinite(x) || (in < 0 && x != 0.f) || out[f * ch + ch - 1] != x) ++bad;
                        if (in >= 0 && x != 0.f) ++sounding[in];
                        peak = std::max(peak, std::fabs(x));
                    }
                }
                for (int c = 0; c < 5; ++c)
                    if (sounding[c] < chirp * 9 / 10) ++bad;
                if (p.state() != DelayProbe::kCaptured) ++bad;
                p.finish();
                // cancel() in the lead-in, inside a chirp, between chirps, and after the capture.
                for (int atMs : {100, 1340, 1700, 3000, kEndMs + 100}) {
                    p.start();
                    int pos = 0;
                    for (; pos < msToFrames(sr, atMs); pos += bl) p.process(mic.data(), out.data(), bl, ch);
                    p.cancel();
                    const int quiet = pos + msToFrames(sr, kFadeMs);  // a cut chirp fades out (gate 10)
                    for (; pos < end + bl; pos += bl) {
                        std::fill(out.begin(), out.end(), 0.f);
                        if (p.process(mic.data(), out.data(), bl, ch) != 1.f) ++bad;
                        for (int f = 0; f < bl; ++f)
                            if (pos + f >= quiet && (out[f * ch] != 0.f || out[f * ch + ch - 1] != 0.f)) ++bad;
                    }
                    if (p.state() != DelayProbe::kCancelled || p.analyse() != -1.0) ++bad;
                    p.start();  // ignored until finish()
                    if (p.state() != DelayProbe::kCancelled) ++bad;
                    p.finish();
                }
                // A NaN mic must not produce a NaN result.
                std::fill(mic.begin(), mic.end(), std::numeric_limits<float>::quiet_NaN());
                p.start();
                for (int pos = 0; pos < end; pos += bl) p.process(mic.data(), out.data(), bl, ch);
                if (p.analyse() != -1.0) ++bad;
            }
    gate(7, "output: chirps only, peak <= 0.1, no NaN, cancel stops them", bad == 0 && peak <= 0.1f && peak > 0.09f,
         "%ld bad, peak %.5f", bad, peak);
}

static void timing() {
    for (int ri = 0; ri < 2; ++ri) {
        const int sr = kRates[ri], bl = 192, end = msToFrames(sr, kEndMs);
        DelayProbe p;
        p.prepare(sr);
        p.start();
        std::vector<float> mic(bl), out(bl);
        for (int pos = 0; pos < end; pos += bl) {
            for (int f = 0; f < bl; ++f) mic[f] = 0.1f * g_bg[ri][kWhite][pos + f];
            p.process(mic.data(), out.data(), bl, 1);
        }
        const auto t0 = std::chrono::steady_clock::now();
        double sum = 0;
        for (int i = 0; i < 20; ++i) sum += p.analyse();
        const double ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count() / 20;
        printf("gate 8 analyse() at %d Hz: %.1f ms%s\n", sr, ms, sum > 0 ? "" : " (rejected)");
    }
}

// What is left of a measurement cancelled at `at`: the reference output ramped to zero over the fade.
// restart: 0 = none, 1 = finish() + start() before the next block, 2 = one block of the fade first.
// The new run must then put out its own chirps, on top of the fade and afterwards.
static void cutFade() {
    long bad = 0;
    int cuts = 0;
    for (int sr : kRates)
        for (int bl : kBlocks)
            for (int ch : {1, 2}) {
                DelayProbe p;
                p.prepare(sr);
                const int end = msToFrames(sr, kEndMs), fade = msToFrames(sr, kFadeMs);
                std::vector<float> mic((size_t)bl * ch, 0.f), out(mic.size()), ref((size_t)end + bl, 0.f);
                const auto block = [&] {
                    std::fill(out.begin(), out.end(), 0.f);
                    p.process(mic.data(), out.data(), bl, ch);
                };
                p.start();
                for (int pos = 0; pos < end; pos += bl) {
                    block();
                    for (int f = 0; f < bl; ++f) ref[pos + f] = out[f * ch];
                }
                p.finish();
                for (int atMs : {603, 1340, 2110, 3660})
                    for (int restart = 0; restart < 3; ++restart) {
                        if (!p.start()) ++bad;
                        int cut = 0;
                        for (; cut < msToFrames(sr, atMs); cut += bl) block();
                        if (!p.sounding()) ++bad;
                        ++cuts;
                        p.cancel();
                        int next = 0;  // frames of the new run so far
                        for (int k = 0; k < end + bl; k += bl) {
                            const bool again = restart != 0 && k >= (restart == 1 ? 0 : bl);
                            if (restart != 0 && k == (restart == 1 ? 0 : bl)) {
                                p.finish();
                                if (!p.start()) ++bad;
                            }
                            block();
                            for (int f = 0; f < bl; ++f) {
                                float want = 0.f;
                                if (k + f < fade) want = ref[cut + k + f] * (float)(fade - k - f) / fade;
                                if (again && next + f < end) want += ref[next + f];
                                for (int c = 0; c < ch; ++c)
                                    if (!(std::fabs(out[f * ch + c] - want) <= 1e-6f)) ++bad;
                            }
                            if (again) next += bl;
                            if (restart == 0 && k >= fade && p.sounding()) ++bad;
                        }
                        p.cancel();
                        p.finish();
                    }
            }
    gate(10, "cut chirp: 5 ms ramp to zero, also across finish() + start()", bad == 0 && cuts > 0,
         "%ld bad samples in %d cuts", bad, cuts);
}

static void cancelWait() {
    using Clock = std::chrono::steady_clock;
    const auto since = [](Clock::time_point t) {
        return std::chrono::duration<double, std::milli>(Clock::now() - t).count();
    };
    const int sr = 48000, bl = 192, end = msToFrames(sr, kEndMs), delay = sr / 10;
    DelayProbe p;
    p.prepare(sr);
    std::vector<float> mic(bl), out(bl), sent((size_t)end + bl, 0.f);
    const auto capture = [&] {  // a loop 100 ms late: an analyse() left to finish accepts it
        p.finish();
        p.start();
        for (int pos = 0; pos < end; pos += bl) {
            for (int f = 0; f < bl; ++f) mic[f] = pos + f >= delay ? sent[pos + f - delay] : 0.f;
            std::fill(out.begin(), out.end(), 0.f);
            p.process(mic.data(), out.data(), bl, 1);
            std::copy(out.begin(), out.end(), sent.begin() + pos);
        }
    };
    capture();
    auto t0 = Clock::now();
    const double whole = p.analyse(), full = since(t0);
    // CPU time, so that a preempted worker does not pass for one that was inside analyse().
    const auto cpu = [] {
        timespec t{};
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t);
        return t.tv_sec * 1e3 + t.tv_nsec * 1e-6;
    };
    std::vector<double> waits;
    for (int i = 0; i < 40 && waits.size() < 9; ++i) {
        capture();
        double result = 0, ran = 0;
        std::atomic<bool> started{false};
        std::thread worker([&] {
            const double from = cpu();
            started = true;
            result = p.analyse();
            ran = cpu() - from;
        });
        while (!started) {}
        // No sleep: it overshoots by more than a fast analyse() lasts.
        t0 = Clock::now();
        while (since(t0) < full / 4) {}
        t0 = Clock::now();
        p.cancel();
        worker.join();
        const double ms = since(t0);
        // result >= 0: done before the cancel. No CPU spent: cancelled before it started.
        if (result < 0 && ran > 0.1) waits.push_back(ms);
    }
    std::sort(waits.begin(), waits.end());
    const double median = waits.empty() ? -1 : waits[waits.size() / 2];
    gate(11, "cancel() during analyse(): median wait < 10 ms",
         std::fabs(whole - 100) <= 2 && waits.size() >= 5 && median < 10,
         "%.2f ms median of %d interrupted, a whole analyse() %.1f ms", median, (int)waits.size(), full);
}

int main() {
    const auto t0 = std::chrono::steady_clock::now();
    for (int ri = 0; ri < 2; ++ri) makeBackgrounds(ri);
    output();
    cutFade();
    timing();
    cancelWait();
    cleanPath();
    noisy(2, false, 95, 0);
    noisy(3, true, 90, 1);
    noPath();
    lostChirps();
    tooLate();
    tooLateReflections();
    printf("%s, %.0f s\n", g_fail ? "FAILED" : "all gates passed",
           std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count());
    return g_fail != 0;
}
