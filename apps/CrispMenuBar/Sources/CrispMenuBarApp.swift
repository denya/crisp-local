import AppKit
import SwiftUI

#if !CRISP_TESTS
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

#endif

private struct MenuIcon: View {
    @ObservedObject var mic: AudioBridge
    @ObservedObject var speaker: AudioBridge

    var body: some View {
        Image(systemName: mic.running || speaker.running ? "waveform.badge.mic" : "waveform")
            .accessibilityLabel("Crisp Local")
    }
}

extension View {
    func card(cornerRadius: CGFloat = 12, padding amount: CGFloat = 12) -> some View {
        self.padding(amount)
            .background(CrispStyle.surface, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.16), CrispStyle.stroke],
                            startPoint: .top,
                            endPoint: UnitPoint(x: 0.5, y: 0.12)
                        ),
                        lineWidth: 1
                    )
            )
    }
}

struct CrispPopoverView: View {
    @ObservedObject var controller: CrispController
    @ObservedObject var studio: Studio

    init(controller: CrispController) {
        self.controller = controller
        studio = controller.studio
    }

    var body: some View {
        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
        let height = max(380, (screen?.visibleFrame.height ?? 800) - 48)
        ViewThatFits(in: .vertical) {
            content.fixedSize(horizontal: false, vertical: true)
            ScrollView { content }.frame(height: height)
        }
        .frame(width: 344)
        .frame(maxHeight: height)
        .fixedSize(horizontal: false, vertical: true)
        .background(CrispStyle.canvas)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .tint(CrispStyle.button)
    }

    private var content: some View {
        VStack(spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: "waveform")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(CrispStyle.green)
                    .frame(width: 24, height: 24)
                    .background(CrispStyle.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                Text("Crisp Local")
                    .font(.system(size: 15.5, weight: .semibold, design: .rounded))
                RouteStatusPill(mic: controller.mic, speaker: controller.speaker)
                Spacer()
                Button(action: controller.showSettings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(CrispPressStyle())
                .accessibilityLabel("Settings")
                .help("Settings (⌘,)")
                .keyboardShortcut(",", modifiers: .command)
            }
            .padding(.horizontal, 2)
            .padding(.bottom, 1)

            if let message = controller.lastBanner {
                Notice(text: message) { controller.lastBanner = nil }
            }

            RouteCard(controller: controller, bridge: controller.mic)
            RouteCard(controller: controller, bridge: controller.speaker)
            FileCleanerCard()
            StudioCard(
                studio: studio,
                record: controller.record,
                speaker: controller.resolved(.speaker),
                inCall: controller.snapshot.crispMicInUse || controller.snapshot.crispSpeakerInUse,
                preview: controller.settings.micAccent ? "Accent" : "Noise Cancellation"
            )

            HStack(spacing: 5) {
                Text("v\(controller.appVersion)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(CrispStyle.muted)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
                    .buttonStyle(CrispPressStyle())
                    .font(.system(size: 11))
                    .foregroundStyle(CrispStyle.muted)
            }
            .padding(.horizontal, 4)
            .padding(.top, 1)
        }
        .padding(12)
    }
}

private struct RouteStatusPill: View {
    @ObservedObject var mic: AudioBridge
    @ObservedObject var speaker: AudioBridge

    var body: some View {
        let active = (mic.running && !mic.bypass) || (speaker.running && !speaker.bypass)
        if active {
            CrispStatusPill(text: "LIVE", color: CrispStyle.green)
        } else if mic.running || speaker.running {
            CrispStatusPill(text: "BYPASS", color: CrispStyle.amber)
        }
    }
}

struct Notice: View {
    let text: String
    let dismiss: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(CrispStyle.green)
                .font(.system(size: 12))
                .padding(.top, 1)
            ScrollView {
                Text(text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.primary.opacity(0.9))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 72)
            .scrollBounceBehavior(.basedOnSize)
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(CrispStyle.muted)
            }
            .buttonStyle(CrispPressStyle())
            .accessibilityLabel("Dismiss")
        }
        .padding(9)
        .background(CrispStyle.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(CrispStyle.stroke, lineWidth: 1)
        )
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
        .foregroundStyle(CrispStyle.error)
    }
}

private struct StudioCard: View {
    @ObservedObject var studio: Studio
    let record: () -> Void
    let speaker: AudioDeviceInfo?
    let inCall: Bool
    let preview: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Test Mic")
                        .font(.system(size: 13, weight: .semibold))
                    Text(inCall ? "Available after your call" : studio.phase == .idle && studio.error == nil && studio.status != "Cancelled"
                         ? "Record & compare (\(preview))"
                         : studio.status)
                        .monospacedDigit()
                        .font(.system(size: 11))
                        .foregroundStyle(CrispStyle.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if studio.busy {
                    if studio.phase == .recording {
                        Button("Stop", action: studio.finishEarly)
                            .buttonStyle(CrispPrimaryButtonStyle())
                            .controlSize(.small)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Button("Cancel") { studio.cancel() }
                        .buttonStyle(.bordered)
                } else {
                    Button(studio.phase == .ready ? "Again" : "Record", action: record)
                        .disabled(inCall)
                        .buttonStyle(.bordered)
                        .foregroundStyle(.primary)
                }
            }
            if studio.phase == .recording {
                ProgressView(value: studio.level).tint(CrispStyle.button)
            }
            if let error = studio.error { ErrorDetail(message: error) }
            if studio.phase == .ready {
                HStack(spacing: 6) {
                    playback(.original).disabled(inCall)
                    playback(.processed).disabled(inCall)
                    Spacer(minLength: 0)
                    Button(action: studio.reveal) { Image(systemName: "folder") }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Reveal in Finder")
                        .help("Reveal in Finder")
                }
            }
        }
        .controlSize(.small)
        .card()
    }

    private func playback(_ track: Studio.Track) -> some View {
        let playing = studio.playing == track
        return Button { studio.play(track, device: speaker) } label: {
            Label((playing ? "Stop " : "Play ") + track.rawValue, systemImage: playing ? "stop.fill" : "play.fill")
                .foregroundStyle(playing ? CrispStyle.green : .primary)
        }
        .buttonStyle(.bordered)
    }
}
