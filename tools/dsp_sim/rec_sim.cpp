// Recorder (recorder.h) check: LDFLAGS=-Wl,--wrap=fwrite SRC=rec_sim.cpp tools/dsp_sim/run.sh
// Pushes 1.5 s of a sine in 192-frame blocks at real-time pace into a 1 s
// cap, then verifies the WAV header, the sample count and the stop reason.
// Then a poller race check (cap and user stop): any reader that observes
// isRecording()==false must already see the final reason and duration.
// Then failing writes (a fwrite shim: the "disk" holds g_limit bytes, a write at offset 0
// can be made to fail): the stop reason, the header and the sample count must agree with
// what is in the file. Needs LDFLAGS=-Wl,--wrap=fwrite (see line 1).
// Then the low-space stop (an injected free-space reading): below the threshold the writer ends the
// take as "low_space" with a valid file, at the threshold or unknown it does not, once a second at most.
#include <cerrno>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

#include "recorder.h"

#include <atomic>

// fwrite shim, see the header comment. g_limit < 0: no limit.
static std::atomic<long> g_limit{-1};
static std::atomic<bool> g_failHeaderWrite{false};
extern "C" size_t __real_fwrite(const void *, size_t, size_t, FILE *);
extern "C" size_t __wrap_fwrite(const void *p, size_t size, size_t n, FILE *f) {
    const long pos = std::ftell(f);
    if (pos == 0 && g_failHeaderWrite.load() && n * size == 44 && std::memcmp(p, "RIFF", 4) == 0) {
        errno = EIO;
        return 0;
    }
    const long lim = g_limit.load();
    if (lim >= 0 && pos >= 0 && pos + (long)(size * n) > lim && pos != 0) {
        const size_t fit = pos >= lim ? 0 : (size_t)(lim - pos) / size;
        const size_t w = fit ? __real_fwrite(p, size, fit, f) : 0;
        errno = ENOSPC;
        return w;
    }
    return __real_fwrite(p, size, n, f);
}

// Polls like the UI (tight loop here, to widen the window); returns the
// number of violations: saw !isRecording() with empty reason or a duration
// that later changed.
static int raceRun(Recorder &rec, const char *path, bool userStop, std::string &why) {
    if (!rec.start(path, 48000, 1, 1)) { why = "start"; return 1; }
    std::atomic<bool> done{false};
    int64_t seenDur = -1;
    std::string seenReason;
    std::thread poller([&] {
        // done is set only after isRecording() went false, so checking
        // isRecording() first guarantees one sample of the false state.
        for (;;) {
            if (!rec.isRecording()) {
                seenReason = rec.lastReason();
                seenDur = rec.durationMs();
                return;
            }
            if (done.load()) return;
        }
    });
    std::vector<float> buf(192, 0.25f);
    // userStop: ~0.5 s then stop("user"); else push past the 1 s cap.
    const int blocks = userStop ? 125 : 300;
    for (int b = 0; b < blocks; ++b) {
        rec.push(buf.data(), 192);
        std::this_thread::sleep_for(std::chrono::microseconds(4000));
        if (!userStop && !rec.isRecording()) break;
    }
    if (userStop) rec.stop("user");
    else while (rec.isRecording()) std::this_thread::sleep_for(std::chrono::milliseconds(1));
    done.store(true);
    poller.join();
    rec.stop("user");  // join the writer (no-op reason-wise after cap)
    const char *want = userStop ? "user" : "cap";
    int bad = 0;
    if (seenReason != want) { why += " reason=" + seenReason; ++bad; }
    if (seenDur != rec.durationMs()) { why += " dur=" + std::to_string(seenDur) + "!=" + std::to_string(rec.durationMs()); ++bad; }
    if (rec.lastReason() != want) { why += " final=" + rec.lastReason(); ++bad; }
    return bad;
}

static uint32_t rd32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }

static bool fileHeader(const char *path, uint32_t &data, long &size) {
    FILE *f = std::fopen(path, "rb");
    if (!f) return false;
    uint8_t h[44] = {};
    const bool hdr = std::fread(h, 1, 44, f) == 44;
    std::fseek(f, 0, SEEK_END);
    size = std::ftell(f);
    std::fclose(f);
    data = rd32(h + 40);
    return hdr && !std::memcmp(h, "RIFF", 4) && !std::memcmp(h + 8, "WAVEfmt ", 8) && rd32(h + 4) == 36 + data;
}

static int check(bool ok, const char *name, const std::string &detail) {
    std::printf("%s %s %s\n", ok ? "PASS" : "FAIL", name, detail.c_str());
    return ok ? 0 : 1;
}

