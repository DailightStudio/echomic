#ifndef ECHOMIC_AUDIO_ENGINE_H
#define ECHOMIC_AUDIO_ENGINE_H

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <mutex>
#include <vector>

#include <oboe/Oboe.h>

#include "echo_effect.h"
#include "compressor.h"
#include "reverb.h"
#include "high_pass_filter.h"
#include "noise_gate.h"
#include "frequency_shifter.h"
#include "eq5band.h"
#include "feedback_suppressor.h"
#include "recorder.h"
#include "pitch_corrector.h"
#include "mr_player.h"

/**
 * Full-duplex low-latency engine built on Oboe's FullDuplexStream helper.
 *
 * The output stream is the master clock: oboe::FullDuplexStream's own
 * onAudioReady() drives the whole thing -- it drains/primes the input
 * stream's internal buffer against the output callback's cadence and then
 * hands both buffers to onBothStreamsReady(), which is where the DSP chain
 * runs in place before the result is copied to the output buffer. The input
 * stream itself has no data callback; FullDuplexStream reads it with a
 * non-blocking read() from inside the output callback.
 *
 * Both streams request AAudio LowLatency + Exclusive Float so the framework
 * can pick the fast mixer path, with Oboe's built-in automatic fallback to
 * Shared mode if Exclusive isn't available on the device.
 */
class AudioEngine : public oboe::AudioStreamErrorCallback {
public:
    // Output device types the recording delay is remembered for (AudioEnginePlugin.outputKind()).
    enum Route { kRouteSpeaker = 0, kRouteWired = 1, kRouteBluetooth = 2, kRouteOther = 3, kMrRoutes = 4 };
    AudioEngine();
    ~AudioEngine() override;

    bool start();
    void stop();

    // Capped at 4x: the sim that found the limiter overshoot (fix 3) also
    // showed unusably harsh limiting artifacts above this with the old
    // UI's up-to-8x boost slider.
    void setGain(float gain) {
        gain_.store(std::min(std::max(gain, 0.0f), kMaxGain));
    }
    void setBoost(bool enabled)       { boost_.store(enabled); }
    void setEchoDelay(float delayMs) { echo_.setDelayMs(delayMs); }
    void setEchoFeedback(float feedback) { echo_.setFeedback(feedback); }
    void setEchoTone(float tone) { echo_.setTone(tone); }
    void setReverbWet(float wet)      { reverb_.setWet(wet); }
    void setMasterGain(float gain)    { masterGain_.store(gain); }
    void setGateThreshold(float db)         { gate_.setThresholdDb(db); }
    void setEQBand(int band, float gainDb)   { eq_.setBandGain(band, gainDb); }
    void setFrequencyShiftEnabled(bool en)   { freqShifter_.enabled.store(en); }
    void setAutotuneHold(bool on)            { tuner_.setHold(on); }
    void setPitchMonitor(bool on)            { tuner_.setMonitor(on); }
    // Records the post-limiter output to a WAV at `path`. Ends on
    // stopRecording(), maxSeconds, free space below minFreeBytes (reason "low_space"; 0 = never),
    // or any closeStreams() (reason "engine").
    bool startRecording(const char *path, int maxSeconds, int64_t minFreeBytes);
    void stopRecording(const char *reason);
    bool isRecording() const              { return recorder_.isRecording(); }
    int64_t recordingDurationMs() const   { return recorder_.durationMs(); }
    std::string recordingStopReason()     { return recorder_.lastReason(); }
    // ---- MR (accompaniment) transport; see mr_player.h for the thread contract. ----
    // mrLoad: MrPlayer::kLoadOk, kLoadUnsupportedRate (file above 2x the stream rate, left
    // unloaded) or kLoadBadArgs. mrUnload/mrLoad run with the decoder (producer) stopped.
    int mrLoad(int fileRate, int64_t durationMs);
    void mrUnload()                       { mr_.unload(); mrFileRate_.store(0); }
    void mrSetPlaying(bool on)            { mr_.setPlaying(on); }
    void mrSetVolume(float v)             { mr_.setVolume(v); }
    void mrBeginSeek(int64_t ms)          { mr_.beginSeek(ms * mrFileRate_.load() / 1000); }
    int mrFreeFrames() const              { return mr_.freeFrames(); }
    int mrPush(const float *data, int frames, int ch) { return mr_.pushInterleaved(data, frames, ch); }
    void mrMarkEnd()                      { mr_.markEnd(); }
    int64_t mrPositionMs() const          { return mr_.positionMs(); }
    int mrState() const                   { return mr_.state(); }
    int mrEndCount() const                { return static_cast<int>(mr_.endCount()); }
    // Re-reads the stream latencies and moves the recording delay when they changed by >= 10 ms (never
    // while recording). Skips the tick when a stream (re)open holds the lifecycle lock.
    void updateMrRecordDelay();
    // Speaker mode: VoiceCommunication input preset (platform AEC) plus
    // gain caps. Live-switches the streams if the engine is running.
    void setSpeakerAecDesired(bool on);
    // Output device type the next openStreams() runs on (kRouteSpeaker/Wired/Bluetooth/Other; anything
    // else counts as other): keys the remembered recording delay. Set by the plugin from the device list.
    void setOutputRoute(int route) {
        outputRoute_.store(route >= 0 && route < kMrRoutes ? route : kRouteOther);
    }
    bool isSpeakerAecActive() const   { return speakerAecActive_.load(); }
    float getRmsLevel() const         { return rmsLevel_.load(); }
    float getPitchHz() const          { return tuner_.lastDetectedHz(); }
    bool isRunning() const            { return running_.load(); }
    // Mic -> callback -> speaker round-trip estimate in ms (input + output
    // stream latency as Oboe reports them); < 0 while not running.
    double getLatencyMs();
    // True when the last getLatencyMs() included the typical input latency instead of a reading.
    bool isLatencyEstimated() const   { return latencyEstimated_.load(); }

