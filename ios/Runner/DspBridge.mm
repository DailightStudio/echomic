#import "DspBridge.h"

#include <atomic>

// Relative include so no HEADER_SEARCH_PATHS build setting is needed.
#include "../../android/app/src/main/cpp/pitch_corrector.h"
#include "../../android/app/src/main/cpp/echo_monitor.h"
#include "../../android/app/src/main/cpp/delay_probe.h"
#include "../../android/app/src/main/cpp/mr_player.h"
#include "../../android/app/src/main/cpp/offline_fx.h"

#include <new>
#include <vector>

struct PitchCorrectorHandle {
    PitchCorrector pc;
};

PitchCorrectorHandle* pc_create(void) { return new PitchCorrectorHandle(); }

void pc_destroy(PitchCorrectorHandle* h) { delete h; }

void pc_prepare(PitchCorrectorHandle* h, float sampleRate, int channels) {
    h->pc.prepare(sampleRate, channels);
}

void pc_reset(PitchCorrectorHandle* h) { h->pc.reset(); }

void pc_set_hold(PitchCorrectorHandle* h, bool on) { h->pc.setHold(on); }

void pc_set_monitor(PitchCorrectorHandle* h, bool on) { h->pc.setMonitor(on); }

float pc_last_hz(const PitchCorrectorHandle* h) { return h->pc.lastDetectedHz(); }

void pc_process(PitchCorrectorHandle* h, float* buf, int frames, int channels) {
    h->pc.process(buf, frames, channels);
}

struct MrPlayerHandle {
    MrPlayer mr;
};

MrPlayerHandle* mr_create(void) { return new MrPlayerHandle(); }

void mr_destroy(MrPlayerHandle* h) { delete h; }

bool mr_prepare(MrPlayerHandle* h, int streamRate) { return h->mr.prepare(streamRate); }

int mr_load(MrPlayerHandle* h, int fileRate, int64_t durationFrames) {
    return h->mr.load(fileRate, durationFrames);
}

void mr_unload(MrPlayerHandle* h) { h->mr.unload(); }

void mr_set_playing(MrPlayerHandle* h, bool on) { h->mr.setPlaying(on); }

void mr_set_volume(MrPlayerHandle* h, float v) { h->mr.setVolume(v); }

bool mr_set_record_delay(MrPlayerHandle* h, int frames, bool frozen) {
    return h->mr.setRecordDelayFrames(frames, frozen);
}

void mr_begin_seek(MrPlayerHandle* h, int64_t fileFrame) { h->mr.beginSeek(fileFrame); }

int mr_free_frames(const MrPlayerHandle* h) { return h->mr.freeFrames(); }

int mr_push(MrPlayerHandle* h, const float* data, int frames, int channels) {
    return h->mr.pushInterleaved(data, frames, channels);
}

void mr_mark_end(MrPlayerHandle* h) { h->mr.markEnd(); }

bool mr_render(MrPlayerHandle* h, float* out, int frames, int channels, int64_t t) {
    h->mr.render(out, frames, channels, t);
    return h->mr.loaded() || h->mr.rendering();
}

void mr_mix_record(MrPlayerHandle* h, float* voice, int frames, int channels, int64_t t,
                   float g0, float g1) {
    h->mr.mixRecord(voice, frames, channels, t, g0, g1);
}

void mr_limit_record(MrPlayerHandle* h, float* voice, int frames, int channels) {
    h->mr.limitRecord(voice, frames * channels);
}

int64_t mr_position_ms(const MrPlayerHandle* h) { return h->mr.positionMs(); }

int mr_state(const MrPlayerHandle* h) { return h->mr.state(); }

int mr_end_count(const MrPlayerHandle* h) { return static_cast<int>(h->mr.endCount()); }

struct OfxHandle {
    OfflineFx fx;
    WavWriter wav;
    std::vector<float> buf;
    int channels = 1;
};

OfxHandle* ofx_begin(const char* path, int sampleRate, int channels, float delayMs, float feedback,
                     float tone, float reverbMix) {
    if (!path) return nullptr;
    auto* s = new (std::nothrow) OfxHandle();
    if (!s) return nullptr;
    const bool ok = s->fx.prepare(sampleRate, channels, delayMs, feedback, tone, reverbMix) &&
                    s->wav.open(path, sampleRate, channels);
    if (!ok) { delete s; return nullptr; }
    s->channels = channels;
    return s;
}

bool ofx_feed(OfxHandle* h, float* buf, int frames) {
    if (!buf || frames <= 0) return false;
    h->fx.process(buf, frames);
    return h->wav.write(buf, frames);
}

