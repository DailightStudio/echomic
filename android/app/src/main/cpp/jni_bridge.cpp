#include <jni.h>

#include <cstdint>
#include <memory>
#include <new>
#include <string>
#include <vector>

#include "audio_engine.h"
#include "offline_fx.h"

// Single process-wide engine instance shared by all JNI calls. Created
// eagerly in JNI_OnLoad (which System.loadLibrary() runs synchronously
// before any native method can be invoked) so that setters called before the
// first nativeStart() are not silently dropped -- the engine buffers every
// parameter on its own atomics/control-thread state regardless of whether
// the Oboe streams are open yet.
static std::unique_ptr<AudioEngine> gEngine;

extern "C" {

JNIEXPORT jint JNI_OnLoad(JavaVM * /*vm*/, void * /*reserved*/) {
    if (!gEngine) {
        gEngine = std::make_unique<AudioEngine>();
    }
    return JNI_VERSION_1_6;
}

JNIEXPORT jboolean JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeStart(JNIEnv * /*env*/,
                                                              jobject /*thiz*/) {
    // Defensive fallback: JNI_OnLoad should always have run first, but avoid
    // ever dereferencing a null engine if that assumption is ever violated.
    if (!gEngine) {
        gEngine = std::make_unique<AudioEngine>();
    }
    return gEngine->start() ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeStop(JNIEnv * /*env*/,
                                                             jobject /*thiz*/) {
    if (gEngine) {
        gEngine->stop();
    }
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeSetGain(JNIEnv * /*env*/,
                                                               jobject /*thiz*/,
                                                               jfloat gain) {
    if (gEngine) {
        gEngine->setGain(static_cast<float>(gain));
    }
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeSetEchoDelay(
    JNIEnv * /*env*/, jobject /*thiz*/, jfloat delayMs) {
    if (gEngine) {
        gEngine->setEchoDelay(static_cast<float>(delayMs));
    }
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeSetEchoFeedback(
    JNIEnv * /*env*/, jobject /*thiz*/, jfloat feedback) {
    if (gEngine) {
        gEngine->setEchoFeedback(static_cast<float>(feedback));
    }
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeSetEchoTone(
    JNIEnv * /*env*/, jobject /*thiz*/, jfloat tone) {
    if (gEngine) {
        gEngine->setEchoTone(static_cast<float>(tone));
    }
}

JNIEXPORT jfloat JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeGetRmsLevel(JNIEnv * /*env*/,
                                                                     jobject /*thiz*/) {
    return gEngine ? static_cast<jfloat>(gEngine->getRmsLevel()) : 0.0f;
}

JNIEXPORT jdouble JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeGetLatencyMs(JNIEnv * /*env*/,
                                                                      jobject /*thiz*/) {
    return gEngine ? static_cast<jdouble>(gEngine->getLatencyMs()) : -1.0;
}

JNIEXPORT jboolean JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeIsLatencyEstimated(JNIEnv * /*env*/,
                                                                            jobject /*thiz*/) {
    return (gEngine && gEngine->isLatencyEstimated()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeIsRunning(JNIEnv * /*env*/,
                                                                   jobject /*thiz*/) {
    return (gEngine && gEngine->isRunning()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeSetReverbWet(JNIEnv * /*env*/,
                                                                      jobject /*thiz*/,
                                                                      jfloat wet) {
    if (gEngine) gEngine->setReverbWet(static_cast<float>(wet));
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeSetMasterGain(JNIEnv * /*env*/,
                                                                       jobject /*thiz*/,
                                                                       jfloat gain) {
    if (gEngine) gEngine->setMasterGain(static_cast<float>(gain));
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeSetGateThreshold(
    JNIEnv * /*env*/, jobject /*thiz*/, jfloat db) {
    if (gEngine) gEngine->setGateThreshold(static_cast<float>(db));
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeSetEQBand(
    JNIEnv * /*env*/, jobject /*thiz*/, jint band, jfloat gainDb) {
    if (gEngine) gEngine->setEQBand(static_cast<int>(band), static_cast<float>(gainDb));
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeSetBoost(
    JNIEnv * /*env*/, jobject /*thiz*/, jboolean enabled) {
    if (gEngine) gEngine->setBoost(enabled == JNI_TRUE);
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeSetFrequencyShift(
    JNIEnv * /*env*/, jobject /*thiz*/, jboolean enabled) {
    if (gEngine) gEngine->setFrequencyShiftEnabled(enabled == JNI_TRUE);
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeSetSpeakerAec(
    JNIEnv * /*env*/, jobject /*thiz*/, jboolean on) {
    if (gEngine) gEngine->setSpeakerAecDesired(on == JNI_TRUE);
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeSetOutputRoute(
    JNIEnv * /*env*/, jobject /*thiz*/, jint route) {
    if (gEngine) gEngine->setOutputRoute(static_cast<int>(route));
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeSetAutotuneHold(
    JNIEnv * /*env*/, jobject /*thiz*/, jboolean on) {
    if (gEngine) gEngine->setAutotuneHold(on == JNI_TRUE);
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeSetPitchMonitor(
    JNIEnv * /*env*/, jobject /*thiz*/, jboolean on) {
    if (gEngine) gEngine->setPitchMonitor(on == JNI_TRUE);
}

JNIEXPORT jfloat JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeGetPitchHz(
    JNIEnv * /*env*/, jobject /*thiz*/) {
    return gEngine ? static_cast<jfloat>(gEngine->getPitchHz()) : 0.0f;
}

JNIEXPORT jboolean JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeIsSpeakerAecActive(
    JNIEnv * /*env*/, jobject /*thiz*/) {
    return (gEngine && gEngine->isSpeakerAecActive()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeStartRecording(
    JNIEnv *env, jobject /*thiz*/, jstring path, jint maxSeconds, jlong minFreeBytes) {
    if (!gEngine || !path) return JNI_FALSE;
    const char *cPath = env->GetStringUTFChars(path, nullptr);
    if (!cPath) return JNI_FALSE;
    const bool ok = gEngine->startRecording(cPath, static_cast<int>(maxSeconds),
                                             static_cast<int64_t>(minFreeBytes));
    env->ReleaseStringUTFChars(path, cPath);
    return ok ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeStopRecording(
    JNIEnv * /*env*/, jobject /*thiz*/) {
    if (gEngine) gEngine->stopRecording("user");
}

JNIEXPORT jboolean JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeIsRecording(
    JNIEnv * /*env*/, jobject /*thiz*/) {
    return (gEngine && gEngine->isRecording()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jlong JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeRecordingDurationMs(
    JNIEnv * /*env*/, jobject /*thiz*/) {
    return gEngine ? static_cast<jlong>(gEngine->recordingDurationMs()) : 0;
}

JNIEXPORT jstring JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeRecordingStopReason(
    JNIEnv *env, jobject /*thiz*/) {
    const std::string reason = gEngine ? gEngine->recordingStopReason() : std::string();
    return env->NewStringUTF(reason.c_str());
}

// Same gEngine->isRunning() query as AudioEnginePlugin's nativeIsRunning,
// bound to MainActivity too so Back (popSystemNavigator()) can check it
// synchronously without going through the Flutter plugin/method channel.
JNIEXPORT jboolean JNICALL
Java_com_dailightstudio_echomic_MainActivity_nativeIsRunning(JNIEnv * /*env*/,
                                                               jobject /*thiz*/) {
    return (gEngine && gEngine->isRunning()) ? JNI_TRUE : JNI_FALSE;
}

// ---- MR (accompaniment) transport, plan_grow_109 M3/M4 ----------------------------------------
// All of these run on Kotlin threads (main / mr-decode), never on the audio thread.
// nativeMrLoad: 0 ok, 1 file rate above 2x the stream rate (left unloaded), 2 bad arguments.
JNIEXPORT jint JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeMrLoad(
    JNIEnv * /*env*/, jobject /*thiz*/, jint fileRate, jlong durationMs) {
    return gEngine ? static_cast<jint>(gEngine->mrLoad(static_cast<int>(fileRate),
                                                       static_cast<int64_t>(durationMs)))
                   : 2;
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeMrUnload(JNIEnv * /*env*/, jobject /*thiz*/) {
    if (gEngine) gEngine->mrUnload();
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeMrSetPlaying(
    JNIEnv * /*env*/, jobject /*thiz*/, jboolean on) {
    if (gEngine) gEngine->mrSetPlaying(on == JNI_TRUE);
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeMrSetVolume(
    JNIEnv * /*env*/, jobject /*thiz*/, jfloat v) {
    if (gEngine) gEngine->mrSetVolume(static_cast<float>(v));
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeMrBeginSeek(
    JNIEnv * /*env*/, jobject /*thiz*/, jlong ms) {
    if (gEngine) gEngine->mrBeginSeek(static_cast<int64_t>(ms));
}

JNIEXPORT jint JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeMrFreeFrames(
    JNIEnv * /*env*/, jobject /*thiz*/) {
    return gEngine ? static_cast<jint>(gEngine->mrFreeFrames()) : 0;
}

// buf: direct ByteBuffer in native byte order holding `frames` interleaved float frames of `ch`
// channels. Reads it in place (no copy); returns the frames taken (0 on any invalid argument).
JNIEXPORT jint JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeMrPush(
    JNIEnv *env, jobject /*thiz*/, jobject buf, jint frames, jint ch) {
    if (!gEngine || !buf || frames <= 0 || ch <= 0 || ch > 32) return 0;
    void *addr = env->GetDirectBufferAddress(buf);
    const jlong cap = env->GetDirectBufferCapacity(buf);
    if (!addr || cap < 0 || (reinterpret_cast<uintptr_t>(addr) & 3u) != 0) return 0;
    if (static_cast<int64_t>(frames) * ch * static_cast<int64_t>(sizeof(float)) > cap) return 0;
    return static_cast<jint>(gEngine->mrPush(static_cast<const float *>(addr), frames, ch));
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeMrMarkEnd(JNIEnv * /*env*/, jobject /*thiz*/) {
    if (gEngine) gEngine->mrMarkEnd();
}

JNIEXPORT jlong JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeMrPositionMs(
    JNIEnv * /*env*/, jobject /*thiz*/) {
    return gEngine ? static_cast<jlong>(gEngine->mrPositionMs()) : 0;
}

// 0 none, 1 paused, 2 playing, 3 ended, 4 error (loaded but unplayable at the stream rate).
JNIEXPORT jint JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeMrState(JNIEnv * /*env*/, jobject /*thiz*/) {
    return gEngine ? static_cast<jint>(gEngine->mrState()) : 0;
}

// Number of song ends the audio thread has reached (wraps): see MrPlayState.
JNIEXPORT jint JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeMrEndCount(JNIEnv * /*env*/, jobject /*thiz*/) {
    return gEngine ? static_cast<jint>(gEngine->mrEndCount()) : 0;
}

JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_AudioEnginePlugin_nativeMrUpdateDelay(
    JNIEnv * /*env*/, jobject /*thiz*/) {
    if (gEngine) gEngine->updateMrRecordDelay();
}

// ---- File echo (plan_grow_109 F2): offline render of a decoded file; see offline_fx.h -------------
// Not part of the live engine: a session is owned by one Kotlin render thread (FileEchoPlugin) and shares
// nothing with gEngine except nativeIsRecording below, which only reads an atomic flag.

namespace {
struct OfxSession {
    OfflineFx fx;
    WavWriter wav;
    std::vector<float> buf;
    int channels = 1;
};
constexpr int kOfxTailChunk = 4096;
}  // namespace

// Returns an opaque handle, 0 on any failure (bad rate/channels/path, cannot create the file).
JNIEXPORT jlong JNICALL
Java_com_dailightstudio_echomic_FileEchoPlugin_nativeOfxBegin(
    JNIEnv *env, jobject /*thiz*/, jstring path, jint sampleRate, jint channels,
    jfloat delayMs, jfloat feedback, jfloat tone, jfloat reverbMix) {
    if (!path) return 0;
    auto *s = new (std::nothrow) OfxSession();
    if (!s) return 0;
    const char *cPath = env->GetStringUTFChars(path, nullptr);
    if (!cPath) { delete s; return 0; }
    const bool ok = s->fx.prepare(sampleRate, channels, delayMs, feedback, tone, reverbMix) &&
                    s->wav.open(cPath, sampleRate, channels);
    env->ReleaseStringUTFChars(path, cPath);
    if (!ok) { delete s; return 0; }
    s->channels = channels;
    return reinterpret_cast<jlong>(s);
}

// arr: interleaved float, at least frames * channels long. Echo, reverb, limiter, then written.
JNIEXPORT jboolean JNICALL
Java_com_dailightstudio_echomic_FileEchoPlugin_nativeOfxFeed(
    JNIEnv *env, jobject /*thiz*/, jlong handle, jfloatArray arr, jint frames) {
    auto *s = reinterpret_cast<OfxSession *>(handle);
    if (!s || !arr || frames <= 0) return JNI_FALSE;
    const jsize n = static_cast<jsize>(frames) * s->channels;
    if (static_cast<int64_t>(frames) * s->channels > env->GetArrayLength(arr)) return JNI_FALSE;
    s->buf.resize(static_cast<size_t>(n));
    env->GetFloatArrayRegion(arr, 0, n, s->buf.data());
    s->fx.process(s->buf.data(), frames);
    return s->wav.write(s->buf.data(), frames) ? JNI_TRUE : JNI_FALSE;
}

// Writes the tail and closes the file; true only when the file is complete.
JNIEXPORT jboolean JNICALL
Java_com_dailightstudio_echomic_FileEchoPlugin_nativeOfxFinish(
    JNIEnv * /*env*/, jobject /*thiz*/, jlong handle) {
    auto *s = reinterpret_cast<OfxSession *>(handle);
    if (!s) return JNI_FALSE;
    s->buf.resize(static_cast<size_t>(kOfxTailChunk) * s->channels);
    bool ok = true;
    for (int n; ok && (n = s->fx.processTail(s->buf.data(), kOfxTailChunk)) > 0;) {
        ok = s->wav.write(s->buf.data(), n);
    }
    const bool closed = s->wav.close();
    return (ok && closed) ? JNI_TRUE : JNI_FALSE;
}

// Frees the session (closes the file unpatched if finish was not reached).
JNIEXPORT void JNICALL
Java_com_dailightstudio_echomic_FileEchoPlugin_nativeOfxEnd(
    JNIEnv * /*env*/, jobject /*thiz*/, jlong handle) {
    delete reinterpret_cast<OfxSession *>(handle);
}

JNIEXPORT jboolean JNICALL
Java_com_dailightstudio_echomic_FileEchoPlugin_nativeIsRecording(
    JNIEnv * /*env*/, jobject /*thiz*/) {
    return (gEngine && gEngine->isRecording()) ? JNI_TRUE : JNI_FALSE;
}

}  // extern "C"
