import AVFoundation
import Flutter
import Foundation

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

    static func register(with messenger: FlutterBinaryMessenger) {
        let channel = FlutterMethodChannel(name: channelName,
                                           binaryMessenger: messenger)
        let eventChannel = FlutterEventChannel(name: eventChannelName,
                                               binaryMessenger: messenger)
        let instance = AudioEnginePlugin()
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
            expectedRunning = false
            result(nil)
        case "routeInfo":
            result(engine.routeInfo())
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
            result(FlutterMethodNotImplemented)
        }
    }

    private static let minFreeBytes: Int64 = 200 * 1024 * 1024
    private static let maxRecordSeconds = 600

    /// Documents/Recordings (app-private; not exposed to the Files app).
    private func recordingsDir() -> URL? {
        guard let docs = FileManager.default.urls(for: .documentDirectory,
                                                  in: .userDomainMask).first else { return nil }
        let dir = docs.appendingPathComponent("Recordings", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        return dir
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
            // Speaker mode flipped (live reconfigure finished): same 'route'
            // event, so the UI re-applies the speaker feedback cap.
            let aec = running && self.engine.speakerAecActive
            if aec != self.lastSpeakerAecActive {
                self.lastSpeakerAecActive = aec
                self.pushRoute()
            }
            // 레벨 이벤트 (Float -> Double: StandardMessageCodec 는 Double 만 직렬화)
            if running {
                sink(["type": "level", "rms": Double(self.engine.currentRMSLevel), "hz": Double(self.engine.pitchHz)])
            }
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
