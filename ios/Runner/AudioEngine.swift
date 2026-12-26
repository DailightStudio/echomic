import AVFoundation
import AudioToolbox

enum AudioEngineError: LocalizedError {
    /// Mic permission has never been requested -- caller must call
    /// AVAudioSession.sharedInstance().requestRecordPermission(_:) and
    /// retry start().
    case microphoneAccessNotRequested
    case microphoneAccessDenied
    /// The negotiated hardware input format reports 0 Hz and/or 0 channels
    /// (e.g. mid-interruption, or a route still settling after an accessory
    /// change). Connecting AVAudioEngine nodes with such a format raises an
    /// uncatchable ObjC exception instead of throwing, so this is checked
    /// explicitly before any connect(...) call.
    case invalidInputFormat

    var errorDescription: String? {
        switch self {
        case .microphoneAccessNotRequested:
            return "Microphone access not requested yet"
        case .microphoneAccessDenied:
            return "Microphone access denied"
        case .invalidInputFormat:
            return "Invalid audio input format (0 Hz or 0 channels)"
        }
    }
}

/// Lock-free single-producer/single-consumer ring buffer for interleaved
/// Float audio.
///
/// The producer (mic input render callback) and consumer (output render
/// callback) can run on different real-time threads -- e.g. the built-in mic
/// and a Bluetooth A2DP speaker do not share a hardware clock -- so no locks
/// are used. `writeFrame` is only ever written by the producer and
/// `readFrame` only by the consumer, with one deliberate exception (the
/// overflow-drop in `writePlanar`, documented below). Plain `Int`
/// loads/stores are used instead of an atomic type: on arm64 an aligned
/// word-sized load/store cannot tear, and any momentary staleness in the
/// other side's cursor only shifts the buffer's apparent fill by a few
/// samples for one render cycle, self-correcting on the next.
final class SPSCRingBuffer {
    private let channelCount: Int
    private let framesCapacity: Int   // power of two
    private let indexMask: Int
    private let storage: UnsafeMutablePointer<Float>

    private var writeFrame: Int = 0   // producer-owned
    private var readFrame: Int = 0    // consumer-owned (see writePlanar note)

    /// Samples above this fill (in frames) are dropped from the tail on the
    /// next write, bounding the latency a backlog can add (e.g. right after
    /// a route change stalls the consumer for a few cycles).
    var maxFillFrames: Int

    init(channelCount: Int, framesCapacity: Int, maxFillFrames: Int) {
        precondition(framesCapacity > 0 && (framesCapacity & (framesCapacity - 1)) == 0,
                     "framesCapacity must be a power of two")
        self.channelCount = max(1, channelCount)
        self.framesCapacity = framesCapacity
        self.indexMask = framesCapacity - 1
        self.maxFillFrames = min(max(maxFillFrames, 1), framesCapacity - 1)
        let sampleCapacity = framesCapacity * self.channelCount
        storage = .allocate(capacity: sampleCapacity)
        storage.initialize(repeating: 0, count: sampleCapacity)
    }

    deinit {
        storage.deallocate()
    }

    /// Producer: interleave `frameCount` frames from a non-interleaved
    /// (planar) source buffer list into the ring.
    func writePlanar(_ bufferList: UnsafeMutableAudioBufferListPointer, frameCount: Int) {
        guard frameCount > 0 else { return }
        let nch = min(channelCount, bufferList.count)
        guard nch > 0 else { return }

        // Bound the backlog: drop the oldest unread samples up front so
        // added latency stays capped even after a burst (e.g. a route
        // change stalls the consumer for a cycle or two). readFrame is
        // consumer-owned in the steady state; this is the one place the
        // producer also advances it, and only ever forward -- the worst
        // case from racing the consumer's own advance is a stale fill
        // estimate for one cycle, never a crash or desync (indices are
        // always masked before use).
        let used = writeFrame - readFrame
        let newUsed = used + frameCount
        if newUsed > maxFillFrames {
            readFrame += (newUsed - maxFillFrames)
        }

        for f in 0..<frameCount {
            let dstFrame = (writeFrame + f) & indexMask
            let base = dstFrame * channelCount
            for ch in 0..<channelCount {
                let srcCh = ch < nch ? ch : nch - 1
                guard let raw = bufferList[srcCh].mData else { continue }
                let srcPtr = raw.assumingMemoryBound(to: Float.self)
                storage[base + ch] = srcPtr[f]
            }
        }
        writeFrame += frameCount
    }

    /// Consumer: pull up to `frameCount` interleaved frames into `dst`
    /// (capacity >= frameCount*channelCount). Zero-fills the shortfall on
    /// underrun instead of leaving stale data.
    func readInterleaved(into dst: UnsafeMutablePointer<Float>, frameCount: Int) {
        let available = max(0, writeFrame - readFrame)
        let toRead = max(0, min(available, frameCount))

        for f in 0..<toRead {
            let srcFrame = (readFrame + f) & indexMask
            let base = srcFrame * channelCount
            let dstBase = f * channelCount
            for ch in 0..<channelCount {
                dst[dstBase + ch] = storage[base + ch]
            }
        }
        if toRead < frameCount {
            for i in (toRead * channelCount)..<(frameCount * channelCount) {
                dst[i] = 0
            }
        }
        readFrame += toRead
    }
}

/// Low-latency full-duplex engine on top of AVAudioEngine.
///
/// Routing: engine.inputNode -> AVAudioSinkNode (captures into a
/// preallocated lock-free ring buffer) ... AVAudioSourceNode (reads the
/// ring, runs the DSP chain) -> AVAudioUnitEQ -> AVAudioUnitReverb ->
/// AVAudioUnitEffect (system peak limiter) -> mainMixer -> output.
///
/// The session stays in `.playAndRecord` (not voice-chat/voice-processing)
/// with `.mixWithOthers` so the other app's MR track keeps playing, and
/// `.allowBluetoothA2DP` + `.defaultToSpeaker` for BT speaker / speakerphone
/// output. Sink/source nodes are Apple's standard low-latency producer /
/// consumer primitives for exactly this "process my own mic in real time"
/// use case (as opposed to routing the mic through a player node, which
/// forces at least one extra IO buffer of latency and a stale-backlog risk
/// after route changes).
final class AudioEngine: NSObject {

