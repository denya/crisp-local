import AppKit
import AVFoundation
import ServiceManagement
import Combine
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class CrispController: ObservableObject {
    @Published private(set) var snapshot: AudioSnapshot
    @Published var settings: AudioSettings {
        didSet {
            guard settings != oldValue else { return }
            pendingSettings?.cancel()
            pendingSettings = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                self?.saveSettings()
            }
            var sliderOnlyCheck = oldValue
            var comparable = settings
            for key in [\AudioSettings.micMix, \.speakerMix] {
                sliderOnlyCheck[keyPath: key].strength = 0
                comparable[keyPath: key].strength = 0
            }
            sliderOnlyCheck.attenuation = settings.attenuation
            sliderOnlyCheck.preservation = settings.preservation
            pendingReconcile?.cancel()
            if sliderOnlyCheck == comparable {
                pendingReconcile = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    self?.pendingReconcile = nil
                    self?.reconcile()
                }
            } else {
                pendingReconcile = nil
                reconcile()
            }
        }
    }
    @Published var previewMic = false {
        didSet {
            guard previewMic != oldValue else { return }
            if previewMic { reconcile() } else { tick() }
        }
    }
    @Published var lastBanner: String?
    @Published private(set) var installingDriver = false
    @Published private(set) var loadingDriver = false
    @Published private(set) var launchAtLogin: Bool
    @Published private(set) var references: [String] = []
    @Published private(set) var voices: [String] = []
    @Published private(set) var adapters: [String] = []
    let mic, speaker: AudioBridge
    let studio = Studio()
    let engines: Engines
    let models: ModelManager
    private let prefsFile, launchAgentURL, crispDir: URL
    private let snapshotQueue = DispatchQueue(label: "app.crisp-local.snapshot", qos: .userInitiated)
    private let halWatcher = CoreAudioServiceWatcher()
    private var snapshotInFlight = false
    private var pollTimer: Timer?
    private var wakeRefreshTask: Task<Void, Never>?
    private var settingsWindow: NSWindow?
    private var pendingSettings: Task<Void, Never>?
    private var pendingReconcile: Task<Void, Never>?
    private var askingPermission = false
    private var sleeping = false
    private var quitting = false
    private var ensuring = Set<Side>()
    private var nextEnsure: [Side: Date] = [:]
    private var removingAliases = Set<Side>()
    private var nextRemoveAlias: [Side: Date] = [:]
    private var repoRoot: String { engines.root }

    init() {
        let root = Engines.runtimeRoot()
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        crispDir = support.appendingPathComponent("CrispLocal", isDirectory: true)
        prefsFile = crispDir.appendingPathComponent("devices.json")
        let legacyPrefsFile = support.appendingPathComponent("Crisp Audio Setup/devices.json")
        launchAgentURL = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/app.crisp-local.menubar.plist")
        launchAtLogin = Self.loginEnabled(launchAgentURL)
        engines = Engines(root: root)
        models = ModelManager(directory: crispDir, root: root, supported: Set(OptionalModel.allCases.filter(engines.supports)))
        mic = AudioBridge(.mic, root: root)
        speaker = AudioBridge(.speaker, root: root)
        let loadFile = fm.fileExists(atPath: prefsFile.path) ? prefsFile : legacyPrefsFile
        var saved = AudioSettings.load(loadFile, root: root)
        if !engines.supports(saved.mode.model) { saved.disable(saved.mode.model) }
        if !engines.hasSpeakerGate || !engines.supports(.speakerGate) { saved.disable(.speakerGate) }
        if saved.backend == .werman && !engines.hasWerman { saved.backend = .deepFilter }
        if saved.backend == .bvc && !engines.hasBVC { saved.backend = .deepFilter }
        settings = saved
        snapshot = CoreAudioMonitor.snapshot(excludingPIDs: [])
        models.onDelete = { [weak self] model in self?.settings.disable(model) }
        models.beforeClearRecordings = { [weak self] in self?.studio.discardRecordings() }
        studio.recordingsChanged = { [weak self] in self?.models.refreshSizes() }
        refreshAssets()
        halWatcher.start { [weak self] in
            DispatchQueue.main.async { [weak self] in self?.refreshSnapshotNow() }
        }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sleeping = true
                self.wakeRefreshTask?.cancel()
                self.previewMic = false
                self.studio.interrupt()
                self.mic.stop("Off", sync: true)
                self.speaker.stop("Off", sync: true)
            }
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sleeping = false
                self.tick()
                // Bluetooth/USB audio devices can finish re-enumerating ~1-1.5 s after wake.
                self.wakeRefreshTask?.cancel()
                self.wakeRefreshTask = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
                    self?.tick()
                }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.shutdown() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self { self.launchAtLogin = Self.loginEnabled(self.launchAgentURL) }
            }
        }
        let timer = Timer(timeInterval: 0.75, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        reconcile()
    }

    func resolved(_ side: Side) -> AudioDeviceInfo? {
        let devices = side == .mic ? snapshot.eligibleMics : snapshot.eligibleSpeakers
        let uid = settings.uid(side)
        if uid != "auto" { return devices.first { $0.uid == uid } }
        if let device = devices.first(where: { side == .mic ? $0.isDefaultInput : $0.isDefaultOutput }) { return device }
        return devices.first { $0.transportBadge == "Built-in" } ?? devices.first
    }

    func installed(_ side: Side) -> Bool { snapshot.hasCrispDriver || (side == .mic ? snapshot.hasBlackHole2ch : snapshot.hasBlackHole16ch) }
    func onDisk(_ side: Side) -> Bool { snapshot.hasCrispDriverOnDisk || (side == .mic ? snapshot.hasBlackHole2chOnDisk : snapshot.hasBlackHole16chOnDisk) }

    private func saveSettings() {
        pendingSettings = nil
        do { try settings.save(prefsFile, devices: snapshot.devices) }
        catch { lastBanner = error.localizedDescription }
    }

    private func tick() {
        guard !sleeping, !quitting else { return }
        guard !snapshotInFlight else { return }
        snapshotInFlight = true
        let excluded = Set([mic.pid, speaker.pid].compactMap { $0 })
        snapshotQueue.async { [weak self] in
            let current = CoreAudioMonitor.snapshot(excludingPIDs: excluded)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.snapshotInFlight = false
                self.applySnapshot(current)
            }
        }
    }

    private func refreshSnapshotNow() {
        guard !sleeping, !quitting else { return }
        let current = CoreAudioMonitor.snapshot(excludingPIDs: Set([mic.pid, speaker.pid].compactMap { $0 }))
        applySnapshot(current)
    }

    private func applySnapshot(_ current: AudioSnapshot) {
        guard !sleeping, !quitting else { return }
        if current != snapshot { snapshot = current }
        if current.crispMicInUse && previewMic { previewMic = false }
        if (studio.busy || studio.playing != nil) && (current.crispMicInUse || current.crispSpeakerInUse) {
            studio.interrupt("Call detected. Mic test stopped.")
        }
        reconcile()
    }

    private func reconcile() {
        guard !sleeping, !quitting else { return }
        let settings = effectiveSettings
        for bridge in [mic, speaker] {
            let side = bridge.side
            guard installed(side) else {
                bridge.stop(loadingDriver ? "Loading audio driver…" : onDisk(side) ? "Restart Mac to finish setup" : "Set up in Settings")
                continue
            }
            if snapshot.hasCrispDriver {
                if side == .mic ? snapshot.hasCrispMicAlias : snapshot.hasCrispSpeakerAlias {
                    removeAlias(side)
                }
            } else if !(side == .mic ? snapshot.hasCrispMicAlias : snapshot.hasCrispSpeakerAlias) {
                ensureAlias(side)
            }
            guard let device = resolved(side) else {
                bridge.stop("Choose a connected device in Settings")
                continue
            }
            let active = side == .mic ? snapshot.crispMicInUse : snapshot.crispSpeakerInUse
            let names = side == .mic ? snapshot.activeInputAppNames : snapshot.activeOutputAppNames
            let preview = side == .mic && previewMic && !active
            let needed = active || preview || !settings.autoDetect
            if side == .mic && (needed || bridge.running) && !microphoneAllowed() { continue }
            let route = engines.pipeline(settings, side: side, device: device, native: snapshot.hasCrispDriver)
            bridge.reconcile(route, enabled: settings.enabled(side), needed: needed,
                             app: preview ? "Mic preview" : names.first,
                             mix: route.nativeControls || engines.supportsMix(settings, side) ? settings.mix(side) : nil)
        }
    }

    private func microphoneAllowed() -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined:
            mic.stop("Waiting for microphone access")
            if !askingPermission {
                askingPermission = true
                Task { [weak self] in
                    _ = await AVCaptureDevice.requestAccess(for: .audio)
                    self?.askingPermission = false
                    self?.tick()
                }
            }
        default:
            mic.stop("Microphone access denied")
            if previewMic { lastBanner = Studio.permissionMessage; previewMic = false }
        }
        return false
    }

    // A saved optional route must not start a downloader on launch or
    // interrupt a call while weights are unavailable.
    private var effectiveSettings: AudioSettings {
        var result = settings
        if !engines.supports(result.mode.model) || !models.installed(result.mode.model) { result.disable(result.mode.model) }
        if !engines.supports(.speakerGate) || !models.installed(.speakerGate) { result.disable(.speakerGate) }
        return result
    }

    private func ensureAlias(_ side: Side) {
        guard !snapshot.hasCrispDriver, !ensuring.contains(side), Date() >= nextEnsure[side, default: .distantPast] else { return }
        ensuring.insert(side)
        nextEnsure[side] = Date().addingTimeInterval(6)
        let command = Command(path: engines.aliasTool(side), args: ["ensure"])
        do {
            _ = try command.start(root: repoRoot) { [weak self] line in
                self?.lastBanner = line
            } onExit: { [weak self] _ in self?.ensuring.remove(side) }
        } catch {
            ensuring.remove(side)
            lastBanner = error.localizedDescription
        }
    }

    private func removeAlias(_ side: Side, sync: Bool = false) {
        let toolPath = engines.aliasTool(side)
        guard FileManager.default.isExecutableFile(atPath: toolPath) else { return }
        if sync {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: toolPath)
            process.arguments = ["remove"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            if (try? process.run()) != nil { process.waitUntilExit() }
            return
        }
        guard !removingAliases.contains(side), Date() >= nextRemoveAlias[side, default: .distantPast] else { return }
        removingAliases.insert(side)
        nextRemoveAlias[side] = Date().addingTimeInterval(6)
        let command = Command(path: toolPath, args: ["remove"])
        do {
            _ = try command.start(root: repoRoot) { _ in } onExit: { [weak self] _ in
                self?.removingAliases.remove(side)
            }
        } catch {
            removingAliases.remove(side)
        }
    }

    private func shutdown() {
        guard !quitting else { return }
        quitting = true
        pendingReconcile?.cancel()
        pendingReconcile = nil
        wakeRefreshTask?.cancel()
        wakeRefreshTask = nil
        halWatcher.stop()
        if let pendingSettings { pendingSettings.cancel(); saveSettings() }
        pollTimer?.invalidate()
        for model in OptionalModel.allCases { models.cancel(model) }
        studio.cancel()
        studio.stopPlayback()
        mic.stop("Off", sync: true)
        speaker.stop("Off", sync: true)
        for side in Side.allCases {
            let hasAlias = side == .mic ? snapshot.hasCrispMicAlias : snapshot.hasCrispSpeakerAlias
            if !snapshot.hasCrispDriver || hasAlias {
                removeAlias(side, sync: true)
            }
        }
    }

    func showSettings() {
        launchAtLogin = Self.loginEnabled(launchAgentURL)
        refreshAssets()
        models.refreshSizes()
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: CrispSettings(controller: self)))
            window.title = "Crisp Local Settings"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    func refreshAssets() {
        let directory = URL(fileURLWithPath: repoRoot + "/audio/live-accent/references")
        let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        func files(_ extensions: [String], including paths: [String]) -> [String] {
            var result = entries.filter { extensions.contains($0.pathExtension.lowercased()) }.map(\.path).sorted()
            for path in paths where !path.isEmpty && !result.contains(path) { result.append(path) }
            return result
        }
        let voicesDir = URL(fileURLWithPath: repoRoot + "/data/voices")
        let localVoices = ((try? FileManager.default.contentsOfDirectory(at: voicesDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "wav" }
            .map(\.path)
            .sorted()
        let enrolledVoice = crispDir.appendingPathComponent("my_voice_ref.wav").path
        var voiceCandidates: [String] = []
        if FileManager.default.isReadableFile(atPath: enrolledVoice) { voiceCandidates.append(enrolledVoice) }
        voiceCandidates += localVoices
        voiceCandidates.append(settings.voice)
        references = files(["wav"], including: [settings.target])
        voices = files([], including: voiceCandidates)
        adapters = files(["pt", "safetensors"], including: [settings.lora])
    }

    var canEnrollFromLastTest: Bool {
        engines.hasCloneAccent && !studio.busy && FileManager.default.isReadableFile(atPath: crispDir.appendingPathComponent("studio-test/original.wav").path)
    }

    func enrollVoiceFromLastTest() {
        let src = crispDir.appendingPathComponent("studio-test/original.wav")
        let dst = crispDir.appendingPathComponent("my_voice_ref.wav")
        let fm = FileManager.default
        guard canEnrollFromLastTest else {
            lastBanner = "Record a short Test Mic clip first."
            return
        }
        do {
            try fm.createDirectory(at: crispDir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            if let attrs = try? fm.attributesOfItem(atPath: dst.path),
               (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
                lastBanner = "Refused symlinked voice reference path."
                return
            }
            let tmp = crispDir.appendingPathComponent(".my_voice_ref.\(UUID().uuidString).tmp")
            defer { try? fm.removeItem(at: tmp) }
            try fm.copyItem(at: src, to: tmp)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
            _ = try fm.replaceItemAt(dst, withItemAt: tmp)
            settings.voice = dst.path
            refreshAssets()
            lastBanner = "Saved your voice reference (0600) for Cloned-Voice Accent."
        } catch {
            lastBanner = "Could not save voice reference: \(error.localizedDescription)"
        }
    }

    func chooseAsset(_ key: WritableKeyPath<AudioSettings, String>) {
        let panel = NSOpenPanel()
        if key == \.lora {
            panel.allowedContentTypes = ["pt", "safetensors"].compactMap { UTType(filenameExtension: $0) }
        } else { panel.allowedContentTypes = [.wav] }
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            settings[keyPath: key] = url.path
            refreshAssets()
        }
    }

    static func legacyLoginMatches(_ url: URL, executable: String?) -> Bool {
        guard let executable, let data = try? Data(contentsOf: url),
              let item = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return false }
        return item["RunAtLoad"] as? Bool == true && item["ProgramArguments"] as? [String] == [executable]
    }

    private static func loginEnabled(_ legacy: URL) -> Bool {
        SMAppService.mainApp.status == .enabled || legacyLoginMatches(legacy, executable: Bundle.main.executableURL?.path)
    }

    func setLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        defer { launchAtLogin = Self.loginEnabled(launchAgentURL) }
        do {
            if enabled && service.status != .requiresApproval { try service.register() }
            if enabled && service.status == .requiresApproval {
                lastBanner = "Allow Crisp Local in System Settings → General → Login Items."
                SMAppService.openSystemSettingsLoginItems()
                return
            }
            if !enabled && [.enabled, .requiresApproval].contains(service.status) { try service.unregister() }
            if FileManager.default.fileExists(atPath: launchAgentURL.path) {
                try FileManager.default.removeItem(at: launchAgentURL)
            }
        } catch { lastBanner = error.localizedDescription }
    }

    static func driverCommand(_ path: String) -> Command {
        // Keep spaces, quotes and shell metacharacters out of the script.
        let script = """
        on run argv
            do shell script (quoted form of (item 1 of argv)) with administrator privileges
        end run
        """
        return Command(path: "/usr/bin/osascript", args: ["-e", script, path])
    }

    static func installFailure(_ code: Int32, _ message: String) -> String? {
        guard code != 0, !message.contains("(-128)") else { return nil }
        return message.isEmpty ? "Driver installation failed." : message
    }

    func installDriver() {
        guard !installingDriver else { return }
        let path = engines.driverInstaller
        guard FileManager.default.isExecutableFile(atPath: path) else {
            lastBanner = "Missing installer at " + path
            return
        }
        let command = Self.driverCommand(path)
        installingDriver = true
        var failure = ""
        do {
            _ = try command.start(root: repoRoot) { line in
                failure += line + "\n"
            } onExit: { [weak self] code in
                guard let self else { return }
                if code == 0 {
                    self.loadingDriver = true
                    self.reconcile()
                    // coreaudiod restarts asynchronously after install; poll for up to 5 s
                    // instead of leaving the UI stuck on "Restart Mac".
                    Task { @MainActor [weak self] in
                        defer {
                            self?.installingDriver = false
                            self?.loadingDriver = false
                            self?.reconcile()
                        }
                        let deadline = ContinuousClock.now + .seconds(5)
                        while let self, !self.snapshot.hasCrispDriver, ContinuousClock.now < deadline {
                            self.refreshSnapshotNow()
                            if self.snapshot.hasCrispDriver { break }
                            try? await Task.sleep(until: min(deadline, .now + .milliseconds(300)), clock: .continuous)
                        }
                    }
                } else {
                    self.installingDriver = false
                    if let message = Self.installFailure(code, failure) { self.lastBanner = message }
                }
            }
        } catch {
            installingDriver = false
            lastBanner = error.localizedDescription
        }
    }

    func record() {
        refreshSnapshotNow()
        guard !studio.busy else { return }
        if snapshot.crispMicInUse || snapshot.crispSpeakerInUse {
            lastBanner = "Finish your call before recording a mic test."
            return
        }
        previewMic = false
        studio.record(root: repoRoot, settings: effectiveSettings, device: resolved(.mic), directory: crispDir)
    }
}
