import SwiftUI

struct CrispSettings: View {
    @ObservedObject var controller: CrispController
    private var settings: Binding<AudioSettings> { $controller.settings }

    var body: some View {
        VStack(spacing: 0) {
            TabView {
                quality.tabItem { Label("Audio & Quality", systemImage: "slider.horizontal.3") }
                routing.tabItem { Label("Devices & Routing", systemImage: "hifispeaker.2") }
                experimental.tabItem { Label("Voice & Accent", systemImage: "flask") }
            }
            .formStyle(.grouped)
            .toggleStyle(.switch)
            .tint(CrispStyle.button)
            .padding(14)
            if let message = controller.lastBanner {
                Notice(text: message) { controller.lastBanner = nil }.padding(.horizontal)
            }
        }
        .frame(width: 580, height: 560)
    }

    private var quality: some View {
        Form {
            Section("Microphone") {
                QuickMix(mix: settings.micMix, side: .mic, showStrength: true)
            }
            Section("Speaker") {
                QuickMix(mix: settings.speakerMix, side: .speaker, showStrength: true)
            }
            Section("Noise Engine") {
                Picker("Microphone backend", selection: settings.backend) {
                    Text(controller.engines.hasNativeDF ? "DeepFilterNet3 (Native Rust · default)" : "DeepFilterNet3 (default)").tag(Backend.deepFilter)
                    if controller.engines.hasSpeakerGate {
                        Text("DeepFilterNet3 + My Voice Lock (Speaker Gate)").tag(Backend.speakerGate)
                    }
                    Text("Werman (Legacy)").tag(Backend.werman).disabled(!controller.engines.hasWerman)
                    if controller.engines.hasBVC { Text("Personal-Voice BVC").tag(Backend.bvc) }
                }
                if controller.engines.hasSpeakerGate {
                    Text("My Voice Lock uses your CAMPPlus voiceprint to pass your voice cleanly while ducking other people talking nearby.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("To enable My Voice Lock, enroll your voice first: audio/live-accent/.venv/bin/python audio/live-df/enroll_voice.py --input my_voice.wav")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var routing: some View {
        Form {
            Section("Physical devices") {
                devicePicker(.mic, controller.snapshot.eligibleMics, settings.micUID)
                devicePicker(.speaker, controller.snapshot.eligibleSpeakers, settings.speakerUID)
            }
            Section("Virtual devices") {
                ForEach(Side.allCases, id: \.self) { side in
                    HStack {
                        Text("Crisp " + side.title)
                        Spacer()
                        if controller.snapshot.hasCrispDriver {
                            Label("Connected (Crisp Native Driver)", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(CrispStyle.green)
                        } else if controller.installed(side) {
                            let ready = side == .mic ? controller.snapshot.hasCrispMicAlias : controller.snapshot.hasCrispSpeakerAlias
                            Text(ready ? "Connected (" + side.cable + ")" : "Connecting " + side.cable + "…")
                                .foregroundStyle(ready ? CrispStyle.green : Color.secondary)
                        } else {
                            Text(controller.onDisk(side) ? "Restart Mac to finish setup" : "Not installed")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if !controller.snapshot.hasCrispDriver {
                    Button("Install Crisp Audio Driver…") { controller.installDriver() }
                        .help("Opens Terminal for administrator approval. Installing restarts Mac audio.")
                }
                Text("In your call app, select Crisp Microphone and Crisp Speaker. Turning noise cancellation off keeps audio flowing.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Advanced") {
                Toggle(isOn: settings.autoDetect) {
                    Text("Auto-detect live calls")
                    Text("Only activate audio processing when a call app uses Crisp Microphone/Speaker, saving CPU")
                }
                Toggle("Launch at login", isOn: Binding(get: { controller.launchAtLogin }, set: controller.setLogin))
            }
        }
    }

    private func devicePicker(_ side: Side, _ devices: [AudioDeviceInfo], _ uid: Binding<String>) -> some View {
        Picker("Physical " + side.title, selection: uid) {
            Text("Automatic").tag("auto")
            if uid.wrappedValue != "auto" && !devices.contains(where: { $0.uid == uid.wrappedValue }) {
                Text("Disconnected").tag(uid.wrappedValue)
            }
            ForEach(devices) { device in
                Text(device.name).tag(device.uid)
            }
        }
    }

    private var experimental: some View {
        Form {
            Section {
                Toggle("Microphone", isOn: settings.micAccent)
                Toggle("Speaker", isOn: settings.speakerAccent)
                Text("Replaces noise cancellation on the selected route. Conversion can add delay and download model files on first use. Switch the route off in Crisp to pass audio through unchanged.")
                    .font(.callout).foregroundStyle(.secondary)
            } header: {
                Label("Experimental: Accent Conversion", systemImage: "flask").foregroundStyle(.purple)
            }
            Section("Voice & Accent") {
                Picker("Mode", selection: settings.mode) {
                    ForEach(AccentMode.allCases, id: \.self) { mode in Text(mode.label).tag(mode) }
                }
                asset("Target Accent Reference", paths: controller.references, key: \.target, empty: "Default (US English)")
                asset("My Cloned Voice", paths: controller.voices, key: \.voice, empty: "Use recorded voice for tests")
                    .disabled(controller.settings.mode != .cloneAccent)
                LabeledContent("Voice Preservation") {
                    Slider(value: settings.preservation, in: 0...1, step: 0.01)
                        .accessibilityLabel("Voice Preservation")
                    Text(controller.settings.preservation, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit().frame(width: 45)
                }
                .disabled(controller.settings.mode == .cloneAccent)
                asset("LoRA adapter", paths: controller.adapters, key: \.lora, empty: "None")
                    .disabled(controller.settings.mode == .cloneAccent)
            }
        }
    }

    private func displayName(_ path: String) -> String {
        switch URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent {
        case "neutral-en-us": "US English (Samantha)"
        case "en-us-ralph": "US English (Ralph)"
        case "en-gb-daniel": "British English (Daniel)"
        case "en-au-karen": "Australian English (Karen)"
        case "en-ie-moira": "Irish English (Moira)"
        case "my_voice_ref": "My Voice (Enrolled)"
        default: URL(fileURLWithPath: path).lastPathComponent
        }
    }

    private func asset(_ title: String, paths: [String], key: WritableKeyPath<AudioSettings, String>, empty: String) -> some View {
        LabeledContent(title) {
            Picker(title, selection: settings[dynamicMember: key]) {
                Text(empty).tag("")
                ForEach(paths, id: \.self) { path in
                    Text(displayName(path)).tag(path)
                }
            }
            .labelsHidden()
            .frame(maxWidth: 200)
            Button(key == \.lora ? "Choose…" : "Choose WAV…") { controller.chooseAsset(key) }
        }
    }
}
