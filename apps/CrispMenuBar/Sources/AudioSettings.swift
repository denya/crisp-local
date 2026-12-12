import Foundation

enum Side: CaseIterable {
    case mic, speaker
    var title: String { self == .mic ? "Microphone" : "Speaker" }
    var direction: String { self == .mic ? "Input" : "Output" }
    var symbol: String { self == .mic ? "mic.fill" : "speaker.wave.2.fill" }
    var channels: String { self == .mic ? "2ch" : "16ch" }
    var cable: String { "BlackHole " + channels }
    var uid: String { self == .mic ? CoreAudioMonitor.blackHole2chUID : CoreAudioMonitor.blackHole16chUID }
    var aliasTool: String { self == .mic ? "live-mic/.build/crisp-mic-alias" : "live-speaker/.build/crisp-speaker-alias" }
}

enum Backend: String, Codable {
    case deepFilter = "DeepFilterNet3"
    case werman = "Werman"
    case bvc = "Personal-Voice BVC"
}

enum AccentMode: String, CaseIterable, Codable {
    case v2 = "v2-accent", fast, clarity
    var label: String {
        switch self {
        case .v2: "v2 Cloned Voice + Accent"
        case .fast: "Fast Streaming"
        case .clarity: "Clarity"
        }
    }
}

struct AudioSettings: Codable, Equatable {
    var micUID = "auto", speakerUID = "auto"
    var micEnabled = true, speakerEnabled = true
    var autoDetect = true
    var focus = true, agc = true
    var attenuation = 100.0
    var backend = Backend.deepFilter
    var micAccent = false, speakerAccent = false
    var mode = AccentMode.v2
    var target = "", voice = "", lora = ""
    var preservation = 0.70

    func enabled(_ side: Side) -> Bool { side == .mic ? micEnabled : speakerEnabled }
    func accent(_ side: Side) -> Bool { side == .mic ? micAccent : speakerAccent }
    func uid(_ side: Side) -> String { side == .mic ? micUID : speakerUID }

    var accentArguments: [String] {
        var args = ["--preset", mode.rawValue, "--voice-preserve", String(preservation)]
        if !target.isEmpty { args += ["--ref", target] }
        if mode == .v2 && !voice.isEmpty { args += ["--voice-ref", voice] }
        if !lora.isEmpty { args += ["--lora", lora] }
        return args
    }

    // Keep devices.json compatible with the standalone audio chooser. The old
    // "enabled" flags controlled device visibility, not noise cancellation.
    static func load(_ file: URL, root: String) -> Self {
        let data = try? Data(contentsOf: file)
        let dict = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let stored = dict["menuAudio"] as? [String: Any]
        var s = AudioSettings()
        if let stored, let encoded = try? JSONSerialization.data(withJSONObject: stored),
           let saved = try? JSONDecoder().decode(Self.self, from: encoded) {
            s = saved
        } else {
            s.autoDetect = dict["menuAutoDetect"] as? Bool ?? true
            s.target = dict["accentRefPath"] as? String ?? ""
            s.lora = dict["accentLoraPath"] as? String ?? ""
            s.preservation = dict["accentVoicePreserve"] as? Double ?? 0.7
            let voice = root + "/data/voiceink/demo/denis_voice_ref.wav"
            if FileManager.default.fileExists(atPath: voice) { s.voice = voice }
        }
        s.micUID = (dict["mic"] as? [String: Any])?["uid"] as? String ?? "auto"
        s.speakerUID = (dict["speaker"] as? [String: Any])?["uid"] as? String ?? "auto"
        s.attenuation = min(100, max(20, s.attenuation))
        s.preservation = min(1, max(0, s.preservation))
        return s
    }

