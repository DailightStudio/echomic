#ifndef ECHOMIC_DSP_BRIDGE_H
#define ECHOMIC_DSP_BRIDGE_H

#include <stdbool.h>
#include <stdint.h>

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

// In-engine MR (accompaniment) player (android/app/src/main/cpp/mr_player.h, plan_grow_109 M6).
// Thread contract as in mr_player.h: control calls (prepare/load/unload/set_*) one thread at a time
// (never on the render thread); producer calls (free_frames/push/begin_seek/mark_end) the decode
// queue only; mr_render the render thread only; mr_mix_record the tap thread only.
typedef struct MrPlayerHandle MrPlayerHandle;

MrPlayerHandle* _Nonnull mr_create(void);
void mr_destroy(MrPlayerHandle* _Nullable h);
// Streams stopped. False = the loaded file is above 2x the stream rate (state 4 until a usable prepare).
bool mr_prepare(MrPlayerHandle* _Nonnull h, int streamRate);
// 0 ok, 1 file rate above 2x the stream rate (left unloaded), 2 bad arguments. Producer stopped.
int mr_load(MrPlayerHandle* _Nonnull h, int fileRate, int64_t durationFrames);
void mr_unload(MrPlayerHandle* _Nonnull h);
void mr_set_playing(MrPlayerHandle* _Nonnull h, bool on);
void mr_set_volume(MrPlayerHandle* _Nonnull h, float v);
// frozen = a recording runs: the call is refused (false), D must not move under it.
bool mr_set_record_delay(MrPlayerHandle* _Nonnull h, int frames, bool frozen);
void mr_begin_seek(MrPlayerHandle* _Nonnull h, int64_t fileFrame);
int mr_free_frames(const MrPlayerHandle* _Nonnull h);
// Interleaved float frames, downmixed to mono; returns the frames taken.
int mr_push(MrPlayerHandle* _Nonnull h, const float* _Nonnull data, int frames, int channels);
void mr_mark_end(MrPlayerHandle* _Nonnull h);
// Overwrites out (interleaved) with the MR; false = the player is idle (silence, nothing rendering).
bool mr_render(MrPlayerHandle* _Nonnull h, float* _Nonnull out, int frames, int channels, int64_t t);
// voice (interleaved) += gain-ramped MR delayed by the record delay, then the recording limiter.
void mr_mix_record(MrPlayerHandle* _Nonnull h, float* _Nonnull voice, int frames, int channels,
                   int64_t t, float g0, float g1);
// The recording limiter alone, for a block mr_mix_record cannot place (no stream time). Tap thread.
void mr_limit_record(MrPlayerHandle* _Nonnull h, float* _Nonnull voice, int frames, int channels);
int64_t mr_position_ms(const MrPlayerHandle* _Nonnull h);
// 0 none, 1 paused, 2 playing, 3 ended, 4 error (loaded but unplayable at the stream rate).
int mr_state(const MrPlayerHandle* _Nonnull h);
// Songs that played to their end since creation (wraps; compare for inequality only).
int mr_end_count(const MrPlayerHandle* _Nonnull h);

// File echo (offline render of a decoded file; android/app/src/main/cpp/offline_fx.h, plan_grow_109 F3).
// One session per render, used by one thread (the render worker): echo -> reverb -> limiter, written as a
// 16-bit WAV. Same chain and writer as Android's nativeOfx*.
typedef struct OfxHandle OfxHandle;

// NULL on any failure (rate outside 8000..192000, channels outside 1..2, cannot create the file).
OfxHandle* _Nullable ofx_begin(const char* _Nonnull path, int sampleRate, int channels,
                               float delayMs, float feedback, float tone, float reverbMix);
// buf: interleaved float, frames * channels; processed in place, then written. False on a write error.
bool ofx_feed(OfxHandle* _Nonnull h, float* _Nonnull buf, int frames);
// Renders the tail, patches the header, closes the file. True only when the file is complete.
bool ofx_finish(OfxHandle* _Nonnull h);
// Frees the session (closes the file unpatched if ofx_finish was not reached).
void ofx_end(OfxHandle* _Nullable h);

// Bluetooth "echo and reverb only" correction signal (android/app/src/main/cpp/echo_monitor.h).
// prepare / reset: control thread, streams stopped. Setters: any thread (atomic). capture / repeats /
// correction / active: render thread only, no allocation/locking.
typedef struct EchoMonitorHandle EchoMonitorHandle;

