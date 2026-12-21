import AVFoundation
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

// MARK: - MR import

/// MR (accompaniment) import: Files picker, Open In, music library. Same
/// channel / event contract as Android's MrImportPlugin; copies land in
/// `Application Support/mr/<id>.<ext>` + `<id>.json` (title, durationMs).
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
            pickFile(result)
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

    private func pickFile(_ result: @escaping FlutterResult) {
        guard beginPending("pick", result) else { return }
        guard let top = topViewController() else {
            result(FlutterError(code: "no_activity", message: "no view controller", details: nil))
            return
        }
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.mp3, .mpeg4Audio, .wav, .aiff, .audio], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = self
        picker.presentationController?.delegate = self
        pendingKind = "pick"
        pendingResult = result
        pickerOpen = true
        top.present(picker, animated: true)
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

    private static func mrDir() -> URL? {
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
        guard let data = try? JSONSerialization.data(withJSONObject: ["title": title, "durationMs": durationMs]),
              (try? data.write(to: sidecar, options: .atomic)) != nil,
              (try? fm.moveItem(at: staged, to: dest)) != nil else {
            try? fm.removeItem(at: staged)
            try? fm.removeItem(at: sidecar)
            return ["error": "unreadable"]
        }
        return ["id": id, "file": dest.path, "title": title, "durationMs": durationMs, "bytes": Int(bytes)]
    }

    /// Duration in ms when the platform decoder can open [url], else nil.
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
        return (try? FileManager.default.removeItem(at: f)) != nil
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
        guard pendingKind == "pick", let result = takePending() else { return }
        guard let url = urls.first else { result(nil); return }
        work.async { [self] in
            reply(result, importFile(url, removeSource: true))
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        pickerOpen = false
        if pendingKind == "pick" { takePending()?(nil) }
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
        case "pick": takePending()?(nil)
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
