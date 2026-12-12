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
    @Published private(set) var launchAtLogin: Bool
    @Published private(set) var references: [String] = []
    @Published private(set) var voices: [String] = []
    @Published private(set) var adapters: [String] = []
    let mic, speaker: AudioBridge
    let studio = Studio()
    let engines: Engines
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
        let bundle = Bundle.main
        let root = (bundle.object(forInfoDictionaryKey: "CrispRepoRoot") as? String)
            ?? bundle.bundleURL.deletingLastPathComponent().path
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        prefsFile = support.appendingPathComponent("Crisp Audio Setup/devices.json")
        crispLocalDir = support.appendingPathComponent("CrispLocal", isDirectory: true)
        launchAgentURL = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/app.crisp-local.menubar.plist")
        launchAtLogin = fm.fileExists(atPath: launchAgentURL.path)
        engines = Engines(root: root)
        mic = AudioBridge(.mic, root: root)
        speaker = AudioBridge(.speaker, root: root)
        settings = AudioSettings.load(prefsFile, root: root)
        snapshot = CoreAudioMonitor.snapshot(excludingPIDs: [])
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

    private func ensureAlias(_ side: Side) {
        guard !snapshot.hasCrispDriver, !ensuring.contains(side), Date() >= nextEnsure[side, default: .distantPast] else { return }
        ensuring.insert(side)
        nextEnsure[side] = Date().addingTimeInterval(6)
        let command = Command(path: repoRoot + "/audio/" + side.aliasTool, args: ["ensure"])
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
        let toolPath = repoRoot + "/audio/" + side.aliasTool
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
        let path = repoRoot + "/audio/driver/install.sh"
        guard FileManager.default.isExecutableFile(atPath: path) else {
            lastBanner = "Missing installer at " + path
            return
        }
        for side in Side.allCases {
            removeAlias(side, sync: true)
        }
        let escaped = path.replacingOccurrences(of: "\\", with: "\\\\")
                          .replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
        tell application "Terminal"
            activate
            do script (quoted form of "\(escaped)")
        end tell
        """
        var problem: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&problem)
        if let problem { lastBanner = problem[NSAppleScript.errorMessage] as? String ?? problem.description }
    }

    func record() {
        studio.record(root: repoRoot, settings: settings, device: resolved(.mic), directory: crispLocalDir)
    }
}