EchoMonitorHandle* _Nonnull em_create(void);
void em_destroy(EchoMonitorHandle* _Nullable h);
// Allocates.
void em_prepare(EchoMonitorHandle* _Nonnull h, int sampleRate, int channels, int maxBlockFrames);
void em_reset(EchoMonitorHandle* _Nonnull h);
void em_set_delay_ms(EchoMonitorHandle* _Nonnull h, float delayMs);
void em_set_feedback(EchoMonitorHandle* _Nonnull h, float feedback);
void em_set_tone(EchoMonitorHandle* _Nonnull h, float tone);
void em_set_reverb_mix(EchoMonitorHandle* _Nonnull h, float mix);
void em_set_dry_gain(EchoMonitorHandle* _Nonnull h, float d);
void em_set_enabled(EchoMonitorHandle* _Nonnull h, bool on);
void em_set_autotune_hold(EchoMonitorHandle* _Nonnull h, bool held);
void em_set_round_trip_ms(EchoMonitorHandle* _Nonnull h, double ms);
// Every block, with the echo's input (interleaved) and gain.
void em_capture(EchoMonitorHandle* _Nonnull h, const float* _Nonnull preEcho, int frames, float gain);
// Interleaved repeats of the last em_capture; may be processed in place. Valid after em_prepare.
float* _Nonnull em_repeats(EchoMonitorHandle* _Nonnull h);
// full, out: interleaved, the block given to the last em_capture.
void em_correction(EchoMonitorHandle* _Nonnull h, const float* _Nonnull full, float* _Nonnull out,
                   int frames, float master);
bool em_active(const EchoMonitorHandle* _Nonnull h);
int em_advance_ms(const EchoMonitorHandle* _Nonnull h);

// Round trip measurement (android/app/src/main/cpp/delay_probe.h). Thread contract as in delay_probe.h:
// prepare/start/finish from the control thread (prepare with the stream stopped and no analyse running),
// process from the render thread, analyse from a worker while captured, cancel and the queries anywhere.
typedef struct DelayProbeHandle DelayProbeHandle;

DelayProbeHandle* _Nonnull dp_create(void);
void dp_destroy(DelayProbeHandle* _Nullable h);
// Allocates.
void dp_prepare(DelayProbeHandle* _Nonnull h, int sampleRate);
// False = not started (not prepared, or the last measurement is not finished).
bool dp_start(DelayProbeHandle* _Nonnull h);
void dp_cancel(DelayProbeHandle* _Nonnull h);
// mic: raw input, interleaved. Adds the chirp to out (every channel). Returns the voice's gain target.
float dp_process(DelayProbeHandle* _Nonnull h, const float* _Nonnull mic, float* _Nonnull out,
                 int frames, int channels);
bool dp_running(const DelayProbeHandle* _Nonnull h);
// Render thread: a chirp is half played, so keep calling dp_process (a cancelled one fades out there).
bool dp_sounding(const DelayProbeHandle* _Nonnull h);
bool dp_captured(const DelayProbeHandle* _Nonnull h);
// Milliseconds, or -1 when rejected.
double dp_analyse(const DelayProbeHandle* _Nonnull h);
void dp_finish(DelayProbeHandle* _Nonnull h);

// Lock-free float cell for main-thread -> render-thread parameter handoff
// (std::atomic<float>, relaxed store/load; same design as the Android echo
// params). Create/destroy on the control thread only; store/load any thread.
typedef struct AtomicFloat AtomicFloat;

AtomicFloat* _Nonnull af_create(float initial);
void af_destroy(AtomicFloat* _Nullable a);
void af_store(AtomicFloat* _Nonnull a, float v);
float af_load(const AtomicFloat* _Nonnull a);

// Lock-free counter: the render thread counts, the main thread reads (std::atomic<int>, relaxed).
typedef struct AtomicInt AtomicInt;

AtomicInt* _Nonnull ai_create(void);  // starts at 0
void ai_destroy(AtomicInt* _Nullable a);
void ai_increment(AtomicInt* _Nonnull a);
int ai_load(const AtomicInt* _Nonnull a);

#ifdef __cplusplus
}
#endif

#endif  // ECHOMIC_DSP_BRIDGE_H
