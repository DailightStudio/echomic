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

    // Parameters are read on the realtime render thread; writes come from the UI
    // thread. They are plain scalars, written atomically enough for audio use.
    private var delayFrames: Int = 1
    private var feedback: Float = 0.3
    // True while the requested delay is below minEchoMs -- the delay line
    // keeps running (so re-enabling doesn't pop in with stale history) but
    // the audible output is forced dry.
    private var belowMinDelay: Bool = true
    private var tone: Float = 0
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
    }

    func reset() {
        for i in buffer.indices { buffer[i] = 0 }
        for i in lp.indices { lp[i] = 0 }
        writeIndex = 0
    }

    func setDelayMs(_ delayMs: Float) {
        let clamped = min(max(delayMs, 0), EchoEffect.maxDelayMs)
        belowMinDelay = clamped < EchoEffect.minEchoMs
        var frames = Int((clamped / 1000.0) * sampleRate)
        if frames < 1 { frames = 1 }
        if maxFrames > 0 && frames >= maxFrames { frames = maxFrames - 1 }
        delayFrames = frames
    }

    func setFeedback(_ value: Float) {
        feedback = min(max(value, 0), 0.95)  // keep the loop stable
    }

    /// 0 = off (exact bypass), 1 = darkest (corner ~1.8 kHz). Only the clamped
    /// tone is stored here; the coefficient is derived on the render side from the
    /// sample rate in effect, so a route restart cannot leave a stale coefficient.
    func setTone(_ value: Float) {
        var t = value
        if !(t > 0) { t = 0 }  // also catches NaN
        if t > 1 { t = 1 }
        tone = t
    }

    /// Process interleaved float samples in place.
    func process(_ samples: UnsafeMutablePointer<Float>, frameCount: Int, gain: Float) {
        guard maxFrames > 0 else { return }
        let channels = channelCount
        let delay = delayFrames
        let fb = feedback
        // Delay line keeps running even while bypassed, so a later delay
        // increase resumes from a live feedback tail instead of dead silence.
        let bypass = belowMinDelay
        let toneNow = tone
        let toneOn = toneNow >= EchoEffect.toneOffBelow
        // Corner is 18 kHz * 10^-t, clamped below Nyquist; a = 1 - exp(-2*pi*fc/sr).
        let sr = sampleRate
        let fc = min(18_000 * powf(10, -toneNow), 0.45 * sr)
        let toneA = 1 - expf(-6.2831853 * fc / sr)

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