    func save(_ file: URL, devices: [AudioDeviceInfo]) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        var dict: [String: Any] = [:]
        if fm.fileExists(atPath: file.path) {
            dict = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] ?? [:]
        }
        dict["menuAudio"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(self))
        dict["menuAutoDetect"] = autoDetect
        dict["micMode"] = backend == .werman ? "room-focus" : "deepfilter3"
        dict["speakerAccent"] = speakerAccent ? mode.rawValue : "deepfilter3"
        dict["accentRefPath"] = target
        dict["accentVoicePreserve"] = preservation
        dict["accentLoraPath"] = lora
        for (key, uid) in [("mic", micUID), ("speaker", speakerUID)] {
            if uid == "auto" { dict.removeValue(forKey: key) }
            else if let device = devices.first(where: { $0.uid == uid }) {
                dict[key] = ["uid": uid, "name": device.name]
            }
        }
        try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
            .write(to: file, options: .atomic)
    }
}

struct Engine {
    let path: String
    let prefix: [String]
    let signalBypass: Bool
    let gainOn, gainOff: Bool

    init(root: String, name: String) {
        let folder = root + "/audio/live-" + name
        let python = folder + "/.venv/bin/python"
        let script = folder + "/engine.py"
        // The optional Rust wrapper predates telemetry, AGC and signal control.
        // Prefer the upgraded Python implementation when that binary shadows it.
        let usePython = FileManager.default.isExecutableFile(atPath: python)
        let shadowed = name == "df" && FileManager.default.isExecutableFile(atPath: folder + "/native/target/release/crisp-df-native")
        path = shadowed && usePython ? python : folder + "/crisp-" + name
        prefix = path == python ? [script] : []
        let source = usePython ? (try? String(contentsOfFile: script, encoding: .utf8)) ?? "" : ""
        signalBypass = source.contains("--bypass") && source.contains("signal.SIGUSR1") && source.contains("signal.SIGUSR2")
        gainOn = source.contains("--agc")
        gainOff = source.contains("--no-agc")
    }
}

struct Pipeline: Equatable {
    let command: Command
    let signalBypass: Bool
    let accent: Bool
    let device: String
}

struct Engines {
    let root: String
    let df, accent: Engine
    var bvc: String { root + "/audio/live-bvc/crisp-bvc" }
    var hasBVC: Bool { FileManager.default.isExecutableFile(atPath: bvc) }
    var hasWerman: Bool { FileManager.default.isExecutableFile(atPath: root + "/audio/live-mic/.build/werman/live-mic") }

    init(root: String) {
        self.root = root
        df = Engine(root: root, name: "df")
        accent = Engine(root: root, name: "accent")
    }

    func pipeline(_ s: AudioSettings, side: Side, device: AudioDeviceInfo) -> Pipeline {
        let live = ["--live", "--in-device", side == .mic ? device.name : side.cable,
                    "--out-device", side == .mic ? side.cable : device.name]
        var args = live
        let engine: Engine
        if s.accent(side) {
            engine = accent
            args += s.accentArguments
        } else if side == .mic && s.backend == .werman {
            let cmd = Command(path: root + "/audio/live-mic/live-mic",
                              args: ["--backend", "werman", "run", "--mic", device.uid, "--sink", side.uid,
                                     "--mode", s.focus ? "room-focus" : "clean", "--consent"])
            return Pipeline(command: cmd, signalBypass: false, accent: false, device: device.uid)
        } else if side == .mic && s.backend == .bvc && hasBVC {
            return Pipeline(command: Command(path: bvc, args: args), signalBypass: false,
                            accent: false, device: device.uid)
        } else {
            engine = df
            args += ["--atten-lim", String(Int(s.attenuation))]
            if !s.focus { args.append("--no-focus") }
            if s.agc && engine.gainOn { args.append("--agc") }
            if !s.agc && engine.gainOff { args.append("--no-agc") }
        }
        return Pipeline(command: Command(path: engine.path, args: engine.prefix + args),
                        signalBypass: engine.signalBypass, accent: s.accent(side), device: device.uid)
    }
}
