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

extension View {
    func card() -> some View {
        padding(12)
            .background(.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(.primary.opacity(0.07)))
    }
}

struct CrispPopoverView: View {
    @ObservedObject var controller: CrispController
    @State var expanded: Side?

    var body: some View {
        let height = max(380, (NSScreen.main?.visibleFrame.height ?? 800) - 48)
        ViewThatFits(in: .vertical) {
            content.fixedSize(horizontal: false, vertical: true)
            ScrollView { content }.frame(height: height)
        }
        .frame(width: 396)
        .frame(maxHeight: height)
        .fixedSize(horizontal: false, vertical: true)
        .tint(CrispStyle.button)
        .onDisappear { controller.previewMic = false }
    }

    private var content: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                if let icon = CrispStyle.icon {
                    Image(nsImage: icon).resizable().frame(width: 30, height: 30)
                }
                Text("Crisp").font(.system(size: 19, weight: .bold, design: .rounded))
                Spacer()
                Button {
                    controller.previewMic.toggle()
                } label: {
                    Label(controller.previewMic ? "Stop preview" : "Mic preview",
                          systemImage: controller.previewMic ? "stop.circle.fill" : "waveform")
                }
                .controlSize(.small)
                .help("Run the microphone while this panel is open. No recording is saved.")
                Button(action: controller.showSettings) {
                    Image(systemName: "gearshape").font(.title3).frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Settings")
                .help("Settings")
                .keyboardShortcut(",", modifiers: .command)
            }
            .padding(.horizontal, 3)
            RouteCard(controller: controller, bridge: controller.mic, expanded: $expanded)
            RouteCard(controller: controller, bridge: controller.speaker, expanded: $expanded)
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
        .padding(12)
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

struct ErrorDetail: View {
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
                    }.buttonStyle(.borderedProminent).tint(CrispStyle.button)
                }
            }
            Text(studio.phase == .idle && studio.error == nil && studio.status != "Cancelled" ? "\(preview) · 8-second microphone test" : studio.status)
                .monospacedDigit().font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if studio.phase == .recording {
                ProgressView(value: studio.level).tint(CrispStyle.button).accessibilityLabel("Microphone level")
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
                .foregroundStyle(playing ? CrispStyle.green : .primary)
        }
    }
}
