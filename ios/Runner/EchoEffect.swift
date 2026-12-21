import Foundation

/// Circular-buffer based echo, matching the Android C++ implementation.
///
/// For every input sample:
///   delayed = buffer[read]
///   out     = in * gain + delayed * feedback
///   buffer[write] = out          // store the wet output so it feeds back
///
/// The buffer is sized for the maximum delay (500 ms) so changing the delay at
/// runtime never reallocates on the audio thread.
///
/// Tone (0..1): a one-pole low-pass on `delayed` before it is fed back, so each
/// repeat is darker than the last. tone 0 is an exact bypass (bit-identical to
/// the plain comb); tone 1 puts the corner at about 1.8 kHz. DC gain 1 and
/// |H| <= 1, so the loop gain never exceeds the plain comb's.
final class EchoEffect {

    /// Owns one C `std::atomic<float>` (DspBridge) for the UI -> render handoff.
    private final class Param {
        private let cell: OpaquePointer
        init(_ initial: Float) { cell = af_create(initial) }
        deinit { af_destroy(cell) }
        func store(_ v: Float) { af_store(cell, v) }
        func load() -> Float { af_load(cell) }
    }

    static let maxDelayMs: Float = 500.0
    // Below this, the delay line is too short to be heard as a discrete
    // echo -- with feedback > 0 it instead behaves as a 1-sample comb
    // filter (metallic/phasey artifact). Force echo off in that range.
    static let minEchoMs: Float = 20.0
    // Tone below this is treated as 0 (exact bypass).
    static let toneOffBelow: Float = 0.001

    private var buffer: [Float] = []
    private var sampleRate: Float = 48_000
    private var channelCount: Int = 1
    private var maxFrames: Int = 0
    private var writeIndex: Int = 0

    // Parameters are written from the UI thread and read on the realtime render
    // thread, so each is an atomic float (relaxed store/load). Only these
    // atomics cross threads; delay frames, bypass and the tone coefficient are
    // derived on the render side from the loaded values.
    private let delayMs = Param(150)
    private let feedback = Param(0.3)
    private let tone = Param(0)
    // Render-thread-only cache of the LP coefficient and the inputs it was
    // computed for (tone, sample rate). A tone of -1 (never a valid value) forces a recompute.
    private var toneA: Float = 1
    private var coefTone: Float = -1
    private var coefSampleRate: Float = 0
    // Per-channel low-pass state, sized in prepare().
    private var lp: [Float] = []

    /// Allocate the delay line. Call before installing the tap (not on the
    /// audio thread).
    func prepare(sampleRate: Float, channelCount: Int) {
        self.sampleRate = sampleRate
        self.channelCount = max(1, channelCount)
        maxFrames = Int((EchoEffect.maxDelayMs / 1000.0) * sampleRate) + 1
        buffer = [Float](repeating: 0, count: maxFrames * self.channelCount)
        writeIndex = 0
        lp = [Float](repeating: 0, count: self.channelCount)
        coefTone = -1  // sample rate may have changed: recompute on the render side
    }

    func reset() {
        for i in buffer.indices { buffer[i] = 0 }
        for i in lp.indices { lp[i] = 0 }
        writeIndex = 0
    }

    func setDelayMs(_ value: Float) {
        // `value > 0` is false for NaN, so NaN is stored as 0.
        let v = value > 0 ? value : 0
        delayMs.store(min(v, EchoEffect.maxDelayMs))
    }

    func setFeedback(_ value: Float) {
        feedback.store(min(max(value, 0), 0.95))  // keep the loop stable
    }

    /// 0 = off (exact bypass), 1 = darkest (corner ~1.8 kHz). Only the clamped
    /// tone is stored here; the coefficient is derived on the render side from the
    /// sample rate in effect, so a route restart cannot leave a stale coefficient.
    func setTone(_ value: Float) {
        var t = value
        if !(t > 0) { t = 0 }  // also catches NaN
        if t > 1 { t = 1 }
        tone.store(t)
    }

    /// Process interleaved float samples in place.
    func process(_ samples: UnsafeMutablePointer<Float>, frameCount: Int, gain: Float) {
        guard maxFrames > 0 else { return }
        let channels = channelCount
        let sr = sampleRate
        let ms = delayMs.load()
        var delay = Int((ms / 1000.0) * sr)
        if delay < 1 { delay = 1 }
        if delay >= maxFrames { delay = maxFrames - 1 }
        let fb = feedback.load()
        // Delay line keeps running even while bypassed, so a later delay
        // increase resumes from a live feedback tail instead of dead silence.
        let bypass = ms < EchoEffect.minEchoMs
        let toneNow = tone.load()
        let toneOn = toneNow >= EchoEffect.toneOffBelow
        // Corner is 18 kHz * 10^-t, clamped below Nyquist; a = 1 - exp(-2*pi*fc/sr).
        // Recomputed only when tone or sample rate changed since the last block.
        if toneOn && (toneNow != coefTone || sr != coefSampleRate) {
            let fc = min(18_000 * powf(10, -toneNow), 0.45 * sr)
            toneA = 1 - expf(-6.2831853 * fc / sr)
            coefTone = toneNow
            coefSampleRate = sr
        }
        let toneA = self.toneA

        for frame in 0..<frameCount {
            var readIndex = writeIndex - delay
            if readIndex < 0 { readIndex += maxFrames }

            let writeBase = writeIndex * channels
            let readBase = readIndex * channels

            for ch in 0..<channels {
                let idx = frame * channels + ch
                let dry = samples[idx] * gain
                var delayed = buffer[readBase + ch]
                if toneOn {
                    var s = lp[ch]
                    s += toneA * (delayed - s)
                    if abs(s) < 1e-20 { s = 0 }  // flush subnormals so silence stays silent
                    lp[ch] = s
                    delayed = s
                } else {
                    lp[ch] = delayed  // keep state current so enabling tone does not click
                }
                let wet = dry + delayed * fb
                buffer[writeBase + ch] = wet
                samples[idx] = bypass ? dry : wet
            }

            writeIndex += 1
            if writeIndex >= maxFrames { writeIndex = 0 }
        }
    }
}
