// Offline routing checks. The fixtures never start helpers or open audio devices.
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
        let missing = ["cfm_model.pth", "config_v2.yaml"].contains(name)
        let status = missing ? 404 : name == "campplus_cn_common.bin" ? 503 : 200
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
    static func fixture(_ uid: String, alive: Bool = true) -> AudioDeviceInfo {
        AudioDeviceInfo(id: 1, uid: uid, name: "Fixture",
                        transport: uid.hasPrefix("app.crisp-local.driver.") ? kAudioDeviceTransportTypeVirtual : kAudioDeviceTransportTypeBuiltIn,
                        inChannels: 2, outChannels: 2, inRate: 48000, outRate: 48000,
                        isDefaultInput: false, isDefaultOutput: false, isAlive: alive)
    }

    @MainActor static func main() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try testBundle(scratch)
        try await testStorage(scratch)
        let uids = ["mic", "mic-sink", "speaker", "speaker-tap"].map { "app.crisp-local.driver." + $0 }
        let legacy = [fixture("BlackHole2ch_UID"), fixture("BlackHole16ch_UID")]
        let all = uids.map { fixture($0) } + legacy
        let helpers: [String: AudioDeviceID] = [uids[1]: 2, uids[3]: 4]
        precondition(CoreAudioMonitor.includingHelpers([1, 3]) { helpers[$0] ?? 0 } == [1, 3, 2, 4])
        precondition(CoreAudioMonitor.includingHelpers([1, 2, 3, 4]) { helpers[$0] ?? 0 } == [1, 2, 3, 4])
        precondition(CoreAudioMonitor.includingHelpers([1, 3]) { _ in 0 } == [1, 3])
        precondition(all.prefix(4).allSatisfy { !$0.isEligibleMic && !$0.isEligibleSpeaker })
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
                    let byUID = native && engines.hasNativeDF && mode == nil
                    precondition(args[args.firstIndex(of: "--in-device")! + 1] == (side == .mic ? "Fixture" : (byUID ? tapUID : tap)))
                    precondition(args[args.firstIndex(of: "--out-device")! + 1] == (side == .mic ? (byUID ? sinkUID : sink) : "Fixture"))
                    precondition(route.virtualUID == (side == .mic ? sinkUID : tapUID))
                }
            }
            settings.micAccent = false
            settings.backend = .werman
            let args = engines.pipeline(settings, side: .mic, device: physical, native: native).command.args
            precondition(args[args.firstIndex(of: "--sink")! + 1] == sinkUID)
        }
        print("PASS complete, partial, offline, coinstalled devices, DF, accent, Werman and bypass UIDs")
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
            precondition(live.command.args.suffix(4) == ["--atten-lim", "42", "--no-focus", "--no-agc"])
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
        let manager = ModelManager(directory: directory, cacheRoots: [], configuration: configuration)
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
        try write(gate, count: 15)
        try write(recording, count: 11)
        try write(other, count: 3)
        try write(fast.appendingPathComponent(OptionalModel.accentFast.files[0].name), count: 17)
        await manager.refreshSizes().value
        precondition(manager.state(.speakerGate) == .installed(bytes: 15))
        precondition(manager.state(.accentFast) == .notInstalled)
        precondition(manager.modelBytes == 32 && manager.recordingBytes == 11 && manager.totalBytes == 43)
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
        let cached = ModelManager(directory: directory, cacheRoots: [cache], configuration: configuration)
        await cached.refreshSizes().value
        cached.download(.speakerGate)
        precondition(cached.isExternal(.speakerGate) && !cached.downloading && cached.totalBytes == 0)
        cached.clearAllModels()
        await cached.refreshSizes().value
        precondition(fm.fileExists(atPath: shared.path) && cached.installed(.speakerGate))

        configuration.protocolClasses = [StalledConfig.self]
        let stalled = ModelManager(directory: directory, cacheRoots: [], configuration: configuration)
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