bool ofx_finish(OfxHandle* h) {
    constexpr int kTailChunk = 4096;
    h->buf.resize(static_cast<size_t>(kTailChunk) * h->channels);
    bool ok = true;
    for (int n; ok && (n = h->fx.processTail(h->buf.data(), kTailChunk)) > 0;) {
        ok = h->wav.write(h->buf.data(), n);
    }
    const bool closed = h->wav.close();
    return ok && closed;
}

void ofx_end(OfxHandle* h) { delete h; }

struct EchoMonitorHandle {
    EchoMonitor monitor;
};

EchoMonitorHandle* em_create(void) { return new EchoMonitorHandle(); }

void em_destroy(EchoMonitorHandle* h) { delete h; }

void em_prepare(EchoMonitorHandle* h, int sampleRate, int channels, int maxBlockFrames) {
    h->monitor.prepare(sampleRate, channels, maxBlockFrames);
}

void em_reset(EchoMonitorHandle* h) { h->monitor.reset(); }

void em_set_delay_ms(EchoMonitorHandle* h, float delayMs) { h->monitor.setDelayMs(delayMs); }

void em_set_feedback(EchoMonitorHandle* h, float feedback) { h->monitor.setFeedback(feedback); }

void em_set_tone(EchoMonitorHandle* h, float tone) { h->monitor.setTone(tone); }

void em_set_reverb_mix(EchoMonitorHandle* h, float mix) { h->monitor.setReverbMix(mix); }

void em_set_dry_gain(EchoMonitorHandle* h, float d) { h->monitor.setDryGain(d); }

void em_set_enabled(EchoMonitorHandle* h, bool on) { h->monitor.setEnabled(on); }

void em_set_autotune_hold(EchoMonitorHandle* h, bool held) { h->monitor.setAutotuneHold(held); }

void em_set_round_trip_ms(EchoMonitorHandle* h, double ms) { h->monitor.setRoundTripMs(ms); }

void em_capture(EchoMonitorHandle* h, const float* preEcho, int frames, float gain) {
    h->monitor.capture(preEcho, frames, gain);
}

float* em_repeats(EchoMonitorHandle* h) { return h->monitor.repeats(); }

void em_correction(EchoMonitorHandle* h, const float* full, float* out, int frames, float master) {
    h->monitor.correction(full, out, frames, master);
}

bool em_active(const EchoMonitorHandle* h) { return h->monitor.active(); }

int em_advance_ms(const EchoMonitorHandle* h) { return h->monitor.advanceMs(); }

struct DelayProbeHandle {
    DelayProbe probe;
};

DelayProbeHandle* dp_create(void) { return new DelayProbeHandle(); }

void dp_destroy(DelayProbeHandle* h) { delete h; }

void dp_prepare(DelayProbeHandle* h, int sampleRate) { h->probe.prepare(sampleRate); }

bool dp_start(DelayProbeHandle* h) { return h->probe.start(); }

void dp_cancel(DelayProbeHandle* h) { h->probe.cancel(); }

float dp_process(DelayProbeHandle* h, const float* mic, float* out, int frames, int channels) {
    return h->probe.process(mic, out, frames, channels);
}

bool dp_running(const DelayProbeHandle* h) { return h->probe.state() == DelayProbe::kRunning; }

bool dp_sounding(const DelayProbeHandle* h) { return h->probe.sounding(); }

bool dp_captured(const DelayProbeHandle* h) { return h->probe.state() == DelayProbe::kCaptured; }

double dp_analyse(const DelayProbeHandle* h) { return h->probe.analyse(); }

void dp_finish(DelayProbeHandle* h) { h->probe.finish(); }

struct AtomicFloat {
    std::atomic<float> v;
    explicit AtomicFloat(float x) : v(x) {}
};

AtomicFloat* af_create(float initial) { return new AtomicFloat(initial); }

void af_destroy(AtomicFloat* a) { delete a; }

void af_store(AtomicFloat* a, float v) { a->v.store(v, std::memory_order_relaxed); }

float af_load(const AtomicFloat* a) { return a->v.load(std::memory_order_relaxed); }

struct AtomicInt {
    std::atomic<int> v{0};
};

AtomicInt* ai_create(void) { return new AtomicInt(); }

void ai_destroy(AtomicInt* a) { delete a; }

void ai_increment(AtomicInt* a) { a->v.fetch_add(1, std::memory_order_relaxed); }

int ai_load(const AtomicInt* a) { return a->v.load(std::memory_order_relaxed); }