    private var engine = AVAudioEngine()
    private let reverb = AVAudioUnitReverb()
    private let eq = AVAudioUnitEQ(numberOfBands: 5)
    // Output limiter: the LAST stage that can clip. EQ boosts and the reverb's
    // wet tail can both push samples over 0 dBFS, so the limiter must run
    // after both -- not between the DSP chain and EQ, which is where the old
    // per-sample limiter ran. AVAudioUnitEQ/AVAudioUnitReverb are opaque
    // AudioUnits wired directly into the AVAudioEngine graph (not something
    // our own AVAudioSourceNode render block can intercept), so the
    // straightforward way to put a limiter after them is another AudioUnit in
    // the same graph: Apple's built-in Peak Limiter effect
    // (kAudioUnitSubType_PeakLimiter), wrapped as an AVAudioUnitEffect and
    // connected as reverb -> limiter -> mainMixer.
    private let limiter: AVAudioUnitEffect = {
        let desc = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_PeakLimiter,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0)
        return AVAudioUnitEffect(audioComponentDescription: desc)
    }()
    // The 5 EQ bands: frequency, type, bandwidth.
    fileprivate static let eqConfig: [(Float, AVAudioUnitEQFilterType, Float)] = [
        (100,  .lowShelf,  1.0),
        (400,  .parametric, 1.5),
        (1000, .parametric, 1.5),
        (3000, .parametric, 1.5),
        (8000, .highShelf,  1.0),
    ]
    private let echo = EchoEffect()
    private let comp = Compressor()
    private let suppressor = FeedbackSuppressor()
    private let freqShifter = FrequencyShifter()
    // Shared C++ auto-tune (android/app/src/main/cpp/pitch_corrector.h) via DspBridge.mm.
    private let tuner: OpaquePointer = pc_create()
    // In-engine MR player (mr_player.h) via DspBridge.mm. Internal: the plugin's decode queue pushes to it.
    let mr: OpaquePointer = mr_create()
    // Voice chain (bus 0) and MR (bus 1) meet here, before the limiter. The MR never goes through the
    // EQ / reverb / echo / gate chain.
    private let preLimitMix = AVAudioMixerNode()
    private var mrNode: AVAudioSourceNode?
    private var mrScratch: UnsafeMutablePointer<Float>?
    // Block-to-block master gain of the live MR (render thread only); -1 = snap on the next block.
    private var mrGainPrev: Float = -1
    // Recording delay D (ms) currently applied; -1 = none yet for this start.
    private var mrDelayMs: Double = -1
    // Per-platform trim of D, set from the loopback check (plan_grow_109 D checks).
    private static let mrSyncTrimMs: Double = 0
    private let hpf  = HighPassFilter()
    private let gate = NoiseGate()
    // Bluetooth monitor ("echo and reverb only"): echo_monitor.h via DspBridge.mm builds a correction
    // signal (its own suppressor / shifter on the repeats, its own copy of the EQ) that joins the voice
    // on preLimitMix bus 2. The voice chain itself is unchanged.
    private let monitor: OpaquePointer = em_create()
    private let monSuppressor = FeedbackSuppressor()
    private let monShifter = FrequencyShifter()
    private let eqMon = AVAudioUnitEQ(numberOfBands: 5)
    private var corrNode: AVAudioSourceNode?
    private var corrScratch: UnsafeMutablePointer<Float>?
    // Block handed from renderSource to renderCorr (render thread only).
    private var corrTime: Float64 = -1
    private var corrCount = 0
    private let corrMisses: OpaquePointer = ai_create()  // counted by renderCorr, read on the main thread
    private var corrMissCount: Int { Int(ai_load(corrMisses)) }
    // The user's switch; main thread only, like everything down to the DEBUG block.
    private var btMonitorOn = false
    // Reverb dry gain per wetDryMix (ReverbDryProbe); nil = not measured or unusable, the mode stays off.
    private var dryTable: [Float]?
    private var dryProbeRunning = false
    private var dryProbeTries = 0  // of 3 per process
    // The run of hand-off misses behind the state "missing" (see btMonitorState); systemUptime.
    private var btMissSeen = 0
    private var btMissFirst: TimeInterval = 0
    private var btMissLast: TimeInterval = -1
    private var btMissing = false
    private var btTuneSince: TimeInterval?  // systemUptime the auto-tune hold began; nil = not held
    // What the last "bt monitor" log line said; -1 = none yet for this start.
    private var btLogState = ""
    private var btLogMs: Double = -1
    #if DEBUG
    // Simulator tests only (no Bluetooth route there): the monitor treats any route as Bluetooth.
    private var btForce = false
    // Simulator tests only: > 0 = the delay probe hears its own chirps this many frames later, not the mic.
    private var loopFrames = 0
    private var loopRing: UnsafeMutablePointer<Float>?  // mono, loopRingFrames
    private var loopMic: UnsafeMutablePointer<Float>?   // interleaved, one block
    private var loopPos = 0                             // render thread only
    private static let loopRingFrames = 1 << 16
    // Simulator tests only: > 0 = a test tone at this stream rate replaces the mic (see ToneProfile).
    private var toneRate: Double = 0
    private let toneProfile = ToneProfile()
    #endif

    // Measured round trip (delay_probe.h via DspBridge.mm): chirps out, the raw mic back, the voice faded
    // out meanwhile. The chirps leave through the monitor's node (corrNode).
    private let probe: OpaquePointer = dp_create()
    private let probeQueue = DispatchQueue(label: "com.dailightstudio.echomic.delayprobe", qos: .userInitiated)
    private var probeScratch: UnsafeMutablePointer<Float>?  // the chirps of one block, interleaved
    private var probeStep: Float = 0  // fade per frame: 50 ms between 0 and 1
    private var probeGain: Float = 1  // render thread only, like corrProbing
    private var corrProbing = false
    private var btMeasurement: BtMeasurement?  // main thread only; nil = none running
    private var btMeasureCount = 0
    private static let btDelayKey = "btDelayExtraMs"  // UserDefaults: port uid -> measured - reported (ms)

    private struct BtMeasurement {
        let id: Int
        let uid: String
        let misses: Int
        let deadline: TimeInterval
        let completion: ([String: Any]) -> Void
    }

    // eq/reverb/limiter are attached once per `engine` instance and never
    // detached (only disconnected) across stop()/start() cycles, to avoid the
    // "detach of unattached node" NSException on a partial-start failure
    // path. A fresh `engine` (media services reset) needs them re-attached.
    private var persistentNodesAttached = false

    private var sinkNode: AVAudioSinkNode?
    private var sourceNode: AVAudioSourceNode?
    private var ringBuffer: SPSCRingBuffer?

    private static let ringFrameCapacity = 8192   // power of two
    private static let dspScratchCapacity = 8192  // frames

    private var dspScratch: UnsafeMutablePointer<Float>?
    private var dspScratchCapacityFrames: Int = 0
    private var channelCount: Int = 1

    private var gain: Float = 1.0
    // false = no amplification: input gain pinned to 1.0 and the compressor
    // is bypassed entirely (not called at all -- no makeup, no 4:1 ratio).
    private var boostEnabled = true
    private(set) var isRunning = false

    private var processingFormat: AVAudioFormat?

    private var isReconfiguring = false

    // Speaker mode: platform voice processing (AEC) on the built-in
    // speaker. Policy is pushed from Dart; active reflects the running graph.
    var speakerAecPolicyAuto = true
    private(set) var speakerAecActive = false

    private var observers: [NSObjectProtocol] = []

    // Cached echo params so they survive a prepare()/restart.
    private var lastDelayMs: Float = 150.0
    private var lastFeedback: Float = 0.3
    private var lastTone: Float = 0

    // Cached EQ/reverb state so they survive a prepare()/restart.
    private var lastEQGains: [Float] = [Float](repeating: 0, count: 5)
    private var lastReverbMix: Float = 0

    private var masterVolume: Float = 1.0

    private(set) var currentRMSLevel: Float = 0.0

    /// Why the engine last stopped on its own ("unplug" / "interruption"),
    /// nil after a user stop(). Read by the plugin when it reports
    /// running:false so the UI can say what actually happened.
    private(set) var lastStopReason: String?

    // MARK: Recording state
    // The limiter tap block runs on an AVAudioEngine-internal (non-render)
    // thread; recFile/recFrames/recToken are shared with the main thread and
    // guarded by recLock. isRecording/lastRecording* are main-thread only.
    private let recLock = NSLock()
    private var recFile: AVAudioFile?
    private var recFrames: AVAudioFramePosition = 0
    private var recMaxFrames: AVAudioFramePosition = 0
    private var recSampleRate: Double = 48000
    private var recToken = 0
    // A write failure the tap saw ("no_space" / "error"); stopRecording reports it even if the user's
    // stop (which bumps recToken and so drops the tap's own hand-off) got there first. Guarded by recLock.
    private var recFailReason: String?
    // Next time (ProcessInfo.systemUptime) the tap may look at the free space; guarded by recLock.
    private var recNextSpaceCheck: TimeInterval = 0
    private var recTapNode: AVAudioNode?
    // Recording mix (MR present at record start): scratch for the tap thread, all guarded by recLock.
    private var recMixBuf: UnsafeMutablePointer<Float>?
    private var recMixFrames = 0
    private var recMixChannels = 0
    private var recGainPrev: Float = -1
    #if DEBUG
    private var mrDbgRenderTime: Float64 = 0
    private var mrDbgTapCount = 0
    #endif
    private(set) var isRecording = false
    // Recording gate, any thread. startRecording decides "mix the MR" and raises it under this lock; the MR
    // decode queue checks it and runs mr_load / mr_unload under the same lock (whenNotRecording), so a
    // load can neither slip in between that decision and the first tap buffer nor change the song mid-take.
    private let recGate = NSLock()
    private var recGateOn = false
    private(set) var lastRecordingPath: String?
    private(set) var lastRecordStopReason: String?

    // MARK: - Parameters

    // Hard ceiling at 4x: beyond that the compressor makeup + echo feed and
    // the output limiter start fighting each other audibly, and it is well
    // past any legitimate "quiet mic" use case.
    func setGain(_ value: Float) { gain = min(max(value, 0), 4.0) }
    func setBoost(_ enabled: Bool) { boostEnabled = enabled }
    func setEchoDelay(_ delayMs: Float) {
        lastDelayMs = delayMs
        echo.setDelayMs(delayMs)
        em_set_delay_ms(monitor, delayMs)
    }
    func setEchoFeedback(_ value: Float) {
        lastFeedback = value
        echo.setFeedback(value)
        em_set_feedback(monitor, value)
    }
    func setEchoTone(_ value: Float) {
        lastTone = value
        echo.setTone(value)
        em_set_tone(monitor, value)
    }

    // wetDryMix: 0.0(dry)~1.0(wet) -> AVAudioUnitReverb expects 0~100.
    //
    // NOTE: AVAudioUnitReverb.wetDryMix is a true equal-power-ish crossfade
    // on a single node, not an independent dry gain + wet send: at mix=1.0
    // the dry voice is fully silent, and the dry level falls as the mix
    // rises even well below 1.0. There is no parameter on this node that
    // reduces the dry signal less than that mapping dictates. The correct
    // fix -- a parallel topology (source -> dry mixer bus, source -> 100%-
    // wet reverb -> wet mixer bus, both summed before the limiter) would
    // decouple dry level from wetDryMix entirely, but needs a mixer node
    // with per-bus input volumes threaded through the existing
    // attach/detach lifecycle (see persistentNodesAttached) and could not
    // be verified against a real compiler on this machine, so it is left
    // as a documented follow-up rather than risking an unverified graph
    // change.
    func setReverbMix(_ mix: Float) {
        lastReverbMix = min(max(mix, 0), 1)
        reverb.wetDryMix = lastReverbMix * 100
        em_set_reverb_mix(monitor, lastReverbMix)
        em_set_dry_gain(monitor, dryGain(lastReverbMix))
    }

    /// Dry gain of the reverb stage at `mix` (0..1), linear between the probe's points; 1 before the probe.
    private func dryGain(_ mix: Float) -> Float {
        guard let table = dryTable, table.count > 1, mix.isFinite else { return 1 }
        let x = mix * Float(table.count - 1)
        let i = min(Int(x), table.count - 2)
        return table[i] + (table[i + 1] - table[i]) * (x - Float(i))
    }

    func setMasterVolume(_ volume: Float) { masterVolume = min(max(volume, 0), 1) }

    func setGateThreshold(_ db: Float) { gate.setThresholdDb(db) }

    func setFrequencyShiftEnabled(_ enabled: Bool) {
        freqShifter.enabled = enabled
        monShifter.enabled = enabled
    }

    /// Momentary auto-tune: atomic flag, the C++ side crossfades over 20 ms.
    func setAutotuneHold(_ on: Bool) {
        pc_set_hold(tuner, on)
        em_set_autotune_hold(monitor, on)
        btTuneSince = on ? btTuneSince ?? ProcessInfo.processInfo.systemUptime : nil
    }

    /// Bypass pitch estimation for the UI tuner (output untouched). Atomic flag.
    func setPitchMonitor(_ on: Bool) { pc_set_monitor(tuner, on) }

    /// Last detected Hz (0 = unvoiced). Atomic read, safe from the main thread.
    var pitchHz: Float { pc_last_hz(tuner) }

    deinit {
        pc_destroy(tuner)
        mr_destroy(mr)
        em_destroy(monitor)
        dp_destroy(probe)
        ai_destroy(corrMisses)
    }

    func setSpeakerAec(_ auto: Bool) {
        speakerAecPolicyAuto = auto
        guard isRunning, !isReconfiguring, speakerAecActive != desiredSpeakerAec() else { return }
        isReconfiguring = true
        DispatchQueue.main.async {
            self.internalStop(keepObservers: true)
            _ = self.start()
            self.isReconfiguring = false
        }
    }

    func setEQBand(_ band: Int, gainDb: Float) {
        guard band >= 0, band < eq.bands.count else { return }
        let clamped = min(max(gainDb, -12), 12)
        lastEQGains[band] = clamped
        eq.bands[band].gain = clamped
        eqMon.bands[band].gain = clamped
    }

    // MARK: - Bluetooth monitor

    /// "Hear only the echo and reverb". Takes effect only on a Bluetooth output (see updateMonitor).
    func setBtMonitor(_ on: Bool) {
        btMonitorOn = on
        if !on { cancelBtMeasurement() }
        updateMonitor()
    }

    /// The switch is on and the mode can apply here: Bluetooth, measured reverb, no AEC.
    private var btMonitorWanted: Bool {
        btMonitorOn && dryTable != nil && !speakerAecActive && routeIsBluetooth()
    }

    /// A take tapping the limiter records the output: the dry voice has to stay in it.
    private var btMonitorHeld: Bool { isRecording && recTapNode === limiter }

    /// The one reading of what the monitor does (route event, routeInfo, log line): "off" | "held" |
    /// "missing" | "tuned" | "on". Main thread. It also follows the miss counter: misses going on for 0.5 s
    /// (pauses up to 0.2 s) make it "missing", 0.5 s without one ends that. "tuned": the auto-tune hold, on
    /// for 0.5 s, keeps the voice in. "off" while the engine is not running.
    func btMonitorState() -> String {
        let now = ProcessInfo.processInfo.systemUptime
        let misses = corrMissCount
        if misses != btMissSeen {
            btMissSeen = misses
            if now - btMissLast > 0.2 { btMissFirst = now }
            btMissLast = now
            if now - btMissFirst >= 0.5 { btMissing = true }
        } else if now - btMissLast >= 0.5 {
            btMissing = false
        }
        guard isRunning, btMonitorWanted else { return "off" }
        if btMonitorHeld { return "held" }
        if btMissing { return "missing" }
        if let since = btTuneSince, now - since >= 0.5 { return "tuned" }
        return "on"
    }

    /// Main thread, from the plugin's poll: btMonitorState, a change of it logged.
    func pollBtMonitor() -> String {
        let state = btMonitorState()
        if isRunning && state != btLogState { logMonitor(state: state, ms: loopLatencyMs().ms) }
        return state
    }

    /// Main thread. Pushes the round trip and whether the dry voice may be removed, and on the first
    /// Bluetooth run starts the reverb probe.
    private func updateMonitor() {
        let ms = loopLatencyMs().ms
        em_set_round_trip_ms(monitor, ms)
        em_set_enabled(monitor, btMonitorWanted && !btMonitorHeld)
        if isRunning { logMonitor(state: btMonitorState(), ms: ms) }
        if isRunning && routeIsBluetooth() { probeReverbDry() }
    }

    var btMonitorSupported: Bool { dryTable != nil }

    /// "none" | "ok" | "failed" (every try used up) of the reverb probe.
    private var btMonitorProbe: String {
        if dryTable != nil { return "ok" }
        return dryProbeTries >= 3 && !dryProbeRunning ? "failed" : "none"
    }

    /// One line per state change and per round-trip change (>= 10 ms, what the monitor follows).
    private func logMonitor(state: String, ms: Double) {
        if state == btLogState && btLogMs >= 0 && abs(ms - btLogMs) < 10 { return }
        btLogState = state
        btLogMs = ms
        let session = AVAudioSession.sharedInstance()
        let times = String(format: "in=%.1fms out=%.1fms io=%.1fms L=%.1fms",
                           session.inputLatency * 1000, session.outputLatency * 1000,
                           session.ioBufferDuration * 1000, ms)
        // A is taken up by the render thread's next block.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self = self else { return }
            NSLog("echomic: bt monitor state=\(state) \(times) A=\(em_advance_ms(self.monitor))ms misses=\(self.corrMissCount)")
        }
    }

    #if DEBUG
    /// Simulator tests only: `force` (nil = only read) makes the route count as Bluetooth, which also
    /// starts the reverb probe on a running engine; `loopbackMs` (0 = off) feeds the delay probe its own
    /// chirps that much later. `active` = the correction is being applied.
    func debugBtMonitor(force: Bool?, loopbackMs: Double?) -> [String: Any] {
        if let ms = loopbackMs, let rate = processingFormat?.sampleRate {
            loopFrames = min(max(Int(ms * rate / 1000.0 + 0.5), 0),
                             AudioEngine.loopRingFrames - AudioEngine.dspScratchCapacity)
        }
        if let force = force {
            btForce = force
            if !force { loopFrames = 0 }
            updateMonitor()
        }
        return ["active": em_active(monitor)]
    }

    /// Simulator tests only. Returns `bins`, ToneProfile's mean squares: of the take at `file`, else of
    /// the output (the limiter's, through the main mixer) since the last call. `on` then starts or stops
    /// the test tone that replaces the mic.
    func debugTestTone(on: Bool?, file: String?) -> [String: Any] {
        if let path = file { return ["bins": ToneProfile.bins(ofFileAt: path)] }
        let bins = toneProfile.take()
        if let on = on, isRunning, let rate = processingFormat?.sampleRate {
            stopTestTone()
            if on {
                let profile = toneProfile
                engine.mainMixerNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, when in
                    if when.isSampleTimeValid { profile.add(buffer, start: when.sampleTime) }
                }
                toneRate = rate
            }
        }
        return ["bins": bins]
    }

    private func stopTestTone() {
        if toneRate > 0 { engine.mainMixerNode.removeTap(onBus: 0) }
        toneRate = 0
    }
    #endif

    // MARK: - Bluetooth round trip measurement

    /// The button: five chirps, about 4.5 s. Main thread; `completion` is called exactly once, on the main
    /// thread, with {ok, reason, otherAudio} and, when ok, {measuredMs, extraMs}.
    func measureBtDelay(completion: @escaping ([String: Any]) -> Void) {
        let uid = bluetoothUID()
        let refusal: String?
        if !isRunning {
            refusal = "notRunning"
        } else if uid == nil {
            refusal = "notBluetooth"
        } else if isRecording {
            refusal = "recording"
        } else if mr_state(mr) == 2 {
            refusal = "mrPlaying"
        } else if btMeasurement != nil {
            refusal = "busy"
        } else if btMonitorState() == "missing" {
            refusal = "interrupted"  // the chirps leave by the node whose blocks are being missed
        } else {
            refusal = nil
        }
        guard refusal == nil, let port = uid else {
            completion(btDelayResult(refusal ?? "notBluetooth", measuredMs: -1, reportedMs: reportedLatencyMs()))
            return
        }
        #if DEBUG
        loopRing?.initialize(repeating: 0, count: AudioEngine.loopRingFrames)
        #endif
        let misses = corrMissCount
        guard dp_start(probe) else {
            completion(btDelayResult("busy", measuredMs: -1, reportedMs: reportedLatencyMs()))
            return
        }
        btMeasureCount += 1
        btMeasurement = BtMeasurement(id: btMeasureCount, uid: port, misses: misses,
                                      deadline: ProcessInfo.processInfo.systemUptime + 15,
                                      completion: completion)
        pollBtMeasurement(btMeasureCount)
    }

    /// Main thread. Every exit path: the render thread fades the voice back, nothing is stored.
    func cancelBtMeasurement() {
        guard btMeasurement != nil else { return }
        dp_cancel(probe)
        probeQueue.sync {}  // dp_analyse may still be reading the capture
        endBtMeasurement("cancelled")
    }

    private func pollBtMeasurement(_ id: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self = self, let m = self.btMeasurement, m.id == id else { return }
            if dp_captured(self.probe) {
                // Read now: a block missed while dp_analyse runs took no chirp with it.
                let lost = self.corrMissCount != m.misses  // a miss = a block of chirp lost
                self.probeQueue.async {
                    let ms = dp_analyse(self.probe)
                    DispatchQueue.main.async {
                        guard let m = self.btMeasurement, m.id == id else { return }  // cancelled meanwhile
                        var reason = "ok"
                        if self.bluetoothUID() != m.uid {
                            reason = "cancelled"
                        } else if lost {
                            reason = "interrupted"
                        } else if ms < 0 {
                            reason = "notHeard"
                        }
                        self.endBtMeasurement(reason, measuredMs: ms)
                    }
                }
            } else if ProcessInfo.processInfo.systemUptime > m.deadline {
                self.cancelBtMeasurement()  // the engine stopped rendering
            } else {
                self.pollBtMeasurement(id)
            }
        }
    }

    private func endBtMeasurement(_ reason: String, measuredMs: Double = -1) {
        guard let m = btMeasurement else { return }
        btMeasurement = nil
        dp_finish(probe)
        // Read now, not at the start: the session's figures can settle while the chirps play, and this
        // difference is added to later readings.
        let reported = reportedLatencyMs()
        if reason == "ok" {
            var all = UserDefaults.standard.dictionary(forKey: AudioEngine.btDelayKey) ?? [:]
            all[m.uid] = measuredMs - reported
            UserDefaults.standard.set(all, forKey: AudioEngine.btDelayKey)
            updateMonitor()
        }
        m.completion(btDelayResult(reason, measuredMs: measuredMs, reportedMs: reported))
    }

    /// The result for Dart, and its log line (no port uid or name in either).
    private func btDelayResult(_ reason: String, measuredMs: Double, reportedMs: Double) -> [String: Any] {
        let ok = reason == "ok"
        var out: [String: Any] = ["ok": ok, "reason": reason,
                                  "otherAudio": AVAudioSession.sharedInstance().isOtherAudioPlaying]
        if ok {
            out["measuredMs"] = measuredMs
            out["extraMs"] = measuredMs - reportedMs
        }
        let times = String(format: "measured=%.1fms reported=%.1fms extra=%.1fms",
                           measuredMs, reportedMs, ok ? measuredMs - reportedMs : 0)
        NSLog("echomic: bt delay ok=\(ok) reason=\(reason) \(times)")
        return out
    }

    /// The round trip as the session reports it: hardware in + out plus the two IO buffers the engine needs
    /// to turn a block around.
    private func reportedLatencyMs() -> Double {
        let session = AVAudioSession.sharedInstance()
        return (session.inputLatency + session.outputLatency + session.ioBufferDuration * 2) * 1000.0
    }

    /// Measured minus reported round trip of the current Bluetooth output; nil = never measured.
    private func btExtraMs() -> Double? {
        guard let uid = bluetoothUID() else { return nil }
        return UserDefaults.standard.dictionary(forKey: AudioEngine.btDelayKey)?[uid] as? Double
    }

    /// The loop delay in use (L): the reported one, plus what the session did not report on a measured
    /// Bluetooth device.
    private func loopLatencyMs() -> (ms: Double, measured: Bool) {
        guard let extra = btExtraMs() else { return (reportedLatencyMs(), false) }
        return (max(reportedLatencyMs() + extra, 0), true)
    }

    /// Off the main thread (offline engines of its own). A table that misses the limits is dropped, which
    /// leaves the mode unavailable until a later updateMonitor tries again, at most 3 times per process.
    private func probeReverbDry() {
        guard dryTable == nil, !dryProbeRunning, dryProbeTries < 3, let format = processingFormat else { return }
        dryProbeRunning = true
        dryProbeTries += 1
        let rate = format.sampleRate
        let channels = format.channelCount
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let table: [Float]?
            if let probe = ReverbDryProbe.run(sampleRate: rate, channels: channels) {
                let ok = probe.report["dryAtZero"] as? Bool == true
                    && (probe.report["wetAtZero"] as? Double ?? 1) < 0.001
                    && (probe.report["interpErr"] as? Double ?? 1) < 0.01
                NSLog("echomic: bt monitor probe ok=\(ok) \(probe.report)")
                table = ok ? probe.table : nil
            } else {
                NSLog("echomic: bt monitor probe failed to run")
                table = nil
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.dryProbeRunning = false
                guard let measured = table else { return }
                self.dryTable = measured
                em_set_dry_gain(self.monitor, self.dryGain(self.lastReverbMix))
                self.updateMonitor()
            }
        }
    }

    // MARK: - Lifecycle

    func start() -> Bool {
        lastStopReason = nil
        if isRunning { return true }
        do {
            try checkMicPermission()
            try configureSession()
            attachPersistentNodesIfNeeded()

            // Voice processing changes the input format, so toggle it before
            // reading the format below. The engine is stopped here, which
            // setVoiceProcessingEnabled requires.
            let aec = desiredSpeakerAec()
            if engine.inputNode.isVoiceProcessingEnabled != aec {
                try engine.inputNode.setVoiceProcessingEnabled(aec)
            }
            if aec {
                // Our compressor does the gain; keep Apple's AGC out of it.
                engine.inputNode.isVoiceProcessingAGCEnabled = false
                if #available(iOS 17.0, *) {
                    // Duck the other app's MR track as little as possible.
                    // Advanced ducking would duck it whenever the local user
                    // sings -- the opposite of what we want. On iOS 16 VPIO
                    // applies its default ducking and there is no API to
                    // lower it.
                    engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration =
                        AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                            enableAdvancedDucking: false, duckingLevel: .min)
                }
            }
            speakerAecActive = aec

            // .playAndRecord enables both the real inputNode and A2DP/speaker
            // output, so the processing format is derived straight from the
            // negotiated hardware input format -- no separate capture session
            // needed.
            let inputFormat = engine.inputNode.outputFormat(forBus: 0)
            // A disconnected/invalid route (e.g. mid-interruption, or an
            // accessory route still settling) can report 0 Hz / 0 channels
            // here. engine.connect(inputNode, ...) below would then raise
            // an uncatchable ObjC exception instead of a Swift error --
            // fail start() cleanly instead.
            guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
                throw AudioEngineError.invalidInputFormat
            }
            let sampleRate = inputFormat.sampleRate
            let channels = Int(inputFormat.channelCount)
            channelCount = channels

            guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: AVAudioChannelCount(channels),
                interleaved: false
            ) else { return false }
            processingFormat = format

            echo.prepare(sampleRate: Float(format.sampleRate),
                         channelCount: channels)
            echo.reset()
            echo.setDelayMs(lastDelayMs)
            echo.setFeedback(lastFeedback)
            echo.setTone(lastTone)

            em_prepare(monitor, Int32(sampleRate.rounded()), Int32(channels),
                       Int32(AudioEngine.dspScratchCapacity))
            em_reset(monitor)
            em_set_delay_ms(monitor, lastDelayMs)
            em_set_feedback(monitor, lastFeedback)
            em_set_tone(monitor, lastTone)
            em_set_reverb_mix(monitor, lastReverbMix)
            em_set_dry_gain(monitor, dryGain(lastReverbMix))
            // Off until updateMonitor() has seen this run's route (the flag outlives a restart).
            em_set_enabled(monitor, false)
            corrTime = -1
            corrCount = 0
            // A new run: the last one's misses say nothing about it.
            btMissing = false
            btMissSeen = corrMissCount
            btMissLast = -1
            btLogMs = -1

            probeQueue.sync {}  // never re-prepare under a running dp_analyse
            dp_prepare(probe, Int32(sampleRate.rounded()))
            probeStep = Float(1.0 / (0.05 * sampleRate))
            probeGain = 1
            corrProbing = false

            comp.prepare(sampleRate: Float(format.sampleRate))
            comp.reset()

            suppressor.prepare(sampleRate: Float(format.sampleRate),
                               channelCount: channels)
            freqShifter.prepare(sampleRate: Float(format.sampleRate))
            monSuppressor.prepare(sampleRate: Float(format.sampleRate),
                                  channelCount: channels)
            monShifter.prepare(sampleRate: Float(format.sampleRate))
            pc_prepare(tuner, Float(format.sampleRate), Int32(channels))
            pc_reset(tuner)
            // MR: re-plans the resampler for this stream rate and clears its history (the stream restart
            // marker). False = the loaded file is above 2x the rate: state 4, the plugin reports it from its
            // poll and the MR stays silent until a usable prepare/load.
            if !mr_prepare(mr, Int32(sampleRate.rounded())) {
                NSLog("echomic: MR unusable at stream rate \(sampleRate) (state \(mr_state(mr)))")
            }
            mrGainPrev = -1

            hpf.prepare(sampleRate: Float(format.sampleRate))
            gate.prepare(sampleRate: Float(format.sampleRate))

            // Configure 5 EQ bands, the same on the monitor's copy
            for (i, (freq, type, bw)) in AudioEngine.eqConfig.enumerated() {
                for unit in [eq, eqMon] {
                    unit.bands[i].frequency  = freq
                    unit.bands[i].filterType = type
                    unit.bands[i].bandwidth  = bw
                    unit.bands[i].gain       = lastEQGains[i]
                    unit.bands[i].bypass     = false
                }
            }

            reverb.loadFactoryPreset(.largeHall)
            reverb.wetDryMix = lastReverbMix * 100  // restore cached mix

            // Pre-allocate the realtime ring buffer + DSP scratch so neither
            // audio callback ever touches the heap.
            let ring = SPSCRingBuffer(channelCount: channels,
                                      framesCapacity: AudioEngine.ringFrameCapacity,
                                      maxFillFrames: AudioEngine.ringFrameCapacity / 2)
            ringBuffer = ring

            let scratch = UnsafeMutablePointer<Float>.allocate(
                capacity: AudioEngine.dspScratchCapacity * channels)
            scratch.initialize(repeating: 0, count: AudioEngine.dspScratchCapacity * channels)
            dspScratch = scratch
            dspScratchCapacityFrames = AudioEngine.dspScratchCapacity
            let mrBuf = UnsafeMutablePointer<Float>.allocate(
                capacity: AudioEngine.dspScratchCapacity * channels)
            mrBuf.initialize(repeating: 0, count: AudioEngine.dspScratchCapacity * channels)
            mrScratch = mrBuf
            let corrBuf = UnsafeMutablePointer<Float>.allocate(
                capacity: AudioEngine.dspScratchCapacity * channels)
            corrBuf.initialize(repeating: 0, count: AudioEngine.dspScratchCapacity * channels)
            corrScratch = corrBuf
            let chirpBuf = UnsafeMutablePointer<Float>.allocate(
                capacity: AudioEngine.dspScratchCapacity * channels)
            chirpBuf.initialize(repeating: 0, count: AudioEngine.dspScratchCapacity * channels)
            probeScratch = chirpBuf
            #if DEBUG
            let ringBuf = UnsafeMutablePointer<Float>.allocate(capacity: AudioEngine.loopRingFrames)
            ringBuf.initialize(repeating: 0, count: AudioEngine.loopRingFrames)
            loopRing = ringBuf
            let micBuf = UnsafeMutablePointer<Float>.allocate(
                capacity: AudioEngine.dspScratchCapacity * channels)
            micBuf.initialize(repeating: 0, count: AudioEngine.dspScratchCapacity * channels)
            loopMic = micBuf
            #endif

            let sink = AVAudioSinkNode { [weak self] _, frameCount, audioBufferList in
                guard let self = self, let ring = self.ringBuffer else { return noErr }
                let abl = UnsafeMutableAudioBufferListPointer(
                    UnsafeMutablePointer(mutating: audioBufferList))
                ring.writePlanar(abl, frameCount: Int(frameCount))
                return noErr
            }
            engine.attach(sink)
            engine.connect(engine.inputNode, to: sink, format: inputFormat)
            sinkNode = sink

            let source = AVAudioSourceNode(format: format) { [weak self] isSilence, timestamp, frameCount, audioBufferList in
                isSilence.pointee = false
                return self?.renderSource(sampleTime: timestamp.pointee.mSampleTime,
                                          frameCount: frameCount, audioBufferList: audioBufferList) ?? noErr
            }
            engine.attach(source)
            sourceNode = source

            // The MR node renders on the session clock: it is pulled by preLimitMix every cycle, so it
            // is sample-locked to the voice and pauses with the engine.
            let mrSource = AVAudioSourceNode(format: format) { [weak self] isSilence, timestamp, frameCount, audioBufferList in
                guard let self = self else {
                    isSilence.pointee = true
                    return noErr
                }
                return self.renderMr(isSilence: isSilence, timestamp: timestamp,
                                     frameCount: frameCount, audioBufferList: audioBufferList)
            }
            engine.attach(mrSource)
            mrNode = mrSource

            // The monitor's correction: a source that only copies the block renderSource built this cycle
            // (preLimitMix pulls bus 0 before bus 2).
            let corr = AVAudioSourceNode(format: format) { [weak self] isSilence, timestamp, frameCount, audioBufferList in
                guard let self = self else {
                    isSilence.pointee = true
                    return noErr
                }
                return self.renderCorr(isSilence: isSilence, timestamp: timestamp,
                                       frameCount: frameCount, audioBufferList: audioBufferList)
            }
            engine.attach(corr)
            corrNode = corr

            engine.connect(source, to: eq, format: format)
            engine.connect(eq, to: reverb, format: format)
            engine.connect(reverb, to: preLimitMix, fromBus: 0, toBus: 0, format: format)
            engine.connect(mrSource, to: preLimitMix, fromBus: 0, toBus: 1, format: format)
            engine.connect(corr, to: eqMon, format: format)
            engine.connect(eqMon, to: preLimitMix, fromBus: 0, toBus: 2, format: format)
            engine.connect(preLimitMix, to: limiter, format: format)
            engine.connect(limiter, to: engine.mainMixerNode, format: format)

            engine.prepare()
            try engine.start()

            // Bound the ring to ~2 *actual* IO buffers (the preferred 5 ms
            // duration is only a request; Bluetooth routes in particular
            // often force a larger one).
            let session = AVAudioSession.sharedInstance()
            let ioFrames = Int((session.ioBufferDuration * session.sampleRate).rounded())
            ring.maxFillFrames = min(max(ioFrames, 64) * 2, AudioEngine.ringFrameCapacity - 1)

            mrDelayMs = -1
            updateMrRecordDelay()

            registerSessionObservers()

            isRunning = true
            updateMonitor()
            // The latencies settle a moment after the start.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                if let self = self, self.isRunning { self.updateMonitor() }
            }
            return true
        } catch {
            NSLog("echomic: failed to start engine: \(error)")
            stop()
            return false
        }
    }

    func stop() {
        lastStopReason = nil
        internalStop(keepObservers: false)
    }

    // MARK: - Recording (post-limiter = exactly what reaches the output)

    /// Runs `body` (any thread) unless a recording runs or is starting; false = refused, body not run.
    /// The gate is held during `body`: keep it short (no file open, no waiting).
    func whenNotRecording(_ body: () -> Void) -> Bool {
        recGate.lock()
        defer { recGate.unlock() }
        if recGateOn { return false }
        body()
        return true
    }

    private func setRecGate(_ on: Bool) {
        recGate.lock()
        recGateOn = on
        recGate.unlock()
    }

    /// Starts writing the limiter output to an AAC .m4a at `path`. Main thread.
    func startRecording(path: String, maxSeconds: Int) -> Bool {
        guard isRunning, !isRecording else { return false }
        cancelBtMeasurement()
        // With an MR loaded the recording is voice (tapped before the limiter, so the MR is not in it)
        // + the MR delayed by the round trip, through the MR player's own limiter; without one it is the
        // limiter output exactly as before (the limiter tap, bit-identical). Decided once per take, under
        // the gate that load/unload also take, and held until stopRecording: the MR cannot appear or
        // change mid-take. (Per-buffer deciding would need the limiter re-applied to a reverb tap.)
        // With the Bluetooth monitor wanted the limiter output lacks the dry voice, so the voice is tapped
        // before it too (mr_mix_record adds nothing without an MR, then limits).
        recGate.lock()
        let mixMr = mr_state(mr) != 0
        recGateOn = true
        recGate.unlock()
        let monitorWanted = btMonitorOn && routeIsBluetooth() && dryTable != nil
        let tapVoice = mixMr || monitorWanted
        let tapNode: AVAudioNode = tapVoice ? reverb : limiter
        let fmt = tapNode.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else { setRecGate(false); return false }
        let url = URL(fileURLWithPath: path)
        var settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: fmt.sampleRate,
            AVNumberOfChannelsKey: Int(fmt.channelCount),
            AVEncoderBitRateKey: 96000,
        ]
        var file = try? AVAudioFile(forWriting: url, settings: settings,
                                    commonFormat: .pcmFormatFloat32,
                                    interleaved: fmt.isInterleaved)
        if file == nil {
            // Low route rates (e.g. 16 kHz HFP) may reject 96 kbps; let the
            // encoder pick its default bitrate instead.
            settings.removeValue(forKey: AVEncoderBitRateKey)
            try? FileManager.default.removeItem(at: url)
            file = try? AVAudioFile(forWriting: url, settings: settings,
                                    commonFormat: .pcmFormatFloat32,
                                    interleaved: fmt.isInterleaved)
        }
        guard let recordFile = file else {
            NSLog("echomic: cannot create recording file at \(path)")
            setRecGate(false)
            return false
        }

        recLock.lock()
        recToken += 1
        let token = recToken
        recFailReason = nil
        recNextSpaceCheck = ProcessInfo.processInfo.systemUptime + Self.spaceCheckInterval
        recFile = recordFile
        recFrames = 0
        recSampleRate = fmt.sampleRate
        recMaxFrames = AVAudioFramePosition(fmt.sampleRate * Double(max(maxSeconds, 1)))
        recMixBuf?.deallocate()
        recMixBuf = nil
        if tapVoice {
            let frames = 4096
            let chs = Int(fmt.channelCount)
            let buf = UnsafeMutablePointer<Float>.allocate(capacity: frames * chs)
            buf.initialize(repeating: 0, count: frames * chs)
            recMixBuf = buf
            recMixFrames = frames
            recMixChannels = chs
            recGainPrev = -1
            #if DEBUG
            mrDbgTapCount = 0
            #endif
        }
        recLock.unlock()

        updateMonitor()

        // Idempotent: a tap left on the reused `limiter` / `reverb` (e.g. after
        // mediaServicesWereReset skipped removeTap) would make installTap
        // throw an NSException. Removing a nonexistent tap is a no-op.
        limiter.removeTap(onBus: 0)
        reverb.removeTap(onBus: 0)
        tapNode.installTap(onBus: 0, bufferSize: 4096, format: fmt) { [weak self] buffer, when in
            self?.writeTapBuffer(buffer, when: when, token: token)
        }
        recTapNode = tapNode
        isRecording = true
        updateMonitor()  // a take on the limiter tap holds the full voice
        lastRecordingPath = path
        lastRecordStopReason = nil
        return true
    }

    /// Tap thread: append one buffer. Closes the file and hands the stop to
    /// the main thread on cap or write error.
    private func writeTapBuffer(_ buffer: AVAudioPCMBuffer, when: AVAudioTime, token: Int) {
        var stopReason: String?
        var spaceURL: URL?  // set when the once-a-second free-space look is due
        recLock.lock()
        if token == recToken, let file = recFile {
            do {
                if let mix = recMixBuf { mixMrIntoTap(buffer, when: when, scratch: mix) }
                try file.write(from: buffer)
                recFrames += AVAudioFramePosition(buffer.frameLength)
                if recFrames >= recMaxFrames { stopReason = "cap" }
            } catch {
                stopReason = Self.isOutOfSpace(error, url: file.url) ? "no_space" : "error"
                recFailReason = stopReason
            }
            if stopReason != nil {
                recFile = nil  // releasing closes the file
            } else {
                let now = ProcessInfo.processInfo.systemUptime
                if now >= recNextSpaceCheck {
                    recNextSpaceCheck = now + Self.spaceCheckInterval
                    spaceURL = file.url
                }
            }
        }
        recLock.unlock()
        // Free space, off the lock (a file system call). Low: stop and keep the take (a clean save, not a
        // failure); the main-thread stop below closes the file and finalizes it as usual.
        if stopReason == nil, let url = spaceURL,
           Self.isLowOnSpace(free: Self.freeBytes(url), min: AudioEnginePlugin.stopFreeBytes) {
            stopReason = "low_space"
        }
        if let reason = stopReason {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.recLock.lock()
                let current = self.recToken == token
                self.recLock.unlock()
                if current { self.stopRecording(reason: reason) }
            }
        }
    }

    /// How often a running recording looks at the free space (tap thread, never the render thread).
    private static let spaceCheckInterval: TimeInterval = 1

    /// Free bytes on the volume holding `url`, as writes see them (`volumeAvailableCapacityKey`, not the
    /// "important usage" figure, which counts purgeable space a write cannot use); nil when unreadable.
    /// A fresh URL per read: resource values are cached on a URL, and this one is read every second.
    private static func freeBytes(_ url: URL) -> Int64? {
        let fresh = URL(fileURLWithPath: url.path)
        return (try? fresh.resourceValues(forKeys: [.volumeAvailableCapacityKey]))
            .flatMap { $0.volumeAvailableCapacity }.map { Int64($0) }
    }

    /// A reading below `min` is low; an unreadable one (nil) says nothing.
    static func isLowOnSpace(free: Int64?, min: Int64) -> Bool {
        guard let free = free else { return false }
        return free < min
    }

    /// True if the file at `path` opens as audio and has at least one frame.
    private static func isReadableAudio(path: String) -> Bool {
        guard let f = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return false }
        return f.length > 0
    }

    /// A failed recording write caused by a full disk: the error says so, or (AVAudioFile reports most
    /// failures as a bare OSStatus) the volume holding the file is down to its last bytes.
    private static func isOutOfSpace(_ error: Error, url: URL) -> Bool {
        if AudioEnginePlugin.isNoSpaceError(error) { return true }
        return isVolumeNearlyFull(url)
    }

    private static func isVolumeNearlyFull(_ url: URL) -> Bool {
        (freeBytes(url) ?? Int64.max) < 2 * 1024 * 1024
    }

    /// Tap thread, recLock held: voice += the MR the singer heard while singing this buffer (delayed by
    /// the round trip D, ramped with the master gain like the live MR), then the MR player's limiter.
    /// In place on the tap buffer, in chunks of the preallocated scratch. Needs the tap's `sampleTime` to
    /// be on the same timeline as the MR node's render `mSampleTime` (plan M6 spike, DEBUG log below).
    private func mixMrIntoTap(_ buffer: AVAudioPCMBuffer, when: AVAudioTime,
                              scratch: UnsafeMutablePointer<Float>) {
        guard let data = buffer.floatChannelData else { return }
        let timed = when.isSampleTimeValid  // without it the MR cannot be placed; the limiter still runs
        let chs = Int(buffer.format.channelCount)
        let total = Int(buffer.frameLength)
        guard chs > 0, chs <= recMixChannels, total > 0 else { return }
        let stride = buffer.stride
        let g1 = mrMasterGain()
        let g0 = recGainPrev < 0 ? g1 : recGainPrev
        recGainPrev = g1
        #if DEBUG
        mrDbgTapCount += 1
        if timed && mrDbgTapCount <= 120 && mrDbgTapCount % 12 == 1 {
            NSLog("echomic: MR spike tap.sampleTime=\(when.sampleTime) lastMrRender=\(mrDbgRenderTime) diff=\(Double(when.sampleTime) - mrDbgRenderTime)")
        }
        #endif
        var off = 0
        while off < total {
            let n = min(recMixFrames, total - off)
            for c in 0..<chs {
                let src = data[c]
                for f in 0..<n { scratch[f * chs + c] = src[(off + f) * stride] }
            }
            let ga = g0 + (g1 - g0) * Float(off) / Float(total)
            let gb = g0 + (g1 - g0) * Float(off + n) / Float(total)
            if timed {
                mr_mix_record(mr, scratch, Int32(n), Int32(chs), Int64(when.sampleTime) + Int64(off), ga, gb)
            } else {
                mr_limit_record(mr, scratch, Int32(n), Int32(chs))
            }
            for c in 0..<chs {
                let dst = data[c]
                for f in 0..<n { dst[(off + f) * stride] = scratch[f * chs + c] }
            }
            off += n
        }
    }

    /// Main thread. `removeTap` is false only after mediaServicesWereReset,
    /// when the old engine/nodes must not be called into.
    func stopRecording(reason requested: String, removeTap: Bool = true) {
        guard isRecording else { return }
        var reason = requested
        if removeTap { recTapNode?.removeTap(onBus: 0) }
        recTapNode = nil
        recLock.lock()
        recToken += 1     // late tap blocks / pending cap dispatches become no-ops
        recFile = nil     // releasing the AVAudioFile finalizes the .m4a
        recMixBuf?.deallocate()
        recMixBuf = nil
        if let failed = recFailReason { reason = failed }  // a write failure beats user/cap
        recLock.unlock()
        // The moov atom is written when the file closes (recFile = nil above), which can itself run out
        // of space, and a failed write may leave none at all: after every stop keep the .m4a only if it
        // opens and has frames, else delete it and report nothing saved (0 ms). A stop that was fine
        // otherwise becomes no_space when the volume is nearly full, else error.
        if let path = lastRecordingPath, !Self.isReadableAudio(path: path) {
            if reason != "no_space" && reason != "error" {
                reason = Self.isVolumeNearlyFull(URL(fileURLWithPath: path)) ? "no_space" : "error"
            }
            try? FileManager.default.removeItem(atPath: path)
            recLock.lock()
            recFrames = 0
            recLock.unlock()
        }
        isRecording = false
        setRecGate(false)
        lastRecordStopReason = reason
        // D was frozen while recording: catch up now (the delay may have moved). The monitor's hold ends.
        if removeTap && isRunning {
            updateMrRecordDelay()
            updateMonitor()
        }
    }

    /// Duration of the current (or last finished) recording.
    var recordingDurationMs: Int {
        recLock.lock()
        defer { recLock.unlock() }
        guard recSampleRate > 0 else { return 0 }
        return Int(Double(recFrames) * 1000.0 / recSampleRate)
    }

    /// Current output route class + round-trip latency estimate for the UI.
    /// `output`: "speaker" | "wired" | "bluetooth" | "other".
    func routeInfo() -> [String: Any] {
        let session = AVAudioSession.sharedInstance()
        var output = "other"
        for port in session.currentRoute.outputs {
            switch port.portType {
            case .builtInSpeaker, .builtInReceiver: output = "speaker"
            case .headphones, .usbAudio, .lineOut: output = "wired"
            case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE: output = "bluetooth"
            default: break
            }
            if output != "other" { break }
        }
        var info: [String: Any] = ["output": output]
        info["mode"] = speakerAecActive ? "speaker_aec" : "raw"
        info["btMonitorSupported"] = btMonitorSupported
        info["btMonitorState"] = btMonitorState()
        info["btMonitorProbe"] = btMonitorProbe
        if isRunning {
            // Mic -> our render callback -> speaker, measured on a measured Bluetooth device.
            info["latencyMs"] = loopLatencyMs().ms
            info["latencyEstimated"] = false // both sides are read from the session
            info["outLatencyMs"] = session.outputLatency * 1000.0
            info["btMonitorAdvanceMs"] = Int(em_advance_ms(monitor))
            info["btMonitorMisses"] = corrMissCount
        }
        if routeIsBluetooth() {
            let extra = btExtraMs()
            info["btDelayMeasured"] = extra != nil
            if let extra = extra { info["btDelayExtraMs"] = extra }
        }
        return info
    }

    // MARK: - Internals

    private func attachPersistentNodesIfNeeded() {
        guard !persistentNodesAttached else { return }
        engine.attach(eq)
        engine.attach(reverb)
        engine.attach(preLimitMix)
        engine.attach(limiter)
        engine.attach(eqMon)
        persistentNodesAttached = true
    }

    /// Tears down the engine graph and deactivates the session. `keepObservers`
    /// is only `true` for an immediate, synchronous stop+start done by this
    /// class itself while reconfiguring a still-running engine (new device /
    /// configuration change) -- never to let some later notification resume
    /// us; auto-resume from a stopped state is intentionally not implemented
    /// (see the session observers below).
    private func internalStop(keepObservers: Bool) {
        cancelBtMeasurement()  // returns only once no dp_analyse runs
        // The MR pauses at its position; Play again after the next Start.
        mr_set_playing(mr, false)
        stopRecording(reason: "engine")
        #if DEBUG
        stopTestTone()
        #endif
        if !keepObservers {
            removeSessionObservers()
        }

        if let s = sinkNode {
            engine.disconnectNodeInput(s)
            engine.detach(s)
            sinkNode = nil
        }
        if let s = sourceNode {
            engine.disconnectNodeOutput(s)
            engine.detach(s)
            sourceNode = nil
        }
        if let s = mrNode {
            engine.disconnectNodeOutput(s)
            engine.detach(s)
            mrNode = nil
        }
        if let s = corrNode {
            engine.disconnectNodeOutput(s)
            engine.detach(s)
            corrNode = nil
        }
        // eq/reverb/limiter stay attached for this `engine` instance's
        // lifetime; only drop connections so start() can reconnect with a
        // new format. Detaching here would NSException-crash when stop()
        // runs on a partial start() failure path.
        engine.disconnectNodeOutput(limiter)
        engine.disconnectNodeOutput(preLimitMix)
        engine.disconnectNodeOutput(reverb)
        engine.disconnectNodeOutput(eq)
        engine.disconnectNodeOutput(eqMon)

        if engine.isRunning { engine.stop() }

        ringBuffer = nil
        dspScratch?.deallocate()
        dspScratch = nil
        mrScratch?.deallocate()
        mrScratch = nil
        corrScratch?.deallocate()
        corrScratch = nil
        freeProbeBuffers()
        dspScratchCapacityFrames = 0

        try? AVAudioSession.sharedInstance().setActive(
            false, options: [.notifyOthersOnDeactivation])
        isRunning = false
        speakerAecActive = false
        processingFormat = nil
    }

    /// Drops all local bookkeeping without touching `engine` -- used only
    /// after mediaServicesWereReset, where the existing engine/session
    /// objects are already invalid and must not be called into.
    private func resetLocalState() {
        cancelBtMeasurement()
        mr_set_playing(mr, false)
        stopRecording(reason: "engine", removeTap: false)
        #if DEBUG
        toneRate = 0  // the old engine must not be called into
        #endif
        sinkNode = nil
        sourceNode = nil
        mrNode = nil
        corrNode = nil
        ringBuffer = nil
        dspScratch?.deallocate()
        dspScratch = nil
        mrScratch?.deallocate()
        mrScratch = nil
        corrScratch?.deallocate()
        corrScratch = nil
        freeProbeBuffers()
        dspScratchCapacityFrames = 0
        isRunning = false
        speakerAecActive = false
        processingFormat = nil
    }

    private func freeProbeBuffers() {
        probeScratch?.deallocate()
        probeScratch = nil
        #if DEBUG
        loopRing?.deallocate()
        loopRing = nil
        loopMic?.deallocate()
        loopMic = nil
        #endif
    }

    private func routeIsBuiltInSpeaker() -> Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            $0.portType == .builtInSpeaker || $0.portType == .builtInReceiver
        }
    }

    private func routeIsBluetooth() -> Bool { bluetoothUID() != nil }

    /// Port uid of the Bluetooth output, nil on any other route. Stays on the phone: never logged or sent.
    private func bluetoothUID() -> String? {
        #if DEBUG
        if btForce { return "debug" }
        #endif
        return AVAudioSession.sharedInstance().currentRoute.outputs.first {
            $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP || $0.portType == .bluetoothLE
        }?.uid
    }

    private func desiredSpeakerAec() -> Bool {
        speakerAecPolicyAuto && routeIsBuiltInSpeaker()
    }

    private func checkMicPermission() throws {
        // AVAudioApplication.shared.recordPermission (iOS 17+) supersedes
        // this, but its exact member names could not be verified against an
        // SDK on this machine; AVAudioSession.recordPermission is the
        // long-standing, guaranteed-available API (iOS 8+) and is only
        // deprecated, not removed, on iOS 17 -- a compile-clean choice at
        // the cost of one deprecation warning on newer SDKs.
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted: return
        case .undetermined: throw AudioEngineError.microphoneAccessNotRequested
        case .denied: throw AudioEngineError.microphoneAccessDenied
        @unknown default: throw AudioEngineError.microphoneAccessDenied
        }
    }

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        // .playAndRecord (not voiceChat/voice-processing) + .mixWithOthers
        // keeps the other app's MR track playing under the mic instead of
        // being stopped when we activate. .allowBluetoothA2DP routes output
        // to a BT speaker (mic then falls back to the built-in mic -- A2DP
        // has no input path). .defaultToSpeaker keeps speakerphone use at
        // normal (not earpiece-quiet) volume when no accessory is attached.
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.mixWithOthers, .allowBluetoothA2DP, .defaultToSpeaker])
        try session.setPreferredIOBufferDuration(0.005)
        try session.setPreferredSampleRate(48_000)
        try session.setActive(true)
    }

    // MARK: - Session recovery

    private func registerSessionObservers() {
        removeSessionObservers()

        let center = NotificationCenter.default

        let interruption = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self = self,
                  let info = note.userInfo,
                  let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }

            switch type {
            case .began:
                // Do NOT rely on iOS to have already stopped the engine for
                // us: isRunning must flip to false right away so the
                // plugin's level/state poll reports it (otherwise the UI
                // keeps showing "running" while the engine is dead).
                guard self.isRunning else { return }
                self.lastStopReason = "interruption"
                DispatchQueue.main.async {
                    self.internalStop(keepObservers: false)
                }
            case .ended:
                // Auto-resume is intentionally NOT implemented. Silently
                // restarting after e.g. a phone call would leave the mic
                // live while the UI still shows "stopped" if the user
                // doesn't notice the app resumed on its own (App Review
                // 2.5.14 risk). Once stopped here, the user must tap Start
                // again.
                break
            @unknown default:
                break
            }
        }

        let routeChange = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self = self,
                  let info = note.userInfo,
                  let rawReason = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else { return }

            self.cancelBtMeasurement()

            // Latency can change with the route without a reconfigure: recompute D (the values settle a
            // moment after the notification, so once more a second later).
            if self.isRunning {
                self.updateMrRecordDelay()
                self.updateMonitor()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    if let self = self, self.isRunning {
                        self.updateMrRecordDelay()
                        self.updateMonitor()
                    }
                }
            }

            switch reason {
            case .oldDeviceUnavailable:
                // Headphones unplugged (or similar): never fall through to
                // the built-in speaker+mic combination while running --
                // that is the textbook acoustic-feedback (howl) setup.
                // Auto-resume is intentionally NOT implemented here (see
                // the interruption observer above) -- stays stopped until
                // the user taps Start again.
                // With the speaker-mode policy on, switch live to voice
                // processing (AEC) instead of stopping.
                guard self.isRunning else { return }
                if self.speakerAecPolicyAuto {
                    guard !self.isReconfiguring else { return }
                    self.isReconfiguring = true
                    DispatchQueue.main.async {
                        self.internalStop(keepObservers: true)
                        // start() clears lastStopReason and its failure path
                        // stop()s; report the unplug, not a user stop.
                        if !self.start() { self.lastStopReason = "unplug" }
                        self.isReconfiguring = false
                    }
                    return
                }
                self.lastStopReason = "unplug"
                DispatchQueue.main.async {
                    self.internalStop(keepObservers: false)
                }
            case .newDeviceAvailable:
                // Only acts while already running, to reconnect onto the
                // new route's format (e.g. a different mic sample rate).
                // This is a live reconfigure, not a resume from stopped --
                // isRunning is true throughout (stop+start happen back to
                // back, synchronously, on the main queue, so the plugin's
                // poll never observes an intermediate `false`).
                guard self.isRunning, !self.isReconfiguring else { return }
                let newFormat = self.engine.inputNode.outputFormat(forBus: 0)
                // Also reconfigure when the speaker-mode decision flips
                // (e.g. headphones plugged in -> back to raw), even if the
                // format is unchanged.
                guard let fmt = self.processingFormat, newFormat.sampleRate > 0,
                      abs(fmt.sampleRate - newFormat.sampleRate) > 1.0
                        || fmt.channelCount != newFormat.channelCount
                        || self.speakerAecActive != self.desiredSpeakerAec() else { return }
                self.isReconfiguring = true
                DispatchQueue.main.async {
                    self.internalStop(keepObservers: true)
                    _ = self.start()
                    self.isReconfiguring = false
                }
            default:
                break
            }
        }

        let mediaReset = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, !self.isReconfiguring else { return }
            self.isReconfiguring = true
            // Every existing AVAudioEngine/session object is invalid once
            // media services reset -- drop bookkeeping without touching the
            // now-defunct engine, then build a fresh one. Deliberately does
            // NOT auto-restart even if it was running before (see the
            // interruption observer above) -- the user must tap Start
            // again.
            self.resetLocalState()
            self.engine = AVAudioEngine()
            self.persistentNodesAttached = false
            self.isReconfiguring = false
        }

        let configChange = center.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, self.isRunning, !self.isReconfiguring else { return }
            self.isReconfiguring = true
            DispatchQueue.main.async {
                self.internalStop(keepObservers: true)
                _ = self.start()
                self.isReconfiguring = false
            }
        }

        observers = [interruption, routeChange, mediaReset, configChange]
    }

    private func removeSessionObservers() {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
        observers.removeAll()
    }

    // MARK: - MR

    /// The voice's master stage (master volume, speaker-mode headroom cap) as a gain for the MR, live
    /// and recorded alike: the recording keeps the balance the singer heard.
    private func mrMasterGain() -> Float {
        let g = masterVolume * (speakerAecActive ? 0.7 : 1.0)
        return g < 0.9999 ? g : 1.0
    }

    /// Recording delay D = what the singer's voice lags the MR they heard: input + output latency + the
    /// two IO buffers (same formula as `routeInfo`). Applied when it moved by >= 10 ms (a smaller change
    /// would only skip audio in the recording for nothing); never while recording (the player refuses).
    private func updateMrRecordDelay() {
        let session = AVAudioSession.sharedInstance()
        let secs = session.inputLatency + session.outputLatency + session.ioBufferDuration * 2
        let ms = min(max(secs * 1000.0 + AudioEngine.mrSyncTrimMs, 0), 500)
        if mrDelayMs >= 0 && abs(ms - mrDelayMs) < 10 { return }
        let rate = processingFormat?.sampleRate ?? session.sampleRate
        if mr_set_record_delay(mr, Int32(ms * rate / 1000.0 + 0.5), isRecording) {
            mrDelayMs = ms
        }
    }

    // MARK: - Realtime processing (hot path -- no allocations)

    /// MR AVAudioSourceNode render callback: the MR player's block, master gain ramp, de-interleave.
    /// Always writes the buffer (a fade-out after unload must reach the mixer); `isSilence` only when
    /// the player is idle.
    private func renderMr(isSilence: UnsafeMutablePointer<ObjCBool>,
                          timestamp: UnsafePointer<AudioTimeStamp>,
                          frameCount: AVAudioFrameCount,
                          audioBufferList: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
        let count = Int(frameCount)
        let channels = channelCount

        guard let scratch = mrScratch, count > 0, count <= dspScratchCapacityFrames else {
            for buffer in abl {
                if let raw = buffer.mData {
                    memset(raw, 0, Int(buffer.mDataByteSize))
                }
            }
            isSilence.pointee = true
            return noErr
        }

        #if DEBUG
        mrDbgRenderTime = timestamp.pointee.mSampleTime
        #endif
        let active = mr_render(mr, scratch, Int32(count), Int32(channels),
                               Int64(timestamp.pointee.mSampleTime))
        let g1 = mrMasterGain()
        let g0 = mrGainPrev < 0 ? g1 : mrGainPrev
        mrGainPrev = g1
        if active && (g0 != 1.0 || g1 != 1.0) {
            let dg = (g1 - g0) / Float(count)
            for f in 0..<count {
                let gf = g0 + dg * Float(f + 1)
                for c in 0..<channels { scratch[f * channels + c] *= gf }
            }
        }
        for ch in 0..<min(channels, abl.count) {
            guard let raw = abl[ch].mData else { continue }
            let dst = raw.assumingMemoryBound(to: Float.self)
            for f in 0..<count {
                dst[f] = scratch[f * channels + ch]
            }
        }
        isSilence.pointee = ObjCBool(!active)
        return noErr
    }

    /// Monitor AVAudioSourceNode render callback, no DSP: the correction renderSource built for this very
    /// block, else zeros. A miss (active but no matching block) leaves the full voice for that block.
    private func renderCorr(isSilence: UnsafeMutablePointer<ObjCBool>,
                            timestamp: UnsafePointer<AudioTimeStamp>,
                            frameCount: AVAudioFrameCount,
                            audioBufferList: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
        let count = Int(frameCount)
        let channels = channelCount
        let active = corrProbing || em_active(monitor)  // the chirps go out this way too

        if active, let corr = corrScratch,
           corrTime == timestamp.pointee.mSampleTime, corrCount == count {
            for ch in 0..<min(channels, abl.count) {
                guard let raw = abl[ch].mData else { continue }
                let dst = raw.assumingMemoryBound(to: Float.self)
                for f in 0..<count {
                    dst[f] = corr[f * channels + ch]
                }
            }
        } else {
            if active { ai_increment(corrMisses) }
            for buffer in abl {
                if let raw = buffer.mData {
                    memset(raw, 0, Int(buffer.mDataByteSize))
                }
            }
        }
        isSilence.pointee = ObjCBool(!active)
        return noErr
    }

    /// AVAudioSourceNode render callback: pulls from the ring buffer, runs
    /// the DSP chain, and de-interleaves into the node's output buffer list.
    private func renderSource(sampleTime: Float64,
                              frameCount: AVAudioFrameCount,
                              audioBufferList: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
        let count = Int(frameCount)
        let channels = channelCount

        guard let ring = ringBuffer, let scratch = dspScratch,
              count > 0, count <= dspScratchCapacityFrames else {
            // Defensive silence: never let stale/garbage data reach the
            // speaker if a render call ever arrives larger than expected.
            for buffer in abl {
                if let raw = buffer.mData {
                    memset(raw, 0, Int(buffer.mDataByteSize))
                }
            }
            return noErr
        }

        ring.readInterleaved(into: scratch, frameCount: count)
        #if DEBUG
        if toneRate > 0 {
            ToneProfile.fill(scratch, frameCount: count, channels: channels, sampleTime: sampleTime, rate: toneRate)
        }
        #endif

        // Delay measurement: the raw mic is captured and the chirps go to their own buffer. The voice fades
        // out on the way in, which stops the loop and keeps the returns out of the echo, and on the way out
        // (old repeats). No measurement and probeGain 1: nothing here changes a sample.
        let probing = dp_running(probe) || dp_sounding(probe)  // or a cancelled chirp still fading out
        var probeTarget: Float = 1
        if probing, let chirp = probeScratch {
            chirp.initialize(repeating: 0, count: count * channels)
            #if DEBUG
            let mic = loopbackInput(scratch, frameCount: count, channels: channels)
            #else
            let mic = scratch
            #endif
            probeTarget = dp_process(probe, mic, chirp, Int32(count), Int32(channels))
            #if DEBUG
            loopbackStore(chirp, frameCount: count, channels: channels)
            #endif
        }
        let probeFrom = probeGain
        probeGain = probeFade(scratch, frameCount: count, channels: channels, from: probeFrom, to: probeTarget)

        hpf.process(scratch, frameCount: count, channels: channels)
        gate.process(scratch, frameCount: count, channels: channels)
        if boostEnabled {
            comp.process(scratch, frameCount: count, channels: channels, applyMakeup: true)
        }
        // Auto-tune after comp, before echo, so echo/reverb tails repeat the corrected note.
        pc_process(tuner, scratch, Int32(count), Int32(channels))
        // Speaker mode caps the input gain at 2x: the AEC cannot cancel
        // clipped output.
        let echoGain = min(boostEnabled ? gain : 1, speakerAecActive ? 2.0 : 4.0)
        // The monitor's copy of the echo loop needs the echo's input, so before echo.process.
        em_capture(monitor, scratch, Int32(count), echoGain)
        echo.process(scratch, frameCount: count, gain: echoGain)
        suppressor.process(scratch, frameCount: count, channels: channels)
        freqShifter.process(scratch, frameCount: count, channels: channels)

        // Master volume + RMS level (non-atomic, but adequate for UI polling).
        let total = count * channels
        let vol = masterVolume * (speakerAecActive ? 0.7 : 1.0)
        var sumSq: Float = 0
        for i in 0..<total {
            scratch[i] *= vol
            sumSq += scratch[i] * scratch[i]
        }
        currentRMSLevel = sqrt(sumSq / Float(total))

        // The repeats' suppressor and shifter run on every block, active or not: run only while active,
        // their stale state clicks at the next activation.
        let repeats = em_repeats(monitor)
        monSuppressor.process(repeats, frameCount: count, channels: channels)
        monShifter.process(repeats, frameCount: count, channels: channels)
        corrProbing = probing
        let monitorActive = em_active(monitor)
        if monitorActive || probing, let corr = corrScratch {
            if monitorActive {
                em_correction(monitor, scratch, corr, Int32(count), vol)
                _ = probeFade(corr, frameCount: count, channels: channels, from: probeFrom, to: probeTarget)
            } else {
                corr.initialize(repeating: 0, count: total)
            }
            if probing, let chirp = probeScratch {
                for i in 0..<total { corr[i] += chirp[i] }
            }
            corrTime = sampleTime
            corrCount = count
        } else {
            corrCount = 0
        }
        // Only now: the correction is built from the unfaded voice and takes the fade once.
        _ = probeFade(scratch, frameCount: count, channels: channels, from: probeFrom, to: probeTarget)

        for ch in 0..<min(channels, abl.count) {
            guard let raw = abl[ch].mData else { continue }
            let dst = raw.assumingMemoryBound(to: Float.self)
            for f in 0..<count {
                dst[f] = scratch[f * channels + ch]
            }
        }
        return noErr
    }

    /// Multiplies `buf` by a gain that goes from `from` towards `to`, probeStep per frame, and returns the
    /// gain reached. At 1 -> 1 nothing is touched.
    private func probeFade(_ buf: UnsafeMutablePointer<Float>, frameCount: Int, channels: Int,
                           from: Float, to: Float) -> Float {
        if from == 1 && to == 1 { return 1 }
        var g = from
        for f in 0..<frameCount {
            g = to > g ? min(to, g + probeStep) : max(to, g - probeStep)
            for c in 0..<channels { buf[f * channels + c] *= g }
        }
        return g
    }

    #if DEBUG
    /// Simulator tests only: the chirps of `loopFrames` ago (longer than one block) in place of the mic.
    private func loopbackInput(_ mic: UnsafeMutablePointer<Float>, frameCount: Int,
                               channels: Int) -> UnsafeMutablePointer<Float> {
        guard loopFrames > 0, let ring = loopRing, let out = loopMic else { return mic }
        let mask = AudioEngine.loopRingFrames - 1
        for f in 0..<frameCount {
            let v = ring[(loopPos + f - loopFrames) & mask]
            for c in 0..<channels { out[f * channels + c] = v }
        }
        return out
    }

    private func loopbackStore(_ chirp: UnsafeMutablePointer<Float>, frameCount: Int, channels: Int) {
        guard let ring = loopRing else { return }
        let mask = AudioEngine.loopRingFrames - 1
        for f in 0..<frameCount { ring[(loopPos + f) & mask] = chirp[f * channels] }
        loopPos += frameCount
    }
    #endif
}

