#include "audio_engine.h"

#include <android/log.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <thread>

#define LOG_TAG "EchomicEngine"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

namespace {
// Debounce before reopening streams after ErrorDisconnected (headset/BT
// plug event): gives the audio route a moment to settle so the reopen
// doesn't race the system still tearing down/renegotiating the old route.
constexpr auto kRestartDebounce = std::chrono::milliseconds(300);
// Right after duplex_.start() the streams have no timestamp yet, so the round trip D cannot be
// measured. A background retry polls until the first complete measurement (or gives up after ~3 s).
constexpr auto kMrDelayRetryInterval = std::chrono::milliseconds(100);
constexpr int kMrDelayRetries = 30;
}  // namespace

AudioEngine::AudioEngine() : duplex_(this) {}

AudioEngine::~AudioEngine() {
    stop();
}

oboe::DataCallbackResult AudioEngine::DuplexProcessor::onBothStreamsReady(
        const void *inputData, int numInputFrames, void *outputData, int numOutputFrames) {
    return engine_->processBothStreamsReady(inputData, numInputFrames, outputData,
                                             numOutputFrames);
}

oboe::ResultWithValue<int32_t> AudioEngine::DuplexProcessor::readInput(int32_t numFrames) {
    oboe::ResultWithValue<int32_t> result = oboe::FullDuplexStream::readInput(numFrames);
    if (!result) {
        // Audio-thread context (inside the output stream's realtime
        // callback): hand off to handleInputReadFailure(), which stays
        // allocation/lock-free itself and only ever spawns one background
        // thread per failure window.
        engine_->handleInputReadFailure();
    }
    return result;
}

bool AudioEngine::start() {
    std::lock_guard<std::mutex> lock(lifecycleLock_);
    if (running_.load()) return true;
    generation_.fetch_add(1, std::memory_order_relaxed);
    if (!openStreams()) {
        closeStreams();
        return false;
    }
    running_.store(true);
    return true;
}

void AudioEngine::stop() {
    std::lock_guard<std::mutex> lock(lifecycleLock_);
    if (!running_.load() && !inputStream_ && !outputStream_) return;
    // Invalidate any restart thread that might currently be sleeping off a
    // disconnect debounce, and any late error callback from the streams
    // closeStreams() is about to tear down.
    generation_.fetch_add(1, std::memory_order_relaxed);
    running_.store(false);
    mr_.setPlaying(false);  // the MR pauses at its position; Play again after the next Start
    closeStreams();
}

