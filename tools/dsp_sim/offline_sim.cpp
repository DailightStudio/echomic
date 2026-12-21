// Offline file-echo chain (offline_fx.h, plan F1) check.
// Build as its own binary so a concurrent sim is not clobbered (run.sh always writes ./sim):
//   clang++ --target=x86_64-linux-android30 -O2 -std=c++17 -static-libstdc++ \
//     -I ../../android/app/src/main/cpp offline_sim.cpp -o offline_sim
// then push to /data/local/tmp and run (optional argv[1] = scratch dir, default /data/local/tmp).
// Gates (exit code != 0 if any fails):
//  1. Finite output and peak <= limiter ceiling (0.98) on a 2 s tone burst (mono 48k), a speech-like
//     noise file (stereo 44.1k) and a worst case (full-scale noise, fb 0.9, reverb 1).
//  2. Tail length: within [0, 4 s]; feedback 0 + reverb 0 -> 0; a 0.95 / 500 ms echo is capped at
//     exactly 4 s and ends on silence (fade); for uncapped settings everything after tailFrames()
//     is below -60 dB (checked on an unfaded run 2 s past the end).
//  3. Deterministic: two renders to WAV are byte-identical; the WAV header is consistent.
//  4. Feedback 0 + reverb 0 equals the input (amp 0.5 is below the limiter threshold: exact; amp 1.0:
//     within the limiter ceiling).
//  5. Output does not depend on the chunk size (1, 37, 4096 frames: bitwise equal), tail included.
//  6. Parameters reach the chain: tone 1 differs from tone 0, reverb differs from none, and the
//     echo repeat shows up at the delay.
//  7. Bad input: NaN/inf samples give finite output; invalid sr/channels are rejected; non-finite
//     parameters do not break prepare().
//  8. WavWriter: round trip within 1 LSB of the float render; a write to a full disk (/dev/full)
//     and to a missing directory report failure instead of a good file.
#include <algorithm>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>
#include "offline_fx.h"

static int g_fail = 0;
static void gate(int n, const char* name, bool ok, const char* fmt = "", ...) {
    printf("gate %d %s: %s", n, name, ok ? "PASS" : "FAIL");
    if (fmt[0]) { va_list a; va_start(a, fmt); printf(" ("); vprintf(fmt, a); printf(")"); va_end(a); }
    puts(""); if (!ok) ++g_fail;
}

static const float kCeiling = 0.98f;

struct Cfg { int sr, ch; float delay, fb, tone, rev; };

// --- signals (deterministic) ---
struct Lcg {
    uint32_t s;
    float next() { s = s * 1664525u + 1013904223u; return ((s >> 8) & 0xFFFF) / 32768.0f - 1.0f; }
};
static std::vector<float> toneBurst(int sr, int ch, float amp) {  // 2 s: 0.5 s burst of 1 kHz, then silence
    std::vector<float> v((size_t)sr * 2 * ch, 0.f);
    for (int f = 0; f < sr / 2; ++f) {
        float e = std::min(1.f, std::min(f, sr / 2 - f) / 200.f);  // 4 ms edges
        for (int c = 0; c < ch; ++c) v[(size_t)f * ch + c] = amp * e * std::sin(6.2831853f * 1000.f * f / sr);
    }
    return v;
}
static std::vector<float> speechLike(int sr, int ch, float amp, float seconds) {
    const int n = (int)(sr * seconds);
    std::vector<float> v((size_t)n * ch);
    Lcg r[8]; for (int c = 0; c < 8; ++c) r[c].s = 12345u + 77u * c;
    float lp[8] = {};
    for (int f = 0; f < n; ++f) {
        float syl = std::max(0.f, std::sin(6.2831853f * 3.5f * f / sr));  // ~3.5 syllables/s
        for (int c = 0; c < ch; ++c) {
            lp[c] += 0.15f * (r[c].next() - lp[c]);
            v[(size_t)f * ch + c] = std::min(1.f, std::max(-1.f, amp * 3.f * syl * lp[c]));
        }
    }
    return v;
}

