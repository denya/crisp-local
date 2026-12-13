import AppKit
import Combine
import AVFoundation

@MainActor
final class Studio: NSObject, ObservableObject {
    static let permissionMessage = "Allow Crisp in System Settings → Privacy & Security → Microphone."
    enum Phase { case idle, opening, recording, loading, processing, ready }
    enum Track: String { case original = "Original", processed = "Processed" }
    struct Clip: Decodable {
        let original, processed: String
        let durationSec: Double
        var urls: [URL] { [original, processed].map { URL(fileURLWithPath: $0) } }
    }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var status = "Compare your voice before and after."
    @Published private(set) var error: String?
    @Published private(set) var level = 0.0
    @Published private(set) var elapsed = 0.0
    @Published private(set) var playing: Track?
    var recordingsChanged: (() -> Void)?
    private let requestAccess: () async -> Bool

    init(requestAccess: @escaping () async -> Bool = { await AVCaptureDevice.requestAccess(for: .audio) }) {
        self.requestAccess = requestAccess
    }

    private final class PlaybackBox: @unchecked Sendable {
        var engine: AVAudioEngine?
        func stop() {
            engine?.stop()
            engine = nil
        }
    }

    private var clip: Clip?
    private var staging: URL?
    private var target: URL?
    private var task: Process?
    private var capture: AudioCapture?
    private var take: (folder: URL, root: String, settings: AudioSettings)?
    private let playbackQueue = DispatchQueue(label: "app.crisp-local.studio-playback", qos: .userInitiated)
    private let playback = PlaybackBox()
    private var playbackToken = UUID()
    private var timer: Timer?
    private var token = UUID()
    private var began = Date()
    private var deadline = Date()
    private var diagnostics = [String]()
    private var progress = ""

    var busy: Bool { phase != .idle && phase != .ready }

