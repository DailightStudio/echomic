import Accelerate
import AVFoundation
import CommonCrypto
import Flutter
import Foundation
import MediaPlayer
import UIKit
import UniformTypeIdentifiers

/// Bridges the Dart MethodChannel to the native AVAudioEngine-based engine.
final class AudioEnginePlugin: NSObject {

    private static let channelName = "com.dailightstudio.echomic/audio"
    private static let eventChannelName = "com.dailightstudio.echomic/events"

    private let engine = AudioEngine()

    private var eventSink: FlutterEventSink?
    private var pollingTimer: Timer?
    // Last running/stopped state reported to Dart over the event channel
    // (set directly on start/stop, and resynced by the poll below on any
    // transition the engine makes on its own) -- never trust a single
    // source for this so Dart's UI can't drift from the real engine state.
    private var expectedRunning = false
    // Last recording state reported to Dart; a flip emits a 'record' event.
    private var lastRecording = false
    private var lastSpeakerAecActive = false
    private var lastBtMonitorSupported = false
    private var lastBtMonitorState = "off"
    // MR transport (decode queue, Dart-facing methods) and the MR state the poll last saw (state 4 =
    // loaded but unusable at the stream rate -> one {type: mr, error: unsupportedRate} event per entry).
    private var lastMrState = 0
    private lazy var mrController = MrController(engine: engine) { [weak self] event in
        self?.eventSink?(event)
    }

    static func register(with messenger: FlutterBinaryMessenger) {
        let channel = FlutterMethodChannel(name: channelName,
                                           binaryMessenger: messenger)
        let eventChannel = FlutterEventChannel(name: eventChannelName,
                                               binaryMessenger: messenger)
        let instance = AudioEnginePlugin()
        isRecordingProvider = { [weak instance] in instance?.engine.isRecording ?? false }
        channel.setMethodCallHandler { call, result in
            instance.handle(call, result: result)
        }
        eventChannel.setStreamHandler(instance)
    }

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "start":
            let ok = engine.start()
            expectedRunning = ok
            result(ok)
        case "stop":
            engine.stop()
            // A start before the next poll still pushes its state.
            lastBtMonitorState = "off"
            expectedRunning = false
            result(nil)
        case "routeInfo":
            result(engine.routeInfo())
        #if DEBUG
        case "debugReverbProbe":
            // simulator tests only
            let rate = doubleArg(call, "sampleRate") ?? 48000
            let channels = AVAudioChannelCount((call.arguments as? [String: Any])?["channels"] as? Int ?? 1)
            guard let probe = ReverbDryProbe.run(sampleRate: rate, channels: channels),
                  let checks = ReverbDryProbe.debugChecks(sampleRate: rate, channels: channels) else {
                result(nil)
                return
            }
            result(probe.report.merging(checks) { $1 })
        case "debugBtMonitor":
            // simulator tests only: they have no Bluetooth route
            result(engine.debugBtMonitor(force: (call.arguments as? [String: Any])?["force"] as? Bool,
                                         loopbackMs: doubleArg(call, "loopbackMs")))
        case "debugTestTone":
            // simulator tests only
            let args = call.arguments as? [String: Any]
            result(engine.debugTestTone(on: args?["on"] as? Bool, file: args?["file"] as? String))
        #endif
        case "setGain":
            if let gain = doubleArg(call, "gain") {
                engine.setGain(Float(gain))
            }
            result(nil)
        case "setEchoDelay":
            if let delayMs = doubleArg(call, "delayMs") {
                engine.setEchoDelay(Float(delayMs))
            }
            result(nil)
        case "setEchoFeedback":
            if let feedback = doubleArg(call, "feedback") {
                engine.setEchoFeedback(Float(feedback))
            }
            result(nil)
        case "setEchoTone":
            if let tone = doubleArg(call, "tone") {
                engine.setEchoTone(Float(tone))
            }
            result(nil)
        case "setReverbMix":
            if let mix = doubleArg(call, "mix") {
                engine.setReverbMix(Float(mix))
            }
            result(nil)
        case "setMasterVolume":
            if let volume = doubleArg(call, "volume") {
                engine.setMasterVolume(Float(volume))
            }
            result(nil)
        case "setGateThreshold":
            if let db = doubleArg(call, "db") {
                engine.setGateThreshold(Float(db))
            }
            result(nil)
        case "setEQBand":
            if let band = (call.arguments as? [String: Any])?["band"] as? Int,
               let gainDb = doubleArg(call, "gainDb") {
                engine.setEQBand(band, gainDb: Float(gainDb))
            }
            result(nil)
        case "setBoost":
            if let enabled = (call.arguments as? [String: Any])?["enabled"] as? Bool {
                engine.setBoost(enabled)
            }
            result(nil)
        case "setFrequencyShift":
            if let enabled = (call.arguments as? [String: Any])?["enabled"] as? Bool {
                engine.setFrequencyShiftEnabled(enabled)
            }
            result(nil)
        case "setSpeakerAec":
            if let enabled = (call.arguments as? [String: Any])?["enabled"] as? Bool {
                engine.setSpeakerAec(enabled)
            }
            result(nil)
        case "setAutotuneHold":
            let on = (call.arguments as? [String: Any])?["on"] as? Bool ?? false
            engine.setAutotuneHold(on)
            result(nil)
        case "setBtMonitor":
            let on = (call.arguments as? [String: Any])?["on"] as? Bool ?? false
            engine.setBtMonitor(on)
            result(nil)
        case "measureBtDelay":
            // Answers when the measurement ends (about 4.5 s), also when it is refused or cancelled.
            engine.measureBtDelay { [weak self] r in
                if r["ok"] as? Bool == true { self?.pushRoute() }  // latencyMs and btDelayMeasured changed
                result(r)
            }
        case "setPitchMonitor":
            let on = (call.arguments as? [String: Any])?["on"] as? Bool ?? false
            engine.setPitchMonitor(on)
            result(nil)
        case "recordingsDir":
            if let dir = recordingsDir() {
                result(dir.path)
            } else {
                result(FlutterError(code: "no_dir", message: "Cannot create Recordings folder", details: nil))
            }
        case "startRecording":
            guard let dir = recordingsDir() else {
                result(FlutterError(code: "no_dir", message: "Cannot create Recordings folder", details: nil))
                return
            }
            let free = (try? dir.resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage ?? 0
            if free < AudioEnginePlugin.minFreeBytes {
                result(FlutterError(code: "disk_full", message: "Less than 200 MB free", details: nil))
                return
            }
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = "yyyyMMdd_HHmmss"
            // 1 s resolution + AVAudioFile(forWriting:) truncation: never reuse a name.
            let stem = fmt.string(from: Date())
            var path = dir.appendingPathComponent(stem + ".m4a").path
            var n = 2
            while FileManager.default.fileExists(atPath: path) {
                path = dir.appendingPathComponent("\(stem)_\(n).m4a").path
                n += 1
            }
            result(engine.startRecording(path: path,
                                         maxSeconds: AudioEnginePlugin.maxRecordSeconds))
        case "stopRecording":
            engine.stopRecording(reason: "user")
            result(nil)
        default:
            if !mrController.handle(call, result: result) { result(FlutterMethodNotImplemented) }
        }
    }

    /// A recording is not started with less than this free.
    static let minFreeBytes: Int64 = 200 * 1024 * 1024
    /// A running recording stops and is saved when the free space drops below this (AudioEngine's tap checks).
    static let stopFreeBytes: Int64 = 20 * 1024 * 1024
    private static let maxRecordSeconds = 600

    /// Whether the live engine records (main thread); read by FileEchoPlugin, which refuses to render then.
    static var isRecordingProvider: () -> Bool = { false }

    private func recordingsDir() -> URL? { AudioEnginePlugin.recordingsDirectory() }

    /// Documents/Recordings (app-private; not exposed to the Files app).
    static func recordingsDirectory() -> URL? { createRecordingsDirectory().url }

    /// Like [recordingsDirectory], with the error of a failed creation (nil error and url: no Documents).
    static func createRecordingsDirectory() -> (url: URL?, error: Error?) {
        guard let docs = FileManager.default.urls(for: .documentDirectory,
                                                  in: .userDomainMask).first else { return (nil, nil) }
        let dir = docs.appendingPathComponent("Recordings", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return (nil, error)
        }
        return (dir, nil)
    }

    /// The error says the disk is full (out-of-space, ENOSPC or EDQUOT), itself or in its underlying
    /// error chain (Cocoa wraps the POSIX error), nothing else.
    static func isNoSpaceError(_ error: Error) -> Bool {
        isNoSpaceError(error as NSError, depth: 0)
    }

    private static func isNoSpaceError(_ ns: NSError, depth: Int) -> Bool {
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError { return true }
        if ns.domain == NSPOSIXErrorDomain && (ns.code == Int(ENOSPC) || ns.code == Int(EDQUOT)) { return true }
        guard depth < 8, let under = ns.userInfo[NSUnderlyingErrorKey] as? NSError else { return false }
        return isNoSpaceError(under, depth: depth + 1)
    }

    private func doubleArg(_ call: FlutterMethodCall, _ key: String) -> Double? {
        guard let args = call.arguments as? [String: Any] else { return nil }
        return args[key] as? Double
    }

    // MARK: - Level / state polling

    private var routeObserver: NSObjectProtocol?

    private func startRouteEvents() {
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.pushRoute()
        }
    }

    private func pushRoute() {
        guard let sink = eventSink else { return }
        var event: [String: Any] = ["type": "route"]
        for (k, v) in engine.routeInfo() { event[k] = v }
        if let state = event["btMonitorState"] as? String { lastBtMonitorState = state }
        sink(event)
    }

    private func stopRouteEvents() {
        if let o = routeObserver { NotificationCenter.default.removeObserver(o) }
        routeObserver = nil
    }

    private func startPolling() {
        pollingTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self = self, let sink = self.eventSink else { return }
            let running = self.engine.isRunning
            // 상태 변화 감지: Dart 가 마지막으로 알고 있던 상태와 실제 엔진
            // 상태가 다르면 알려서 동기화한다 (엔진이 스스로 멈춘 경우는
            // false, 드물게 늦게 true 로 바뀐 경우까지 모두 포함).
            if running != self.expectedRunning {
                var event: [String: Any] = ["type": "state", "running": running]
                if !running, let reason = self.engine.lastStopReason { event["reason"] = reason }
                sink(event)
                self.expectedRunning = running
            }
            // One 'route' event when any of these changed: speaker mode flipped (live reconfigure
            // finished; the UI re-applies the speaker feedback cap), the reverb probe finished after the
            // first route event (the switch appears), or the Bluetooth monitor's state moved.
            let aec = running && self.engine.speakerAecActive
            let btSupported = self.engine.btMonitorSupported
            let btState = self.engine.pollBtMonitor()
            if aec != self.lastSpeakerAecActive || btSupported != self.lastBtMonitorSupported
                || btState != self.lastBtMonitorState {
                self.lastSpeakerAecActive = aec
                self.lastBtMonitorSupported = btSupported
                self.pushRoute()
            }
            // 레벨 이벤트 (Float -> Double: StandardMessageCodec 는 Double 만 직렬화)
            let mrState = Int(mr_state(self.engine.mr))
            if running {
                var level: [String: Any] = ["type": "level", "rms": Double(self.engine.currentRMSLevel),
                                            "hz": Double(self.engine.pitchHz)]
                if mrState != 0 {
                    level["mrPos"] = Int(mr_position_ms(self.engine.mr))
                    level["mrState"] = mrState
                }
                sink(level)
            }
            if mrState == 4 && self.lastMrState != 4 {
                sink(["type": "mr", "error": "unsupportedRate"])
            }
            self.mrController.onPoll(mrState, ends: Int(mr_end_count(self.engine.mr)))  // every tick: MrPlayState needs each reading
            self.lastMrState = mrState
            // 녹음 상태 변화: engine stops it on its own (cap, engine stop)
            let recording = self.engine.isRecording
            if recording != self.lastRecording {
                self.lastRecording = recording
                var event: [String: Any] = ["type": "record", "recording": recording]
                if let path = self.engine.lastRecordingPath { event["path"] = path }
                if !recording {
                    event["durationMs"] = self.engine.recordingDurationMs
                    event["reason"] = self.engine.lastRecordStopReason ?? "engine"
                }
                sink(event)
            }
        }
    }

    private func stopPolling() {
        pollingTimer?.invalidate()
        pollingTimer = nil
    }
}

