import AVFoundation
// Offline checks by default. CRISP_TEST_VIRTUAL_IO=1 also exercises the installed hidden HAL endpoints.
import AppKit
import CoreAudio
import Foundation
import Combine

// Intercept every request, including redirects/fallbacks. No network or user cache.
private class FixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let name = url.lastPathComponent
        let status = name == "campplus_cn_common.bin" ? 503 : 200
        let body = Data(name.utf8)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Length": String(body.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class StalledConfig: FixtureProtocol, @unchecked Sendable {
    override func startLoading() {
        if request.url?.pathExtension != "yml" { super.startLoading() }
    }
}

@main
struct RoutingTests {
    static func fixture(_ uid: String, alive: Bool = true, inRate: Int = 48000, outRate: Int = 48000) -> AudioDeviceInfo {
        AudioDeviceInfo(id: 1, uid: uid, name: "Fixture",
                        transport: uid.hasPrefix("app.crisp-local.driver.") ? kAudioDeviceTransportTypeVirtual : kAudioDeviceTransportTypeBuiltIn,
                        inChannels: 2, outChannels: 2, inRate: inRate, outRate: outRate,
                        isDefaultInput: false, isDefaultOutput: false, isAlive: alive)
    }

    @MainActor static func main() async throws {
        try testFileCleaner(library: Bundle.main.privateFrameworksURL!, resources: Bundle.main.resourceURL!)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try testBundle(scratch)
        try testWAVExport(scratch)
        try await testStorage(scratch)
        try await testStandalone(scratch)
        try await testBridge(scratch)
        testContrast()
        if ProcessInfo.processInfo.environment["CRISP_TEST_VIRTUAL_IO"] == "1" {
            try await testVirtualIO()
        }
        let uids = ["mic", "mic-sink", "speaker", "speaker-tap"].map { "app.crisp-local.driver." + $0 }
        let legacy = [fixture("BlackHole2ch_UID"), fixture("BlackHole16ch_UID")]
        let all = uids.map { fixture($0) } + legacy
        let helpers: [String: AudioDeviceID] = [uids[1]: 2, uids[3]: 4]
        precondition(CoreAudioMonitor.includingHelpers([1, 3]) { helpers[$0] ?? 0 } == [1, 3, 2, 4])
        precondition(CoreAudioMonitor.includingHelpers([1, 2, 3, 4]) { helpers[$0] ?? 0 } == [1, 2, 3, 4])
        precondition(CoreAudioMonitor.includingHelpers([1, 3]) { _ in 0 } == [1, 3])
        precondition(all.prefix(4).allSatisfy { !$0.isEligibleMic && !$0.isEligibleSpeaker })
        // Bluetooth HFP (8 kHz) and Hi-Res USB DACs (192 kHz) must both remain eligible.
        precondition(fixture("bt-hfp", inRate: 8000, outRate: 8000).isEligibleMic)
        precondition(fixture("bt-hfp", inRate: 8000, outRate: 8000).isEligibleSpeaker)
        precondition(fixture("hires-dac", inRate: 192000, outRate: 192000).isEligibleMic)
        precondition(fixture("hires-dac", inRate: 192000, outRate: 192000).isEligibleSpeaker)
        precondition(CoreAudioMonitor.isVirtualSpeakerUID(CoreAudioMonitor.crispDriverSpeakerUID))
        precondition(CoreAudioMonitor.isVirtualSpeakerUID(CoreAudioMonitor.crispSpeakerAliasUID))
        precondition(!CoreAudioMonitor.isVirtualSpeakerUID("physical-speaker"))
        precondition(CoreAudioMonitor.driverLoaded(all))
        precondition(!CoreAudioMonitor.driverLoaded(legacy))
        for uid in uids {
            let partial = all.filter { $0.uid != uid }
            precondition(!CoreAudioMonitor.driverLoaded(partial))
            precondition(!CoreAudioMonitor.driverLoaded(partial + [fixture(uid, alive: false)]))
        }

        let engines = Engines(root: FileManager.default.currentDirectoryPath)
        let physical = fixture("physical")
        for native in [true, false] {
            var settings = AudioSettings()
            settings.speakerMix = Mix(focus: true)
            precondition(!settings.mix(.speaker).focus)
            let sink = native ? "Crisp Mic Sink" : "BlackHole 2ch"
            let tap = native ? "Crisp Speaker Tap" : "BlackHole 16ch"
            let sinkUID = native ? uids[1] : "BlackHole2ch_UID"
            let tapUID = native ? uids[3] : "BlackHole16ch_UID"
            for mode in [nil, AccentMode.fast, .cloneAccent] {
                settings.micAccent = mode != nil
                settings.speakerAccent = mode != nil
                if let mode { settings.mode = mode }
                for side in Side.allCases {
                    let route = engines.pipeline(settings, side: side, device: physical, native: native)
                    let args = route.command.args
                    let byUID = engines.hasNativeDF && mode == nil
                    precondition(args[args.firstIndex(of: "--in-device")! + 1] == (side == .mic ? (byUID ? physical.uid : "Fixture") : (byUID ? tapUID : tap)))
                    precondition(args[args.firstIndex(of: "--out-device")! + 1] == (side == .mic ? (byUID ? sinkUID : sink) : (byUID ? physical.uid : "Fixture")))
                    precondition(route.virtualUID == (side == .mic ? sinkUID : tapUID))
                    if mode == .cloneAccent {
                        precondition(route.command.path.hasSuffix("/crisp-clone-accent"))
                        precondition(route.signalBypass)
                        if side == .speaker {
                            // Never clone remote callers into the user's own enrolled voice.
                            precondition(args.contains("--preserve-caller-voice"))
                            precondition(!args.contains("--voice-ref"))
                        }
                    }
                }
            }
            settings.micAccent = false
            settings.backend = .werman
            let args = engines.pipeline(settings, side: .mic, device: physical, native: native).command.args
            precondition(args[args.firstIndex(of: "--sink")! + 1] == sinkUID)
        }
        print("PASS complete, partial, offline, coinstalled devices, DF, accent, Werman and bypass UIDs")
    }