// Full render in chunks: input chunks, then tail chunks. Returns interleaved float.
static std::vector<float> render(const std::vector<float>& in, const Cfg& c, int chunk, int* tailOut = nullptr) {
    OfflineFx fx;
    if (!fx.prepare(c.sr, c.ch, c.delay, c.fb, c.tone, c.rev)) { puts("prepare failed"); exit(2); }
    std::vector<float> out;
    std::vector<float> buf((size_t)chunk * c.ch);
    const int frames = (int)(in.size() / c.ch);
    for (int p = 0; p < frames; p += chunk) {
        int n = std::min(chunk, frames - p);
        std::copy(in.begin() + (size_t)p * c.ch, in.begin() + (size_t)(p + n) * c.ch, buf.begin());
        fx.process(buf.data(), n);
        out.insert(out.end(), buf.begin(), buf.begin() + (size_t)n * c.ch);
    }
    int tw = 0;
    for (int n; (n = fx.processTail(buf.data(), chunk)) > 0;) {
        out.insert(out.end(), buf.begin(), buf.begin() + (size_t)n * c.ch);
        tw += n;
    }
    if (tailOut) *tailOut = tw;
    if (tw != fx.tailFrames()) { printf("tail frames written %d != tailFrames %d\n", tw, fx.tailFrames()); ++g_fail; }
    return out;
}
static float peakOf(const std::vector<float>& v, size_t from = 0) {
    float p = 0; for (size_t i = from; i < v.size(); ++i) p = std::max(p, std::fabs(v[i])); return p;
}
static bool allFinite(const std::vector<float>& v) { for (float x : v) if (!std::isfinite(x)) return false; return true; }

static bool writeWav(const std::string& path, const std::vector<float>& v, int sr, int ch) {
    WavWriter w;
    if (!w.open(path.c_str(), sr, ch)) return false;
    return w.write(v.data(), (int)(v.size() / ch)) && w.close();
}
static std::vector<uint8_t> readFile(const std::string& path) {
    std::vector<uint8_t> b; FILE* f = fopen(path.c_str(), "rb"); if (!f) return b;
    uint8_t t[4096]; size_t n; while ((n = fread(t, 1, sizeof t, f)) > 0) b.insert(b.end(), t, t + n);
    fclose(f); return b;
}
static uint32_t rd32(const uint8_t* p) { return p[0] | (p[1] << 8) | (p[2] << 16) | ((uint32_t)p[3] << 24); }
static uint16_t rd16(const uint8_t* p) { return p[0] | (p[1] << 8); }