// MARK: - FlutterStreamHandler

extension AudioEnginePlugin: FlutterStreamHandler {
    func onListen(withArguments arguments: Any?,
                  eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        self.eventSink = events
        lastMrState = 0
        startPolling()
        startRouteEvents()
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        stopPolling()
        stopRouteEvents()
        self.eventSink = nil
        return nil
    }
}

// MARK: - MR transport

/// Main-thread bookkeeping of [MrController] (port of MrPlayState.kt): when play() must rewind an ended
/// song. The native state stays ENDED until the audio thread applies a queued seek, so "ENDED" alone
/// cannot tell a finished song from one a queued seek is about to restart. Both flags describe such a
/// seek: set only while native reads ENDED, dropped only by a reading that is not ENDED. A reading can
/// still be missed, so play() trusts a user seek only when no play() has been waiting since, and once.
final class MrPlayState {
    static let stateNone = 0, statePlaying = 2, stateEnded = 3, stateError = 4

    private var seekAtEnd = false    // the user seeked: the next play() resumes there, no rewind
    private var playPending = false  // play() waits for a seek to leave ENDED: not a (new) end yet
    private var pendingEnds = 0      // native end count when that play() was pressed

    func onSeek(_ nativeState: Int, ends: Int) {
        observe(nativeState, ends)
        if nativeState == Self.stateEnded { seekAtEnd = true }
    }

    func onUnload() { clear() }

    /// A load answered with `error` (nil = loaded). A load refused for `recording` touched nothing.
    func onLoadResult(_ error: String?) {
        if error == "recording" { return }
        clear()
    }

    /// True when play() must queue a seek to 0 first. Call only when play() goes ahead.
    func onPlay(_ nativeState: Int, ends: Int) -> Bool {
        observe(nativeState, ends)
        if nativeState != Self.stateEnded { return false }
        let rewind = !seekAtEnd || playPending
        seekAtEnd = false
        playPending = true
        pendingEnds = ends
        return rewind
    }

    func onPoll(_ nativeState: Int, ends: Int) { observe(nativeState, ends) }

    // `ends` is native's end count. A restart that played and ended again between two ticks leaves the
    // state ENDED all along, but the count moved past the one play() saw: that is a real end.
    private func observe(_ nativeState: Int, _ ends: Int) {
        if nativeState != Self.stateEnded || (playPending && ends != pendingEnds) { clear() }
    }

    private func clear() {
        seekAtEnd = false
        playPending = false
    }
}

/// MR decode queue (`mr-decode`, plan_grow_109 M6; port of MrTransport.kt): the only producer of the
/// native ring. Everything that touches the file or the ring runs on this one serial queue, in order.
/// `load` is a command too: close the old file (so no push can follow), `mr_load` (resets the ring),
/// open the new one, decode. Decoding never waits on the ring: with less than `chunkFrames` free the
/// pump reschedules itself (20 ms while playing, 1 s otherwise; any command or play wakes it at once).
/// `done` callbacks run on the queue; the caller hops to the main thread.
///
/// Length: `load` answers with AVAudioFile.length, the container's, which is an estimate for some files (an
/// MP3's Xing header can say twice, or less than, what the file holds). The length is the frames decoded:
/// `setLength` (the peaks pass counted them) or the end of a decode that ran from position 0 (`onDuration`),
/// whichever comes first. Nothing stops at the container's length. A length that was counted before and stored
/// with the song (`load(decodedMs:)`) is the length from the load on: the container's is then not used at all.
final class MrTransport {
    struct LoadResult {
        var error: String?
        var durationMs: Int64 = 0
        var sampleRate = 0
        var channels = 0
    }

    static let chunkFrames = 4096
    /// mr_player.h kRingFrames: what mr_free_frames reports right after a load/begin_seek. Keep in sync.
    private static let ringFrames = 1 << 17
    /// One block (kHistGuard = 4096 stream frames, up to 2x as many file frames) + kTailKeep (40) +
    /// kMaxTaps (72) of resampler look-around. Mirrors mr_player.h and MrTransport.kt; keep in sync.
    private static let seekReserve = 2 * 4096 + 40 + 72
    private static let maxPushStalls = 100  // ~2 s of the ring refusing a push it reported room for

    private let mr: OpaquePointer
    private let isRunning: () -> Bool
    private let onDuration: (Int64) -> Void
    private let onError: (String) -> Void
    private let queue = DispatchQueue(label: "mr-decode", qos: .userInitiated)

    // Duration of the loaded file, 0 when none (any thread): the container's until the decoded one is known.
    private let durLock = NSLock()
    private var _durationMs: Int64 = 0
    var durationMs: Int64 {
        durLock.lock(); defer { durLock.unlock() }
        return _durationMs
    }
    private func setDuration(_ v: Int64) {
        durLock.lock(); _durationMs = v; durLock.unlock()
    }

    // Queue-confined.
    private var file: AVAudioFile?
    private var fileURL: URL?
    // Frames decoded since position 0 with no seek between (-1 after one): at the end of the file, its length.
    private var counted: Int64 = 0
    private var endKnown = false  // the duration is the decoded one already: the end reports nothing
    // Frames still to read and drop before the decoder is at the seek target `skipTo` (see doSeek).
    private var skipLeft: Int64 = 0
    private var skipTo: Int64 = 0
    private var endsAtSeek = 0  // mr_end_count when the position was last set (load, seek)
    private var readBuf: AVAudioPCMBuffer?
    private var mono = [Float](repeating: 0, count: MrTransport.chunkFrames)
    private var fileRate = 0
    private var eof = false
    private var backoff = false
    private var pumpGen = 0
    private var pendOff = 0       // frames of `mono` not yet accepted by the ring
    private var pendFrames = 0
    private var pushStalls = 0
    // After load/begin_seek the whole ring is handed back at once, but an audio block that began before
    // may still be reading the old data while new writes (which start at the old head) alias it. Until
    // the audio thread stores a tail (freeFrames() then differs from ring minus pushes), only
    // `guardLimit` frames may be pushed: the ring minus the old content (at least `seekReserve`).
    private var guardOn = false
    private var guardLimit = 0
    private var guardPushed = 0

    #if DEBUG
    // For the simulator tests: the peak of the first chunk the ring was given after the last load or seek (-1
    // until there is one). It tells where a seek landed by the audio, not by the position the player reports.
    private var _firstPeak: Float = -1  // under durLock
    var firstPeak: Float {
        durLock.lock(); defer { durLock.unlock() }
        return _firstPeak
    }
    private func setFirstPeak(_ v: Float) {
        durLock.lock(); _firstPeak = v; durLock.unlock()
    }
    #endif

    /// `onDuration(ms)` (on the queue): the decoded length of the loaded file, found at its end.
    init(mr: OpaquePointer, isRunning: @escaping () -> Bool, onDuration: @escaping (Int64) -> Void,
         onError: @escaping (String) -> Void) {
        self.mr = mr
        self.isRunning = isRunning
        self.onDuration = onDuration
        self.onError = onError
    }

    // ---- any thread ---------------------------------------------------------------------------
    /// Runs `body` unless a recording runs/starts (AudioEngine.whenNotRecording); false = refused.
    typealias Gate = (() -> Void) -> Bool

    /// The decision (recording or not) and the mr_load / mr_unload it allows happen inside `gate`, so a
    /// recording that starts meanwhile sees the new song or none, never one that changes under it.
    /// Refused -> error `recording`. `decodedMs` > 0: the length of the file as a whole decode counted it
    /// (stored with the song); it is the length from here on and the answer's.
    func load(path: String, decodedMs: Int64 = 0, gate: @escaping Gate, done: @escaping (LoadResult) -> Void) {
        queue.async { [self] in
            doLoad(path: path, decodedMs: decodedMs, gate: gate, done: done)
            reschedule(after: 0)
        }
    }

    /// `done(false)`: refused, a recording runs (the song stays).
    func unload(gate: @escaping Gate, done: @escaping (Bool) -> Void) {
        queue.async { [self] in
            let ok = gate {
                closeSource()
                setDuration(0)  // state reads none: no stale duration (Android resets it too)
                mr_unload(mr)
            }
            done(ok)
        }
    }

    func seek(ms: Int64) {
        queue.async { [self] in
            doSeek(ms)
            reschedule(after: 0)
        }
    }

    /// The decoded length of `path`, counted by the peaks pass. Ignored unless it is the loaded file.
    func setLength(path: String, ms: Int64) {
        queue.async { [self] in
            guard file != nil, fileURL?.path == path, ms > 0, !(endKnown && durationMs == ms) else { return }
            endKnown = true
            setDuration(ms)
            // A position past the new end (a seek made while the container's longer length was the limit) is
            // brought back to it, here and nowhere else. A player that ended since the position was set stays
            // ended. (Its state does not tell: it still reads "ended" after a seek, until an audio block has run.)
            let pos = mr_position_ms(mr)
            if pos > ms && Int(mr_end_count(mr)) == endsAtSeek {
                doSeek(pos)  // clamps to the new length
                reschedule(after: 0)
            }
        }
    }

    /// Wakes an idle pump (the ring was full and nothing was playing): call after play.
    func wake() {
        queue.async { [self] in reschedule(after: 0) }
    }

    // ---- mr-decode queue ----------------------------------------------------------------------
    /// Queue-confined. A newer schedule supersedes an older one (its closure sees a stale generation).
    private func reschedule(after ms: Int) {
        guard file != nil, !eof else { return }
        pumpGen += 1
        let gen = pumpGen
        queue.asyncAfter(deadline: .now() + .milliseconds(ms)) { [self] in
            guard gen == pumpGen else { return }
            tick()
        }
    }

    private func tick() {
        guard file != nil, !eof else { return }
        if skipLeft > 0 {
            // One chunk per turn of the queue: a seek, load or unload that came meanwhile runs before the next.
            skipChunk()
            reschedule(after: 0)
        } else if !backoff && room() >= Self.chunkFrames {
            pump()
            reschedule(after: 0)
        } else {
            // No room: consumption is imminent only while playing; otherwise sleep long.
            backoff = false
            reschedule(after: mr_state(mr) == MrPlayState.statePlaying ? 20 : 1000)
        }
    }

    private func armGuard(freeBefore: Int) {
        let limit = Self.ringFrames - max(Self.ringFrames - freeBefore, Self.seekReserve)
        // A guard still armed (no block finished since: the free count is exactly what our pushes left)
        // keeps protecting the original content: freeBefore no longer counts it, so the new limit alone
        // would be looser. Only a stored tail lets go.
        let stillArmed = guardOn && freeBefore == Self.ringFrames - guardPushed
        guardLimit = stillArmed ? min(guardLimit, limit) : limit
        guardPushed = 0
        // Not running: no audio block can be in flight.
        guardOn = isRunning()
    }

    /// Frames the producer may push now.
    private func room() -> Int {
        let free = Int(mr_free_frames(mr))
        if !guardOn { return free }
        if free != Self.ringFrames - guardPushed {  // a block finished after the handover
            guardOn = false
            return free
        }
        return max(0, guardLimit - guardPushed)
    }

