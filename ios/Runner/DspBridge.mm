#import "DspBridge.h"

#include <atomic>

// Relative include so no HEADER_SEARCH_PATHS build setting is needed.
#include "../../android/app/src/main/cpp/pitch_corrector.h"
#include "../../android/app/src/main/cpp/mr_player.h"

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

int64_t mr_position_ms(const MrPlayerHandle* h) { return h->mr.positionMs(); }

int mr_state(const MrPlayerHandle* h) { return h->mr.state(); }

int mr_end_count(const MrPlayerHandle* h) { return static_cast<int>(h->mr.endCount()); }

struct AtomicFloat {
    std::atomic<float> v;
    explicit AtomicFloat(float x) : v(x) {}
};

AtomicFloat* af_create(float initial) { return new AtomicFloat(initial); }

void af_destroy(AtomicFloat* a) { delete a; }

void af_store(AtomicFloat* a, float v) { a->v.store(v, std::memory_order_relaxed); }

float af_load(const AtomicFloat* a) { return a->v.load(std::memory_order_relaxed); }
