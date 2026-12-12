import AppKit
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
            sliderOnlyCheck.micMix.strength = settings.micMix.strength
            sliderOnlyCheck.speakerMix.strength = settings.speakerMix.strength
            sliderOnlyCheck.attenuation = settings.attenuation
            sliderOnlyCheck.preservation = settings.preservation
            pendingReconcile?.cancel()
            if sliderOnlyCheck == settings {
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
    @Published private(set) var launchAtLogin: Bool
    @Published private(set) var references: [String] = []
    @Published private(set) var voices: [String] = []
    @Published private(set) var adapters: [String] = []
    let mic, speaker: AudioBridge
    let studio = Studio()
    let engines: Engines
    let models: ModelManager
    private let prefsFile, launchAgentURL, crispLocalDir: URL
    private var pollTimer: Timer?
    private var settingsWindow: NSWindow?
    private var pendingSettings: Task<Void, Never>?
    private var pendingReconcile: Task<Void, Never>?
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
        prefsFile = support.appendingPathComponent("Crisp Audio Setup/devices.json")
        crispLocalDir = support.appendingPathComponent("CrispLocal", isDirectory: true)
        launchAgentURL = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/app.crisp-local.menubar.plist")
        launchAtLogin = fm.fileExists(atPath: launchAgentURL.path)
        engines = Engines(root: root)
        models = ModelManager(directory: crispLocalDir, root: root)
        mic = AudioBridge(.mic, root: root)
        speaker = AudioBridge(.speaker, root: root)
        var saved = AudioSettings.load(prefsFile, root: root)
        if !engines.hasAccentRuntime { saved.disable(saved.mode.model) }
        if !engines.hasSpeakerGate || !engines.hasAccentRuntime { saved.disable(.speakerGate) }
        if saved.backend == .werman && !engines.hasWerman { saved.backend = .deepFilter }
        if saved.backend == .bvc && !engines.hasBVC { saved.backend = .deepFilter }
        settings = saved
        snapshot = CoreAudioMonitor.snapshot(excludingPIDs: [])
        models.onDelete = { [weak self] model in self?.settings.disable(model) }
        models.beforeClearRecordings = { [weak self] in self?.studio.discardRecordings() }
        studio.recordingsChanged = { [weak self] in self?.models.refreshSizes() }
        refreshAssets()
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.sleeping = true
                self?.mic.stop("Off")
                self?.speaker.stop("Off")
            }
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.sleeping = false
                self?.tick()
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.shutdown() }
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
        let current = CoreAudioMonitor.snapshot(excludingPIDs: Set([mic.pid, speaker.pid].compactMap { $0 }))
        if current != snapshot { snapshot = current }
        reconcile()
    }

    private func reconcile() {
        guard !sleeping, !quitting else { return }
        let settings = effectiveSettings
        for bridge in [mic, speaker] {
            let side = bridge.side
            guard installed(side) else {
                bridge.stop(onDisk(side) ? "Restart Mac to finish setup" : "Set up in Settings")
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
            bridge.reconcile(engines.pipeline(settings, side: side, device: device, native: snapshot.hasCrispDriver),
                             enabled: settings.enabled(side), needed: active || preview || !settings.autoDetect,
                             app: preview ? "Mic preview" : names.first,
                             mix: engines.supportsMix(settings, side) ? settings.mix(side) : nil)
        }
    }

    // A saved optional route must not start a downloader on launch or
    // interrupt a call while weights are unavailable.
    private var effectiveSettings: AudioSettings {
        var result = settings
        if !models.installed(result.mode.model) { result.disable(result.mode.model) }
        if !models.installed(.speakerGate) { result.disable(.speakerGate) }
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
        refreshAssets()
        models.refreshSizes()
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: CrispSettings(controller: self)))
            window.title = "Crisp Settings"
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
        references = files(["wav"], including: [settings.target])
        voices = files([], including: localVoices + [settings.voice])
        adapters = files(["pt", "safetensors"], including: [settings.lora])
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

    func setLogin(_ enabled: Bool) {
        do {
            if enabled {
                let item: [String: Any] = ["Label": "app.crisp-local.menubar", "RunAtLoad": true,
                                           "ProgramArguments": [Bundle.main.executableURL!.path]]
                try FileManager.default.createDirectory(at: launchAgentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try PropertyListSerialization.data(fromPropertyList: item, format: .xml, options: 0)
                    .write(to: launchAgentURL, options: .atomic)
            } else {
                try FileManager.default.removeItem(at: launchAgentURL)
            }
            launchAtLogin = enabled
        } catch { lastBanner = error.localizedDescription }
    }

    func installDriver() {
        guard !installingDriver else { return }
        let path = engines.driverInstaller
        guard FileManager.default.isExecutableFile(atPath: path) else {
            lastBanner = "Missing installer at " + path
            return
        }
        // Pass the path as data, including spaces, quotes or backslashes.
        let script = """
        on run argv
            do shell script (quoted form of (item 1 of argv)) with administrator privileges
        end run
        """
        let command = Command(path: "/usr/bin/osascript", args: ["-e", script, path])
        installingDriver = true
        var failure = ""
        do {
            _ = try command.start(root: repoRoot) { line in
                failure += line + "\n"
            } onExit: { [weak self] code in
                guard let self else { return }
                self.installingDriver = false
                if code == 0 { self.tick() }
                else if !failure.contains("(-128)") {
                    self.lastBanner = failure.isEmpty ? "Driver installation failed." : failure
                }
            }
        } catch {
            installingDriver = false
            lastBanner = error.localizedDescription
        }
    }

    func record() {
        studio.record(root: repoRoot, settings: effectiveSettings, device: resolved(.mic), directory: crispLocalDir)
    }
}