    private func doLoad(path: String, decodedMs: Int64, gate: Gate, done: (LoadResult) -> Void) {
        // The slow part (opening the file) runs outside the gate; the old song keeps playing meanwhile.
        let opened: (file: AVAudioFile, buf: AVAudioPCMBuffer, url: URL)?
        let url = URL(fileURLWithPath: path)
        if let f = try? AVAudioFile(forReading: url),
           f.processingFormat.sampleRate >= 1, f.processingFormat.channelCount > 0, f.length > 0,
           let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat,
                                      frameCapacity: AVAudioFrameCount(Self.chunkFrames)) {
            opened = (f, buf, url)
        } else {
            opened = nil
        }
        // Checked here, in the same gate as everything that touches the player: a recording that started
        // while the file opened is not changed under. Refused: nothing touched, the current song plays on.
        var result = LoadResult()
        if !gate({ result = commitLoad(opened, decodedMs) }) {
            done(LoadResult(error: "recording"))
            return
        }
        done(result)
    }

    // Inside the gate.
    private func commitLoad(_ opened: (file: AVAudioFile, buf: AVAudioPCMBuffer, url: URL)?,
                            _ decodedMs: Int64) -> LoadResult {
        closeSource()  // no push can follow from here on
        setDuration(0)
        guard let (f, buf, url) = opened else {
            mr_unload(mr)  // the old song is gone; do not leave it loaded without a producer
            return LoadResult(error: "unreadable")
        }
        let rate = Int(f.processingFormat.sampleRate.rounded())
        let freeBefore = Int(mr_free_frames(mr))
        // A length a whole decode counted is the length; without one, what the container says is all there is.
        let known = decodedMs > 0
        #if DEBUG
        setFirstPeak(-1)
        #endif
        let rc = mr_load(mr, Int32(rate), known ? decodedMs * Int64(rate) / 1000 : f.length)
        if rc != 0 {
            mr_unload(mr)
            return LoadResult(error: rc == 1 ? "unsupportedRate" : "unreadable")
        }
        armGuard(freeBefore: freeBefore)
        endsAtSeek = Int(mr_end_count(mr))
        file = f
        fileURL = url
        counted = 0
        endKnown = known
        skipLeft = 0
        readBuf = buf
        fileRate = rate
        eof = false
        backoff = false
        pendOff = 0
        pendFrames = 0
        pushStalls = 0
        // Without a decoded length, provisional: what the container says (see the class doc).
        let dur = known ? decodedMs : f.length * 1000 / Int64(rate)
        setDuration(dur)
        return LoadResult(error: nil, durationMs: dur, sampleRate: rate,
                          channels: Int(f.processingFormat.channelCount))
    }

    private func doSeek(_ ms: Int64) {
        guard let f = file else { return }
        let target = min(max(ms, 0), durationMs) * Int64(fileRate) / 1000
        // The player first: it has the new position at once, whatever the decoder still has to do to get there.
        counted = target == 0 ? 0 : -1
        beginSeek(target)
        pendOff = 0
        pendFrames = 0
        pushStalls = 0
        eof = false
        // The audio can go on past AVAudioFile.length (a container that says less than the file holds): a
        // position there is reached by reading up to it, it cannot be set. `tick` reads that way a chunk at a
        // time (skipChunk), so that a later seek, load or unload does not wait behind it.
        let at = min(target, f.length)
        f.framePosition = at
        skipLeft = target - at
        skipTo = target
    }

    private func beginSeek(_ frame: Int64) {
        let freeBefore = Int(mr_free_frames(mr))
        #if DEBUG
        setFirstPeak(-1)
        #endif
        mr_begin_seek(mr, frame)
        endsAtSeek = Int(mr_end_count(mr))  // the ends counted up to here are not ends of what follows
        armGuard(freeBefore: freeBefore)
    }

    /// One chunk of the way to a seek target past AVAudioFile.length: read and dropped.
    private func skipChunk() {
        guard let f = file, let buf = readBuf, let url = fileURL else { return }
        let want = Int(min(Int64(Self.chunkFrames), skipLeft))
        if case .frames(let n) = AudioChunk.next(of: f, at: url, into: buf, frames: want), n > 0 {
            skipLeft -= min(Int64(n), skipLeft)
            return
        }
        // The audio ended (or a read failed) short of the target: the position is where the decoder got to, not
        // where the seek asked to be. The next decode says which of the two it was.
        let reached = skipTo - skipLeft
        skipLeft = 0
        beginSeek(reached)
    }

    /// Decodes up to one chunk into `mono` (channels averaged); 0 = end of file.
    private func decodeChunk() throws -> Int {
        guard let f = file, let buf = readBuf, let url = fileURL else { return 0 }
        // The audio ends where the decoder says, not at AVAudioFile.length: an MP3 whose length is overstated
        // THROWS on the read at its end (asked again, it is `end`; see AudioChunk), an understated one reads on.
        switch AudioChunk.next(of: f, at: url, into: buf, frames: Self.chunkFrames) {
        case .end: return 0
        case .failed: throw NSError(domain: "mr", code: 2)
        case .frames: break
        }
        let n = min(Int(buf.frameLength), Self.chunkFrames)
        if n <= 0 { return 0 }
        guard let data = buf.floatChannelData else { throw NSError(domain: "mr", code: 1) }
        let ch = Int(buf.format.channelCount)
        let inv = 1.0 / Float(ch)
        for i in 0..<n {
            var sum: Float = 0
            for c in 0..<ch { sum += data[c][i] }
            mono[i] = ch == 1 ? sum : sum * inv
        }
        return n
    }

    // One chunk: decode (unless a previous partial push is pending) and push.
    private func pump() {
        do {
            if pendFrames == 0 {
                let got = try decodeChunk()
                if got <= 0 {
                    // Decoded from the start to the end: that many frames is the length, whatever the container
                    // said (unless the peaks pass, which counts the same frames, already gave it).
                    if counted > 0 && !endKnown {
                        endKnown = true
                        let ms = counted * 1000 / Int64(fileRate)
                        setDuration(ms)
                        onDuration(ms)
                    }
                    mr_mark_end(mr)
                    eof = true
                    return
                }
                if counted >= 0 { counted += Int64(got) }
                pendOff = 0
                pendFrames = got
                #if DEBUG
                if firstPeak < 0 { setFirstPeak(mono[0..<got].reduce(0) { max($0, abs($1)) }) }
                #endif
            }
            let off = pendOff
            let frames = pendFrames
            let taken = mono.withUnsafeBufferPointer { p -> Int in
                guard let base = p.baseAddress else { return 0 }
                return Int(mr_push(mr, base + off, Int32(frames), 1))
            }
            if taken > 0 {
                pendOff += taken
                pendFrames -= taken
                pushStalls = 0
                if guardOn { guardPushed += taken }
            } else {
                backoff = true
                pushStalls += 1
                if pushStalls > Self.maxPushStalls { fail() }
            }
        } catch {
            fail()
        }
    }

    // A broken decoder is not recoverable: drop it and unload natively, so the state reads "none" and
    // play is refused.
    private func fail() {
        closeSource()
        setDuration(0)
        mr_set_playing(mr, false)
        mr_unload(mr)
        onError("unreadable")
    }

    private func closeSource() {
        file = nil
        fileURL = nil
        readBuf = nil
        eof = false
        skipLeft = 0
        pendOff = 0
        pendFrames = 0
        pumpGen += 1  // cancels a scheduled pump
    }
}

/// Dart-facing MR transport on the audio channel (port of MrController.kt): `mrSupported`,
/// `mrLoad {path, durationMs?, decoded?}`, `mrUnload`, `mrPlay`, `mrPause`, `mrSeek {ms}`, `mrVolume {v}`,
/// `mrDuration {path, ms}` (the decoded length, from the peaks pass), `mrState`; event
/// `{type: mr, durationMs}` when the player decoded the file to its end first. Main thread, except
/// the decode queue's callbacks (which hop to main). iOS has no audio focus to request: the MR is a
/// node in our own engine under `.mixWithOthers`.
final class MrController {
    private let engine: AudioEngine
    private let state = MrPlayState()
    private let transport: MrTransport

    init(engine: AudioEngine, emit: @escaping ([String: Any]) -> Void) {
        self.engine = engine
        self.transport = MrTransport(
            mr: engine.mr,
            isRunning: { engine.isRunning },
            onDuration: { ms in DispatchQueue.main.async { emit(["type": "mr", "durationMs": Int(ms)]) } },
            onError: { code in DispatchQueue.main.async { emit(["type": "mr", "error": code]) } })
    }

    /// Every poll tick, with the native state.
    func onPoll(_ nativeState: Int, ends: Int) { state.onPoll(nativeState, ends: ends) }

    /// True when `call` was an MR method (result is answered).
    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) -> Bool {
        let args = call.arguments as? [String: Any]
        switch call.method {
        case "mrSupported":
            // Plan_grow_109 M6 spike gate: whether the record tap's when.sampleTime and the MR node's
            // render mSampleTime differ by a constant offset was never checked on a device, so the
            // recording mix may be misaligned. Until it passes (DEBUG NSLog "echomic: MR spike
            // tap.sampleTime=... diff=..." in AudioEngine.mixMrIntoTap: diff must stay constant) only
            // DEBUG builds offer MR; Dart hides it when unsupported. Then return true unconditionally.
            // When it returns true unconditionally, restore CFBundleDocumentTypes and
            // LSSupportsOpeningDocumentsInPlace=false in Info.plist (git history of this commit).
            #if DEBUG
            result(true)
            #else
            result(false)
            #endif
        case "mrLoad":
            load(args, result)
        case "mrUnload":
            // Load/unload are disabled while recording (the recording would lose the MR mid-take).
            if engine.isRecording {
                result(false)
            } else {
                let eng = engine
                transport.unload(gate: { eng.whenNotRecording($0) }) { ok in
                    DispatchQueue.main.async { [self] in
                        if ok { state.onUnload() }  // a refused unload touched nothing
                        result(ok)
                    }
                }
            }
        case "mrPlay":
            result(play())
        case "mrPause":
            mr_set_playing(engine.mr, false)
            result(nil)
        case "mrSeek":
            guard let ms = (args?["ms"] as? NSNumber)?.int64Value else {
                result(FlutterError(code: "bad_args", message: "ms missing", details: nil))
                return true
            }
            state.onSeek(Int(mr_state(engine.mr)), ends: Int(mr_end_count(engine.mr)))
            transport.seek(ms: ms)
            result(nil)
        case "mrDuration":
            guard let path = args?["path"] as? String, let ms = (args?["ms"] as? NSNumber)?.int64Value else {
                result(FlutterError(code: "bad_args", message: "path or ms missing", details: nil))
                return true
            }
            // the same resolved path the load opened
            transport.setLength(path: URL(fileURLWithPath: path).resolvingSymlinksInPath().path, ms: ms)
            result(nil)
        case "mrVolume":
            mr_set_volume(engine.mr, Float((args?["v"] as? NSNumber)?.doubleValue ?? 1.0))
            result(nil)
        case "mrState":
            let state: [String: Any] = [
                "state": Int(mr_state(engine.mr)),
                "positionMs": Int(mr_position_ms(engine.mr)),
                "durationMs": Int(transport.durationMs),
            ]
            #if DEBUG
            // simulator tests only (see MrTransport)
            result(state.merging(["firstPeak": Double(transport.firstPeak)]) { $1 })
            #else
            result(state)
            #endif
        default:
            return false
        }
        return true
    }

    private func load(_ args: [String: Any]?, _ result: @escaping FlutterResult) {
        guard let path = args?["path"] as? String else {
            result(FlutterError(code: "bad_args", message: "path missing", details: nil))
            return
        }
        if engine.isRecording {
            result(["error": "recording"])
            return
        }
        // Only files imported into Application Support/mr (MrImportPlugin) are playable through the channel.
        guard let dir = MrImportPlugin.mrDir() else {
            result(["error": "unreadable"])
            return
        }
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard file.path.hasPrefix(dir.resolvingSymlinksInPath().path + "/"),
              FileManager.default.fileExists(atPath: file.path, isDirectory: &isDir), !isDir.boolValue else {
            result(["error": "unreadable"])
            return
        }
        // The decoder opens the checked, symlink-resolved file; recording is re-checked on the queue,
        // atomically with the load.
        // `decoded`: `durationMs` was counted by a whole decode of this file (stored with the song), so it is
        // the length. Without it the stored length is not used: the container's stands in until one is counted.
        let stored = (args?["durationMs"] as? NSNumber)?.int64Value ?? 0
        let decodedMs = (args?["decoded"] as? Bool) == true ? stored : 0
        let eng = engine
        transport.load(path: file.path, decodedMs: decodedMs, gate: { eng.whenNotRecording($0) }) { r in
            DispatchQueue.main.async { [self] in
                state.onLoadResult(r.error)
                if let e = r.error {
                    result(["error": e])
                } else {
                    result(["durationMs": Int(r.durationMs), "sampleRate": r.sampleRate, "channels": r.channels])
                }
            }
        }
    }

    private func play() -> Bool {
        guard engine.isRunning else { return false }
        let s = Int(mr_state(engine.mr))
        if s == MrPlayState.stateNone || s == MrPlayState.stateError { return false }
        // Ended and no seek of the user waiting: replay from the start.
        if state.onPlay(s, ends: Int(mr_end_count(engine.mr))) { transport.seek(ms: 0) }
        engine.cancelBtMeasurement()  // the MR would play into the measurement
        mr_set_playing(engine.mr, true)
        transport.wake()
        return true
    }
}