    // oboe::AudioStreamErrorCallback (registered on the output stream only;
    // FullDuplexStream's contract is that the caller stops/closes the input
    // stream and, for ErrorDisconnected, reopens both streams).
    void onErrorAfterClose(oboe::AudioStream *stream, oboe::Result error) override;

private:
    // oboe::FullDuplexStream itself declares virtual start()/stop() methods
    // (returning oboe::Result) that would collide with AudioEngine's own
    // differently-typed, JNI-facing start()/stop() if AudioEngine inherited
    // it directly (same name+params, incompatible return type -> a hard
    // compile error, not just shadowing). So it is held as a member instead,
    // the same composition Google's own LiveEffect sample uses
    // (LiveEffectEngine holds a FullDuplexPass rather than inheriting it).
    class DuplexProcessor : public oboe::FullDuplexStream {
    public:
        explicit DuplexProcessor(AudioEngine *engine) : engine_(engine) {}
        oboe::DataCallbackResult onBothStreamsReady(const void *inputData,
                                                     int numInputFrames,
                                                     void *outputData,
                                                     int numOutputFrames) override;
        // FullDuplexStream::onAudioReady() (see the vendored
        // FullDuplexStream.h) treats a failed readInput() as a silent
        // DataCallbackResult::Stop -- no error callback, so without this
        // override running_ never notices and the UI meter just freezes.
        oboe::ResultWithValue<int32_t> readInput(int32_t numFrames) override;

    private:
        AudioEngine *engine_;
    };

    bool openStreams();
    // lifecycleLock_ held. True once a complete latency measurement was obtained (applied or not), or
    // (lastTry) once the output latency plus a typical input latency was used instead.
    bool updateMrRecordDelayLocked(bool lastTry = false);
    // lifecycleLock_ held: polls updateMrRecordDelayLocked every 100 ms until it succeeds; the last
    // poll accepts the output-only fallback.
    void startMrDelayRetry();
    void closeStreams();
    void runDsp(float *buf, int numFrames);
    oboe::DataCallbackResult processBothStreamsReady(const void *inputData,
                                                      int numInputFrames,
                                                      void *outputData,
                                                      int numOutputFrames);
    void handleInputReadFailure();
    void scheduleModeSwitch();

    DuplexProcessor duplex_;