    func record(root: String, settings: AudioSettings, device: AudioDeviceInfo?, directory: URL) {
        guard !busy else { return }
        guard let device else { error = "Connect a microphone to record a test."; return }
        stopPlayback()
        let folder = directory.appendingPathComponent("studio-test", isDirectory: true)
        let engines = Engines(root: root)
        if engines.hasNativeDF || settings.micAccent || engines.supportsMix {
            recordNative(root: root, settings: settings, device: device, folder: folder)
            return
        }
        let audio = root + "/audio"
        let interpreters = ["df", "accent"].map { audio + "/live-" + $0 + "/.venv/bin/python" }
        guard let python = interpreters.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            error = "The audio engine is missing. Reinstall Crisp."
            return
        }
        var args = ["-u", audio + "/test-record.py", "--in-device", device.name, "--seconds", "8",
                    "--mode", "deepfilter3", "--out-dir", folder.path, "--atten-lim", String(Int(settings.micMix.strength))]
        if !settings.micMix.focus { args.append("--no-focus") }
        if !settings.micMix.agc { args.append("--no-agc") }
        if settings.backend == .speakerGate && engines.hasSpeakerGate {
            args += ["--speaker-gate", "--voice-profile", engines.voiceprintPath]
        }
        run(Command(path: python, args: args), root: root)
    }

    // The recorder's nested Accent subprocess can fill its stdout pipe while
    // test-record.py waits for stderr. Capture here and own the model directly.
    private func recordNative(root: String, settings: AudioSettings, device: AudioDeviceInfo, folder: URL) {
        begin()
        let id = token
        do {
            let temp = try stage(in: folder)
            take = (temp, root, settings)
        } catch { cancel(error.localizedDescription); return }
        Task { [weak self] in
            guard self?.token == id else { return }
            let granted = await self?.requestAccess() ?? false
            guard let self, self.token == id else { return }
            guard granted else { self.cancel(Self.permissionMessage); return }
            let recorder = AudioCapture()
            self.capture = recorder
            recorder.start(source: device.uid) { [weak self] elapsed, rms in
                guard let self, self.token == id, self.capture != nil else { return }
                if self.phase == .opening { self.receive("STATE:RECORDING") }
                self.level = Metric.level(rms)
                if elapsed >= 8 { self.finishEarly() }
            } failure: { [weak self] message in
                guard let self, self.token == id else { return }
                self.cancel(message)
            }
        }
    }

    // Publish a matched pair only after both files are closed. Cancellation
    // must not replace the previous take or leave an enrollable partial clip.
    func stage(in folder: URL) throws -> URL {
        let fm = FileManager.default
        let parent = folder.deletingLastPathComponent()
        for url in [parent, folder] where (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw CocoaError(.fileWriteNoPermission)
        }
        let temp = parent.appendingPathComponent(".take-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        staging = temp
        target = folder
        return temp
    }

    private func publish(_ clip: Clip) throws -> Clip {
        let fm = FileManager.default
        for url in clip.urls {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, (values.fileSize ?? 0) > 44 else { throw CocoaError(.fileReadCorruptFile) }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        guard let staging, let target else { return clip }
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: staging, options: .usingNewMetadataOnly)
        } else {
            try fm.moveItem(at: staging, to: target)
        }
        self.staging = nil
        self.target = nil
        return Clip(original: target.appendingPathComponent("original.wav").path,
                    processed: target.appendingPathComponent("processed.wav").path, durationSec: clip.durationSec)
    }

    func processTake(root: String, settings: AudioSettings, folder: URL, duration: Double) {
        if !busy { begin() }
        let original = folder.appendingPathComponent("original.wav").path
        let processed = folder.appendingPathComponent("processed.wav").path
        clip = Clip(original: original, processed: processed, durationSec: duration)
        if !settings.micAccent {
            receive("STATE:PROCESSING")
            let engines = Engines(root: root)
            if settings.backend == .speakerGate && engines.hasSpeakerGate {
                var args = ["--benchmark", "--speaker-gate", "--voice-profile", engines.voiceprintPath,
                            "--atten-lim", String(Int(settings.micMix.strength)),
                            "--input", original, "--output", processed]
                if !settings.micMix.focus { args.append("--no-focus") }
                args.append(settings.micMix.agc ? "--agc" : "--no-agc")
                launch(Command(path: root + "/audio/live-df/crisp-df", args: args), root: root)
            } else if engines.supportsMix(settings, .mic) {
                let args = ["--benchmark", "--input", original, "--output", processed]
                launch(settings.micMix.command(root: root, args: args), root: root)
            } else {
                if settings.backend == .werman || settings.backend == .bvc {
                    receive("PROGRESS:Testing with DeepFilterNet3 (offline preview)")
                }
                var args = ["--benchmark", "--atten-lim", String(Int(settings.micMix.strength)),
                            "--input", original, "--output", processed]
                if !settings.micMix.focus { args.append("--no-focus") }
                args.append(settings.micMix.agc ? "--agc" : "--no-agc")
                launch(Command(path: engines.df.path, args: args), root: root)
            }
            return
        }
        receive("STATE:LOADING_MODEL")
        if settings.mode == .cloneAccent {
            var args = ["--benchmark", "--input", original, "--output", processed]
            if !settings.target.isEmpty { args += ["--ref", settings.target] }
            let vref = (!settings.voice.isEmpty && FileManager.default.isReadableFile(atPath: settings.voice))
                ? settings.voice : original
            args += ["--voice-ref", vref]
            launch(Command(path: root + "/audio/live-accent/crisp-clone-accent", args: args), root: root)
            return
        }
        let args = settings.accentArguments + ["--benchmark", "--input", original, "--output", processed]
        launch(Command(path: root + "/audio/live-accent/crisp-accent", args: args), root: root)
    }

    private func begin() {
        phase = .opening
        status = "Opening microphone…"
        error = nil
        clip = nil
        diagnostics = []
        progress = ""
        elapsed = 0
        level = 0
        token = UUID()
        began = Date()
        deadline = began.addingTimeInterval(20)
        let clock = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(clock, forMode: .common)
        timer = clock
    }

    func run(_ command: Command, root: String) {
        guard !busy else { return }
        begin()
        launch(command, root: root)
    }

    private func launch(_ command: Command, root: String) {
        let id = token
        do {
            task = try command.start(root: root, mergeOutput: true) { [weak self] line in
                guard let self, self.token == id else { return }
                self.receive(line)
            } onExit: { [weak self] code in
                guard let self, self.token == id else { return }
                self.finish(code)
            }
        } catch { cancel(error.localizedDescription) }
    }

    private func tick() {
        guard busy else { return }
        if Date() >= deadline {
            cancel("Timed out while \(phase == .opening ? "opening the microphone" : phase == .recording ? "recording" : "processing the test")." + details)
            return
        }
        elapsed = -began.timeIntervalSinceNow
        switch phase {
        case .recording:
            status = String(format: "Recording %.1fs / 8s", min(8, elapsed))
            level *= 0.87
        case .loading, .processing:
            let label = progress.isEmpty ? (phase == .loading ? "Loading model" : "Processing") : progress
            status = "\(label) · \(Int(elapsed))s"
        default: break
        }
    }

    private func receive(_ line: String) {
        if line.hasPrefix("STATE:RECORDING") {
            phase = .recording
            began = Date()
            deadline = began.addingTimeInterval(15)
            tick()
        } else if line.hasPrefix("STATE:LOADING_MODEL") || line.hasPrefix("STATE:PROCESSING") || line.hasPrefix("PROGRESS:") {
            if phase == .recording || phase == .opening {
                began = Date()
                deadline = began.addingTimeInterval(100)
            }
            phase = line.hasPrefix("STATE:LOADING_MODEL") ? .loading : .processing
            progress = line.hasPrefix("PROGRESS:") ? String(line.dropFirst(9)) : ""
            tick()
        } else if line.hasPrefix("ERROR:") {
            cancel(line)
        } else if phase == .loading || phase == .processing, line.contains("%") && line.contains("|") {
            progress = String(line.prefix(65))
        } else if phase == .loading && (line.contains("cfm") || line.contains("infer")) {
            receive("STATE:PROCESSING")
        } else if let metric = Metric.parse(line) {
            level = Metric.level(metric.inRms)
        } else if let result = try? JSONDecoder().decode(Clip.self, from: Data(line.utf8)) {
            clip = result
        } else {
            diagnostics.append(line)
            if diagnostics.count > 20 { diagnostics.removeFirst() }
        }
    }

    private var details: String {
        diagnostics.isEmpty ? "" : "\n" + diagnostics.joined(separator: "\n")
    }

    private func finish(_ code: Int32) {
        task = nil
        timer?.invalidate()
        timer = nil
        guard code == 0, let clip, clip.urls.allSatisfy({ FileManager.default.isReadableFile(atPath: $0.path) }) else {
            cancel((code == 0 ? "Missing test recording." : "Recorder exited (\(code)).") + details)
            return
        }
        do { self.clip = try publish(clip) }
        catch { cancel("Couldn’t save the test: \(error.localizedDescription)"); return }
        phase = .ready
        recordingsChanged?()
        status = String(format: "%.1fs · Compare both takes", clip.durationSec)
    }

    func finishEarly() {
        guard phase == .recording else { return }
        if let capture, let take {
            let id = token
            self.capture = nil
            self.take = nil
            receive("STATE:PROCESSING")
            capture.stop(saveTo: take.folder.appendingPathComponent("original.wav")) { [weak self] result in
                guard let self, self.token == id else { return }
                switch result {
                case .success(let duration):
                    self.processTake(root: take.root, settings: take.settings, folder: take.folder, duration: duration)
                case .failure(let error): self.cancel(error.localizedDescription)
                }
            }
            return
        }
        guard let task, task.isRunning else { return }
        // The recorder interprets SIGTERM during capture as "finish this take".
        task.terminate()
        phase = .processing
        began = Date()
        deadline = began.addingTimeInterval(100)
        tick()
    }

    func cancel(_ reason: String? = nil) {
        token = UUID()
        capture?.stop()
        capture = nil
        take = nil
        timer?.invalidate()
        timer = nil
        if let task, task.isRunning {
            // Foundation creates a new process group on macOS. Never target a
            // shared group. Cancel must also stop the recorder's model child.
            let pid = task.processIdentifier
            if getpgid(pid) == pid { kill(-pid, SIGKILL) }
            else { stopProcess(task) }
        }
        task = nil
        if let staging { try? FileManager.default.removeItem(at: staging) }
        staging = nil
        target = nil
        clip = nil
        phase = .idle
        level = 0
        status = reason == nil ? "Cancelled" : "Test failed"
        error = reason
        recordingsChanged?()
    }

    func interrupt(_ message: String = "Mic test stopped during sleep.") {
        stopPlayback()
        if busy { cancel(message) }
    }

    func discardRecordings() {
        stopPlayback()
        cancel()
        clip = nil
        elapsed = 0
        status = "Compare your voice before and after."
    }

    func play(_ track: Track, device: AudioDeviceInfo?) {
        if playing == track { stopPlayback(); return }
        stopPlayback()
        guard phase == .ready, let clip else { return }
        guard available(clip) else { return }
        error = nil
        guard let device, device.isEligibleSpeaker, !CoreAudioMonitor.isVirtualSpeakerUID(device.uid) else {
            error = "Choose connected headphones or speakers in Settings."
            return
        }
        let token = UUID()
        playbackToken = token
        playing = track
        let url = URL(fileURLWithPath: track == .original ? clip.original : clip.processed)
        let box = playback
        playbackQueue.async { [weak self] in
            do {
                guard CoreAudioMonitor.stillConnected(device) else {
                    throw NSError(domain: "app.crisp-local", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "The selected speaker disconnected."])
                }
                let file = try AVAudioFile(forReading: url)
                let engine = AVAudioEngine()
                let node = AVAudioPlayerNode()
                let output = engine.outputNode.auAudioUnit
                // Bind directly to the physical speaker AudioDeviceID so auditioning
                // never routes through Crisp Speaker even when it is System Output.
                try output.setDeviceID(device.id)
                guard output.deviceID == device.id else {
                    throw NSError(domain: "app.crisp-local", code: 2,
                                  userInfo: [NSLocalizedDescriptionKey: "Couldn’t select the physical speaker."])
                }
                engine.attach(node)
                engine.connect(node, to: engine.mainMixerNode, format: file.processingFormat)
                engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
                try engine.start()
                guard output.deviceID == device.id else {
                    engine.stop()
                    throw NSError(domain: "app.crisp-local", code: 3,
                                  userInfo: [NSLocalizedDescriptionKey: "Audio output changed. Select your speaker again."])
                }
                box.stop()
                box.engine = engine
                node.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.playbackToken == token else { return }
                        self.stopPlayback()
                    }
                }
                node.play()
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.playbackToken == token else { return }
                    self.error = error.localizedDescription
                    self.stopPlayback()
                }
            }
        }
    }

    func stopPlayback() {
        playbackToken = UUID()
        playing = nil
        let box = playback
        playbackQueue.async { box.stop() }
    }

    private func available(_ clip: Clip) -> Bool {
        guard clip.urls.allSatisfy({ FileManager.default.isReadableFile(atPath: $0.path) }) else {
            discardRecordings()
            error = "Recording no longer available. Record another test."
            return false
        }
        return true
    }

    func reveal() {
        if phase == .ready, let clip, available(clip) { NSWorkspace.shared.activateFileViewerSelecting(clip.urls) }
    }
}
