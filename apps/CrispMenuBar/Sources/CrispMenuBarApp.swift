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

    var body: some View {
        let height = max(360, (NSScreen.main?.visibleFrame.height ?? 800) - 48)
        ViewThatFits(in: .vertical) {
            content.fixedSize(horizontal: false, vertical: true)
            ScrollView { content }.frame(height: height)
        }
        .frame(width: 326)
        .frame(maxHeight: height)
        .fixedSize(horizontal: false, vertical: true)
        .tint(CrispStyle.button)
        .onDisappear { controller.previewMic = false }
    }

    private var content: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                if let icon = CrispStyle.icon {
                    Image(nsImage: icon).resizable().frame(width: 24, height: 24)
                }
                Text("Crisp").font(.system(size: 16, weight: .semibold, design: .rounded))
                Spacer()
                Button {
                    controller.previewMic.toggle()
                } label: {
                    Image(systemName: controller.previewMic ? "stop.circle.fill" : "waveform")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(controller.previewMic ? CrispStyle.green : .secondary)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(controller.previewMic ? "Stop mic preview" : "Start mic preview")
                .help(controller.previewMic ? "Stop live mic monitor" : "Monitor live mic spectrum without a call")
                Button(action: controller.showSettings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Settings")
                .help("Settings (⌘,)")
                .keyboardShortcut(",", modifiers: .command)
            }
            .padding(.horizontal, 2)

            RouteCard(controller: controller, bridge: controller.mic)
            RouteCard(controller: controller, bridge: controller.speaker)
            StudioCard(studio: controller.studio, record: controller.record,
                       preview: controller.settings.micAccent ? "Accent" : "Noise Cancellation")
            if let message = controller.lastBanner {
                Notice(text: message) { controller.lastBanner = nil }
            }
            HStack {
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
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
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Test Mic")
                        .font(.system(size: 13, weight: .semibold))
                    Text(studio.phase == .idle && studio.error == nil && studio.status != "Cancelled"
                         ? "Record & compare (\(preview))"
                         : studio.status)
                        .monospacedDigit()
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if studio.busy {
                    if studio.phase == .recording {
                        Button("Stop", action: studio.finishEarly)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Button("Cancel") { studio.cancel() }
                } else {
                    Button(studio.phase == .ready ? "Again" : "Record", action: record)
                        .buttonStyle(.bordered)
                }
            }
            if studio.phase == .recording {
                ProgressView(value: studio.level).tint(CrispStyle.button)
            }
            if let error = studio.error { ErrorDetail(message: error) }
            if studio.phase == .ready {
                HStack(spacing: 6) {
                    playback(.original)
                    playback(.processed)
                    Spacer(minLength: 0)
                    Button(action: studio.reveal) { Image(systemName: "folder") }
                        .help("Reveal in Finder")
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