    std::shared_ptr<oboe::AudioStream> inputStream_;
    std::shared_ptr<oboe::AudioStream> outputStream_;

    EchoEffect echo_;
    Compressor comp_;
    ReverbEffect reverb_;
    HighPassFilter hpf_;
    NoiseGate gate_;
    FrequencyShifter freqShifter_;
    EQ5Band eq_;
    FeedbackSuppressor suppressor_;
    PitchCorrector tuner_;
    Recorder recorder_;
    // MR mix (plan_grow_109 M3). mrLive_ / recMix_ are sized like scratch_ in openStreams();
    // renderFrames_ is the stream clock the MR history is indexed by (audio thread only,
    // reset to 0 with every openStreams()).
    MrPlayer mr_;
    std::vector<float> mrLive_, recMix_;
    int64_t renderFrames_ = 0;
    std::atomic<int> mrFileRate_{0};
    // Recording delay D (lifecycleLock_): the applied value, whether it came from a measurement (else
    // an estimate), the last measurement per path ([output route][0 raw, 1 speaker AEC]; < 0 = none),
    // the route the open streams were started on, and the epoch that ends a stale retry thread.
    double mrDelayMs_ = 0.0;
    bool mrDelayMeasured_ = false;
    double mrPathDelayMs_[kMrRoutes][2] = {{-1.0, -1.0}, {-1.0, -1.0}, {-1.0, -1.0}, {-1.0, -1.0}};
    int mrRoute_ = 0;
    std::atomic<int> outputRoute_{0};
    uint32_t mrDelayEpoch_ = 0;
    // Master gain the previous block's MR was scaled with (audio thread); < 0 = snap on the next block.
    float mrGainPrev_ = -1.0f;
    std::atomic<float> masterGain_{1.0f};
    std::atomic<float> rmsLevel_{0.0f};
    std::atomic<float> gain_{1.0f};
    // false = no amplification: input gain pinned to 1.0 and compressor bypassed entirely.
    std::atomic<bool> boost_{true};
    // Desired = what the next openStreams() uses; active = what the current
    // streams were opened with (read by runDsp() for the gain caps).
    std::atomic<bool> speakerAecDesired_{false};
    std::atomic<bool> speakerAecActive_{false};
    std::atomic<bool> latencyEstimated_{false};

    // Scratch buffer the DSP chain processes in place before it is copied to
    // the (read-only, from our side) output buffer. Sized once in
    // openStreams() to the output stream's buffer capacity -- never resized
    // on the audio thread.
    std::vector<float> scratch_;

    int channelCount_ = 1;
    int sampleRate_ = 48000;

    std::mutex lifecycleLock_;
    std::atomic<bool> running_{false};

    // Bumped on every start()/stop() and successful reconnect so a debounced
    // restart thread (or a stale/late error callback from an already-replaced
    // stream pair) can recognize it is no longer relevant and bail out
    // instead of acting on a torn-down engine.
    std::atomic<uint64_t> generation_{0};

    // Guards handleInputReadFailure() so a run of consecutive failing
    // callbacks (before the stream actually stops) only spawns one
    // handler thread instead of one per callback.
    std::atomic<bool> inputFailurePending_{false};
    // Same one-shot guard for scheduleModeSwitch().
    std::atomic<bool> modeSwitchPending_{false};

    static constexpr float kMaxGain = 4.0f;
    // Added to the reported round trip when delaying the MR in the recording; set from the D loopback check.
    static constexpr double kMrSyncTrimMs = 0.0;
    // Estimated mic -> speaker round trip until the first measurement (typical LowLatency path / the
    // slower VoiceCommunication speaker path).
    static constexpr double kMrDefaultDelayMs = 40.0;
    static constexpr double kMrDefaultDelayAecMs = 80.0;
    // Input latency assumed when only the output latency can be read (input never gets a timestamp).
    static constexpr double kMrInputLatencyFallbackMs = 20.0;
    // Speaker mode: the AEC cannot cancel clipped output, so keep headroom.
    static constexpr float kSpeakerMaxGain = 2.0f;
    static constexpr float kSpeakerMasterCap = 0.7f;
};

#endif  // ECHOMIC_AUDIO_ENGINE_H