    @MainActor static func testVirtualIO() async throws {
        let snapshot = CoreAudioMonitor.snapshot(excludingPIDs: [])
        precondition(snapshot.hasCrispDriver && !snapshot.crispMicInUse && !snapshot.crispSpeakerInUse,
                     "Requires an idle installed Crisp driver")
        let root = Engines.runtimeRoot()
        let engines = Engines(root: root)
        let sink = fixture(CoreAudioMonitor.crispDriverMicSinkUID)
        let route = engines.pipeline(AudioSettings(), side: .speaker, device: sink, native: true)
        precondition(route.command.args.contains(CoreAudioMonitor.crispDriverSpeakerTapUID))
        precondition(route.command.args.contains(sink.uid))
        let bridge = AudioBridge(.speaker, root: root)
        defer { bridge.stop("Off", sync: true) }
        var pid: pid_t?
        for bypass in [false, true, false] {
            let mix = Mix(strength: bypass ? 30 : 80, focus: false, agc: !bypass)
            bridge.reconcile(route, enabled: !bypass, needed: true, app: "Virtual test", mix: mix)
            if pid == nil { pid = bridge.pid }
            for _ in 0..<300 where !bridge.running || bridge.bypass != bypass {
                try await Task.sleep(for: .milliseconds(10))
            }
            precondition(bridge.running && bridge.bypass == bypass && bridge.pid == pid, bridge.error ?? bridge.status)
        }
        try await Task.sleep(for: .milliseconds(2200))
        precondition(bridge.running && bridge.pid == pid && -bridge.spectrum.timestamp.timeIntervalSinceNow < 1)
        bridge.stop("Off", sync: true)
        precondition(!bridge.running && bridge.pid == nil)
        print("PASS live hidden Tap → Sink, both bypass signals, updated controls and shutdown")
    }