// Disk fills, header patch fails; returns the number of failed checks.
static int failingWrites(const char *path) {
    int bad = 0;
    std::vector<float> buf(192, 0.25f);
    uint32_t data = 0;
    long size = 0;

    // (a) the disk fills 20000 bytes into the data while recording: stop reason no_space (also
    // when the user stop comes after), the header matches what is in the file exactly.
    {
        Recorder rec;
        g_limit = 44 + 20000;
        const bool started = rec.start(path, 48000, 1, 5);
        for (int b = 0; started && b < 200 && rec.isRecording(); ++b) {
            rec.push(buf.data(), 192);
            std::this_thread::sleep_for(std::chrono::microseconds(4000));
        }
        rec.stop("user");
        g_limit = -1;
        const bool hdr = fileHeader(path, data, size);
        bad += check(started && rec.lastReason() == "no_space" && !rec.isRecording() && hdr &&
                         size == 44 + (long)data && data == 20000 && rec.durationMs() == 20000 / 2 * 1000 / 48000,
                     "disk full mid-take", "reason=" + rec.lastReason() + " data=" + std::to_string(data) +
                                               " size=" + std::to_string(size) + " durMs=" + std::to_string(rec.durationMs()));
    }
    // (b) the disk is full only for the final drain after the user stop (it runs before the writer
    // ever ticked): the user reason must not hide the failure, and nothing is counted that is not there.
    {
        Recorder rec;
        g_limit = 44 + 100;
        const bool started = rec.start(path, 48000, 1, 5);
        rec.push(buf.data(), 192);
        rec.stop("user");
        g_limit = -1;
        const bool hdr = fileHeader(path, data, size);
        bad += check(started && rec.lastReason() == "no_space" && hdr && size == 44 + (long)data && data == 100,
                     "disk full in the final drain after user stop",
                     "reason=" + rec.lastReason() + " data=" + std::to_string(data) + " size=" + std::to_string(size));
    }
    // (c) the header patch fails after a clean take: stop reason error, file deleted, 0 ms.
    {
        Recorder rec;
        const bool started = rec.start(path, 48000, 1, 5);
        for (int b = 0; b < 50; ++b) {
            rec.push(buf.data(), 192);
            std::this_thread::sleep_for(std::chrono::microseconds(4000));
        }
        g_failHeaderWrite = true;
        rec.stop("user");
        g_failHeaderWrite = false;
        FILE *f = std::fopen(path, "rb");
        if (f) std::fclose(f);
        bad += check(started && rec.lastReason() == "error" && !f && rec.durationMs() == 0,
                     "header patch fails", "reason=" + rec.lastReason() + (f ? " file kept" : " file deleted") +
                                               " durMs=" + std::to_string(rec.durationMs()));
    }
    return bad;
}

// Pushes 192-frame blocks at real-time pace for up to maxMs, or until the recording ended itself.
static void pushFor(Recorder &rec, int maxMs) {
    std::vector<float> buf(192, 0.25f);
    for (int t = 0; t < maxMs && rec.isRecording(); t += 4) {
        rec.push(buf.data(), 192);
        std::this_thread::sleep_for(std::chrono::milliseconds(4));
    }
}

