import Foundation

enum Side: CaseIterable {
    case mic, speaker
    var title: String { self == .mic ? "Microphone" : "Speaker" }
    var direction: String { self == .mic ? "Input" : "Output" }
    var symbol: String { self == .mic ? "mic.fill" : "speaker.wave.2.fill" }
    var channels: String { self == .mic ? "2ch" : "16ch" }
    var cable: String { "BlackHole " + channels }
    func endpoint(native: Bool) -> (name: String, uid: String) {
        if native {
            return self == .mic ? ("Crisp Mic Sink", CoreAudioMonitor.crispDriverMicSinkUID)
                                : ("Crisp Speaker Tap", CoreAudioMonitor.crispDriverSpeakerTapUID)
        }
        return (cable, self == .mic ? CoreAudioMonitor.blackHole2chUID : CoreAudioMonitor.blackHole16chUID)
    }
    var aliasTool: String { self == .mic ? "live-mic/.build/crisp-mic-alias" : "live-speaker/.build/crisp-speaker-alias" }
}

enum Backend: String, Codable {
    case deepFilter = "DeepFilterNet3"
    case speakerGate = "DeepFilterNet3 + My Voice Lock"
    case werman = "Werman"
    case bvc = "Personal-Voice BVC"
}

enum AccentMode: String, CaseIterable, Codable {
    case cloneAccent = "clone-accent", fast
    var label: String {
        switch self {
        case .cloneAccent: "Cloned Voice + Accent (Parakeet + Kokoro)"
        case .fast: "Fast Streaming (Seed-VC v1)"
        }
    }
}

struct Mix: Codable, Equatable {
    var strength = 100.0
    var focus = true, agc = true
    var gate = false
    var threshold = -50.0
    var bass = 0.0, mid = 0.0, treble = 0.0

    var json: String {
        let data = try! JSONEncoder().encode(self)
        return String(decoding: data, as: UTF8.self)
    }

    static func adapter(_ root: String) -> String {
        Bundle.main.path(forResource: "live_controls", ofType: "py")
            ?? root + "/Crisp.app/Contents/Resources/live_controls.py"
    }

    func command(root: String, args: [String]) -> Command {
        let folder = root + "/audio/live-df"
        return Command(path: folder + "/.venv/bin/python",
                       args: ["-B", "-u", Self.adapter(root), folder, json, "--no-agc", "--atten-lim", String(strength)] + args)
    }
}

struct AudioSettings: Codable, Equatable {
    var micUID = "auto", speakerUID = "auto"
    var micEnabled = true, speakerEnabled = true
    var autoDetect = true
    var focus = true, agc = true
    var attenuation = 100.0
    // Optional on disk so the first release's preferences still decode.
    private var inputMix: Mix?
    private var outputMix: Mix?
    var micMix: Mix {
        get { inputMix ?? Mix(strength: attenuation, focus: focus, agc: agc) }
        set { inputMix = newValue }
    }
    var speakerMix: Mix {
        get { outputMix ?? Mix(strength: attenuation, focus: false, agc: agc) }
        set { outputMix = newValue }
    }

    func mix(_ side: Side) -> Mix {
        if side == .mic { return micMix }
        // Live control updates must preserve the engine's caller-audio policy.
        var mix = speakerMix
        mix.focus = false
        return mix
    }
    var backend = Backend.deepFilter
    var micAccent = false, speakerAccent = false
    var mode = AccentMode.cloneAccent
    var target = "", voice = "", lora = ""
    var preservation = 0.70

    func enabled(_ side: Side) -> Bool { side == .mic ? micEnabled : speakerEnabled }
    func accent(_ side: Side) -> Bool { side == .mic ? micAccent : speakerAccent }
    func uid(_ side: Side) -> String { side == .mic ? micUID : speakerUID }

    var accentArguments: [String] {
        if mode == .cloneAccent {
            var args: [String] = []
            if !target.isEmpty { args += ["--ref", target] }
            if !voice.isEmpty { args += ["--voice-ref", voice] }
            return args
        }
        var args = ["--preset", mode.rawValue, "--voice-preserve", String(preservation)]
        if !target.isEmpty { args += ["--ref", target] }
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
            let voice = root + "/data/voices/my_voice_ref.wav"
            if FileManager.default.fileExists(atPath: voice) { s.voice = voice }
        }
        s.micUID = (dict["mic"] as? [String: Any])?["uid"] as? String ?? "auto"
        s.speakerUID = (dict["speaker"] as? [String: Any])?["uid"] as? String ?? "auto"
        s.attenuation = min(100, max(20, s.attenuation))
        s.preservation = min(1, max(0, s.preservation))
        // Clear legacy hidden EQ/gate flags so upgraded configs always run on native Rust DF3.
        if s.inputMix != nil {
            s.inputMix?.gate = false
            s.inputMix?.bass = 0
            s.inputMix?.mid = 0
            s.inputMix?.treble = 0
        }
        if s.outputMix != nil {
            s.outputMix?.gate = false
            s.outputMix?.bass = 0
            s.outputMix?.mid = 0
            s.outputMix?.treble = 0
        }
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
        let nativeBin = folder + "/native/target/release/crisp-df-native"
        let hasNative = name == "df" && FileManager.default.isExecutableFile(atPath: nativeBin)
        let usePython = FileManager.default.isExecutableFile(atPath: python)
        if hasNative {
            path = nativeBin
            prefix = []
            signalBypass = true
            gainOn = false
            gainOff = true
        } else {
            path = folder + "/crisp-" + name
            prefix = []
            let source = usePython ? (try? String(contentsOfFile: script, encoding: .utf8)) ?? "" : ""
            signalBypass = source.contains("--bypass") && source.contains("signal.SIGUSR1") && source.contains("signal.SIGUSR2")
            gainOn = source.contains("--agc")
            gainOff = source.contains("--no-agc")
        }
    }
}