bool AudioEngine::openStreams() {
    const bool aec = speakerAecDesired_.load();

    // ---- Output stream first so we can match its format for the input. ----
    oboe::AudioStreamBuilder outBuilder;
    outBuilder.setDirection(oboe::Direction::Output)
        ->setPerformanceMode(oboe::PerformanceMode::LowLatency)
        ->setSharingMode(oboe::SharingMode::Exclusive)
        ->setFormat(oboe::AudioFormat::Float)
        ->setChannelCount(oboe::ChannelCount::Mono)
        ->setDataCallback(&duplex_)
        ->setErrorCallback(this)
        // Usage::Game (Android/Oboe's documented low-latency "pro audio"
        // usage) + ContentType::Music, NOT VoiceCommunication:
        // VoiceCommunication puts the stream on the telephony audio path,
        // which (a) routes to the earpiece instead of the loudspeaker when
        // no headset is attached, (b) ties its volume to the call-volume
        // stream instead of the media volume keys, and (c) can duck/pause
        // other apps' playback the way an incoming call would. Game+Music
        // avoids all three while keeping the low-latency fast-mixer path.
        // Output stays on this media path even in speaker mode; only the
        // input preset changes.
        ->setUsage(oboe::Usage::Game)
        ->setContentType(oboe::ContentType::Music);

    oboe::Result result = outBuilder.openStream(outputStream_);
    if (result != oboe::Result::OK) {
        LOGE("Failed to open output stream: %s", oboe::convertToText(result));
        return false;
    }

    sampleRate_ = outputStream_->getSampleRate();
    channelCount_ = outputStream_->getChannelCount();

    // ---- Input stream, matched to the output's rate/channels. ----
    // No data/error callback: under the FullDuplexStream pattern the input
    // stream is read with a non-blocking read() from inside the output
    // stream's callback (see onBothStreamsReady()/FullDuplexStream), so it
    // needs no callback thread of its own.
    oboe::AudioStreamBuilder inBuilder;
    inBuilder.setDirection(oboe::Direction::Input)
        ->setPerformanceMode(oboe::PerformanceMode::LowLatency)
        ->setSharingMode(oboe::SharingMode::Exclusive)
        ->setFormat(oboe::AudioFormat::Float)
        ->setSampleRate(sampleRate_)
        ->setChannelCount(channelCount_)
        // VoiceCommunication is the source the audio policy attaches the
        // platform AEC to (speaker mode only).
        ->setInputPreset(aec ? oboe::InputPreset::VoiceCommunication
                             : oboe::InputPreset::VoicePerformance)
        // BT routes (e.g. HFP mics) may only offer 8/16 kHz PCM16 mono; let
        // Oboe resample/convert to the output format instead of failing start().
        ->setChannelConversionAllowed(true)
        ->setFormatConversionAllowed(true)
        ->setSampleRateConversionQuality(oboe::SampleRateConversionQuality::Medium)
        // Oboe's recommended sizing so the input stream has enough headroom
        // that the output callback's non-blocking reads don't starve it.
        ->setBufferCapacityInFrames(outputStream_->getBufferCapacityInFrames() * 2);

    result = inBuilder.openStream(inputStream_);
    if (result != oboe::Result::OK) {
        LOGE("Failed to open input stream: %s", oboe::convertToText(result));
        return false;
    }

    // With conversion enabled above, Oboe delivers the input already matched
    // to the requested rate/channels, so a mismatch here should be impossible.
    // Keep the check as a safety net since mis-clocked samples would corrupt
    // every filter downstream.
    if (inputStream_->getSampleRate() != sampleRate_ ||
        inputStream_->getChannelCount() != channelCount_) {
        LOGE("Format negotiation failed despite conversion enabled: "
             "in rate=%d ch=%d, out rate=%d ch=%d",
             inputStream_->getSampleRate(), inputStream_->getChannelCount(),
             sampleRate_, channelCount_);
        return false;
    }

    // Prepare the DSP chain for the negotiated format.
    echo_.prepare(sampleRate_, channelCount_);
    echo_.reset();

    comp_.prepare(sampleRate_);
    comp_.reset();

    reverb_.prepare(sampleRate_);
    reverb_.reset();

    hpf_.prepare(sampleRate_);
    gate_.prepare(sampleRate_);
    freqShifter_.prepare(static_cast<float>(sampleRate_));
    eq_.prepare(static_cast<float>(sampleRate_));
    suppressor_.prepare(static_cast<float>(sampleRate_), channelCount_);
    tuner_.prepare(static_cast<float>(sampleRate_), channelCount_);  // also resets
    // MR: re-plans the resampler for this stream rate and clears its history (the stream restart
    // marker). A false return means the loaded file is above 2x the rate: mr_.state() is now 4 and
    // the plugin reports it from its poll loop; the MR stays silent until a usable prepare/load.
    if (!mr_.prepare(sampleRate_)) {
        LOGE("MR unusable at stream rate %d (state %d)", sampleRate_, mr_.state());
    }
    renderFrames_ = 0;
    mrGainPrev_ = -1.0f;  // first block snaps to the master gain
    // Recording delay D until the first complete latency measurement (which fails right after the
    // start): what this path measured last time, else a typical round trip for the path. Set before the
    // streams run so the very first recorded block is not at D = 0.
    mrDelayMeasured_ = false;
    mrRoute_ = outputRoute_.load();
    {
        const double prev = mrPathDelayMs_[mrRoute_][aec ? 1 : 0];
        const double est = prev >= 0.0 ? prev : (aec ? kMrDefaultDelayAecMs : kMrDefaultDelayMs);
        // A recording still running (it should not be) keeps D; mrDelayMs_ then stays the applied value.
        if (mr_.setRecordDelayFrames(static_cast<int>(est * sampleRate_ / 1000.0 + 0.5),
                                     recorder_.isRecording())) {
            mrDelayMs_ = est;
        }
    }

    // Scratch buffer the DSP chain processes in place, sized to the same
    // bound FullDuplexStream uses for its own internal input buffer so a
    // single onBothStreamsReady() callback can never see more input frames
    // than this holds. Allocated here (control thread, before streams
    // start), never resized on the audio thread.
    const int scratchCapacityFrames = outputStream_->getBufferCapacityInFrames();
    scratch_.assign(static_cast<size_t>(scratchCapacityFrames) * channelCount_, 0.0f);
    mrLive_.assign(scratch_.size(), 0.0f);
    recMix_.assign(scratch_.size(), 0.0f);

    // Tighten the output buffer towards the burst size for minimal latency.
    outputStream_->setBufferSizeInFrames(outputStream_->getFramesPerBurst() * 2);

    duplex_.setInputStream(inputStream_.get());
    duplex_.setOutputStream(outputStream_.get());
    // No cushion, read as soon as any frames are available: minimum latency
    // is a product requirement here (vs. the extra underrun margin a
    // non-zero cushion/threshold would buy).
    duplex_.setNumInputBurstsCushion(0);
    duplex_.setMinimumFramesBeforeRead(0);

    oboe::Result startResult = duplex_.start();
    if (startResult != oboe::Result::OK) {
        LOGE("Failed to start full-duplex streams: %s", oboe::convertToText(startResult));
        return false;
    }

    speakerAecActive_.store(aec);
    // lifecycleLock_ is already held by our callers
    if (!updateMrRecordDelayLocked()) startMrDelayRetry();
    LOGI("Streams started: rate=%d ch=%d burst=%d aec=%d", sampleRate_, channelCount_,
         outputStream_->getFramesPerBurst(), aec ? 1 : 0);
    return true;
}

