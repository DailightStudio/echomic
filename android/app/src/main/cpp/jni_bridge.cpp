#include <jni.h>

#include <memory>
#include <string>

#include "audio_engine.h"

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
    JNIEnv *env, jobject /*thiz*/, jstring path, jint maxSeconds) {
    if (!gEngine || !path) return JNI_FALSE;
    const char *cPath = env->GetStringUTFChars(path, nullptr);
    if (!cPath) return JNI_FALSE;
    const bool ok = gEngine->startRecording(cPath, static_cast<int>(maxSeconds));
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

}  // extern "C"