int main(int argc, char** argv) {
    std::string dir = argc > 1 ? argv[1] : "/data/local/tmp";
    const std::string pa = dir + "/ofx_a.wav", pb = dir + "/ofx_b.wav", pc = dir + "/ofx_c.wav";

    const Cfg burstCfg{48000, 1, 300.f, 0.5f, 0.5f, 0.3f};
    const Cfg speechCfg{44100, 2, 220.f, 0.45f, 0.3f, 0.25f};
    const Cfg worstCfg{48000, 2, 100.f, 0.9f, 1.0f, 1.0f};
    const auto burst = toneBurst(48000, 1, 0.9f);
    const auto speech = speechLike(44100, 2, 0.9f, 3.f);
    const auto noise = speechLike(48000, 2, 1.0f, 2.f);

    // 1
    {
        int t1, t2, t3;
        auto a = render(burst, burstCfg, 480, &t1);
        auto b = render(speech, speechCfg, 480, &t2);
        // worst case: full-scale white noise (not the low-passed one)
        std::vector<float> wn(noise.size()); Lcg r{99}; for (auto& x : wn) x = r.next();
        auto c = render(wn, worstCfg, 480, &t3);
        bool fin = allFinite(a) && allFinite(b) && allFinite(c);
        float pa_ = peakOf(a), pb_ = peakOf(b), pc_ = peakOf(c);
        gate(1, "finite + peak <= ceiling", fin && pa_ <= kCeiling && pb_ <= kCeiling && pc_ <= kCeiling,
             "peaks burst %.3f speech %.3f worst %.3f, tails %d %d %d", pa_, pb_, pc_, t1, t2, t3);
        // 4
    }

    // 2
    {
        const int sr = 48000;
        OfflineFx fx;
        bool ok = true; char msg[256]; msg[0] = 0;
        fx.prepare(sr, 1, 200.f, 0.f, 0.f, 0.f); int tNone = fx.tailFrames();
        fx.prepare(sr, 1, 5.f, 0.9f, 0.f, 0.f); int tShort = fx.tailFrames();  // < 20 ms: echo bypassed
        fx.prepare(sr, 1, 500.f, 0.95f, 0.f, 0.f); int tCap = fx.tailFrames();
        fx.prepare(sr, 1, 200.f, 0.f, 0.f, 0.5f); int tRev = fx.tailFrames();
        ok = ok && tNone == 0 && tShort == 0 && tCap == 4 * sr && tRev > 0 && tRev <= 4 * sr;
        snprintf(msg, sizeof msg, "none %d short %d cap %d rev %d", tNone, tShort, tCap, tRev);
        // capped tail ends silent (fade)
        int tw; auto capped = render(burst, Cfg{sr, 1, 500.f, 0.95f, 0.f, 0.f}, 480, &tw);
        float last = std::fabs(capped.back());
        ok = ok && last < 1e-3f;
        // uncapped: after tailFrames() the unfaded chain stays below -60 dB, 2 s further
        const Cfg cfgs[] = {{48000, 1, 200.f, 0.3f, 0.f, 0.f}, {48000, 1, 120.f, 0.5f, 0.5f, 0.3f},
                            {44100, 2, 80.f, 0.6f, 0.f, 1.0f}, {48000, 1, 300.f, 0.4f, 1.f, 0.f},
                            {48000, 1, 250.f, 0.0f, 0.f, 1.0f}};
        float worst = 0;
        for (const Cfg& c : cfgs) {
            OfflineFx f2; f2.prepare(c.sr, c.ch, c.delay, c.fb, c.tone, c.rev);
            auto in = (c.ch == 1) ? toneBurst(c.sr, 1, 1.0f) : speech;
            // full-scale input
            if (c.ch == 2) for (auto& x : in) x = std::min(1.f, std::max(-1.f, x * 1.12f));
            const int T = f2.tailFrames();
            std::vector<float> all = in; all.resize(in.size() + (size_t)(T + 2 * c.sr) * c.ch, 0.f);
            f2.process(all.data(), (int)(all.size() / c.ch));
            worst = std::max(worst, peakOf(all, in.size() + (size_t)T * c.ch));
        }
        ok = ok && worst <= 0.001f;
        gate(2, "tail bounds", ok, "%s; capped last %.2e; max after tail %.2e (limit 1e-3)", msg, last, worst);
    }

    // 3
    {
        auto a = render(speech, speechCfg, 480);
        auto b = render(speech, speechCfg, 480);
        bool w1 = writeWav(pa, a, 44100, 2), w2 = writeWav(pb, b, 44100, 2);
        auto fa = readFile(pa), fb = readFile(pb);
        bool hdr = fa.size() > 44 && !memcmp(fa.data(), "RIFF", 4) && !memcmp(fa.data() + 8, "WAVEfmt ", 8) &&
                   !memcmp(fa.data() + 36, "data", 4) && rd32(fa.data() + 4) == fa.size() - 8 &&
                   rd32(fa.data() + 40) == fa.size() - 44 && rd16(fa.data() + 20) == 1 && rd16(fa.data() + 22) == 2 &&
                   rd32(fa.data() + 24) == 44100 && rd32(fa.data() + 28) == 44100u * 4 && rd16(fa.data() + 32) == 4 &&
                   rd16(fa.data() + 34) == 16 && rd32(fa.data() + 40) == a.size() * 2;
        gate(3, "deterministic + wav header", w1 && w2 && fa == fb && hdr, "%zu bytes, header %s", fa.size(), hdr ? "ok" : "BAD");
    }

    // 4
    {
        const Cfg off{48000, 1, 300.f, 0.f, 0.f, 0.f};
        auto in = toneBurst(48000, 1, 0.5f);
        int tw; auto out = render(in, off, 480, &tw);
        float maxd = 0; for (size_t i = 0; i < in.size(); ++i) maxd = std::max(maxd, std::fabs(out[i] - in[i]));
        auto loud = toneBurst(48000, 1, 1.0f);
        auto lout = render(loud, off, 480);
        gate(4, "fx off == input within limiter", maxd == 0.f && tw == 0 && out.size() == in.size() && peakOf(lout) <= kCeiling,
             "amp 0.5 max|diff| %.1e, tail %d, amp 1.0 peak %.3f", maxd, tw, peakOf(lout));
    }

    // 5
    {
        bool ok = true; int bad = 0;
        for (const Cfg& c : {burstCfg, speechCfg}) {
            const auto& in = (c.ch == 1) ? burst : speech;
            auto ref = render(in, c, 4096);
            for (int ch : {1, 37}) {
                auto o = render(in, c, ch);
                if (o.size() != ref.size() || memcmp(o.data(), ref.data(), ref.size() * 4)) { ok = false; ++bad; }
            }
        }
        gate(5, "chunk-size independent", ok, "%d mismatches", bad);
    }

    // 6
    {
        Cfg c{48000, 1, 300.f, 0.5f, 0.f, 0.f};
        auto base = render(burst, c, 480);
        Cfg ct = c; ct.tone = 1.f; auto tn = render(burst, ct, 480);
        Cfg cr = c; cr.rev = 0.5f; auto rv = render(burst, cr, 480);
        auto diff = [](const std::vector<float>& a, const std::vector<float>& b) {
            double d = 0; for (size_t i = 0; i < std::min(a.size(), b.size()); ++i) d += std::fabs(a[i] - b[i]); return d; };
        // repeat at 300 ms: energy in [0.8 s, 1.0 s) comes only from the echo (burst ends at 0.5 s, the
        // first repeat covers 0.3..0.8 s)
        double e = 0; for (int i = (int)(0.55 * 48000); i < (int)(0.75 * 48000); ++i) e += std::fabs(base[i]);
        gate(6, "params reach the chain", diff(base, tn) > 1.0 && diff(base, rv) > 1.0 && e > 10.0,
             "tone diff %.1f, reverb diff %.1f, repeat energy %.1f", diff(base, tn), diff(base, rv), e);
    }

    // 7
    {
        OfflineFx fx;
        bool rej = !fx.prepare(7999, 1, 100, .3f, 0, 0) && !fx.prepare(48000, 0, 100, .3f, 0, 0) &&
                   !fx.prepare(48000, 9, 100, .3f, 0, 0) && !fx.prepare(192001, 2, 100, .3f, 0, 0);
        std::vector<float> in = toneBurst(48000, 1, 0.5f);
        in[100] = NAN; in[200] = INFINITY; in[300] = -INFINITY; in[400] = 50.f;
        auto out = render(in, burstCfg, 480);
        float nanv = NAN, inf = INFINITY;
        bool prep = fx.prepare(48000, 1, nanv, inf, nanv, -inf);
        std::vector<float> z(480, 0.25f);
        fx.process(z.data(), 480);
        gate(7, "bad input", rej && allFinite(out) && peakOf(out) <= kCeiling && prep && allFinite(z),
             "rejected %d, out finite %d, peak %.3f", (int)rej, (int)allFinite(out), peakOf(out));
    }

    // 8
    {
        auto f = render(speech, speechCfg, 480);
        bool w = writeWav(pc, f, 44100, 2);
        auto b = readFile(pc);
        int maxLsb = 0; bool sizeOk = b.size() == 44 + f.size() * 2;
        for (size_t i = 0; sizeOk && i < f.size(); ++i) {
            int16_t s = (int16_t)rd16(b.data() + 44 + 2 * i);
            int ref = (int)std::floor(std::min(1.f, std::max(-1.f, f[i])) * 32767.f + 0.5f);
            maxLsb = std::max(maxLsb, std::abs(s - ref));
        }
        // disk full
        WavWriter full; bool fullFailed;
        if (full.open("/dev/full", 44100, 2)) {
            full.write(f.data(), (int)(f.size() / 2));
            fullFailed = !full.close();
        } else fullFailed = true;  // not openable at all also counts as reported failure
        WavWriter missing; bool missFailed = !missing.open((dir + "/no_such_dir/x.wav").c_str(), 44100, 2);
        WavWriter dbl; dbl.open(pc.c_str(), 44100, 1); bool reopenRej = !dbl.open(pc.c_str(), 44100, 1); dbl.close();
        gate(8, "wav writer", w && sizeOk && maxLsb == 0 && fullFailed && missFailed && reopenRej,
             "size ok %d, max LSB err %d, /dev/full reported %d, missing dir reported %d, reopen rejected %d",
             (int)sizeOk, maxLsb, (int)fullFailed, (int)missFailed, (int)reopenRej);
    }

    remove(pa.c_str()); remove(pb.c_str()); remove(pc.c_str());
    puts(g_fail ? "SOME GATES FAILED" : "ALL PASS");
    return g_fail ? 1 : 0;
}