// Low free space stops and keeps the take; returns the number of failed checks.
static int lowSpace(const char *path) {
    int bad = 0;
    constexpr int64_t kMin = 20LL * 1024 * 1024;
    uint32_t data = 0;
    long size = 0;

    // (a) plenty of space for ~0.6 s, then 10 MB: the writer ends the take itself, as low_space,
    // the file is a valid WAV that holds exactly what was counted, and a later user stop keeps the reason.
    {
        Recorder rec;
        std::atomic<int64_t> free{500LL * 1024 * 1024};
        std::atomic<int> calls{0};
        rec.setSpaceCheckInterval(std::chrono::milliseconds(200));
        rec.setFreeBytesFn([&](const std::string &) { ++calls; return free.load(); });
        const bool started = rec.start(path, 48000, 1, 30, kMin);
        pushFor(rec, 600);
        const bool stillOn = rec.isRecording();
        free = 10LL * 1024 * 1024;
        pushFor(rec, 2000);
        const bool ended = !rec.isRecording();
        rec.stop("user");
        const bool hdr = fileHeader(path, data, size);
        bad += check(started && stillOn && ended && rec.lastReason() == "low_space" && hdr &&
                         size == 44 + (long)data && data > 0 && rec.durationMs() == (int64_t)data / 2 * 1000 / 48000 &&
                         rec.durationMs() >= 500 && rec.durationMs() < 1500,
                     "low space ends the take cleanly",
                     "reason=" + rec.lastReason() + " data=" + std::to_string(data) + " size=" + std::to_string(size) +
                         " durMs=" + std::to_string(rec.durationMs()) + " calls=" + std::to_string(calls.load()));
    }
    // (b) exactly at the threshold, and an unknown reading (-1), do not stop; the user stop is the reason.
    for (const int64_t reading : {kMin, (int64_t)-1}) {
        Recorder rec;
        rec.setSpaceCheckInterval(std::chrono::milliseconds(100));
        rec.setFreeBytesFn([&](const std::string &) { return reading; });
        const bool started = rec.start(path, 48000, 1, 30, kMin);
        pushFor(rec, 700);
        const bool on = rec.isRecording();
        rec.stop("user");
        bad += check(started && on && rec.lastReason() == "user" && fileHeader(path, data, size),
                     reading < 0 ? "unknown free space never stops" : "free space at the threshold does not stop",
                     "reason=" + rec.lastReason());
    }
    // (c) no threshold (0): the reading is never asked.
    {
        Recorder rec;
        std::atomic<int> calls{0};
        rec.setSpaceCheckInterval(std::chrono::milliseconds(50));
        rec.setFreeBytesFn([&](const std::string &) { ++calls; return (int64_t)0; });
        const bool started = rec.start(path, 48000, 1, 30);
        pushFor(rec, 400);
        rec.stop("user");
        bad += check(started && calls.load() == 0 && rec.lastReason() == "user", "no threshold, no check",
                     "calls=" + std::to_string(calls.load()));
    }
    // (d) the real interval: about once a second, never from the audio thread's pushes (2.5 s -> 2 reads).
    {
        Recorder rec;
        std::atomic<int> calls{0};
        rec.setFreeBytesFn([&](const std::string &) { ++calls; return (int64_t)1 << 40; });
        const bool started = rec.start(path, 48000, 1, 30, kMin);
        pushFor(rec, 2500);
        rec.stop("user");
        bad += check(started && calls.load() >= 1 && calls.load() <= 3, "free space read about once a second",
                     "calls=" + std::to_string(calls.load()));
    }
    // (e) the default reading (statvfs) of a real file is a plausible, positive number.
    {
        const int64_t real = Recorder::statvfsFreeBytes(path);
        bad += check(real > 0 && Recorder::statvfsFreeBytes("/no/such/dir/x") < 0, "statvfs reading",
                     "free=" + std::to_string(real));
    }
    return bad;
}

int main() {
    const char *path = "/data/local/tmp/rec_sim.wav";
    const int rate = 48000, block = 192;
    Recorder rec;
    if (!rec.start(path, rate, 1, 1)) { std::puts("FAIL start"); return 1; }
    std::vector<float> buf(block);
    for (int b = 0, n = 0; b < rate * 3 / 2 / block; ++b) {
        for (int i = 0; i < block; ++i, ++n) buf[i] = 0.5f * std::sin(2 * 3.14159265f * 440.0f * n / rate);
        rec.push(buf.data(), block);
        std::this_thread::sleep_for(std::chrono::microseconds(4000));
    }
    rec.stop("user");

    FILE *f = std::fopen(path, "rb");
    uint8_t h[44] = {};
    const bool hdr = f && std::fread(h, 1, 44, f) == 44;
    if (f) std::fclose(f);
    const uint32_t data = rd32(h + 40);
    const bool ok = hdr && !std::memcmp(h, "RIFF", 4) && !std::memcmp(h + 8, "WAVEfmt ", 8) &&
                    rd32(h + 24) == (uint32_t)rate && data == (uint32_t)rate * 2 &&
                    rd32(h + 4) == 36 + data && rec.lastReason() == "cap" && !rec.isRecording() &&
                    rec.durationMs() == 1000 && rec.overruns() == 0;
    std::printf("%s data=%u reason=%s durMs=%lld overruns=%u\n", ok ? "PASS" : "FAIL", data,
                rec.lastReason().c_str(), (long long)rec.durationMs(), rec.overruns());

    int bad = 0;
    const int kIters = 20;
    std::string why;
    for (int i = 0; i < kIters; ++i) {
        bad += raceRun(rec, path, false, why);
        bad += raceRun(rec, path, true, why);
    }
    std::printf("%s race: %d cap + %d user runs, violations=%d%s\n", bad ? "FAIL" : "PASS", kIters,
                kIters, bad, why.c_str());

    // Disk full: the stop reason tells out of space from any other write failure.
    const bool fullOk = !std::strcmp(Recorder::writeFailReason(ENOSPC), "no_space") &&
                        !std::strcmp(Recorder::writeFailReason(EDQUOT), "no_space") &&
                        !std::strcmp(Recorder::writeFailReason(EIO), "error") &&
                        !std::strcmp(Recorder::writeFailReason(0), "error");
    std::printf("%s write failure reasons\n", fullOk ? "PASS" : "FAIL");

    const int failBad = failingWrites(path);
    const int lowBad = lowSpace(path);
    return ok && !bad && fullOk && !failBad && !lowBad ? 0 : 1;
}