// MARK: - MR import

/// MR (accompaniment) import: Files picker, Open In, music library. Same
/// channel / event contract as Android's MrImportPlugin; copies land in
/// `Application Support/mr/<id>.<ext>` + `<id>.json` (title, durationMs, decoded: whether a whole decode
/// counted the length, `setDuration`, or it is what the container said at import).
/// Staged as `<id>.part.<ext>` (keeps the extension for the probe) until
/// probed and its sidecar is written, then renamed into place.
final class MrImportPlugin: NSObject {

    static let shared = MrImportPlugin()

    private static let channelName = "com.dailightstudio.echomic/mr_import"
    private static let eventChannelName = "com.dailightstudio.echomic/mr_import_events"
    private static let maxBytes: Int64 = 200 * 1024 * 1024
    private static let freeMargin: Int64 = 50 * 1024 * 1024
    private static let staleSeconds: TimeInterval = 10 * 60
    private static let maxHeld = 8
    private static let audioExts: Set<String> = ["mp3", "m4a", "mp4", "aac", "wav", "aif", "aiff", "caf", "flac"]

    private let work = DispatchQueue(label: "mr-import")
    private let meta = DispatchQueue(label: "mr-import-meta")

    // Main thread only.
    private var eventSink: FlutterEventSink?
    private var held: [[String: Any]] = []
    private var pendingKind: String?
    private var pendingResult: FlutterResult?
    private var pickerOpen = false
    private var exportSession: AVAssetExportSession?

    // Bumped by cancelImport; a copy / export that sees a new value aborts.
    private let genLock = NSLock()
    private var cancelGen = 0

    static func register(with messenger: FlutterBinaryMessenger) {
        let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
        let events = FlutterEventChannel(name: eventChannelName, binaryMessenger: messenger)
        channel.setMethodCallHandler { call, result in
            shared.handle(call, result: result)
        }
        events.setStreamHandler(shared)
    }

    // MARK: Method channel

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "pick":
            pickFile(result, kind: "pick")
        case "pickUri":
            // Same picker, no import: the picker's temp copy goes to file echo as it is.
            pickFile(result, kind: "pickUri")
        case "deviceSongs":
            deviceSongs(result)
        case "cancelImport":
            genLock.lock(); cancelGen += 1; genLock.unlock()
            exportSession?.cancelExport()
            result(nil)
        case "list":
            meta.async { [self] in reply(result, listFiles()) }
        case "delete":
            guard let file = (call.arguments as? [String: Any])?["file"] as? String else {
                result(FlutterError(code: "bad_args", message: "file required", details: nil))
                return
            }
            meta.async { [self] in reply(result, deleteFile(file)) }
        case "setDuration":
            let args = call.arguments as? [String: Any]
            guard let file = args?["file"] as? String,
                  let ms = (args?["durationMs"] as? NSNumber)?.intValue else {
                result(FlutterError(code: "bad_args", message: "file and durationMs required", details: nil))
                return
            }
            meta.async { [self] in reply(result, setDuration(file, ms)) }
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func reply(_ result: @escaping FlutterResult, _ value: Any?) {
        DispatchQueue.main.async { result(value) }
    }

    /// Claims the single pending slot; answers `busy` and returns false if taken.
    private func beginPending(_ kind: String, _ result: FlutterResult) -> Bool {
        if pendingResult != nil {
            result(FlutterError(code: "busy", message: "another request is open", details: nil))
            return false
        }
        return true
    }

    private func takePending() -> FlutterResult? {
        let r = pendingResult
        pendingResult = nil
        pendingKind = nil
        return r
    }

    // MARK: pick (Files / iCloud Drive / provider apps)

    private func pickFile(_ result: @escaping FlutterResult, kind: String) {
        guard beginPending(kind, result) else { return }
        guard let top = topViewController() else {
            result(FlutterError(code: "no_activity", message: "no view controller", details: nil))
            return
        }
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.mp3, .mpeg4Audio, .wav, .aiff, .audio], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = self
        picker.presentationController?.delegate = self
        pendingKind = kind
        pendingResult = result
        pickerOpen = true
        top.present(picker, animated: true)
    }

    /// `pickUri` answer: the picker's temp copy (`asCopy`) as a file URL, its name and duration. The copy is
    /// removed by FileEchoPlugin when the render ends; one an abandoned flow leaves behind is removed by the
    /// next pick (or purged by the system, it lives in the tmp directory). Work queue only.
    private var lastPickedCopy: URL?

    private func describePicked(_ url: URL) -> [String: Any] {
        if let old = lastPickedCopy, old != url { FileEchoPlugin.removePickedCopy(old) }
        lastPickedCopy = url
        var r: [String: Any] = ["uri": url.absoluteString, "name": url.lastPathComponent]
        if let ms = Self.probe(url) { r["durationMs"] = ms }
        return r
    }

    // MARK: deviceSongs (music library; imports one song instead of listing)

    private func deviceSongs(_ result: @escaping FlutterResult) {
        guard beginPending("deviceSongs", result) else { return }
        pendingKind = "deviceSongs"
        pendingResult = result
        MPMediaLibrary.requestAuthorization { status in
            DispatchQueue.main.async { [self] in
                guard pendingKind == "deviceSongs" else { return }
                switch status {
                case .authorized:
                    guard let top = topViewController() else {
                        takePending()?(FlutterError(code: "no_activity", message: "no view controller", details: nil))
                        return
                    }
                    let picker = MPMediaPickerController(mediaTypes: .music)
                    picker.allowsPickingMultipleItems = false
                    picker.showsCloudItems = false
                    picker.delegate = self
                    picker.presentationController?.delegate = self
                    pickerOpen = true
                    top.present(picker, animated: true)
                default:
                    takePending()?(["granted": false, "permanentlyDenied": true, "items": []])
                }
            }
        }
    }

    private func importPicked(_ item: MPMediaItem) {
        guard let url = item.assetURL, !item.hasProtectedAsset else {
            takePending()?(["granted": true, "items": [], "imported": ["error": "drm"]])
            return
        }
        let title = (item.title ?? "").isEmpty ? "MR" : item.title!
        let gen = currentGen()
        work.async { [self] in
            guard let dir = Self.mrDir() else { return finishSong(["error": "unreadable"]) }
            purgeStale(dir)
            if let free = Self.freeBytes(dir), free < Self.freeMargin {
                return finishSong(["error": "no_space"])
            }
            let id = UUID().uuidString.lowercased()
            let staged = dir.appendingPathComponent("\(id).part.m4a")
            guard let session = AVAssetExportSession(asset: AVURLAsset(url: url),
                                                     presetName: AVAssetExportPresetAppleM4A) else {
                return finishSong(["error": "unreadable"])
            }
            session.outputURL = staged
            session.outputFileType = .m4a
            DispatchQueue.main.async { self.exportSession = session }
            session.exportAsynchronously { [self] in
                DispatchQueue.main.async { self.exportSession = nil }
                work.async { [self] in
                    guard session.status == .completed else {
                        try? FileManager.default.removeItem(at: staged)
                        return finishSong(["error": session.status == .cancelled ? "cancelled" : "unreadable"])
                    }
                    finishSong(finalize(staged, dir: dir, id: id, ext: "m4a", title: title, gen: gen))
                }
            }
        }
    }

    private func finishSong(_ imported: [String: Any]) {
        DispatchQueue.main.async { [self] in
            takePending()?(["granted": true, "items": [], "imported": imported])
        }
    }

    // MARK: Open In (forwarded by SceneDelegate)

    /// Imports files handed to the app (cold start and warm), then emits
    /// `{type: imported, ...}` or `{type: import_error, code}`.
    func handleOpen(_ urls: [URL]) {
        for url in urls where url.isFileURL {
            work.async { [self] in
                let r = importFile(url, removeSource: true)
                let event: [String: Any]
                if let code = r["error"] {
                    event = ["type": "import_error", "code": code]
                } else {
                    event = r.merging(["type": "imported"]) { a, _ in a }
                }
                DispatchQueue.main.async { self.emit(event) }
            }
        }
    }

    private func emit(_ event: [String: Any]) {
        if let sink = eventSink {
            sink(event)
        } else if held.count < Self.maxHeld {
            held.append(event)
        }
    }

    // MARK: Import into Application Support/mr

    private func currentGen() -> Int {
        genLock.lock(); defer { genLock.unlock() }
        return cancelGen
    }

    static func mrDir() -> URL? {
        let fm = FileManager.default
        guard let base = try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                     appropriateFor: nil, create: true) else { return nil }
        var dir = base.appendingPathComponent("mr", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) } catch { return nil }
            var v = URLResourceValues()
            v.isExcludedFromBackup = true
            try? dir.setResourceValues(v)
        }
        return dir
    }

    private static func freeBytes(_ dir: URL) -> Int64? {
        (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }

    /// Copies a local file (picker temp copy or Inbox) into `mr/`.
    private func importFile(_ src: URL, removeSource: Bool) -> [String: Any] {
        let gen = currentGen()
        // In-place (security scoped) sources are never ours to delete.
        let scoped = src.startAccessingSecurityScopedResource()
        defer {
            if scoped { src.stopAccessingSecurityScopedResource() }
            if removeSource && !scoped { try? FileManager.default.removeItem(at: src) }
        }
        guard let dir = Self.mrDir() else { return ["error": "unreadable"] }
        purgeStale(dir)
        let size = Int64((try? src.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1)
        if size > Self.maxBytes { return ["error": "too_large"] }
        if let free = Self.freeBytes(dir), free < max(size, 0) + Self.freeMargin {
            return ["error": "no_space"]
        }
        let id = UUID().uuidString.lowercased()
        let e = src.pathExtension.lowercased()
        let ext = Self.audioExts.contains(e) ? e : "audio"
        let staged = dir.appendingPathComponent("\(id).part.\(ext)")
        do {
            try FileManager.default.copyItem(at: src, to: staged)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            let code = (error as NSError).code == NSFileWriteOutOfSpaceError ? "no_space" : "unreadable"
            return ["error": code]
        }
        let name = src.deletingPathExtension().lastPathComponent
        return finalize(staged, dir: dir, id: id, ext: ext, title: name.isEmpty ? "MR" : name, gen: gen)
    }

    /// Probes the staged file, writes the sidecar, then renames into place.
    private func finalize(_ staged: URL, dir: URL, id: String, ext: String,
                          title: String, gen: Int) -> [String: Any] {
        let fm = FileManager.default
        if currentGen() != gen {
            try? fm.removeItem(at: staged)
            return ["error": "cancelled"]
        }
        let bytes = Int64((try? staged.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        if bytes <= 0 || bytes > Self.maxBytes {
            try? fm.removeItem(at: staged)
            return ["error": bytes > 0 ? "too_large" : "unreadable"]
        }
        guard let durationMs = Self.probe(staged) else {
            try? fm.removeItem(at: staged)
            return ["error": "unreadable"]
        }
        let sidecar = dir.appendingPathComponent("\(id).json")
        let dest = dir.appendingPathComponent("\(id).\(ext)")
        // Sidecar first: a media file without one is an orphan and gets purged.
        let side: [String: Any] = ["title": title, "durationMs": durationMs, "decoded": false]
        guard let data = try? JSONSerialization.data(withJSONObject: side),
              (try? data.write(to: sidecar, options: .atomic)) != nil,
              (try? fm.moveItem(at: staged, to: dest)) != nil else {
            try? fm.removeItem(at: staged)
            try? fm.removeItem(at: sidecar)
            return ["error": "unreadable"]
        }
        return ["id": id, "file": dest.path, "title": title, "durationMs": durationMs, "decoded": false,
                "bytes": Int(bytes)]
    }

    /// The container's length in ms when the platform decoder can open [url], else nil. An estimate for some
    /// files (see AudioChunk): `setDuration` replaces it with the decoded length once the song was decoded.
    private static func probe(_ url: URL) -> Int? {
        guard let f = try? AVAudioFile(forReading: url) else { return nil }
        let rate = f.processingFormat.sampleRate
        guard rate > 0, f.length > 0 else { return nil }
        return Int(Double(f.length) / rate * 1000)
    }

    private func isMedia(_ f: URL) -> Bool {
        let n = f.lastPathComponent
        return !n.hasPrefix(".") && !n.contains(".part.") && !n.hasSuffix(".json") && !n.hasSuffix(".tmp")
    }

    /// Leftovers of an import killed mid-copy (old enough not to be in flight).
    private func purgeStale(_ dir: URL) {
        let cutoff = Date().addingTimeInterval(-Self.staleSeconds)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for f in files where f.lastPathComponent.contains(".part.") || f.pathExtension == "tmp" {
            let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let m, m < cutoff { try? FileManager.default.removeItem(at: f) }
        }
    }

    /// Imported files (newest first) with stored title / duration; purges orphans.
    private func listFiles() -> [[String: Any]] {
        guard let dir = Self.mrDir() else { return [] }
        purgeStale(dir)
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        let all = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true }
        let media = all.filter { isMedia($0) }
        let ids = Set(media.map { $0.deletingPathExtension().lastPathComponent })
        let cutoff = Date().addingTimeInterval(-Self.staleSeconds)
        // A sidecar without media is either mid-import (fresh) or left by a kill (old).
        for f in all where f.pathExtension == "json" && !ids.contains(f.deletingPathExtension().lastPathComponent) {
            let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let m, m < cutoff { try? fm.removeItem(at: f) }
        }
        var rows: [(Date, [String: Any])] = []
        for f in media {
            let id = f.deletingPathExtension().lastPathComponent
            let side = dir.appendingPathComponent("\(id).json")
            guard let data = try? Data(contentsOf: side),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                // No valid sidecar: never fully imported.
                try? fm.removeItem(at: f)
                continue
            }
            let rv = try? f.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let mod = rv?.contentModificationDate ?? .distantPast
            rows.append((mod, [
                "id": id,
                "file": f.path,
                "title": obj["title"] as? String ?? "",
                "durationMs": (obj["durationMs"] as? NSNumber)?.intValue ?? 0,
                "decoded": (obj["decoded"] as? Bool) ?? false,
                "bytes": rv?.fileSize ?? 0,
                "modifiedMs": Int(mod.timeIntervalSince1970 * 1000),
            ]))
        }
        return rows.sorted { $0.0 > $1.0 }.map { $0.1 }
    }

    /// Deletes [path] (and its sidecar) only when it is a direct child of `mr/`.
    private func deleteFile(_ path: String) -> Bool {
        guard let dir = Self.mrDir() else { return false }
        let f = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard f.deletingLastPathComponent().path == dir.resolvingSymlinksInPath().path,
              isMedia(f) else { return false }
        try? FileManager.default.removeItem(
            at: dir.appendingPathComponent(f.deletingPathExtension().lastPathComponent + ".json"))
        return PeaksCache.deleteSource(f)  // the cache entry goes with the file under one lock
    }

    /// Stores the decoded length of [path] (a direct child of `mr/`) in its sidecar, marked as decoded, in
    /// place of the container's estimate the import wrote.
    private func setDuration(_ path: String, _ durationMs: Int) -> Bool {
        guard let dir = Self.mrDir(), durationMs > 0 else { return false }
        let f = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard f.deletingLastPathComponent().path == dir.resolvingSymlinksInPath().path,
              isMedia(f) else { return false }
        let side = dir.appendingPathComponent(f.deletingPathExtension().lastPathComponent + ".json")
        guard let old = try? Data(contentsOf: side),
              var obj = try? JSONSerialization.jsonObject(with: old) as? [String: Any] else { return false }
        obj["durationMs"] = durationMs
        obj["decoded"] = true
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return false }
        return (try? data.write(to: side, options: .atomic)) != nil
    }

    private func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else {
            return nil
        }
        let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first
        var vc = window?.rootViewController
        while let p = vc?.presentedViewController { vc = p }
        return vc
    }
}

