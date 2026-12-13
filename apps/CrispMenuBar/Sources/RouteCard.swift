import SwiftUI

struct RouteCard: View {
    @ObservedObject var controller: CrispController
    @ObservedObject var bridge: AudioBridge
    @ObservedObject private var spectrum: Spectrum

    init(controller: CrispController, bridge: AudioBridge) {
        self.controller = controller
        self.bridge = bridge
        self.spectrum = bridge.spectrum
    }

    private var side: Side { bridge.side }
    private var settings: Binding<AudioSettings> { $controller.settings }
    private var enabled: Binding<Bool> { side == .mic ? settings.micEnabled : settings.speakerEnabled }
    private var accentOn: Bool { controller.settings.accent(side) }
    private var uid: Binding<String> { side == .mic ? settings.micUID : settings.speakerUID }

    private var accentColor: Color {
        if bridge.bypass { return CrispStyle.amber }
        return bridge.running ? CrispStyle.green : .secondary
    }

    private var statusDotColor: Color {
        if bridge.bypass { return CrispStyle.amber }
        if bridge.running { return CrispStyle.green }
        return Color.secondary.opacity(0.45)
    }

    private var statusTextColor: Color {
        if bridge.bypass { return CrispStyle.amber }
        if bridge.running { return CrispStyle.green }
        return CrispStyle.muted
    }

    var body: some View {
        VStack(spacing: 9) {
            HStack(spacing: 10) {
                Image(systemName: side.symbol)
                    .foregroundStyle(accentColor)
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .background(accentColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(side.title)
                            .font(.system(size: 13.5, weight: .semibold))
                        if accentOn {
                            Text("Accent")
                                .font(.system(size: 9.5, weight: .semibold))
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1.5)
                                .background(Color.purple.opacity(0.18), in: Capsule())
                                .foregroundStyle(.primary)
                        } else if bridge.running && !bridge.bypass, let reduction = spectrum.reduction, reduction < -2 {
                            Text("\(reduction) dB")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(CrispStyle.mint)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1.5)
                                .background(CrispStyle.green.opacity(0.14), in: Capsule())
                        }
                    }

                    HStack(spacing: 5) {
                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 5.5, height: 5.5)
                        Text(bridge.status)
                            .font(.system(size: 11))
                            .foregroundStyle(statusTextColor)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                CrispSwitch(isOn: enabled, tint: CrispStyle.green, label: side.title)
                    .help("ON: active processing. OFF: clean pass-through (call stays connected).")
            }

            deviceMenu

            Spectrogram(
                meter: bridge.spectrum,
                active: bridge.running,
                bypass: bridge.bypass
            )

            if let message = bridge.error {
                ErrorDetail(message: message)
            }
        }
        .card()
    }

    private var deviceMenu: some View {
        let devices = side == .mic ? controller.snapshot.eligibleMics : controller.snapshot.eligibleSpeakers
        let current = controller.resolved(side)?.name ?? "No device"
        return Menu {
            Picker(side.title, selection: uid) {
                Text("Automatic").tag("auto")
                if uid.wrappedValue != "auto" && controller.resolved(side) == nil {
                    Text("Disconnected").tag(uid.wrappedValue)
                }
                Divider()
                ForEach(devices) { device in
                    Text(device.name).tag(device.uid)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: side == .mic ? "waveform.path" : "headphones")
                    .font(.system(size: 10))
                    .foregroundStyle(CrispStyle.muted)
                Text((uid.wrappedValue == "auto" ? "Auto · " : "") + current)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .tint(.secondary)
        .font(.system(size: 11.5))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 0.75)
        )
        .accessibilityLabel("Physical " + side.title)
        .accessibilityValue(current)
    }
}

struct MixSlider: View {
    let title: String
    @Binding var value: Double
    var range: ClosedRange<Double> = 20...100
    var unit = "dB"
    var body: some View {
        HStack(spacing: 8) {
            Text(title)
            Spacer(minLength: 8)
            Slider(value: Binding(get: { value }, set: { value = $0.rounded() }), in: range)
                .accessibilityLabel(title)
                .frame(width: 150)
                .controlSize(.small)
            Text("\(Int(value)) \(unit)")
                .monospacedDigit()
                .frame(width: 48, alignment: .trailing)
                .foregroundStyle(.secondary)
        }
        .font(.callout)
    }
}

struct QuickMix: View {
    @Binding var mix: Mix
    let side: Side
    let showStrength: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showStrength {
                MixSlider(title: "Noise Reduction", value: $mix.strength, range: 20...100)
            }
            if side == .mic {
                Toggle(isOn: $mix.focus) {
                    Text("Voice Focus")
                    Text("Reduce distant voices and room echo")
                }
            }
            Toggle(isOn: $mix.agc) {
                Text("Auto Volume (AGC)")
                Text("Gently lift quiet speech so it never drops out")
            }
        }
        .tint(CrispStyle.button)
    }
}