#if DEBUG
/// Simulator tests only: the test tone (a 100 ms burst every 1.3 s of a voice-like 220 Hz, so the echoes of
/// one burst do not reach the next one's start) and the mean square of a signal folded on that period, in
/// 10 ms bins.
private final class ToneProfile {
    private static let period = 1.3, burst = 0.1, bin = 0.01
    private static let binCount = 130
    private let lock = NSLock()  // tap thread adds, main thread takes
    private var sums = [Double](repeating: 0, count: ToneProfile.binCount)
    private var counts = [Int](repeating: 0, count: ToneProfile.binCount)

    /// Render thread: overwrites `buf` (interleaved). Phase from the stream's sample time.
    static func fill(_ buf: UnsafeMutablePointer<Float>, frameCount: Int, channels: Int,
                     sampleTime: Float64, rate: Double) {
        let periodFrames = Int((period * rate).rounded())
        let burstFrames = Int((burst * rate).rounded())
        let step = Float(2.0 * Double.pi * 220.0 / rate)
        for f in 0..<frameCount {
            let n = (Int(sampleTime) + f) % periodFrames
            var v: Float = 0
            if n >= 0 && n < burstFrames {
                // Harmonics, so the feedback suppressor takes it for a voice, not a howl.
                let w = step * Float(n)
                v = sin(w) + 0.7 * sin(2 * w)
                v = 0.2 * (v + 0.5 * sin(3 * w) + 0.4 * sin(4 * w))
            }
            for c in 0..<channels { buf[f * channels + c] = v }
        }
    }

