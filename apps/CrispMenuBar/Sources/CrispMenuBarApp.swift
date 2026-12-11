import AppKit
import SwiftUI

// Concentric rounded corner constants: R_outer = R_inner + padding
private enum Metrics {
    static let innerRadius: CGFloat = 8
    static let cardPad: CGFloat = 12
    static let cardRadius: CGFloat = innerRadius + cardPad // 20pt exact concentric
    static let barPad: CGFloat = 4
    static let barRadius: CGFloat = innerRadius + barPad   // 12pt exact concentric
}

@main
struct CrispMenuBarApp: App {
    @StateObject private var controller = CrispController()

    init() {
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    var body: some Scene {
        MenuBarExtra {
            CrispPopoverView(controller: controller)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: controller.menuBarIconName)
                    .symbolRenderingMode(.hierarchical)
                if controller.isLiveAnywhere {
                    Text("ON")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                }
            }
        }
        .menuBarExtraStyle(.window)
    }
}

struct CrispPopoverView: View {
    @ObservedObject var controller: CrispController

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            microphoneCard
            if controller.accentReady && (controller.micMode.isAccent || controller.speakerMode == .accentFast || controller.speakerMode == .accentV2 || controller.speakerMode == .accentClarity) {
                accentSettingsCard
            }
            speakerCard
            studioTestCard

            if let banner = controller.lastBanner {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(.secondary)
                    Text(banner)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button {
                        controller.lastBanner = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: Metrics.barRadius, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )
            }