// MARK: - Pickers

extension MrImportPlugin: UIDocumentPickerDelegate, MPMediaPickerControllerDelegate,
                          UIAdaptivePresentationControllerDelegate {

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        pickerOpen = false
        guard let kind = pendingKind, kind == "pick" || kind == "pickUri", let result = takePending() else { return }
        guard let url = urls.first else { result(nil); return }
        work.async { [self] in
            reply(result, kind == "pickUri" ? describePicked(url) : importFile(url, removeSource: true))
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        pickerOpen = false
        if pendingKind == "pick" || pendingKind == "pickUri" { takePending()?(nil) }
    }

    func mediaPicker(_ mediaPicker: MPMediaPickerController, didPickMediaItems mediaItemCollection: MPMediaItemCollection) {
        pickerOpen = false
        mediaPicker.dismiss(animated: true)
        guard pendingKind == "deviceSongs" else { return }
        guard let item = mediaItemCollection.items.first else {
            takePending()?(["granted": true, "items": []])
            return
        }
        importPicked(item)
    }

    func mediaPickerDidCancel(_ mediaPicker: MPMediaPickerController) {
        pickerOpen = false
        mediaPicker.dismiss(animated: true)
        if pendingKind == "deviceSongs" { takePending()?(["granted": true, "items": []]) }
    }

    /// Sheet dismissed by swipe: neither delegate callback fires for that.
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        guard pickerOpen else { return }
        pickerOpen = false
        switch pendingKind {
        case "pick", "pickUri": takePending()?(nil)
        case "deviceSongs": takePending()?(["granted": true, "items": []])
        default: break
        }
    }
}

// MARK: - FlutterStreamHandler

extension MrImportPlugin: FlutterStreamHandler {
    func onListen(withArguments arguments: Any?,
                  eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        eventSink = events
        let pending = held
        held.removeAll()
        pending.forEach { events($0) }
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        eventSink = nil
        return nil
    }
}

// MARK: - File echo

/// One render's life cycle, shared by the main thread (cancel) and the render queue (finish). Exactly one of
/// `cancel()` and `finish()` wins: a cancel that wins frees the plugin's job slot at once, the worker then emits
/// nothing and removes whatever it produced; a render that finished first cannot be cancelled any more.
final class FileEchoJob {
    private let lock = NSLock()
    private var state = 0  // 0 running, 1 cancelled, 2 finished

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return state == 1 }

    func cancel() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if state != 0 { return false }
        state = 1
        return true
    }

    func finish() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if state != 0 { return false }
        state = 2
        return true
    }
}

/// "Add echo to a file" (plan_grow_109 F3), same channel / event contract as Android's FileEchoPlugin:
/// AVAudioFile decode in chunks, the shared C++ OfflineFx + WavWriter (ofx_* in DspBridge), result as
/// `Documents/Recordings/echo_<name>.wav`. The file comes from MrImportPlugin's `pickUri` (the app's one
/// document picker): a file URL of the picker's temp copy, removed here when the render ends.
///
/// Methods (channel `com.dailightstudio.echomic/file_echo`):
///  - `supported` -> true.
///  - `render {uri, maxSeconds, decodedMs?, delayMs, feedback, tone, reverbMix}` -> true once started; refused with a
///    FlutterError code `bad_args` | `busy` | `recording` | `no_space`.
///  - `discardPicked {uri}` -> true; deletes the picker's temp copy of a flow that ends without a render.
///  - `cancel` -> nil; the running render ends with an `error` event, code `cancelled`, at once.
/// Events (`.../file_echo_events`): `{type: progress, p: 0..0.99}`, `{type: done, path}`,
/// `{type: error, code: unreadable | write_failed | no_space | cancelled}`.
///
/// The WAV is written to `tmp/echo_render.tmp` and moved into the recordings directory only after the writer
/// closed; cancel and errors delete it, and a leftover one (killed process) is deleted on register.
final class FileEchoPlugin: NSObject {

    static let shared = FileEchoPlugin()

    private static let channelName = "com.dailightstudio.echomic/file_echo"
    private static let eventChannelName = "com.dailightstudio.echomic/file_echo_events"
    private static let chunkFrames = 4096
    private static let minSeconds = 1
    private static let maxSeconds = 600
    /// OfflineFx::kMinSampleRate / kMaxSampleRate / kMaxTailSeconds (offline_fx.h).
    private static let minRate = 8000
    private static let maxRate = 192000
    private static let tailSeconds = 8
    /// Where `progress` stands when the input reaches the length its container gave.
    private static let claimShare = 0.97
    /// The space asked for an input whose length is only the container's word: that length times this.
    private static let claimMargin = 1.5
    /// When maxSeconds cuts the file the last part of the input fades out so the dry signal does not click.
    private static let capFadeMs = 30
    private static let stemMax = 60
    /// APFS names are at most 255 UTF-8 bytes; the stem leaves room for `echo_`, `_N` and `.wav`.
    private static let stemMaxBytes = 180

    /// One render at a time; also what keeps the temp file single-owner.
    private let work = DispatchQueue(label: "file-echo")
    // Main thread only.
    private var eventSink: FlutterEventSink?
    private var job: FileEchoJob?

    static func register(with messenger: FlutterBinaryMessenger) {
        let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
        let events = FlutterEventChannel(name: eventChannelName, binaryMessenger: messenger)
        channel.setMethodCallHandler { call, result in
            shared.handle(call, result: result)
        }
        events.setStreamHandler(shared)
        // Behind any render already queued, so it cannot delete a live file.
        shared.work.async { try? FileManager.default.removeItem(at: tempURL()) }
    }

