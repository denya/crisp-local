import SwiftUI

struct CrispSettings: View {
    @ObservedObject var controller: CrispController
    @ObservedObject private var models: ModelManager
    @State private var confirmCleanup = false
    private var settings: Binding<AudioSettings> { $controller.settings }

    init(controller: CrispController) {
        self.controller = controller
        models = controller.models
    }

    var body: some View {
        VStack(spacing: 0) {
            TabView {
                quality.tabItem { Label("Audio & Quality", systemImage: "slider.horizontal.3") }
                routing.tabItem { Label("Devices & Routing", systemImage: "hifispeaker.2") }
                if controller.engines.hasAccentRuntime {
                    experimental.tabItem { Label("Voice & Accent", systemImage: "flask") }
                }
                storage.tabItem { Label("Models & Storage", systemImage: "internaldrive") }
            }
            .formStyle(.grouped)
            .toggleStyle(.switch)
            .tint(CrispStyle.button)
            .padding(14)
            if let message = models.storageError {
                Notice(text: message) { models.storageError = nil }.padding(.horizontal)
            }
            if let message = controller.lastBanner {
                Notice(text: message) { controller.lastBanner = nil }.padding(.horizontal)
            }
        }
        .frame(width: 650, height: 600)
    }

    private var quality: some View {
        Form {
            Section("Microphone") {
                QuickMix(mix: settings.micMix, side: .mic, showStrength: true)
            }
            Section("Speaker") {
                QuickMix(mix: settings.speakerMix, side: .speaker, showStrength: true)
            }
            if controller.engines.hasAccentRuntime || controller.engines.hasWerman || controller.engines.hasBVC {
                Section("Noise Engine") {
                    Picker("Microphone backend", selection: settings.backend) {
                        Text(controller.engines.hasNativeDF ? "DeepFilterNet3 (Native Rust · default)" : "DeepFilterNet3 (default)").tag(Backend.deepFilter)
                        if controller.engines.hasSpeakerGate {
                            Text("DeepFilterNet3 + My Voice Lock (Speaker Gate)").tag(Backend.speakerGate)
                                .disabled(!models.installed(.speakerGate) || !controller.engines.hasAccentRuntime)
                        }
                        if controller.engines.hasWerman { Text("Werman (Legacy)").tag(Backend.werman) }
                        if controller.engines.hasBVC { Text("Personal-Voice BVC").tag(Backend.bvc) }
                    }
                    ModelRow(models: models, model: .speakerGate, compact: true)
                    if !controller.engines.hasAccentRuntime {
                        Text("My Voice Lock also requires the developer voice engine and an enrolled voiceprint.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else if !controller.engines.hasSpeakerGate {
                        Text("To enable My Voice Lock, enroll your voice with audio/live-df/enroll_voice.py.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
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
                        } else if controller.loadingDriver {
                            Text("Loading audio driver…")
                                .foregroundStyle(.secondary)
                        } else {
                            Text(controller.onDisk(side) ? "Restart Mac to finish setup" : "Not installed")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if !controller.snapshot.hasCrispDriver {
                    Button("Install Crisp Audio Driver…") { controller.installDriver() }
                        .disabled(controller.installingDriver)
                        .help("Installs Crisp Audio Driver and restarts Mac audio.")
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
        let model = controller.settings.mode.model
        let available = controller.engines.supports(model) && models.installed(model)
        return Form {
            Section {
                Toggle("Microphone", isOn: settings.micAccent).disabled(!available && !controller.settings.micAccent)
                Toggle("Speaker", isOn: settings.speakerAccent).disabled(!available && !controller.settings.speakerAccent)
                Text(controller.engines.supports(model)
                     ? "Conversion replaces noise cancellation on the selected route and can add delay."
                     : "Install the developer runtime for this mode before using accent conversion.")
                    .font(.callout).foregroundStyle(.secondary)
            } header: {
                Label("Experimental: Accent Conversion", systemImage: "flask")
            }
            Section("Voice & Accent") {
                Picker("Mode", selection: settings.mode) {
                    ForEach(AccentMode.allCases, id: \.self) { mode in Text(mode.label).tag(mode) }
                }
                .onChange(of: model) { _, selected in
                    if !controller.engines.supports(selected) || !models.installed(selected) { controller.settings.disable(selected) }
                }
                ModelRow(models: models, model: model, compact: true)
                asset("Target Accent Reference", paths: controller.references, key: \.target, empty: "Default (US English)")
                if controller.settings.mode == .cloneAccent {
                    asset("My Cloned Voice", paths: controller.voices, key: \.voice, empty: "Auto-capture from speech")
                    if controller.canEnrollFromLastTest {
                        HStack {
                            Spacer()
                            Button("Use Last Test Mic Clip as My Voice") {
                                controller.enrollVoiceFromLastTest()
                            }
                        }
                    }
                    Text("Clause-buffered (~1.0–1.8 s after pause): native Core ML Parakeet → Kokoro-82M → Seed-VC v2 voice clone. Incoming callers automatically preserve their own voice.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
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
    }

    private var storage: some View {
        Form {
            Section("Core Engine") {
                VStack(alignment: .leading, spacing: 4) {
                    Label("DeepFilterNet3 (Built-in · Ready)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(CrispStyle.green)
                    Text("Included inside Crisp.app · No download needed")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if controller.engines.hasAccentRuntime || models.modelBytes > 0 {
                Section("Optional Models") {
                    ForEach(OptionalModel.allCases) { model in
                        if models.canDownload(model) || models.localBytes(model) > 0 {
                            ModelRow(models: models, model: model)
                        }
                    }
                    if !controller.engines.hasAccentRuntime {
                        Text("These files are for the developer build only. You can delete them here.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            Section("Storage & Cleanup") {
                LabeledContent("Downloaded models", value: ModelManager.format(models.modelBytes))
                LabeledContent("Test recordings") {
                    Text(ModelManager.format(models.recordingBytes))
                    Button("Clear", action: models.clearTestRecordings).disabled(models.recordingBytes == 0)
                }
                LabeledContent("Total reclaimable space", value: ModelManager.format(models.totalBytes))
                    .fontWeight(.medium)
                HStack {
                    Button("Reveal Folder in Finder") {
                        do {
                            if !NSWorkspace.shared.open(try models.prepareDirectory()) {
                                models.storageError = "Couldn’t open the Crisp Local folder in Finder."
                            }
                        } catch { models.storageError = error.localizedDescription }
                    }
                    Spacer()
                    Button("Clear Models & Recordings…", role: .destructive) { confirmCleanup = true }
                        .disabled(models.totalBytes == 0 && !models.downloading)
                        .alert("Clear all models and test recordings?", isPresented: $confirmCleanup) {
                            Button("Cancel", role: .cancel) {}
                            Button("Clear All", role: .destructive, action: models.clearAllModels)
                        } message: {
                            Text("This cancels downloads and removes \(ModelManager.format(models.totalBytes)) from Crisp Local. The built-in engine and shared caches are kept.")
                        }
                }
            }
        }
        .onAppear { models.refreshSizes() }
    }

    private func displayName(_ path: String) -> String {
        switch URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent {
        case "neutral-en-us": "US English"
        case "en-us-ralph": "US English (alternate)"
        case "en-gb-daniel": "British English"
        case "en-au-karen": "Australian English"
        case "en-ie-moira": "Irish English"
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

private struct ModelRow: View {
    @ObservedObject var models: ModelManager
    let model: OptionalModel
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.title).fontWeight(.medium)
                    if !compact { Text(model.subtitle).font(.callout).foregroundStyle(.secondary) }
                    status.font(.caption).monospacedDigit()
                }
                Spacer()
                if models.scanned {
                    switch models.state(model) {
                    case .notInstalled, .failed:
                        if models.canDownload(model) { Button("Download") { models.download(model) } }
                    case .downloading:
                        Button("Cancel") { models.cancel(model) }
                    case .installed:
                        EmptyView()
                    }
                    if !compact && models.localBytes(model) > 0 && !models.downloading {
                        Button("Delete", role: .destructive) { models.delete(model) }
                    }
                }
            }
            if case let .downloading(progress, _) = models.state(model) {
                ProgressView(value: progress).progressViewStyle(.linear).accessibilityLabel(model.title)
            }
            if case let .failed(message) = models.state(model) {
                Text(message).font(.caption).foregroundStyle(CrispStyle.error).textSelection(.enabled)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private var status: some View {
        if !models.scanned {
            Text("Checking local files…").foregroundStyle(.secondary)
        } else {
            switch models.state(model) {
            case .notInstalled, .failed:
                Text(models.localBytes(model) > 0 ? "Old or incomplete files · " + ModelManager.format(models.localBytes(model))
                     : "Not downloaded · " + model.sizeLabel).foregroundStyle(.secondary)
            case .downloading(_, let detail):
                Text(detail).monospaced()
            case .installed(let bytes):
                Label((models.isExternal(model) ? "Local cache · " : "Downloaded · ") + ModelManager.format(bytes),
                      systemImage: "checkmark.circle.fill").foregroundStyle(CrispStyle.green)
            }
        }
    }
}