bool AudioEngine::startRecording(const char *path, int maxSeconds, int64_t minFreeBytes) {
    std::lock_guard<std::mutex> lock(lifecycleLock_);
    // running_ stays true through a reconnect (onErrorAfterClose) while the streams are gone: a
    // recording started then would begin before the reopen sets D, and the reopen would move D under it.
    if (!running_.load() || !inputStream_ || !outputStream_) return false;
    return recorder_.start(path, sampleRate_, channelCount_, maxSeconds, minFreeBytes);
}

void AudioEngine::stopRecording(const char *reason) {
    std::lock_guard<std::mutex> lock(lifecycleLock_);
    recorder_.stop(reason);
}

double AudioEngine::getLatencyMs() {
    std::lock_guard<std::mutex> lock(lifecycleLock_);
    if (!running_.load() || !inputStream_ || !outputStream_) return -1.0;
    double total = 0.0;
    auto in = inputStream_->calculateLatencyMillis();
    auto out = outputStream_->calculateLatencyMillis();
    // No output reading (or 0, which is a missing measurement) is only half the round trip: report none.
    if (!out || out.value() <= 0.0) {
        latencyEstimated_.store(false);
        return -1.0;
    }
    total += out.value();
    // Oboe gives no input timestamp: without it only half the round trip is known. Add the same typical
    // input latency the MR record delay (updateMrRecordDelayLocked, lastTry) assumes, one source.
    const bool inOk = in && in.value() > 0.0;
    if (inOk) total += in.value();
    else total += kMrInputLatencyFallbackMs;
    latencyEstimated_.store(!inOk);
    return total;
}

void AudioEngine::updateMrRecordDelay() {
    // Called from the plugin's main-looper poll every second: never wait for a reopen (BT) that
    // holds the lock, the next tick tries again.
    std::unique_lock<std::mutex> lock(lifecycleLock_, std::try_to_lock);
    if (!lock.owns_lock()) return;
    updateMrRecordDelayLocked();
}

bool AudioEngine::updateMrRecordDelayLocked(bool lastTry) {
    // Same latencies as getLatencyMs(), but without its running_ check: openStreams() calls this
    // before start() has set running_. Only a complete measurement (input and output) counts: half a
    // round trip would freeze a too small D into a recording. Exception (lastTry, the retry gave up):
    // the output latency alone plus a typical input latency, when this path has no earlier
    // measurement; that is an estimate (mrDelayMeasured_ stays false, nothing is remembered), so a
    // later complete measurement replaces it whatever the difference.
    if (!inputStream_ || !outputStream_) return false;
    auto in = inputStream_->calculateLatencyMillis();
    auto out = outputStream_->calculateLatencyMillis();
    const int aecIdx = speakerAecActive_.load() ? 1 : 0;
    if (!out) return false;  // not measurable yet: keep the current delay
    if (!in) {
        if (!lastTry) return false;
        if (mrPathDelayMs_[mrRoute_][aecIdx] >= 0.0) return true;  // the remembered value is better
        const double est = std::min(std::max(out.value() + kMrInputLatencyFallbackMs + kMrSyncTrimMs, 0.0), 500.0);
        if (!mrDelayMeasured_ && mr_.setRecordDelayFrames(static_cast<int>(est * sampleRate_ / 1000.0 + 0.5),
                                                          recorder_.isRecording())) {
            mrDelayMs_ = est;
        }
        return true;
    }
    const double ms = std::min(std::max(in.value() + out.value() + kMrSyncTrimMs, 0.0), 500.0);
    mrPathDelayMs_[mrRoute_][aecIdx] = ms;
    // The first measurement replaces the estimate whatever the difference; later ones only move D
    // when it changed by >= 10 ms, and never while a recording runs (D would skip/repeat audio in the
    // file): setRecordDelayFrames refuses, mrDelayMs_ keeps the applied value, a later tick retries.
    if (mrDelayMeasured_ && std::fabs(ms - mrDelayMs_) < 10.0) return true;
    if (mr_.setRecordDelayFrames(static_cast<int>(ms * sampleRate_ / 1000.0 + 0.5),
                                 recorder_.isRecording())) {
        mrDelayMs_ = ms;
        mrDelayMeasured_ = true;
    }
    return true;
}