    private static func tempURL() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("echo_render.tmp")
    }

    // MARK: Method channel

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "supported":
            result(true)
        case "render":
            render(call, result: result)
        case "discardPicked":
            // The flow ended before a render started (sheet dismissed, premium gate declined).
            if let u = ((call.arguments as? [String: Any])?["uri"] as? String).flatMap(Self.fileURL) {
                Self.removePickedCopy(u)
            }
            result(true)
        case "cancel":
            if let j = job, j.cancel() {
                job = nil
                emit(["type": "error", "code": "cancelled"])
            }
            result(nil)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func render(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        guard let uri = args["uri"] as? String, let url = Self.fileURL(uri),
              let maxS = (args["maxSeconds"] as? NSNumber)?.intValue else {
            // The URL may still parse (only maxSeconds missing): the picker copy is ours to remove.
            if let u = (args["uri"] as? String).flatMap(Self.fileURL) { Self.removePickedCopy(u) }
            result(FlutterError(code: "bad_args", message: "uri (file) and maxSeconds required", details: nil))
            return
        }
        // The file's length when a whole decode counted it (the peaks pass), else 0.
        let decodedMs = (args["decodedMs"] as? NSNumber)?.int64Value ?? 0
        let delayMs = (args["delayMs"] as? NSNumber)?.floatValue ?? 0
        let feedback = (args["feedback"] as? NSNumber)?.floatValue ?? 0
        let tone = (args["tone"] as? NSNumber)?.floatValue ?? 0
        let reverbMix = (args["reverbMix"] as? NSNumber)?.floatValue ?? 0
        // A refusal ends this flow: its picker copy (up to ~150 MB) must not outlive it.
        func refuse(_ code: String, _ message: String) {
            Self.removePickedCopy(url)
            result(FlutterError(code: code, message: message, details: nil))
        }
        if job != nil {
            refuse("busy", "a render is running")
            return
        }
        if AudioEnginePlugin.isRecordingProvider() {
            refuse("recording", "the live engine is recording")
            return
        }
        let made = AudioEnginePlugin.createRecordingsDirectory()
        guard let dir = made.url else {
            // Only a full disk is "no_space"; any other failure to make the folder is a plain refusal.
            let full = made.error.map(AudioEnginePlugin.isNoSpaceError) ?? false
            refuse(full ? "no_space" : "io_error", "Cannot create Recordings folder")
            return
        }
        if !Self.hasFreeSpace(dir) {
            refuse("no_space", "Less than 200 MB free")
            return
        }
        let j = FileEchoJob()
        job = j
        work.async { [self] in
            let outcome = runRender(url: url, destDir: dir, maxSeconds: min(max(maxS, Self.minSeconds), Self.maxSeconds),
                                    decodedMs: decodedMs, delayMs: delayMs, feedback: feedback, tone: tone,
                                    reverbMix: reverbMix, job: j)
            if j.finish() {
                DispatchQueue.main.async { [self] in
                    guard job === j else { return }
                    job = nil
                    if outcome.code == "done" {
                        emit(["type": "done", "path": outcome.path ?? ""])
                    } else {
                        emit(["type": "error", "code": outcome.code])
                    }
                }
            } else if outcome.code == "done", let p = outcome.path {
                // Cancelled (already reported) just after the last check: leave no file behind.
                try? FileManager.default.removeItem(atPath: p)
            }
        }
        result(true)
    }

    private func emit(_ event: [String: Any]) {
        eventSink?(event)
    }

    // MARK: Render (work queue)

    private struct Outcome {
        let code: String  // done | cancelled | unreadable | write_failed | no_space
        var path: String?
    }

    private func runRender(url: URL, destDir: URL, maxSeconds: Int, decodedMs: Int64, delayMs: Float,
                           feedback: Float, tone: Float, reverbMix: Float, job: FileEchoJob) -> Outcome {
        let fm = FileManager.default
        let tmp = Self.tempURL()
        try? fm.removeItem(at: tmp)
        let scoped = url.startAccessingSecurityScopedResource()
        var sink: OpaquePointer?
        defer {
            if let s = sink { ofx_end(s) }
            try? fm.removeItem(at: tmp)  // no-op after a successful move
            if scoped { url.stopAccessingSecurityScopedResource() }
            Self.removePickedCopy(url)
        }

        // DRM or an unsupported format fails here.
        guard let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: true) else {
            return Outcome(code: "unreadable")
        }
        if job.isCancelled { return Outcome(code: "cancelled") }
        let format = file.processingFormat
        let sr = Int(format.sampleRate.rounded())
        let srcCh = Int(format.channelCount)
        if sr < Self.minRate || sr > Self.maxRate || srcCh <= 0 { return Outcome(code: "unreadable") }
        let outCh = srcCh <= 2 ? srcCh : 1
        let capFrames = Int64(maxSeconds) * Int64(sr)
        // Room for the audio expected (see spaceSeconds), not for the cap: that refused a short clip on a device
        // that had room for it. An input that outruns its container's length fails at the write: no_space too.
        let spaceFor = Self.spaceSeconds(cap: maxSeconds, claimSeconds: Double(file.length) / Double(sr),
                                         decodedMs: decodedMs)
        let need = Int64(sr) * Int64(outCh) * 2 * Int64(spaceFor + Self.tailSeconds)
        if !Self.hasFreeSpace(destDir, need: need) || !Self.hasFreeSpace(tmp.deletingLastPathComponent(), need: need) {
            return Outcome(code: "no_space")
        }
        guard let handle = tmp.path.withCString({
            ofx_begin($0, Int32(sr), Int32(outCh), delayMs, feedback, tone, reverbMix)
        }) else { return Outcome(code: "write_failed") }
        sink = handle

        // Either length only shapes the progress (see `progress`): the container's is an estimate, decoded audio
        // can be longer or shorter; the decoded one, when the caller has it, is the length.
        let decoded = decodedMs > 0
        let claim = decoded ? decodedMs * Int64(sr) / 1000 : file.length
        // The last `fadeFrames` before the cap are held back, not fed: only once the cap is reached and the
        // decoder still has audio after it is it known that the cap CUTS the input and they must fade.
        let fadeFrames = Int(min(capFrames, Int64(sr) * Int64(Self.capFadeMs) / 1000))
        let holdFrom = capFrames - Int64(fadeFrames)
        let tail = UnsafeMutablePointer<Float>.allocate(capacity: max(fadeFrames * outCh, 1))
        defer { tail.deallocate() }
        var tailN = 0
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Self.chunkFrames)) else {
            return Outcome(code: "unreadable")
        }
        let mono = UnsafeMutablePointer<Float>.allocate(capacity: Self.chunkFrames)
        defer { mono.deallocate() }
        var fed: Int64 = 0
        var lastPct = -1
        while fed < capFrames {
            if job.isCancelled { return Outcome(code: "cancelled") }
            // `file.length` is not where the audio ends (see AudioChunk): only a failed read is an error.
            let got: Int
            switch AudioChunk.next(of: file, at: url, into: buffer, frames: Self.chunkFrames) {
            case .frames(let n): got = n
            case .end: got = 0
            case .failed: return Outcome(code: "unreadable")
            }
            if got <= 0 { break }
            guard let data = buffer.floatChannelData?[0] else { return Outcome(code: "unreadable") }
            let n = Int(min(Int64(got), capFrames - fed))
            var chunk = data
            if srcCh > 2 {
                // OfflineFx handles mono and stereo; anything wider is averaged to mono.
                let inv = 1 / Float(srcCh)
                for f in 0..<n {
                    var sum: Float = 0
                    for c in 0..<srcCh { sum += data[f * srcCh + c] }
                    mono[f] = sum * inv
                }
                chunk = mono
            }
            let now = Int(min(max(holdFrom - fed, 0), Int64(n)))
            if now > 0 && !ofx_feed(handle, chunk, Int32(now)) {
                return writeFailure([destDir, tmp.deletingLastPathComponent()])
            }
            if n > now {
                memcpy(tail + tailN * outCh, chunk + now * outCh, (n - now) * outCh * MemoryLayout<Float>.size)
                tailN += n - now
            }
            fed += Int64(n)
            let pct = Int(Self.progress(fed: fed, claim: claim, cap: capFrames, decoded: decoded) * 99)
            if pct > lastPct {
                lastPct = pct
                let p = Double(pct) / 100
                DispatchQueue.main.async { [self] in
                    if self.job === job, !job.isCancelled { emit(["type": "progress", "p": p]) }
                }
            }
        }
        if fed == 0 { return Outcome(code: "unreadable") }
        if job.isCancelled { return Outcome(code: "cancelled") }
        if lastPct < 99 {
            // the input ended before the cap: it is all in
            DispatchQueue.main.async { [self] in
                if self.job === job, !job.isCancelled { emit(["type": "progress", "p": 0.99]) }
            }
        }
        if tailN > 0 {
            // Audio after the cap (or a lookahead that failed) = the cap cuts the input: fade. Otherwise the file
            // ended by itself at or before the cap and its end stays as it is.
            var cut = false
            if fed >= capFrames {
                if case .end = AudioChunk.next(of: file, at: url, into: buffer, frames: Self.chunkFrames) {
                    cut = false
                } else {
                    cut = true
                }
            }
            if cut {
                Self.fadeOutBeforeCap(tail, frames: tailN, channels: outCh, start: holdFrom, cap: capFrames,
                                      fade: fadeFrames)
            }
            if !ofx_feed(handle, tail, Int32(tailN)) { return writeFailure([destDir, tmp.deletingLastPathComponent()]) }
        }
        if !ofx_finish(handle) { return writeFailure([destDir, tmp.deletingLastPathComponent()]) }
        if job.isCancelled { return Outcome(code: "cancelled") }

        let stem = Self.outputStem(url.lastPathComponent)
        var dest = destDir.appendingPathComponent("\(stem).wav")
        var n = 2
        while fm.fileExists(atPath: dest.path) {
            dest = destDir.appendingPathComponent("\(stem)_\(n).wav")
            n += 1
        }
        do { try fm.moveItem(at: tmp, to: dest) } catch {
            return AudioEnginePlugin.isNoSpaceError(error)
                ? Outcome(code: "no_space") : writeFailure([destDir, tmp.deletingLastPathComponent()])
        }
        return Outcome(code: "done", path: dest.path)
    }

    // MARK: Helpers

    /// Port of FileEchoRender.spaceSeconds (Kotlin): the seconds of input the free space is checked for, of at most
    /// `cap`. The decoded length when it is known; else the container's with `claimMargin`, an estimate the audio
    /// can outrun; the cap when nothing is known.
    static func spaceSeconds(cap: Int, claimSeconds: Double, decodedMs: Int64) -> Int {
        let s: Double
        if decodedMs > 0 {
            s = (Double(decodedMs) / 1000).rounded(.up)
        } else if claimSeconds > 0 {
            s = (claimSeconds * claimMargin).rounded(.up)
        } else {
            return cap
        }
        return Int(min(Double(cap), s))
    }

    /// Port of FileEchoRender.progress (Kotlin; see there): how far the input is, 0..1. `decoded`: `claim` was
    /// counted by a whole decode, so it is the length: linear up to it, all of the scale, nothing held back.
    /// Otherwise the claim is the container's and the only end known for sure is the cap: up to the claim it runs
    /// to `claimShare` (or the claim's share of the cap, if more); audio that goes on past it takes the rest on a
    /// log scale, so it keeps moving and is 1 only at the cap.
    static func progress(fed: Int64, claim: Int64, cap: Int64, decoded: Bool = false) -> Double {
        let f = Double(min(max(fed, 0), cap))
        let c = Double(cap)
        if claim <= 0 || claim >= cap { return f / c }
        let k = Double(claim)
        if decoded { return min(f / k, 1) }
        let atClaim = max(claimShare, k / c)
        if f <= k { return f / k * atClaim }
        return atClaim + (1 - atClaim) * log(f / k) / log(c / k)
    }

    /// A write failed (ofx_feed / ofx_finish only say "false"): no_space if one of the volumes is down to its
    /// last bytes, else write_failed.
    private func writeFailure(_ dirs: [URL]) -> Outcome {
        let full = dirs.contains { dir in
            let free = (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity
            return (free ?? Int.max) < 2 * 1024 * 1024
        }
        return Outcome(code: full ? "no_space" : "write_failed")
    }

    /// `file://...` or a plain path; nil for anything else.
    private static func fileURL(_ s: String) -> URL? {
        if s.hasPrefix("/") { return URL(fileURLWithPath: s) }
        guard let u = URL(string: s), u.isFileURL else { return nil }
        return u
    }

    /// [need] more than the 200 MB margin is free on the volume of [dir].
    private static func hasFreeSpace(_ dir: URL, need: Int64 = 0) -> Bool {
        let free = (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
        return free >= AudioEnginePlugin.minFreeBytes + need
    }

    /// Deletes [url] only when it is the document picker's temp copy (inside the tmp directory).
    static func removePickedCopy(_ url: URL) {
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().path
        let p = url.resolvingSymlinksInPath().path
        if p.hasPrefix(tmpDir + "/") { try? FileManager.default.removeItem(at: url) }
    }

    /// Linear fade-out of the last [fade] frames before [cap], in place, for a chunk of [frames] interleaved
    /// [channels]-channel frames starting at global frame [start]. The last frame keeps 1/(fade+1) of its level.
    private static func fadeOutBeforeCap(_ buf: UnsafeMutablePointer<Float>, frames: Int, channels: Int,
                                         start: Int64, cap: Int64, fade: Int) {
        if fade <= 0 { return }
        let first = max(cap - Int64(fade) - start, 0)
        if first >= Int64(frames) { return }
        for f in Int(first)..<frames {
            let g = Float(cap - (start + Int64(f))) / Float(fade + 1)
            for c in 0..<channels { buf[f * channels + c] *= g }
        }
    }

    /// `echo_<name without extension>`: no path characters, at most 60 chars and 180 UTF-8 bytes (cut on a
    /// Character boundary), `echo_audio` when empty. Only Cc is blanked (as Kotlin's isISOControl): Cf such as
    /// ZWJ / ZWNJ stays, or joined emoji and some Korean/Indic text would fall apart into spaces.
    static func outputStem(_ displayName: String) -> String {
        var base = displayName
        if let dot = base.lastIndex(of: "."), dot != base.startIndex { base = String(base[..<dot]) }
        let pathChars = CharacterSet(charactersIn: "\\/:*?\"<>|")
        let mapped = String(String.UnicodeScalarView(base.unicodeScalars.map {
            $0.properties.generalCategory == .control || pathChars.contains($0) ? Unicode.Scalar(UInt8(32)) : $0
        }))
        let words = mapped.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        var cut = ""
        var bytes = 0
        for ch in words.trimmingCharacters(in: CharacterSet(charactersIn: ".")) {
            let n = String(ch).utf8.count
            if cut.count >= stemMax || bytes + n > stemMaxBytes { break }
            cut.append(ch)
            bytes += n
        }
        let clean = cut.trimmingCharacters(in: .whitespaces)
        return "echo_" + (clean.isEmpty ? "audio" : clean)
    }
}

extension FileEchoPlugin: FlutterStreamHandler {
    func onListen(withArguments arguments: Any?,
                  eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        eventSink = events
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        eventSink = nil
        return nil
    }
}

// MARK: - Waveform peaks

/// Max-abs over all channels per block of `blockFrames` frames, in constant memory (mirrors Android's
/// PeakAccumulator): at most `cap` blocks are held; when full, neighbour pairs are merged (max) and the block
/// size doubles, so any file length ends up in cap/2..cap blocks without knowing the duration up front.
struct PeakAccumulator {
    private let cap: Int
    private var blocks: [Float]
    private var blockCount = 0
    private var curMax: Float = 0
    private var curFill = 0
    private(set) var blockFrames: Int

    init(initialBlockFrames: Int = 256, cap: Int = 4096) {
        precondition(initialBlockFrames > 0 && cap >= 2 && cap % 2 == 0)
        self.cap = cap
        self.blockFrames = initialBlockFrames
        self.blocks = [Float](repeating: 0, count: cap)
    }

    /// [buf] holds [frames] whole interleaved frames of [channels] channels.
    mutating func add(_ buf: UnsafePointer<Float>, frames: Int, channels: Int) {
        var i = 0
        var left = frames
        while left > 0 {
            // One block at a time: a vectorised max-abs over its samples (a Swift loop per sample takes ~0.5 us
            // in a Debug build, which made a 4 minute WAV take 11 s), the block bookkeeping once per block.
            let n = min(left, blockFrames - curFill)
            let samples = n * channels
            var m: Float = 0
            vDSP_maxmgv(buf + i, 1, &m, vDSP_Length(samples))
            // vDSP does not say what a NaN or an inf does to the max (a float WAV can hold both). A sum of squares
            // is NaN or inf if any sample is, whatever the instruction order: then redo the block with the scalar
            // loop, which skips every non-finite sample.
            var sq: Float = 0
            vDSP_svesq(buf + i, 1, &sq, vDSP_Length(samples))
            if !m.isFinite || !sq.isFinite { m = Self.scalarMax(buf + i, samples) }
            if m > curMax { curMax = m }
            i += samples
            curFill += n
            left -= n
            if curFill == blockFrames { push() }
        }
    }

    /// Max-abs where a NaN or an inf never wins.
    private static func scalarMax(_ p: UnsafePointer<Float>, _ n: Int) -> Float {
        var m: Float = 0
        for k in 0..<n {
            let a = abs(p[k])
            if a.isFinite && a > m { m = a }
        }
        return m
    }

    private mutating func push() {
        blocks[blockCount] = curMax
        blockCount += 1
        curMax = 0
        curFill = 0
        if blockCount == cap {
            let half = cap / 2
            for j in 0..<half { blocks[j] = max(blocks[2 * j], blocks[2 * j + 1]) }
            blockCount = half
            blockFrames *= 2
        }
    }

    /// [count] bytes (0..255, normalized to the loudest bucket), or nil when no frame was added.
    mutating func finish(count: Int) -> [UInt8]? {
        if curFill > 0 { push() }
        let n = blockCount
        if n == 0 || count <= 0 { return nil }
        var raw = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let from = i * n / count
            let to = (i + 1) * n / count
            var m: Float = 0
            // n < count: several buckets share one block (`from` repeats); n >= count: max over the range.
            for j in from..<max(to, from + 1) where blocks[j] > m { m = blocks[j] }
            raw[i] = m
        }
        let top = raw.max() ?? 0
        var out = [UInt8](repeating: 0, count: count)
        if top > 0 && top.isFinite {
            for i in 0..<count {
                let v = (raw[i] / top * 255).rounded()
                out[i] = v.isFinite ? UInt8(min(max(v, 0), 255)) : 0  // UInt8(NaN) traps
            }
        }
        return out
    }
}

