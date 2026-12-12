import AppKit
import SwiftUI

@main
struct CrispMenuBarApp: App {
    @StateObject private var controller = CrispController()

    init() { NSApplication.shared.setActivationPolicy(.accessory) }

    var body: some Scene {
        MenuBarExtra {
            CrispPopoverView(controller: controller)
        } label: {
            MenuIcon(mic: controller.mic, speaker: controller.speaker)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuIcon: View {
    @ObservedObject var mic: AudioBridge
    @ObservedObject var speaker: AudioBridge

    var body: some View {
        Image(systemName: mic.running || speaker.running ? "waveform.badge.mic" : "waveform")
            .accessibilityLabel("Crisp")
    }
}

private extension View {
    func card() -> some View {
        padding(14)
            .background(.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(.primary.opacity(0.07)))
    }
}

struct CrispPopoverView: View {
    @ObservedObject var controller: CrispController

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 9) {
                Image(systemName: "waveform")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(Color(red: 0.06, green: 0.42, blue: 0.35).gradient, in: RoundedRectangle(cornerRadius: 9))
                Text("Crisp").font(.system(size: 19, weight: .bold, design: .rounded))
                Spacer()
                Button(action: controller.showSettings) {
                    Image(systemName: "gearshape").font(.title3).frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Settings")
                .help("Settings")
                .keyboardShortcut(",", modifiers: .command)
            }
            .padding(.horizontal, 3)
            RouteCard(bridge: controller.mic, enabled: $controller.settings.micEnabled,
                      device: controller.resolved(.mic)?.name, accent: controller.settings.micAccent)
            RouteCard(bridge: controller.speaker, enabled: $controller.settings.speakerEnabled,
                      device: controller.resolved(.speaker)?.name, accent: controller.settings.speakerAccent)
            StudioCard(studio: controller.studio, record: controller.record,
                       preview: controller.settings.micAccent ? "Accent conversion" : "Noise cancellation")
            if let message = controller.lastBanner {
                Notice(text: message) { controller.lastBanner = nil }
            }
            HStack {
                Button(action: controller.openRecordingsDashboard) {
                    Label("Recordings", systemImage: "waveform.circle")
                }
                Spacer()
                Button("Quit Crisp") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
            .buttonStyle(.plain)
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.top, 2)
        }
        .padding(14)
        .frame(width: 376)
    }
}

struct Notice: View {
    let text: String
    let dismiss: () -> Void
    var body: some View {
        HStack(alignment: .top) {
            Image(systemName: "info.circle")
            Text(text).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(.plain).accessibilityLabel("Dismiss")
        }.padding(8)
    }
}

private struct RouteCard: View {
    @ObservedObject var bridge: AudioBridge
    @Binding var enabled: Bool
    let device: String?
    let accent: Bool
    var side: Side { bridge.side }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: side.symbol)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.teal)
                    .frame(width: 34, height: 34)
                    .background(.teal.opacity(0.12), in: Circle())
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(side.title).font(.system(size: 14, weight: .semibold))
                        Text("· " + side.direction).foregroundStyle(.secondary)
                    }
                    Text(device ?? "No connected device")
                        .foregroundStyle(.secondary).font(.caption).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if accent {
                    Label("Accent", systemImage: "flask").font(.caption).foregroundStyle(.purple)
                }
            }
            HStack {
                Text("Noise Cancellation").fontWeight(.medium)
                Spacer()
                Text(enabled ? "ON" : "OFF").font(.caption.bold()).foregroundStyle(.secondary)
                Toggle("\(side.title) Noise Cancellation", isOn: $enabled)
                    .labelsHidden().toggleStyle(.switch).tint(.teal)
                    .help("When off, audio passes through Crisp unchanged.")
            }
            SpectrumView(meter: bridge.spectrum, showReduction: enabled && !accent, status: bridge.status,
                         active: bridge.running, bypass: bridge.bypass)
            if let message = bridge.error { ErrorDetail(message: message) }
        }.card()
    }
}

private struct SpectrumView: View {
    @ObservedObject var meter: Spectrum
    let showReduction: Bool
    let status: String
    let active: Bool
    let bypass: Bool

    var body: some View {
        VStack(spacing: 6) {
            row("IN", meter.input, .secondary)
            row("OUT", meter.output, bypass ? .secondary : .teal)
            HStack(spacing: 6) {
                Circle().fill(active ? (bypass ? Color.orange : .teal) : .secondary.opacity(0.5))
                    .frame(width: 6, height: 6)
                Text(status).lineLimit(1)
                Spacer(minLength: 2)
                if showReduction, let reduction = meter.reduction {
                    Text("\(reduction) dB level").monospacedDigit().foregroundStyle(.teal).fontWeight(.medium)
                        .help("Estimated change in level from input to output")
                }
            }
            .frame(height: 15)
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func row(_ title: String, _ levels: [Double], _ color: Color) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary).frame(width: 22, alignment: .leading)
            Canvas { context, size in
                let step = size.width / CGFloat(levels.count)
                for (index, level) in levels.enumerated() {
                    let height = 3 + (size.height - 3) * sqrt(level)
                    let rect = CGRect(x: CGFloat(index) * step, y: (size.height - height) / 2,
                                      width: step - 3, height: height)
                    context.fill(Path(roundedRect: rect, cornerRadius: 2),
                                 with: .color(color.opacity(0.28 + 0.72 * sqrt(level))))
                }
            }
            .frame(height: 18)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title == "IN" ? "Input level" : "Output level")
        .accessibilityValue("\(Int((levels.max() ?? 0) * 100)) percent")
    }
}

private struct ErrorDetail: View {
    let message: String
    var body: some View {
        ScrollView {
            Text(message).font(.caption).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(height: 48)
        .foregroundStyle(.red)
    }
}

private struct StudioCard: View {
    @ObservedObject var studio: Studio
    let record: () -> Void
    let preview: String

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("Record & Listen", systemImage: "headphones").font(.headline)
                Spacer()
                if studio.busy {
                    if studio.phase == .recording {
                        Button("Finish", action: studio.finishEarly)
                    } else { ProgressView().controlSize(.small) }
                    Button("Cancel") { studio.cancel() }
                } else {
                    Button(action: record) {
                        Label(studio.phase == .ready ? "Record Again" : "Record", systemImage: "record.circle")
                    }.buttonStyle(.borderedProminent).tint(.teal)
                }
            }
            Text(studio.phase == .idle && studio.error == nil && studio.status != "Cancelled" ? "\(preview) · 8-second microphone test" : studio.status)
                .monospacedDigit().font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if studio.phase == .recording {
                ProgressView(value: studio.level).tint(.teal).accessibilityLabel("Microphone level")
            }
            if let error = studio.error { ErrorDetail(message: error) }
            if studio.phase == .ready {
                HStack(spacing: 7) {
                    playback(.original)
                    playback(.processed)
                    Spacer(minLength: 0)
                    Button(action: studio.reveal) { Image(systemName: "folder") }
                        .help("Reveal in Finder").accessibilityLabel("Reveal in Finder")
                }
            }
        }
        .controlSize(.small)
        .card()
    }

    private func playback(_ track: Studio.Track) -> some View {
        let playing = studio.playing == track
        return Button { studio.play(track) } label: {
            Label((playing ? "Stop " : "Play ") + track.rawValue, systemImage: playing ? "stop.fill" : "play.fill")
                .foregroundStyle(playing ? Color.teal : .primary)
        }
    }
}