void AudioEngine::startMrDelayRetry() {
    const uint32_t epoch = ++mrDelayEpoch_;  // lifecycleLock_ held; older retry threads see it and exit
    std::thread([this, epoch]() {
        for (int i = 0; i < kMrDelayRetries; ++i) {
            std::this_thread::sleep_for(kMrDelayRetryInterval);
            std::lock_guard<std::mutex> lock(lifecycleLock_);
            if (epoch != mrDelayEpoch_ || !running_.load()) return;
            if (updateMrRecordDelayLocked(i == kMrDelayRetries - 1)) return;
        }
    }).detach();
}

int AudioEngine::mrLoad(int fileRate, int64_t durationMs) {
    if (fileRate <= 0 || durationMs < 0) return MrPlayer::kLoadBadArgs;
    const int64_t frames = durationMs * fileRate / 1000;
    const int r = mr_.load(fileRate, frames);
    if (r != MrPlayer::kLoadBadArgs) mrFileRate_.store(r == MrPlayer::kLoadOk ? fileRate : 0);
    return r;
}

void AudioEngine::closeStreams() {
    // Output first: it owns the data callback, and FullDuplexStream's
    // onAudioReady() reads -- and on error requestStop()s -- the input
    // stream. Closing input first left that callback running on a closed,
    // freed input; the callback blocked on the dead stream's lock while
    // close() on the output waited to join it (ANR seen on the emulator,
    // main thread in AudioTrack::stopAndJoinCallbacks). Same order as Oboe's
    // LiveEffect sample.
    // Recording ends with the streams (stop, reconnect, mode switch).
    recorder_.stop("engine");
    ++mrDelayEpoch_;  // ends a pending delay-measurement retry
    if (outputStream_) {
        outputStream_->requestStop();
        outputStream_->close();
        outputStream_.reset();
    }
    duplex_.setOutputStream(nullptr);
    if (inputStream_) {
        inputStream_->requestStop();
        inputStream_->close();
        inputStream_.reset();
    }
    duplex_.setInputStream(nullptr);
    speakerAecActive_.store(false);
}