/// One sequential chunk read of an AVAudioFile, for the offline decodes (file echo render, peaks): the one place
/// that says where a file's audio ends, so the two cannot disagree about its length.
///
/// `AVAudioFile.length` is not that place. For an MP3 it can be an estimate (the Xing header's frame count, or a
/// guess for VBR without one) above what the decoder gives, and a read at the real end of the data, short of that
/// length, THROWS instead of returning no frames (simulator CI: 26.1 s decoded of a claimed 52.2 s). A throw alone
/// therefore says nothing, so the frame it happened at is asked again on a fresh handle: audio there means the
/// first read failed for another reason. No audio there either is the end of the file when the frame is at or past
/// `length`; short of it, only when nothing after it can be read either (an overstated length). Audio further on
/// means a spot in the middle that cannot be decoded: a failure, or the place it happens at would be taken, and
/// stored, as the length of the file. The estimate can also be below what the decoder gives: sequential reads go
/// on past `length`, and nobody stops at it. The length of a file is the frames these reads gave from its start
/// to `end`.
enum AudioChunk {
    /// `frames(n)`: n > 0 frames are in the buffer. `end`: the audio ends here, wherever `length` said it would.
    /// `failed`: a read error where the file does have more audio (at that frame, or after it).
    case frames(Int), end, failed

    static func next(of file: AVAudioFile, at url: URL, into buffer: AVAudioPCMBuffer, frames: Int) -> AudioChunk {
        let position = file.framePosition
        do {
            try file.read(into: buffer, frameCount: AVAudioFrameCount(frames))
            return buffer.frameLength > 0 ? .frames(Int(buffer.frameLength)) : .end
        } catch {
            guard let probe = try? AVAudioFile(forReading: url, commonFormat: file.processingFormat.commonFormat,
                                               interleaved: file.processingFormat.isInterleaved),
                  probe.processingFormat == buffer.format, position >= 0 else {
                return .failed
            }
            // A position past `length` (audio the container does not count) cannot be set, only read up to.
            var at = min(position, probe.length)
            probe.framePosition = at
            do {
                while at < position {
                    let want = min(Int64(frames), position - at)
                    try probe.read(into: buffer, frameCount: AVAudioFrameCount(want))
                    if buffer.frameLength == 0 { return .end }
                    at += Int64(buffer.frameLength)
                }
                try probe.read(into: buffer, frameCount: AVAudioFrameCount(frames))
            } catch {
                return position < probe.length
                    && audioAfter(position, of: url, like: probe, into: buffer, frames: frames) ? .failed : .end
            }
            return buffer.frameLength > 0 ? .failed : .end
        }
    }

    /// Whether the file gives audio anywhere between `position` and its `length`: looked for at doubling distances,
    /// so a few reads whatever the size of the file. Each on a handle of its own, opened like `probe`: `probe`
    /// has just thrown, and a handle that threw is not asked again (what it answers from then on may be about
    /// itself, not about the file: audio further on would be missed and the spot stored as the end of the file).
    /// A file that cannot be opened again is not known to end here either.
    private static func audioAfter(_ position: Int64, of url: URL, like probe: AVAudioFile,
                                   into buffer: AVAudioPCMBuffer, frames: Int) -> Bool {
        var step = Int64(max(frames, 1))
        while position + step < probe.length {
            guard let fresh = try? AVAudioFile(forReading: url, commonFormat: probe.processingFormat.commonFormat,
                                               interleaved: probe.processingFormat.isInterleaved),
                  fresh.processingFormat == buffer.format else { return true }
            fresh.framePosition = min(position + step, fresh.length)
            if (try? fresh.read(into: buffer, frameCount: AVAudioFrameCount(frames))) != nil, buffer.frameLength > 0 {
                return true
            }
            step *= 2
        }
        return false
    }
}

/// One request's life cycle; the main thread cancels, the worker polls.
final class PeaksJob {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}

/// [code] nil = success (then [peaks] is set); else `cancelled`, `timeout` or `unreadable`.
struct PeaksOutcome {
    var code: String?
    var peaks: [UInt8]?
    var durationMs: Int64 = 0
    /// False when a failed read (`AudioChunk.failed`) stopped the decode before the end of the audio: the peaks are
    /// shown but never cached (here or in Dart, which gets this as `complete`).
    var complete = true
}

/// `Library/Caches/peaks/<sha1(path)>.pk` per MR path (mirrors Android's PeaksCache). A read is valid only if magic,
/// version, source size, source mtime and count all match, so a replaced file is re-analysed and overwrites the same
/// entry. Header (big endian): "EMPK", version 2, size i64, mtime ms i64, durationMs i64, count i32, then the bytes.
/// Version 2: an entry is the frames decoded to the end of the audio (version 1 stopped at AVAudioFile.length, and
/// its duration would now be taken for the decoded length).
/// [path] is always `resolvingSymlinksInPath().path` of the MR file, here and in MrImportPlugin.deleteFile.
enum PeaksCache {
    private static let lock = NSLock()
    private static let magic: UInt32 = 0x454D_504B
    private static let version: UInt32 = 2
    private static let headerBytes = 36