    @MainActor static func testContrast() {
        func luminance(_ color: NSColor) -> CGFloat {
            let rgb = color.usingColorSpace(.sRGB)!
            func linear(_ v: CGFloat) -> CGFloat { v < 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
        }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
                let bg = luminance(name == .aqua ? NSColor(white: 0.93, alpha: 1) : NSColor(white: 0.23, alpha: 1))
                for color in [CrispStyle.greenColor, CrispStyle.amberColor, CrispStyle.errorColor] {
                    let fg = luminance(color)
                    let ratio = (max(fg, bg) + 0.05) / (min(fg, bg) + 0.05)
                    precondition(ratio >= 4.5, "Insufficient contrast: \(ratio)")
                }
            }
        }
        print("PASS Aqua and Dark Aqua status and error contrast")
    }

    @MainActor static func testBridge(_ scratch: URL) async throws {
        let fake = scratch.appendingPathComponent("control fixture")
        let script = #"""
        #!/bin/sh
        metric() { echo "METRIC {\"inRms\":0.01,\"outRms\":0.01,\"bypass\":$1}" >&2; }
        trap 'metric true' USR1
        trap 'metric false' USR2
        metric false
        while :; do
          if read -r line; then
            echo "$line" > mix.json
          elif [ "$?" -le 1 ]; then
            exit 0
          fi
        done
        """#
        try Data(script.utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
        let route = Pipeline(command: Command(path: fake.path, args: ["--controls"]), signalBypass: true,
                             accent: false, device: "fixture", virtualUID: "sink")
        let bridge = AudioBridge(.mic, root: scratch.path)
        defer { bridge.stop("Off", sync: true) }
        var mix = Mix()
        func update(_ enabled: Bool) {
            bridge.reconcile(route, enabled: enabled, needed: true, app: "Mic preview", mix: mix)
        }
        update(true)
        let pid = bridge.pid
        update(false)
        for _ in 0..<150 where !bridge.bypass { try await Task.sleep(for: .milliseconds(10)) }
        precondition(bridge.running && bridge.bypass && bridge.pid == pid)
        mix = Mix(strength: 55, focus: false, agc: false)
        update(true)
        let file = scratch.appendingPathComponent("mix.json")
        for _ in 0..<150 where bridge.bypass || !FileManager.default.fileExists(atPath: file.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let received = try JSONDecoder().decode(Mix.self, from: Data(contentsOf: file))
        precondition(!bridge.bypass && bridge.pid == pid && received == mix)
        bridge.reconcile(route, enabled: true, needed: false, app: nil)
        precondition(!bridge.running && bridge.pid == nil && bridge.spectrum.raster(input: true) == nil)
        print("PASS bridge startup bypass, live mix, preview shutdown and stale meter reset")
    }

    @MainActor static func testStandalone(_ scratch: URL) async throws {
        let fm = FileManager.default
        let root = scratch.appendingPathComponent("No checkout")
        let manager = ModelManager(directory: root, cacheRoots: [])
        await manager.refreshSizes().value
        for model in OptionalModel.allCases {
            manager.download(model)
            precondition(!manager.canDownload(model) && !manager.downloading)
            precondition(!Engines(root: root.path).supports(model))
        }
        let support = try manager.prepareDirectory()
        let mode = try fm.attributesOfItem(atPath: support.path)[.posixPermissions] as? NSNumber
        precondition(mode?.intValue == 0o700)
        precondition(OptionalModel.accentCloned.files.map { OptionalModel.accentCloned.source($0).lastPathComponent } == ["cfm_small.pth", "vc_wrapper.yaml"])
        precondition(OptionalModel.accentFast.files[0].name == "DiT_uvit_tat_xlsr_ema.pth")
        let installer = "/tmp/A 'quoted' $path with spaces/Contents/Resources/install-driver.sh"
        let command = CrispController.driverCommand(installer)
        precondition(command.args.last == installer && !command.args[1].contains(installer))
        precondition(command.args[1].contains("quoted form of"))
        precondition(CrispController.installFailure(1, "User canceled. (-128)") == nil)
        precondition(CrispController.installFailure(1, "bad signature") == "bad signature")
        let plist = support.appendingPathComponent("login.plist")
        let path = "/Applications/Crisp.app/Contents/MacOS/Crisp"
        let item: [String: Any] = ["ProgramArguments": [path], "RunAtLoad": true]
        try PropertyListSerialization.data(fromPropertyList: item, format: .xml, options: 0).write(to: plist)
        precondition(CrispController.legacyLoginMatches(plist, executable: path))
        precondition(!CrispController.legacyLoginMatches(plist, executable: "/moved"))
        precondition(CoreAudioMonitor.clientIDs(native: true, device: 1, alias: 2, cable: 3) == [1])
        precondition(CoreAudioMonitor.clientIDs(native: false, device: 1, alias: 0, cable: 3) == [3])
        for (bundle, name) in [("com.google.Chrome.helper", "Google Chrome"), ("us.zoom.xos", "Zoom"),
                               ("us.zoom.caphost", "Zoom"), ("com.apple.FaceTime", "FaceTime"),
                               ("com.apple.avconferenced", "FaceTime"), ("com.hnc.Discord.helper", "Discord")] {
            precondition(CoreAudioMonitor.appName(bundle: bundle, localized: "Helper") == name)
        }
        for samples in [[], [0.1], Array(repeating: Float(0.1), count: 4799), Array(repeating: 0, count: 4800)] {
            do { try AudioCapture.validateTake(samples, rate: 48000); fatalError("invalid take accepted") }
            catch is AudioCapture.TakeError {}
        }
        let samples = Array(repeating: Float(0.00005), count: 4800)
        try AudioCapture.validateTake(samples, rate: 48000)
        let denied = Studio(requestAccess: { false })
        denied.record(root: root.path, settings: AudioSettings(), device: fixture("no-device"), directory: root)
        for _ in 0..<100 where denied.busy { try await Task.sleep(for: .milliseconds(5)) }
        precondition(denied.phase == .idle && denied.error == Studio.permissionMessage)
        denied.record(root: root.path, settings: AudioSettings(), device: fixture("no-device"), directory: root)
        denied.cancel()
        await Task.yield()
        precondition(!denied.busy && denied.error == nil)
        let studio = Studio()
        let target = root.appendingPathComponent("studio-test", isDirectory: true)
        precondition(Engines.runtimeRoot() == Bundle.main.bundleURL.path)
        precondition(Engines(root: root.path).hasNativeDF)
        var settings = AudioSettings()
        let engines = Engines(root: root.path)
        let live = engines.pipeline(settings, side: .mic, device: fixture("unique"), native: true)
        settings.micMix = Mix(strength: 75, focus: false, agc: false)
        precondition(live == engines.pipeline(settings, side: .mic, device: fixture("unique"), native: true))
        precondition(live.nativeControls && live.command.args.contains("unique"))
        settings.speakerMix.strength = 1e30
        let prefs = root.appendingPathComponent("prefs.json")
        try settings.save(prefs, devices: [])
        precondition(AudioSettings.load(prefs, root: root.path).speakerMix.strength == 100)
        for cancel in [false, true, false] {
            let temp = try studio.stage(in: target)
            _ = try AudioCapture.writePCM16WAV(samples: samples, sampleRate: 48000, to: temp.appendingPathComponent("original.wav"))
            studio.processTake(root: root.path, settings: settings, folder: temp, duration: 0.1)
            if cancel { studio.interrupt() }
            for _ in 0..<500 where studio.busy { try await Task.sleep(for: .milliseconds(10)) }
            precondition(studio.phase == (cancel ? .idle : .ready), studio.error ?? studio.status)
            precondition(!fm.fileExists(atPath: temp.path))
            for file in ["original.wav", "processed.wav"] {
                let url = target.appendingPathComponent(file)
                let bytes = try Data(contentsOf: url)
                precondition(bytes.count > 44 && bytes.starts(with: "RIFF".utf8))
            }
        }
        studio.play(.processed, device: nil)
        precondition(studio.error != nil && studio.playing == nil)
        studio.play(.original, device: fixture(CoreAudioMonitor.crispDriverSpeakerUID))
        precondition(studio.error != nil && studio.playing == nil)
        try fm.removeItem(at: target)
        studio.play(.original, device: nil)
        precondition(studio.phase == .idle && studio.error != nil && studio.playing == nil)
        print("PASS standalone controls, permissions, cache gating, device identity, paired WAV publish, cancellation and missing playback")
    }

    static func testWAVExport(_ scratch: URL) throws {
        let fm = FileManager.default
        let dir = scratch.appendingPathComponent("wav-test", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let wav = dir.appendingPathComponent("original.wav")
        let samples = (0..<4800).map { Float(sin(2.0 * Double.pi * 440.0 * Double($0) / 48000.0) * 0.25) }
        let duration = try AudioCapture.writePCM16WAV(samples: samples, sampleRate: 48000, to: wav)
        precondition(abs(duration - 0.1) < 1e-6)
        let bytes = try Data(contentsOf: wav)
        precondition(bytes.count == 44 + samples.count * 2)
        precondition(String(decoding: bytes[0..<4], as: UTF8.self) == "RIFF")
        precondition(String(decoding: bytes[8..<12], as: UTF8.self) == "WAVE")
        precondition(String(decoding: bytes[12..<16], as: UTF8.self) == "fmt ")
        precondition(String(decoding: bytes[36..<40], as: UTF8.self) == "data")
        let mode = (try fm.attributesOfItem(atPath: wav.path)[.posixPermissions] as? NSNumber)?.intValue
        precondition(mode == 0o600)
        // Refuse writing through a symlink target.
        let link = dir.appendingPathComponent("link.wav")
        try fm.createSymbolicLink(at: link, withDestinationURL: wav)
        var refused = false
        do { _ = try AudioCapture.writePCM16WAV(samples: samples, sampleRate: 48000, to: link) }
        catch { refused = true }
        precondition(refused)
        // End-to-end check with real crisp-df-native --benchmark when built.
        let native = FileManager.default.currentDirectoryPath + "/audio/live-df/native/target/release/crisp-df-native"
        if fm.isExecutableFile(atPath: native) {
            let processed = dir.appendingPathComponent("processed.wav")
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: native)
            proc.arguments = ["--benchmark", "--input", wav.path, "--output", processed.path]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            proc.waitUntilExit()
            precondition(proc.terminationStatus == 0)
            let outBytes = try Data(contentsOf: processed)
            precondition(outBytes.count > 44 && String(decoding: outBytes[0..<4], as: UTF8.self) == "RIFF")
        }
        print("PASS RIFF/WAVE PCM16 export, 0600 permissions, symlink refusal and crisp-df-native --benchmark")
    }

    static func testBundle(_ scratch: URL) throws {
        let fm = FileManager.default
        let bundle = scratch.appendingPathComponent("A standalone Crisp.app")
        let checkout = scratch.appendingPathComponent("checkout")
        func executable(_ url: URL) throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: url)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        let native = checkout.appendingPathComponent("audio/live-df/native/target/release/crisp-df-native")
        let legacy = checkout.appendingPathComponent("audio/live-df/crisp-df")
        try executable(legacy)
        precondition(Engines(root: checkout.path, bundleURL: bundle).df.path == legacy.path)
        try executable(native)
        let dev = Engines(root: checkout.path, bundleURL: bundle)
        precondition(dev.df.path == native.path && dev.hasNativeDF)
        precondition(dev.aliasTool(.speaker) == checkout.path + "/audio/" + Side.speaker.aliasTool)
        precondition(dev.driverInstaller == checkout.path + "/audio/driver/install.sh")
        let helpers = bundle.appendingPathComponent("Contents/Helpers")
        let df = helpers.appendingPathComponent("crisp-df-native")
        let installer = bundle.appendingPathComponent("Contents/Resources/install-driver.sh")
        try executable(df)
        try executable(installer)
        for name in ["crisp-mic-alias", "crisp-speaker-alias"] {
            try executable(helpers.appendingPathComponent(name))
        }
        for root in ["", scratch.appendingPathComponent("missing").path, checkout.path] {
            let engines = Engines(root: root, bundleURL: bundle)
            precondition(engines.hasNativeDF && engines.df.path == df.path)
            precondition(engines.aliasTool(.mic) == helpers.path + "/crisp-mic-alias")
            precondition(engines.aliasTool(.speaker) == helpers.path + "/crisp-speaker-alias")
            precondition(engines.driverInstaller == installer.path)
            var settings = AudioSettings.load(scratch.appendingPathComponent("missing.json"), root: root)
            settings.micMix = Mix(strength: 42, focus: false, agc: false)
            let live = engines.pipeline(settings, side: .mic, device: fixture("test"), native: true)
            precondition(live.command.path == df.path && live.signalBypass)
            precondition(live.command.args.contains(CoreAudioMonitor.crispDriverMicSinkUID))
            precondition(live.launch(mix: settings.micMix, root: root).args.suffix(4) == ["--atten-lim", "42", "--no-focus", "--no-agc"])
        }
        print("PASS bundle-first DF3, alias tools, driver installer and developer fallbacks")
    }

    @MainActor static func testStorage(_ scratch: URL) async throws {
        let fm = FileManager.default
        let directory = scratch.appendingPathComponent("CrispLocal")
        let downloads = directory.appendingPathComponent("models")
        let recordings = directory.appendingPathComponent("studio-test")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureProtocol.self]
        let manager = ModelManager(directory: directory, supported: Set(OptionalModel.allCases), cacheRoots: [], configuration: configuration)
        await manager.refreshSizes().value
        precondition(!fm.fileExists(atPath: directory.path))
        precondition(manager.totalBytes == 0 && !manager.downloading)
        for model in OptionalModel.allCases { precondition(manager.state(model) == .notInstalled) }

        func write(_ file: URL, count: Int) throws {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 1, count: count).write(to: file)
        }
        let gate = downloads.appendingPathComponent("speaker-gate/campplus_cn_common.bin")
        let fast = downloads.appendingPathComponent("accent-fast")
        let recording = recordings.appendingPathComponent("take/original.wav")
        let other = directory.appendingPathComponent("keep.txt")
        let abandoned = directory.appendingPathComponent(".take-" + UUID().uuidString + "/original.wav")
        try write(abandoned, count: 7)
        try write(gate, count: 15)
        try write(recording, count: 11)
        try write(other, count: 3)
        try write(fast.appendingPathComponent(OptionalModel.accentFast.files[0].name), count: 17)
        await manager.refreshSizes().value
        precondition(manager.state(.speakerGate) == .installed(bytes: 15))
        precondition(manager.state(.accentFast) == .notInstalled)
        precondition(manager.modelBytes == 32 && manager.recordingBytes == 18 && manager.totalBytes == 50)
        var settings = AudioSettings()
        settings.backend = .speakerGate
        settings.micAccent = true
        settings.speakerAccent = true
        settings.mode = .fast
        manager.onDelete = { settings.disable($0) }
        var stopped = false
        manager.beforeClearRecordings = { stopped = fm.fileExists(atPath: recording.path) }
        manager.delete(.speakerGate)
        await manager.refreshSizes().value
        precondition(settings.backend == .deepFilter && settings.micAccent && settings.speakerAccent)
        precondition(!fm.fileExists(atPath: gate.path) && manager.state(.speakerGate) == .notInstalled)
        manager.clearTestRecordings()
        precondition(!fm.fileExists(atPath: abandoned.path))
        precondition(stopped && manager.recordingBytes == 0 && !fm.fileExists(atPath: recordings.path))

        func settle() async throws {
            for _ in 0..<300 where manager.downloading { try await Task.sleep(for: .milliseconds(10)) }
            precondition(!manager.downloading)
            await manager.refreshSizes().value
        }
        manager.download(.accentFast)
        guard case .downloading(0, _) = manager.state(.accentFast) else { fatalError("Missing initial progress") }
        manager.cancel(.accentFast)
        precondition(!fm.fileExists(atPath: fast.path) && manager.state(.accentFast) == .notInstalled)
        var progress = [Double]()
        let observer = manager.$states.sink { states in
            if case let .downloading(value, detail) = states[.accentFast] {
                precondition((0...1).contains(value) && detail.contains("MB") && detail.contains("%"))
                progress.append(value)
            }
        }
        manager.download(.accentFast)
        manager.download(.speakerGate)
        manager.download(.accentCloned)
        try await settle()
        observer.cancel()
        guard case .failed(let reason) = manager.state(.speakerGate) else { fatalError("HTTP error accepted") }
        precondition(reason.contains("503") && !fm.fileExists(atPath: gate.deletingLastPathComponent().path))
        precondition(progress.contains { $0 > 0 && $0 < 1 })
        for model in [OptionalModel.accentFast, .accentCloned] {
            precondition(manager.installed(model))
            let folder = downloads.appendingPathComponent(model.id)
            let names = try fm.contentsOfDirectory(atPath: folder.path)
            precondition(Set(names) == Set(model.files.map(\.name)))
        }
        try write(recording, count: 27)
        await manager.refreshSizes().value
        manager.download(.speakerGate)
        manager.clearAllModels()
        try await settle()
        precondition(!settings.micAccent && !settings.speakerAccent && manager.totalBytes == 0)
        precondition(!fm.fileExists(atPath: recordings.path) && fm.fileExists(atPath: other.path))
        for model in OptionalModel.allCases {
            precondition(manager.state(model) == .notInstalled)
            precondition(!fm.fileExists(atPath: downloads.appendingPathComponent(model.id).path))
        }
        let cache = scratch.appendingPathComponent("hf")
        let shared = cache.appendingPathComponent("models--funasr--campplus/snapshots/abc/campplus_cn_common.bin")
        try write(shared, count: 33)
        let cached = ModelManager(directory: directory, supported: Set(OptionalModel.allCases), cacheRoots: [cache], configuration: configuration)
        await cached.refreshSizes().value
        cached.download(.speakerGate)
        precondition(cached.isExternal(.speakerGate) && !cached.downloading && cached.totalBytes == 0)
        cached.clearAllModels()
        await cached.refreshSizes().value
        precondition(fm.fileExists(atPath: shared.path) && cached.installed(.speakerGate))

        configuration.protocolClasses = [StalledConfig.self]
        let stalled = ModelManager(directory: directory, supported: Set(OptionalModel.allCases), cacheRoots: [], configuration: configuration)
        await stalled.refreshSizes().value
        stalled.download(.accentFast)
        let weights = fast.appendingPathComponent(OptionalModel.accentFast.files[0].name)
        for _ in 0..<300 {
            if fm.fileExists(atPath: weights.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(fm.fileExists(atPath: weights.path) && stalled.downloading)
        await stalled.refreshSizes().value
        guard case .downloading = stalled.state(.accentFast) else { fatalError("Scan interrupted transfer") }
        stalled.cancel(.accentFast)
        precondition(!fm.fileExists(atPath: fast.path) && stalled.totalBytes == 0)

        // A replaced storage parent must never redirect cleanup to an external directory.
        let outside = scratch.appendingPathComponent("outside")
        let protected = outside.appendingPathComponent("speaker-gate/keep.bin")
        try write(protected, count: 13)
        try fm.removeItem(at: downloads)
        try fm.createSymbolicLink(at: downloads, withDestinationURL: outside)
        stalled.clearAllModels()
        await stalled.refreshSizes().value
        precondition(stalled.storageError != nil && fm.fileExists(atPath: protected.path))
        print("PASS offline model scan, progress, retry, HTTP errors, cancellation, settings reset and safe cleanup")
    }
}

private func testFileCleaner(library: URL, resources: URL) throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let input = dir.appendingPathComponent("source.wav")
    let output = dir.appendingPathComponent("clean.wav")
    let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100 + 147)!
    buffer.frameLength = buffer.frameCapacity
    var seed: UInt32 = 123
    for i in 0..<Int(buffer.frameLength) {
        seed = seed &* 1664525 &+ 1013904223
        let sample = Float(seed) / Float(UInt32.max) * 0.2 - 0.1
        buffer.floatChannelData![0][i] = sample
        buffer.floatChannelData![1][i] = sample
    }
    var settings = format.settings
    settings[AVLinearPCMIsNonInterleaved] = false
    try AVAudioFile(forWriting: input, settings: settings).write(from: buffer)
    let original = try Data(contentsOf: input)
    func run(_ destination: URL) throws {
        try FileCleaner.clean(input, to: destination, library: library, resources: resources)
    }
    try run(output)
    let wav = try AVAudioFile(forReading: output)
    precondition(wav.processingFormat.sampleRate == 48000 && wav.processingFormat.channelCount == 1)
    precondition(abs(wav.length - 48160) <= 1, "Unexpected duration: \(wav.length)")
    let cleaned = AVAudioPCMBuffer(pcmFormat: wav.processingFormat, frameCapacity: UInt32(wav.length))!
    try wav.read(into: cleaned)
    let samples = UnsafeBufferPointer(start: cleaned.floatChannelData![0], count: Int(cleaned.frameLength))
    let rms = sqrt(samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(samples.count))
    precondition(rms > 0 && rms < 0.04, "Unexpected residual noise: \(rms)")
    for url in [input, output] {
        do { try run(url); fatalError("Overwrote an existing file") }
        catch is FileCleaner.Failure {}
    }
    let after = try Data(contentsOf: input)
    precondition(original == after)
    let tiny = dir.appendingPathComponent("short.wav")
    let target = dir.appendingPathComponent("short-clean.wav")
    try Data("invalid".utf8).write(to: tiny)
    do {
        try FileCleaner.clean(tiny, to: target, library: library, resources: resources)
        fatalError("Invalid input accepted")
    } catch is FileCleaner.Failure {}
    precondition(!FileManager.default.fileExists(atPath: target.path))
    buffer.frameLength = 147
    try AVAudioFile(forWriting: tiny, settings: settings).write(from: buffer)
    try FileCleaner.clean(tiny, to: target, library: library, resources: resources)
    let short = try AVAudioFile(forReading: target)
    precondition(abs(short.length - 160) <= 1)
    print("File cleaner passed: \(samples.count) frames, residual RMS \(rms)")
}