void AudioEngine::runDsp(float *buf, int numFrames) {
    const int channels = channelCount_;
    const int sampleCount = numFrames * channels;

    // Signal flow: HPF -> Gate -> Comp -> Tune -> Echo -> Suppressor -> FreqShifter
    // -> EQ -> Reverb -> Master -> Limiter. The limiter runs last (after
    // master gain), per the audio-dsp-review audit, so it is the final
    // safety ceiling on exactly what reaches the output -- nothing after it
    // can reintroduce clipping.
    hpf_.process(buf, numFrames, channels);
    gate_.process(buf, numFrames, channels);

    const bool boost = boost_.load();
    if (boost) {
        // Boost off = bypass the compressor entirely (gain 1.0): skip
        // process() outright rather than merely disabling its makeup gain,
        // so no envelope-follower gain reduction is applied either.
        comp_.process(buf, numFrames, channels, /*applyMakeup=*/true);
    }
    // Momentary auto-tune: before echo so echo/reverb tails repeat the
    // corrected note. Pure copy-through (zero latency) while not held.
    tuner_.process(buf, numFrames, channels);
    const bool aec = speakerAecActive_.load();
    float g = boost ? gain_.load() : 1.0f;
    if (aec) g = std::min(g, kSpeakerMaxGain);
    echo_.process(buf, numFrames, g);
    suppressor_.process(buf, numFrames, channels);
    freqShifter_.process(buf, numFrames, channels);
    eq_.process(buf, numFrames, channels);
    reverb_.process(buf, numFrames, channels);

    // 마스터볼륨
    float master = masterGain_.load();
    if (aec) master *= kSpeakerMasterCap;
    if (master < 0.9999f) {
        for (int i = 0; i < sampleCount; ++i) buf[i] *= master;
    }

    // Meter (UI polling): ONE measuring point for both branches below -- the voice only, after master
    // gain, before the limiter (the MR branch cannot measure the voice behind the limiter, it limits
    // voice + MR together).
    if (sampleCount > 0) {
        float sumSq = 0.0f;
        for (int i = 0; i < sampleCount; ++i) sumSq += buf[i] * buf[i];
        rmsLevel_.store(std::sqrt(sumSq / static_cast<float>(sampleCount)));
    }

    // The MR follows the voice's master stage (live and recorded alike, so the recording keeps the
    // balance the singer heard): master volume, and in speaker mode the headroom cap, so the MR
    // cannot eat the AEC's headroom or be pumped by the limiter at full scale next to a capped voice.
    const float mrG1 = master < 0.9999f ? master : 1.0f;
    const float mrG0 = mrGainPrev_ < 0.0f ? mrG1 : mrGainPrev_;  // per-block ramp, no zipper
    mrGainPrev_ = mrG1;

    // MR idle (never loaded, or its fade/declick after unload() has finished): the original path,
    // bit-exact. loaded() alone is not enough: right after unload() the player still renders its
    // 5 ms fade-out, and dropping it here would click.
    if (!mr_.loaded() && !mr_.rendering()) {
        // Limiter: always-on safety ceiling, independent of boost.
        comp_.limit(buf, sampleCount);
        recorder_.push(buf, sampleCount);
        renderFrames_ += numFrames;
        return;
    }

    // MR mix. The speaker gets voice + live MR; the recording gets voice + the MR delayed by the
    // round trip D (the MR the singer actually heard while singing this block), each through its own
    // limiter.
    mr_.render(mrLive_.data(), numFrames, channels, renderFrames_);
    if (numFrames > 0 && (mrG0 != 1.0f || mrG1 != 1.0f)) {
        const float dg = (mrG1 - mrG0) / static_cast<float>(numFrames);
        for (int f = 0; f < numFrames; ++f) {
            const float gf = mrG0 + dg * static_cast<float>(f + 1);
            for (int c = 0; c < channels; ++c) mrLive_[static_cast<size_t>(f) * channels + c] *= gf;
        }
    }
    std::copy(buf, buf + sampleCount, recMix_.data());
    mr_.mixRecord(recMix_.data(), numFrames, channels, renderFrames_, mrG0, mrG1);
    recorder_.push(recMix_.data(), sampleCount);
    for (int i = 0; i < sampleCount; ++i) buf[i] += mrLive_[i];
    comp_.limit(buf, sampleCount);
    renderFrames_ += numFrames;
}

oboe::DataCallbackResult AudioEngine::processBothStreamsReady(const void *inputData,
                                                               int numInputFrames,
                                                               void *outputData,
                                                               int numOutputFrames) {
    auto *out = static_cast<float *>(outputData);
    const int outSamples = numOutputFrames * channelCount_;

    if (numInputFrames <= 0) {
        // Priming/underrun: no input yet this callback.
        std::fill(out, out + outSamples, 0.0f);
        return oboe::DataCallbackResult::Continue;
    }

    // inputData is read-only (it is FullDuplexStream's own internal
    // buffer), so copy it into our preallocated scratch buffer to run the
    // DSP chain in place.
    const int frames = numInputFrames;
    const int inSamples = frames * channelCount_;
    const auto *in = static_cast<const float *>(inputData);
    float *buf = scratch_.data();
    std::copy(in, in + inSamples, buf);

    runDsp(buf, frames);

    std::copy(buf, buf + inSamples, out);
    if (numOutputFrames > frames) {
        std::fill(out + inSamples, out + outSamples, 0.0f);
    }
    return oboe::DataCallbackResult::Continue;
}

