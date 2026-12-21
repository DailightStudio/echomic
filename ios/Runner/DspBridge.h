#ifndef ECHOMIC_DSP_BRIDGE_H
#define ECHOMIC_DSP_BRIDGE_H

#include <stdbool.h>

// Plain C API over the shared C++ DSP (android/app/src/main/cpp), callable
// from Swift through Runner-Bridging-Header.h. Swift sees the handle as
// OpaquePointer.

#ifdef __cplusplus
extern "C" {
#endif

typedef struct PitchCorrectorHandle PitchCorrectorHandle;

PitchCorrectorHandle* _Nonnull pc_create(void);
void pc_destroy(PitchCorrectorHandle* _Nullable h);
// Control thread only, never while pc_process may run (allocates).
void pc_prepare(PitchCorrectorHandle* _Nonnull h, float sampleRate, int channels);
void pc_reset(PitchCorrectorHandle* _Nonnull h);
// Any thread (atomic).
void pc_set_hold(PitchCorrectorHandle* _Nonnull h, bool on);
void pc_set_monitor(PitchCorrectorHandle* _Nonnull h, bool on);
float pc_last_hz(const PitchCorrectorHandle* _Nonnull h);
// Render thread: interleaved in-place, no allocation/locking.
void pc_process(PitchCorrectorHandle* _Nonnull h, float* _Nonnull buf, int frames, int channels);

// Lock-free float cell for main-thread -> render-thread parameter handoff
// (std::atomic<float>, relaxed store/load; same design as the Android echo
// params). Create/destroy on the control thread only; store/load any thread.
typedef struct AtomicFloat AtomicFloat;

AtomicFloat* _Nonnull af_create(float initial);
void af_destroy(AtomicFloat* _Nullable a);
void af_store(AtomicFloat* _Nonnull a, float v);
float af_load(const AtomicFloat* _Nonnull a);

#ifdef __cplusplus
}
#endif

#endif  // ECHOMIC_DSP_BRIDGE_H