    static func cacheDir(create: Bool) -> URL? {
        guard let base = try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true) else { return nil }
        let d = base.appendingPathComponent("peaks", isDirectory: true)
        if create && !FileManager.default.fileExists(atPath: d.path) {
            do { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) } catch { return nil }
        }
        return d
    }

    private static func file(_ dir: URL, _ path: String) -> URL {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        let bytes = Array(path.utf8)
        _ = CC_SHA1(bytes, CC_LONG(bytes.count), &digest)
        return dir.appendingPathComponent(digest.map { String(format: "%02x", $0) }.joined() + ".pk")
    }

    /// What a cache entry is valid for: the source's size and mtime (ms).
    struct Stamp: Equatable {
        var size: Int64
        var mtimeMs: Int64
    }

    /// Nil when [src] is gone. Take it BEFORE decoding and hand it to [write].
    static func stamp(_ src: URL) -> Stamp? {
        guard let rv = try? src.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = rv.fileSize, let mod = rv.contentModificationDate else { return nil }
        return Stamp(size: Int64(size), mtimeMs: Int64((mod.timeIntervalSince1970 * 1000).rounded(.down)))
    }

    private static func put<T: FixedWidthInteger>(_ d: inout Data, _ v: T) {
        withUnsafeBytes(of: v.bigEndian) { d.append(contentsOf: $0) }
    }

    private static func get(_ d: Data, _ at: Int, _ n: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<n { v = (v << 8) | UInt64(d[d.startIndex + at + i]) }
        return v
    }

    /// [src] is the resolved MR file URL.
    static func read(src: URL, count: Int) -> (peaks: [UInt8], durationMs: Int64)? {
        lock.lock(); defer { lock.unlock() }
        guard let dir = cacheDir(create: false), let st = stamp(src),
              let data = try? Data(contentsOf: file(dir, src.path)),
              data.count == headerBytes + count,
              get(data, 0, 4) == UInt64(magic), get(data, 4, 4) == UInt64(version),
              Int64(bitPattern: get(data, 8, 8)) == st.size,
              Int64(bitPattern: get(data, 16, 8)) == st.mtimeMs,
              Int(Int32(truncatingIfNeeded: get(data, 32, 4))) == count else { return nil }
        let duration = Int64(bitPattern: get(data, 24, 8))
        return ([UInt8](data.dropFirst(headerBytes)), duration)
    }

    /// False when skipped (cancelled job, vanished source, or [stamp] no longer the source's: it changed while it was
    /// decoded, so these peaks belong to the old bytes) or on an I/O error; the cache is best effort. [stamp] is the
    /// one taken before the decode and is what the entry is stamped with.
    @discardableResult
    static func write(src: URL, stamp st: Stamp, peaks: [UInt8], durationMs: Int64, job: PeaksJob) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        guard !job.isCancelled, stamp(src) == st, let dir = cacheDir(create: true) else { return false }
        let dst = file(dir, src.path)
        let tmp = dir.appendingPathComponent(dst.lastPathComponent + ".tmp")
        var d = Data()
        put(&d, magic)
        put(&d, version)
        put(&d, st.size)
        put(&d, st.mtimeMs)
        put(&d, durationMs)
        put(&d, Int32(peaks.count))
        d.append(contentsOf: peaks)
        do {
            try d.write(to: tmp)
            try? fm.removeItem(at: dst)
            try fm.moveItem(at: tmp, to: dst)
            return true
        } catch {
            try? fm.removeItem(at: tmp)
            return false
        }
    }

    /// Removes the MR file and its cache entry as one step under the lock [write] holds across its check and its
    /// move: a decode finishing at the same time either wrote before (the drop removes it) or finds the file gone
    /// (its stamp check fails), so no orphan stays. [src] is the resolved MR file URL.
    static func deleteSource(_ src: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let dir = cacheDir(create: false) {
            let f = file(dir, src.path)
            try? FileManager.default.removeItem(at: f)
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(f.lastPathComponent + ".tmp"))
        }
        return (try? FileManager.default.removeItem(at: src)) != nil
    }
}

/// MR files whose analysis ran out of its time budget, by size + mtime: asking again would burn the budget again on
/// the same bytes, a replaced file has another stamp and gets a fresh try. Process memory only, at most `cap`, each
/// forgotten after `ttl` seconds so a timeout caused by a busy or throttled device does not last for the process life.
///
/// The age of a mark is real time, device sleep included: on `systemUptime` (the budget's clock, which stops in
/// sleep) a phone locked for two hours still held its marks.
final class PeaksNegatives {
    private let lock = NSLock()
    private let cap: Int
    private let ttl: TimeInterval
    private var order: [String] = []
    private var marks: [String: (stamp: PeaksCache.Stamp, at: TimeInterval)] = [:]

    init(cap: Int = 32, ttl: TimeInterval = 300) { self.cap = cap; self.ttl = ttl }

    /// Seconds on CLOCK_MONOTONIC_RAW: monotonic and, unlike CLOCK_UPTIME_RAW / mach_absolute_time / systemUptime,
    /// still counting while the device sleeps (the same clock as mach_continuous_time).
    private static func elapsed() -> TimeInterval {
        return TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }

    func mark(_ key: String, _ stamp: PeaksCache.Stamp) {
        lock.lock(); defer { lock.unlock() }
        order.removeAll { $0 == key }
        order.append(key)
        marks[key] = (stamp, Self.elapsed())
        while order.count > cap { marks[order.removeFirst()] = nil }
    }

    func has(_ key: String, _ stamp: PeaksCache.Stamp) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let m = marks[key] else { return false }
        if Self.elapsed() - m.at >= ttl {
            marks[key] = nil
            order.removeAll { $0 == key }
            return false
        }
        return m.stamp == stamp
    }
}

/// Waveform peaks (plan_waveform_109) on `com.dailightstudio.echomic/peaks`, same contract as Android's PeaksPlugin.
/// Own serial `.utility` queue and own AVAudioFile: nothing here touches the MR transport or the live engine.
/// Replies are maps (errors inside, never a FlutterError), always sent on the main thread.
///
///  - `peaks {path, count}`: an MR file, a direct child of `Application Support/mr`; cached on disk.
///  - `peaks {uri, count}`: the file echo pick (a `file://` temp copy); never cached, never deleted here
///    (`discardPicked` / render own it).
///    Reply `{peaks: Uint8List(count), durationMs, cached, complete}` (`complete` false: a read error cut the decode
///    short, the peaks cover only the first part) or `{error: bad_args | unreadable | cancelled | timeout}`.
///  - `cancel {key}` (the `path` or `uri` of a request) -> nil. A running job stops at its next chunk, a queued one
///    answers `cancelled` without decoding.
final class PeaksPlugin: NSObject {
    private static let channelName = "com.dailightstudio.echomic/peaks"
    private static let shared = PeaksPlugin()
    private static let defaultCount = 160
    private static let minCount = 16
    private static let maxCount = 512
    private static let chunkFrames = 32768
    private static let budgetSeconds: TimeInterval = 20
    private static let maxGapSeconds: TimeInterval = 5

    // MR files and file echo picks get a queue each: a slow pick (20 s budget) must not hold up the MR card.
    private let mrQueue = DispatchQueue(label: "peaks-mr", qos: .utility)
    private let uriQueue = DispatchQueue(label: "peaks-uri", qos: .utility)
    private let negatives = PeaksNegatives()
    private let lock = NSLock()
    private var jobs: [String: PeaksJob] = [:]

    static func register(with messenger: FlutterBinaryMessenger) {
        let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
        channel.setMethodCallHandler { call, result in
            shared.handle(call, result: result)
        }
    }

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "peaks":
            peaks(call, result: result)
        case "cancel":
            if let key = (call.arguments as? [String: Any])?["key"] as? String {
                lock.lock()
                let j = jobs[key]
                lock.unlock()
                j?.cancel()
            }
            result(nil)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func peaks(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        let path = args["path"] as? String
        let uriStr = args["uri"] as? String
        let count = min(max((args["count"] as? NSNumber)?.intValue ?? Self.defaultCount, Self.minCount), Self.maxCount)
        guard let key = path ?? uriStr, path == nil || uriStr == nil else { return Self.bad(result) }

        // Validated on the main thread, before anything is queued.
        let src: URL
        let useCache: Bool
        if let path = path {
            guard let dir = MrImportPlugin.mrDir() else { return Self.bad(result) }
            let f = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            guard f.deletingLastPathComponent().path == dir.resolvingSymlinksInPath().path else {
                return Self.bad(result)
            }
            src = f
            useCache = true
        } else {
            guard let u = uriStr.flatMap(Self.fileURL) else { return Self.bad(result) }
            src = u
            useCache = false
        }

        let job = PeaksJob()
        lock.lock()
        jobs[key] = job
        lock.unlock()
        (useCache ? mrQueue : uriQueue).async { [self] in
            let out = work(job: job, src: src, useCache: useCache, count: count)
            lock.lock()
            if jobs[key] === job { jobs[key] = nil }
            lock.unlock()
            DispatchQueue.main.async { result(out) }
        }
    }

    private static func bad(_ result: FlutterResult) {
        result(["error": "bad_args"])
    }

    /// `file://...` or a plain path; nil for anything else (same rule as FileEchoPlugin.fileURL).
    private static func fileURL(_ s: String) -> URL? {
        if s.hasPrefix("/") { return URL(fileURLWithPath: s) }
        guard let u = URL(string: s), u.isFileURL else { return nil }
        return u
    }

    // MARK: Work queue

    private func work(job: PeaksJob, src: URL, useCache: Bool, count: Int) -> [String: Any] {
        if job.isCancelled { return ["error": "cancelled"] }
        let t0 = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(t0) * 1000) }
        // Taken before the decode: a file replaced while it runs must not get these peaks stamped as its own.
        var stamp: PeaksCache.Stamp?
        if useCache {
            guard let st = PeaksCache.stamp(src) else { return ["error": "unreadable"] }
            stamp = st
            if let hit = PeaksCache.read(src: src, count: count) {
                NSLog("peaks %d ms cached=%d", ms(), 1)
                return ["peaks": FlutterStandardTypedData(bytes: Data(hit.peaks)),
                        "durationMs": NSNumber(value: hit.durationMs), "cached": true, "complete": true]
            }
            if negatives.has(src.path, st) { return ["error": "timeout"] }
        }
        let o = Self.compute(url: src, count: count, job: job)
        NSLog("peaks %d ms cached=%d code=%@", ms(), 0, o.code ?? "ok")
        if o.code == "timeout", let st = stamp { negatives.mark(src.path, st) }
        guard o.code == nil, let peaks = o.peaks else { return ["error": o.code ?? "unreadable"] }
        // a read that failed short of the file's length is shown, never cached: it would stay short for good
        if let st = stamp, o.complete {
            PeaksCache.write(src: src, stamp: st, peaks: peaks, durationMs: o.durationMs, job: job)
        }
        return ["peaks": FlutterStandardTypedData(bytes: Data(peaks)),
                "durationMs": NSNumber(value: o.durationMs), "cached": false, "complete": o.complete]
    }

    private static func compute(url: URL, count: Int, job: PeaksJob) -> PeaksOutcome {
        // The budget is time spent working, on a clock that stops while the device sleeps: a gap between two reads
        // longer than `maxGapSeconds` (app frozen or suspended) counts as that much, so it cannot fake a timeout.
        let clock = { ProcessInfo.processInfo.systemUptime }
        var last = clock()
        var active: TimeInterval = 0
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        // DRM or an unsupported format fails here.
        guard let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: true) else {
            return PeaksOutcome(code: "unreadable")
        }
        let format = file.processingFormat
        let ch = Int(format.channelCount)
        let sr = format.sampleRate
        guard ch > 0, sr > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkFrames)) else {
            return PeaksOutcome(code: "unreadable")
        }
        var acc = PeakAccumulator()
        var frames: Int64 = 0
        // `file.length` is not the measure of a whole read (see AudioChunk): judged by it, a file whose length is
        // overestimated was never cached, and one whose length is underestimated lost its end. Reaching the end of
        // the audio is; `frames` is then the length of the file, the one everything else uses.
        var complete = true
        decode: while true {
            if job.isCancelled { return PeaksOutcome(code: "cancelled") }
            let t = clock()
            active += min(max(t - last, 0), maxGapSeconds)
            last = t
            if active > budgetSeconds { return PeaksOutcome(code: "timeout") }
            let got: Int
            switch AudioChunk.next(of: file, at: url, into: buffer, frames: chunkFrames) {
            case .frames(let n): got = n
            case .end: break decode
            case .failed:
                // keep what was read: shown, never cached (nothing read at all is `unreadable` below)
                complete = false
                break decode
            }
            guard let data = buffer.floatChannelData?[0] else { return PeaksOutcome(code: "unreadable") }
            acc.add(data, frames: got, channels: ch)
            frames += Int64(got)
        }
        guard let peaks = acc.finish(count: count) else { return PeaksOutcome(code: "unreadable") }
        return PeaksOutcome(code: nil, peaks: peaks, durationMs: Int64(Double(frames) * 1000 / sr), complete: complete)
    }
}