    /// Adds the first channel; `start` = sample time (or file frame) of the first frame.
    func add(_ buffer: AVAudioPCMBuffer, start: Int64) {
        guard let data = buffer.floatChannelData else { return }
        let rate = buffer.format.sampleRate
        let periodFrames = Int64((ToneProfile.period * rate).rounded())
        lock.lock()
        defer { lock.unlock() }
        for f in 0..<Int(buffer.frameLength) {
            let phase = (start + Int64(f)) % periodFrames
            guard phase >= 0 else { continue }
            let i = min(Int(Double(phase) / (ToneProfile.bin * rate)), ToneProfile.binCount - 1)
            let v = Double(data[0][f * buffer.stride])
            sums[i] += v * v
            counts[i] += 1
        }
    }

    /// Mean square per bin since the last call.
    func take() -> [Double] {
        lock.lock()
        defer { lock.unlock() }
        let out = (0..<ToneProfile.binCount).map { counts[$0] > 0 ? sums[$0] / Double(counts[$0]) : 0 }
        sums = [Double](repeating: 0, count: ToneProfile.binCount)
        counts = [Int](repeating: 0, count: ToneProfile.binCount)
        return out
    }

    static func bins(ofFileAt path: String) -> [Double] {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil else { return [] }
        let profile = ToneProfile()
        profile.add(buffer, start: 0)
        return profile.take()
    }
}
#endif