void AudioEngine::onErrorAfterClose(oboe::AudioStream * /*stream*/,
                                    oboe::Result error) {
    // Under the FullDuplexStream contract this fires only for the output
    // stream, which Oboe has already stopped+closed by the time we get here.
    LOGE("Output stream error after close: %s", oboe::convertToText(error));

    uint64_t myGeneration;
    bool shouldRestart;
    {
        std::lock_guard<std::mutex> lock(lifecycleLock_);
        if (!running_.load()) return;  // already stopped/superseded
        myGeneration = generation_.load();

        // Streams are torn down inline here (not via closeStreams()), and
        // the restart reopens them possibly with a different rate/channel
        // count: end the recording now so the WAV never spans formats.
        recorder_.stop("engine");
        outputStream_.reset();
        duplex_.setOutputStream(nullptr);
        // We own stopping/closing the input stream, the errored output's
        // now-dead partner.
        if (inputStream_) {
            inputStream_->requestStop();
            inputStream_->close();
            inputStream_.reset();
        }
        duplex_.setInputStream(nullptr);

        shouldRestart = (error == oboe::Result::ErrorDisconnected);
        if (!shouldRestart) {
            // Not a routing change we can recover from transparently: stop
            // for real so the UI's 'state' running:false event fires.
            running_.store(false);
            mr_.setPlaying(false);
        }
    }
    if (!shouldRestart) return;

    // Disconnect (headset/BT plug event): restart from a separate thread
    // with a short debounce so the reopen doesn't race a route that's still
    // settling. `running_` is left true throughout so the engine's
    // externally-visible state never flaps for a transparent reconnect --
    // only a real stop()/failed-restart flips it to false.
    std::thread([this, myGeneration]() {
        std::this_thread::sleep_for(kRestartDebounce);
        std::lock_guard<std::mutex> lock(lifecycleLock_);
        // Ignore late/stale restarts: a newer start()/stop() (or this
        // thread losing a race to another one) already moved the engine
        // past this generation.
        if (myGeneration != generation_.load() || !running_.load()) return;
        if (!openStreams()) {
            LOGE("Restart after disconnect failed");
            closeStreams();
            running_.store(false);
            mr_.setPlaying(false);
        } else {
            generation_.fetch_add(1, std::memory_order_relaxed);
        }
    }).detach();
}

void AudioEngine::handleInputReadFailure() {
    // Called from the audio callback thread (DuplexProcessor::readInput) --
    // stay allocation/lock-free and syscall-free here (no logging on this
    // thread). The one-shot guard keeps a run of consecutive failing
    // callbacks (before AAudio actually stops calling back) from spawning
    // more than one handler thread.
    if (inputFailurePending_.exchange(true)) return;

    std::thread([this]() {
        LOGE("Input read failed; tearing down and scheduling restart");
        // Debounce before touching either stream: besides giving the route
        // a moment to settle like the ErrorDisconnected path above, this
        // also guarantees the triggering callback invocation has long since
        // returned (so closeStreams() below isn't racing a still-running
        // audio callback touching the same stream objects) -- unlike
        // onErrorAfterClose(), Oboe gives no guarantee here that the stream
        // is already stopped.
        std::this_thread::sleep_for(kRestartDebounce);
        std::lock_guard<std::mutex> lock(lifecycleLock_);
        inputFailurePending_.store(false);
        if (!running_.load()) return;  // already stopped by something else (e.g. fix 2)

        generation_.fetch_add(1, std::memory_order_relaxed);
        closeStreams();
        if (!openStreams()) {
            LOGE("Restart after input read failure failed");
            closeStreams();
            running_.store(false);
            mr_.setPlaying(false);
        } else {
            generation_.fetch_add(1, std::memory_order_relaxed);
        }
    }).detach();
}

void AudioEngine::setSpeakerAecDesired(bool on) {
    speakerAecDesired_.store(on);
    if (running_.load() && on != speakerAecActive_.load()) scheduleModeSwitch();
}

void AudioEngine::scheduleModeSwitch() {
    // A burst of route events only spawns one switch thread; it reads the
    // latest desired mode after the debounce.
    if (modeSwitchPending_.exchange(true)) return;

    std::thread([this]() {
        std::this_thread::sleep_for(kRestartDebounce);
        std::lock_guard<std::mutex> lock(lifecycleLock_);
        modeSwitchPending_.store(false);
        if (!running_.load()) return;
        // A disconnect/input-failure restart may already have reopened the
        // streams with the desired mode.
        if (speakerAecDesired_.load() == speakerAecActive_.load()) return;

        LOGI("Switching speaker AEC mode -> %d", speakerAecDesired_.load() ? 1 : 0);
        generation_.fetch_add(1, std::memory_order_relaxed);
        closeStreams();
        if (!openStreams()) {
            LOGE("Reopen after speaker mode switch failed");
            closeStreams();
            running_.store(false);
            mr_.setPlaying(false);
        } else {
            generation_.fetch_add(1, std::memory_order_relaxed);
        }
    }).detach();
}