struct Pipeline: Equatable {
    let command: Command
    let signalBypass: Bool
    let accent: Bool
    let device: String
    let virtualUID: String
}

struct Engines {
    let root: String
    let df, accent: Engine
    var supportsMix: Bool {
        df.signalBypass && df.gainOff
            && FileManager.default.isReadableFile(atPath: Mix.adapter(root))
            && FileManager.default.isExecutableFile(atPath: root + "/audio/live-df/.venv/bin/python")
    }

    func supportsMix(_ s: AudioSettings, _ side: Side) -> Bool {
        let mix = s.mix(side)
        let customEQ = mix.gate || mix.bass != 0 || mix.mid != 0 || mix.treble != 0
        return supportsMix && customEQ && !s.accent(side) && (side == .speaker || s.backend == .deepFilter)
    }

    var hasNativeDF: Bool { FileManager.default.isExecutableFile(atPath: root + "/audio/live-df/native/target/release/crisp-df-native") }
    var voiceprintPath: String { root + "/audio/live-df/voiceprint.npy" }
    var hasSpeakerGate: Bool { FileManager.default.isReadableFile(atPath: voiceprintPath) }
    var bvc: String { root + "/audio/live-bvc/crisp-bvc" }
    var hasBVC: Bool { FileManager.default.isExecutableFile(atPath: bvc) }
    var hasWerman: Bool { FileManager.default.isExecutableFile(atPath: root + "/audio/live-mic/.build/werman/live-mic") }

    init(root: String) {
        self.root = root
        df = Engine(root: root, name: "df")
        accent = Engine(root: root, name: "accent")
    }

    func pipeline(_ s: AudioSettings, side: Side, device: AudioDeviceInfo, native: Bool) -> Pipeline {
        let endpoint = side.endpoint(native: native)
        let live = ["--live", "--in-device", side == .mic ? device.name : endpoint.name,
                    "--out-device", side == .mic ? endpoint.name : device.name]
        var args = live
        let engine: Engine
        if s.accent(side) {
            if s.mode == .cloneAccent {
                let py = root + "/audio/live-accent/.venv/bin/python"
                let cmd = Command(path: py, args: [root + "/audio/live-accent/clone_accent.py"] + live + s.accentArguments)
                return Pipeline(command: cmd, signalBypass: true, accent: true, device: device.uid, virtualUID: endpoint.uid)
            }
            engine = accent
            args += s.accentArguments
        } else if side == .mic && s.backend == .speakerGate && hasSpeakerGate {
            let mix = s.mix(side)
            var sgArgs = live + ["--speaker-gate", "--voice-profile", voiceprintPath, "--atten-lim", String(Int(mix.strength))]
            if !mix.focus { sgArgs.append("--no-focus") }
            if !mix.agc { sgArgs.append("--no-agc") }
            return Pipeline(command: Command(path: root + "/audio/live-df/crisp-df", args: sgArgs),
                            signalBypass: true, accent: false, device: device.uid, virtualUID: endpoint.uid)
        } else if side == .mic && s.backend == .werman {
            let cmd = Command(path: root + "/audio/live-mic/live-mic",
                              args: ["--backend", "werman", "run", "--mic", device.uid, "--sink", endpoint.uid,
                                     "--mode", s.micMix.focus ? "room-focus" : "clean", "--consent"])
            return Pipeline(command: cmd, signalBypass: false, accent: false, device: device.uid, virtualUID: endpoint.uid)
        } else if side == .mic && s.backend == .bvc && hasBVC {
            return Pipeline(command: Command(path: bvc, args: args), signalBypass: false,
                            accent: false, device: device.uid, virtualUID: endpoint.uid)
        } else {
            engine = df
            if !supportsMix(s, side) {
                let mix = s.mix(side)
                args += ["--atten-lim", String(Int(mix.strength))]
                if !mix.focus { args.append("--no-focus") }
                if mix.agc && engine.gainOn { args.append("--agc") }
                if !mix.agc && engine.gainOff { args.append("--no-agc") }
            }
        }
        // The adapter imports engine.py itself, including on installations
        // where the native wrapper would otherwise add a script argument.
        let prefix = supportsMix(s, side) ? [] : engine.prefix
        return Pipeline(command: Command(path: engine.path, args: prefix + args),
                        signalBypass: engine.signalBypass, accent: s.accent(side), device: device.uid, virtualUID: endpoint.uid)
    }
}