// MARK: - Reverb dry probe

/// Measures AVAudioUnitReverb's dry gain per wetDryMix on offline engines of its own (the live graph is not
/// touched). The Bluetooth monitor takes d * voice back out of the output, so d has to be measured and the
/// dry path has to be delay-free: Apple documents neither.
enum ReverbDryProbe {
    private static let chunk: AVAudioFrameCount = 512

    /// `table[i]` is d at wetDryMix 5 * i (21 points), relative to the same impulse reaching the same mixer
    /// without the reverb. nil = the offline engine failed or that reference is unusable. Not for the render
    /// thread.
    static func run(sampleRate: Double,
                    channels: AVAudioChannelCount) -> (table: [Float], report: [String: Any])? {
        let started = Date()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate,
                                         channels: channels) else { return nil }
        // The impulse's frame: the 0.25 s before it lets the mix settle.
        let at = Int(sampleRate / 4)

        // Wired like the live graph: bus 0 of a mixer of its own (preLimitMix). mix nil = no reverb.
        func impulseResponse(_ mix: Float?) -> [Float]? {
            return render(format: format, frames: at + Int(chunk)) { engine in
                let impulse = source(format, sample: { $0 == at ? 1 : 0 })
                let mixer = AVAudioMixerNode()
                engine.attach(impulse)
                engine.attach(mixer)
                if let mix = mix {
                    let reverb = AVAudioUnitReverb()
                    engine.attach(reverb)
                    reverb.loadFactoryPreset(.largeHall)
                    reverb.wetDryMix = mix
                    engine.connect(impulse, to: reverb, format: format)
                    engine.connect(reverb, to: mixer, fromBus: 0, toBus: 0, format: format)
                } else {
                    engine.connect(impulse, to: mixer, fromBus: 0, toBus: 0, format: format)
                }
                engine.connect(mixer, to: engine.mainMixerNode, format: format)
            }
        }