            footer
        }
        .padding(14)
        .frame(width: 344)
    }

    private var header: some View {
        HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(red: 0.10, green: 0.37, blue: 0.29))
                    .frame(width: 28, height: 28)
                Image(systemName: "waveform")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Color(red: 0.72, green: 0.90, blue: 0.79))
            }

            VStack(alignment: .leading, spacing: 1) {
                Text("Crisp Local")
                    .font(.system(size: 14, weight: .semibold))
                Text("100% on-device audio")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 5) {
                Circle()
                    .fill(controller.isLiveAnywhere ? Color.green : (controller.micEnabled || controller.speakerEnabled ? Color.accentColor.opacity(0.6) : Color.secondary.opacity(0.4)))
                    .frame(width: 7, height: 7)
                Text(controller.overallStateLabel)
                    .font(.system(size: 11, weight: .medium))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.primary.opacity(0.07)))
        }
    }

    private var microphoneCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Microphone")
                            .font(.system(size: 13, weight: .semibold))
                        Text(controller.micStatusLine)
                            .font(.system(size: 11))
                            .foregroundStyle(controller.micLive ? .green : .secondary)
                            .lineLimit(1)
                    }
                } icon: {
                    Image(systemName: controller.micLive ? "mic.fill" : "mic")
                        .foregroundStyle(controller.micLive ? .green : .secondary)
                }

                Spacer()

                Toggle("", isOn: $controller.micEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                    .disabled(!controller.snapshot.hasBlackHole2ch)
            }

            if controller.micLive {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.08))
                        Capsule()
                            .fill(Color.green.opacity(0.85))
                            .frame(width: max(6, geo.size.width * controller.micActivityLevel))
                            .animation(.easeOut(duration: 0.18), value: controller.micActivityLevel)
                    }
                }
                .frame(height: 4)
            }

            VStack(spacing: 6) {
                pickerRow(label: "Input") {
                    let micSel = Binding<String>(
                        get: {
                            controller.snapshot.eligibleMics.contains(where: { $0.uid == controller.selectedMicUID })
                                ? controller.selectedMicUID : "auto"
                        },
                        set: { controller.selectedMicUID = $0 }
                    )
                    Picker("Input", selection: micSel) {
                        let defName = controller.snapshot.eligibleMics.first(where: \.isDefaultInput)?.name ?? "macOS default"
                        Text("Auto (\(defName))").tag("auto")
                        Divider()
                        ForEach(controller.snapshot.eligibleMics) { dev in
                            Text("\(dev.name) · \(dev.inRate / 1000) kHz").tag(dev.uid)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                }

                pickerRow(label: "Filter") {
                    Picker("Filter", selection: $controller.micMode) {
                        ForEach(MicMode.allCases) { mode in
                            let ok = (mode == .roomFocus || mode == .clean)
                                || (mode == .deepfilter3 && controller.dfReady)
                                || (mode.isAccent && controller.accentReady)
                            if ok {
                                Text(mode.title).tag(mode)
                            }
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                }
            }

            Text("Select \"Crisp Microphone\" in Meet, Zoom, or Slack.")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
        .padding(Metrics.cardPad)
        .background(
            RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
                .fill(Color.primary.opacity(0.045))
                .overlay(
                    RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.8)
                )
        )
    }

    private var speakerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Speaker")
                            .font(.system(size: 13, weight: .semibold))
                        Text(controller.speakerStatusLine)
                            .font(.system(size: 11))
                            .foregroundStyle(controller.speakerLive ? .green : (!controller.snapshot.hasBlackHole16ch && controller.snapshot.hasBlackHole16chOnDisk ? .orange : .secondary))
                            .lineLimit(1)
                    }
                } icon: {
                    Image(systemName: controller.speakerLive ? "speaker.wave.2.fill" : "speaker.wave.2")
                        .foregroundStyle(controller.speakerLive ? .green : .secondary)
                }

                Spacer()

                Toggle("", isOn: $controller.speakerEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                    .disabled(!controller.snapshot.hasBlackHole16ch)
            }

            if !controller.snapshot.hasBlackHole16ch {
                if controller.snapshot.hasBlackHole16chOnDisk {
                    HStack(spacing: 8) {
                        Text("BlackHole 16ch is installed. Restart macOS audio (or reboot) to activate.")
                            .font(.system(size: 11))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button("Restart Audio") {
                            controller.restartCoreAudio()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: Metrics.innerRadius, style: .continuous)
                            .fill(Color.orange.opacity(0.14))
                    )
                } else {
                    HStack(spacing: 8) {
                        Text("Install BlackHole 16ch to denoise callers' audio & use live EN accent.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button("Copy brew cmd") {
                            controller.copyInstallBlackHole16ch()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: Metrics.innerRadius, style: .continuous)
                            .fill(Color.primary.opacity(0.05))
                    )
                }
            } else {
                VStack(spacing: 6) {
                    pickerRow(label: "Output") {
                        let spkSel = Binding<String>(
                            get: {
                                controller.snapshot.eligibleSpeakers.contains(where: { $0.uid == controller.selectedSpeakerUID })
                                    ? controller.selectedSpeakerUID : "auto"
                            },
                            set: { controller.selectedSpeakerUID = $0 }
                        )
                        Picker("Output", selection: spkSel) {
                            let defName = controller.snapshot.eligibleSpeakers.first(where: \.isDefaultOutput)?.name ?? "macOS default"
                            Text("Auto (\(defName))").tag("auto")
                            Divider()
                            ForEach(controller.snapshot.eligibleSpeakers) { dev in
                                Text(dev.name).tag(dev.uid)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .controlSize(.small)
                    }

                    pickerRow(label: "Mode") {
                        Picker("Mode", selection: $controller.speakerMode) {
                            ForEach(SpeakerMode.allCases) { mode in
                                let ok = (mode == .rnnoise)
                                    || (mode == .deepfilter3 && controller.dfReady)
                                    || (mode != .deepfilter3 && mode != .rnnoise && controller.accentReady)
                                if ok {
                                    Text(mode.title).tag(mode)
                                }
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .controlSize(.small)
                    }
                }

                Text("Select \"Crisp Speaker\" in Meet, Zoom, or Slack.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(Metrics.cardPad)
        .background(
            RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
                .fill(Color.primary.opacity(0.045))
                .overlay(
                    RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.8)
                )
        )
    }

    private var accentSettingsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Accent Settings", systemImage: "globe")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Button("Choose WAV…") {
                    controller.chooseCustomAccentRef()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            VStack(spacing: 6) {
                pickerRow(label: "Target") {
                    Picker("Target", selection: $controller.selectedAccentRefPath) {
                        ForEach(controller.availableAccentRefs) { opt in
                            Text(opt.name).tag(opt.path)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                }

                HStack(spacing: 8) {
                    Text("Voice")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .leading)
                    Slider(value: $controller.accentVoicePreserve, in: 0.0...1.0, step: 0.05)
                        .controlSize(.small)
                    Text("\(Int(round(controller.accentVoicePreserve * 100)))%")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 34, alignment: .trailing)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: Metrics.innerRadius, style: .continuous)
                        .fill(Color.primary.opacity(0.045))
                )

                if !controller.availableLoras.isEmpty {
                    pickerRow(label: "LoRA") {
                        Picker("LoRA", selection: $controller.selectedLoraPath) {
                            Text("None (Zero-shot)").tag("")
                            ForEach(controller.availableLoras) { opt in
                                Text(opt.name).tag(opt.path)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .controlSize(.small)
                    }
                }
            }

            Text("Higher Voice % keeps your timbre; lower % shifts accent stronger.")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .padding(Metrics.cardPad)
        .background(
            RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
                .fill(Color.accentColor.opacity(0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(0.18), lineWidth: 0.8)
                )
        )
    }

    private var studioTestCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Record & Listen")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(controller.studioStatusLine)
                            .font(.system(size: 10.5))
                            .foregroundStyle(controller.studioState == .recording ? .red : .secondary)
                            .lineLimit(2)
                    }
                } icon: {
                    Image(systemName: controller.studioState == .recording ? "record.circle.fill" : "waveform.circle")
                        .foregroundStyle(controller.studioState == .recording ? .red : .secondary)
                }

                Spacer()

                if controller.studioState == .recording {
                    Button("Stop") {
                        controller.stopStudioRecording()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                } else {
                    Button(controller.studioState == .processing ? "Working…" : "Record") {
                        controller.startStudioTest()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(controller.studioState == .processing)
                }
            }

            if controller.studioState == .ready {
                HStack(spacing: 6) {
                    Button {
                        controller.playStudioTrack("original")
                    } label: {
                        Label(
                            controller.playingStudioTrack == "original" ? "Stop Original" : "Original",
                            systemImage: controller.playingStudioTrack == "original" ? "stop.fill" : "play.fill"
                        )
                        .font(.system(size: 11, weight: .medium))
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        controller.playStudioTrack("processed")
                    } label: {
                        Label(
                            controller.playingStudioTrack == "processed" ? "Stop Processed" : "Processed",
                            systemImage: controller.playingStudioTrack == "processed" ? "stop.fill" : "play.fill"
                        )
                        .font(.system(size: 11, weight: .medium))
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button {
                        controller.openStudioFolder()
                    } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Open test WAVs in Finder")
                }
            }
        }
        .padding(Metrics.cardPad)
        .background(
            RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
                .fill(Color.primary.opacity(0.045))
                .overlay(
                    RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.8)
                )
        )
    }

    private func pickerRow<Content: View>(label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .leading)
            content()
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: Metrics.innerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
    }

    private var footer: some View {
        VStack(spacing: 8) {
            HStack {
                Toggle("Auto-detect live calls", isOn: $controller.autoDetectCalls)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11.5))
                Spacer()
                Toggle("Launch at login", isOn: Binding(
                    get: { controller.launchAtLogin },
                    set: { _ in controller.toggleLaunchAtLogin() }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 11.5))
            }

            HStack(spacing: 6) {
                Toggle("Auto-ingest to gbrain", isOn: $controller.autoIngestGbrain)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11.5))
                    .disabled(!controller.gbrainReady)
                    .help(controller.gbrainReady
                          ? "Save finished transcripts, reviews, and audio into isolated Crisp Private Brain."
                          : "Requires local gbrain CLI and Bun.")

                Spacer()

                if controller.isIngestingGbrain {
                    Text("Syncing…")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                } else if controller.pendingReviewCount > 0 && controller.gbrainReady {
                    Button("Sync (\(controller.pendingReviewCount))") {
                        controller.ingestReviewedNow()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Ingest existing reviewed recordings into Crisp Private Brain now")
                } else if controller.gbrainReady {
                    Text("Private DB")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            HStack(spacing: 6) {
                Button {
                    controller.runMicSelfTest()
                } label: {
                    Label(controller.isTestingMic ? "Testing…" : "Test Mic", systemImage: "ear")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(controller.isTestingMic || !controller.snapshot.hasBlackHole2ch)

                Button {
                    controller.openRecordingsDashboard()
                } label: {
                    Label("Recordings", systemImage: "list.bullet.rectangle")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Open Recordings & Reviews control panel in browser")

                Button {
                    controller.openRecordingsFolder()
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Show raw session files in Finder")

                Spacer()

                Button("Quit") {
                    controller.shutdownAndQuit()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
            }
        }
    }
}
