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
            .padding(14)
            if let message = controller.lastBanner {
                Notice(text: message) { controller.lastBanner = nil }.padding(.horizontal)
            }
        }
        .frame(width: 580, height: 560)
    }

    private var quality: some View {
        Form {
            Section("Noise cancellation") {
                LabeledContent("Suppression strength") {
                    Slider(value: settings.attenuation, in: 20...100, step: 1)
                        .accessibilityLabel("Suppression strength")
                    Text("\(Int(controller.settings.attenuation)) dB").monospacedDigit().frame(width: 56)
                }
                Toggle(isOn: settings.focus) {
                    Text("Voice Focus")
                    Text("Keep nearby speech clear and reduce distant voices on your microphone.")
                }
                Toggle(isOn: settings.agc) {
                    Text("Auto-Gain (AGC)")
                    Text("Gently raise quiet speech on live DeepFilterNet3 routes.")
                }
            }
            Section("Compatibility") {
                Picker("Microphone backend", selection: settings.backend) {
                    Text("DeepFilterNet3 (default)").tag(Backend.deepFilter)
                    Text("Werman").tag(Backend.werman).disabled(!controller.engines.hasWerman)
                    if controller.engines.hasBVC { Text("Personal-Voice BVC").tag(Backend.bvc) }
                }
                Text("Legacy alternatives affect the live microphone only. The speaker and noise cancellation self-test use DeepFilterNet3.")
                    .font(.callout).foregroundStyle(.secondary)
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
                        VStack(alignment: .leading) {
                            Text("Crisp " + side.title)
                            Text(side.cable).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if controller.installed(side) {
                            let available = side == .mic ? controller.snapshot.hasCrispMicAlias : controller.snapshot.hasCrispSpeakerAlias
                            if available {
                                Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.teal)
                            } else {
                                Button("Set Up") { controller.setup(side) }
                            }
                        } else if controller.onDisk(side) {
                            Text("Restart Mac to finish setup").foregroundStyle(.secondary)
                        } else {
                            Button("Install " + side.cable + "…") { controller.setup(side) }
                                .help("Open the BlackHole installer in Terminal")
                        }
                    }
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
                    .disabled(controller.settings.mode != .v2)
                LabeledContent("Voice Preservation") {
                    Slider(value: settings.preservation, in: 0...1, step: 0.01)
                        .accessibilityLabel("Voice Preservation")
                    Text(controller.settings.preservation, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit().frame(width: 45)
                }
                asset("LoRA adapter", paths: controller.adapters, key: \.lora, empty: "None")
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
        case "denis_voice_ref": "Denis"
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
