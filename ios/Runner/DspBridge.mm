#import "DspBridge.h"

#include <atomic>

// Relative include so no HEADER_SEARCH_PATHS build setting is needed.
#include "../../android/app/src/main/cpp/pitch_corrector.h"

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

struct AtomicFloat {
    std::atomic<float> v;
    explicit AtomicFloat(float x) : v(x) {}
};

AtomicFloat* af_create(float initial) { return new AtomicFloat(initial); }

void af_destroy(AtomicFloat* a) { delete a; }

void af_store(AtomicFloat* a, float v) { a->v.store(v, std::memory_order_relaxed); }

float af_load(const AtomicFloat* a) { return a->v.load(std::memory_order_relaxed); }