        guard let reference = impulseResponse(nil) else { return nil }
        let refGain = reference[at]
        guard refGain != 0, refGain.isFinite else {
            NSLog("echomic: reverb probe reference gain is \(refGain)")
            return nil
        }

        var table: [Float] = []
        var dryAtZero = true
        // First non-zero sample at mix 5..50, in frames after the impulse (for the log).
        var dryOffsets: [Int] = []
        for i in 0...20 {
            guard let h = impulseResponse(Float(i * 5)) else { return nil }
            table.append(h[at] / refGain)
            if i >= 1 && i <= 10 {
                let first = h.firstIndex(where: { abs($0) > 1e-6 }) ?? h.count
                dryOffsets.append(first - at)
                if first != at || h[at] <= 0 { dryAtZero = false }
            }
        }
        var interpErr: Float = 0
        for mix: Float in [12.5, 37.5, 62.5, 87.5] {
            guard let h = impulseResponse(mix) else { return nil }
            let i = Int(mix / 5)
            interpErr = max(interpErr, abs(h[at] / refGain - (table[i] + table[i + 1]) / 2))
        }
        let report: [String: Any] = [
            "dryAtZero": dryAtZero,
            "dryOffsets": dryOffsets,
            "wetAtZero": Double(abs(table[20])),
            "interpErr": Double(interpErr),
            "refGain": Double(refGain),
            "table": table.map { Double($0) },
            "elapsedMs": Date().timeIntervalSince(started) * 1000,
        ]
        return (table, report)
    }

    #if DEBUG
    /// Simulator test only: the other things the correction design takes for granted about the graph.
    static func debugChecks(sampleRate: Double, channels: AVAudioChannelCount) -> [String: Any]? {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate,
                                         channels: channels) else { return nil }
        let frames = Int(sampleRate)

        func throughEq() -> [Float]? {
            return render(format: format, frames: frames) { engine in
                let input = source(format, sample: noise)
                let eq = makeEq()
                engine.attach(input)
                engine.attach(eq)
                engine.connect(input, to: eq, format: format)
                engine.connect(eq, to: engine.mainMixerNode, format: format)
            }
        }

        // The live shape: voice -> eq -> reverb -> mixer bus 0, the MR (silent here) on bus 1.
        func voiceMix(_ engine: AVAudioEngine, voice: AVAudioSourceNode) -> AVAudioMixerNode {
            let eq = makeEq()
            let reverb = AVAudioUnitReverb()
            let mix = AVAudioMixerNode()
            let mr = source(format, silent: true, sample: { _ in 0 })
            engine.attach(voice)
            engine.attach(eq)
            engine.attach(reverb)
            engine.attach(mix)
            engine.attach(mr)
            reverb.loadFactoryPreset(.largeHall)
            reverb.wetDryMix = 30
            engine.connect(voice, to: eq, format: format)
            engine.connect(eq, to: reverb, format: format)
            engine.connect(reverb, to: mix, fromBus: 0, toBus: 0, format: format)
            engine.connect(mr, to: mix, fromBus: 0, toBus: 1, format: format)
            engine.connect(mix, to: engine.mainMixerNode, format: format)
            return mix
        }

        func withThirdBus(_ third: Bool) -> [Float]? {
            return render(format: format, frames: frames) { engine in
                let mix = voiceMix(engine, voice: source(format, sample: noise))
                if third {
                    let silent = source(format, silent: true, sample: { _ in 0 })
                    engine.attach(silent)
                    engine.connect(silent, to: mix, fromBus: 0, toBus: 2, format: format)
                }
            }
        }

        // Per render cycle, [bus, sampleTime, frames] of every pull, in pull order.
        var pulls: [[Int]] = []
        var cycles: [[[Int]]] = []
        let pulled = render(format: format, frames: 20 * Int(chunk), build: { engine in
            let voice = source(format, onPull: { pulls.append([0, Int($0), Int($1)]) }, sample: noise)
            let corr = source(format, onPull: { pulls.append([2, Int($0), Int($1)]) }, sample: noise)
            let mix = voiceMix(engine, voice: voice)
            let eq = makeEq()
            engine.attach(corr)
            engine.attach(eq)
            engine.connect(corr, to: eq, format: format)
            engine.connect(eq, to: mix, fromBus: 0, toBus: 2, format: format)
        }, onCycle: {
            cycles.append(pulls)
            pulls = []
        })

        guard pulled != nil, let a = throughEq(), let b = throughEq(),
              let without = withThirdBus(false), let again = withThirdBus(false),
              let added = withThirdBus(true) else { return nil }
        var residual = 0.0
        var input = 0.0
        for i in 0..<a.count {
            let d = Double(a[i] - b[i])
            let x = Double(noise(i))
            residual += d * d
            input += x * x
        }
        let eqCancel = 10 * log10(max(residual, 1e-30) / input)
        let bits = without.map { $0.bitPattern }
        let thirdBus = added.map { $0.bitPattern } == bits
        // Control for the above: false = the reverb itself differs from run to run.
        let thirdBusRepeatable = again.map { $0.bitPattern } == bits
        return [
            "eqCancel": eqCancel,
            "thirdBus": thirdBus,
            "thirdBusRepeatable": thirdBusRepeatable,
            "pullOrder": cycles,
        ]
    }

    /// White noise in -0.5..0.5, the same for the same frame.
    private static func noise(_ n: Int) -> Float {
        var x = UInt32(truncatingIfNeeded: n) &* 2654435761
        x ^= x >> 15
        x = x &* 2246822519
        x ^= x >> 13
        return Float(x) / Float(UInt32.max) - 0.5
    }

    /// The engine's EQ with every band away from 0 dB.
    private static func makeEq() -> AVAudioUnitEQ {
        let gains: [Float] = [6, -4, 3, -5, 4]
        let eq = AVAudioUnitEQ(numberOfBands: 5)
        for (i, (freq, type, bw)) in AudioEngine.eqConfig.enumerated() {
            eq.bands[i].frequency  = freq
            eq.bands[i].filterType = type
            eq.bands[i].bandwidth  = bw
            eq.bands[i].gain       = gains[i]
            eq.bands[i].bypass     = false
        }
        return eq
    }
    #endif

    /// A source that writes `sample(frame)` to every channel, counting frames from its first pull.
    private static func source(_ format: AVAudioFormat, silent: Bool = false,
                               onPull: ((Float64, AVAudioFrameCount) -> Void)? = nil,
                               sample: @escaping (Int) -> Float) -> AVAudioSourceNode {
        var next = 0
        return AVAudioSourceNode(format: format) { isSilence, timestamp, frameCount, audioBufferList in
            onPull?(timestamp.pointee.mSampleTime, frameCount)
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            for f in 0..<Int(frameCount) {
                let v = sample(next + f)
                for buffer in abl {
                    buffer.mData?.assumingMemoryBound(to: Float.self)[f] = v
                }
            }
            next += Int(frameCount)
            isSilence.pointee = ObjCBool(silent)
            return noErr
        }
    }

    /// Channel 0 of at least `frames` frames of the graph `build` makes, rendered offline.
    private static func render(format: AVAudioFormat, frames: Int,
                               build: (AVAudioEngine) -> Void,
                               onCycle: () -> Void = {}) -> [Float]? {
        let engine = AVAudioEngine()
        do {
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: chunk)
            // Explicit: left implicit, a 44.1 kHz mono render came out at 1/sqrt(2), which fits the main
            // mixer keeping its default stereo output (pan law on a mono input).
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: format)
            build(engine)
            try engine.start()
            defer { engine.stop() }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat,
                                                frameCapacity: chunk) else { return nil }
            var out: [Float] = []
            while out.count < frames {
                let status = try engine.renderOffline(chunk, to: buffer)
                guard status == .success, buffer.frameLength > 0,
                      let data = buffer.floatChannelData else { return nil }
                out.append(contentsOf: UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
                onCycle()
            }
            return out
        } catch {
            NSLog("echomic: reverb probe render failed: \(error)")
            return nil
        }
    }
}
