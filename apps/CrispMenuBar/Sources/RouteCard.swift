import SwiftUI

struct RouteCard: View {
    @ObservedObject var controller: CrispController
    @ObservedObject var bridge: AudioBridge
    private var side: Side { bridge.side }
    private var settings: Binding<AudioSettings> { $controller.settings }
    private var enabled: Binding<Bool> { side == .mic ? settings.micEnabled : settings.speakerEnabled }
    private var accentOn: Bool { controller.settings.accent(side) }
    private var uid: Binding<String> { side == .mic ? settings.micUID : settings.speakerUID }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: side.symbol)
                    .foregroundStyle(enabled.wrappedValue ? CrispStyle.green : .secondary)
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(side.title)
                            .font(.system(size: 13.5, weight: .semibold))
                        if accentOn {
                            Text("Accent")
                                .font(.system(size: 9.5, weight: .semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.purple.opacity(0.18), in: Capsule())
                                .foregroundStyle(.primary)
                        }
                    }
                    Text(bridge.status)
                        .font(.system(size: 11))
                        .foregroundStyle(bridge.running && !bridge.bypass ? CrispStyle.green : .secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                Toggle(side.title, isOn: enabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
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
            Text((uid.wrappedValue == "auto" ? "Auto · " : "") + current)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .tint(.secondary)
        .font(.system(size: 11.5))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 6))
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
