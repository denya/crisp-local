import SwiftUI

struct RouteCard: View {
    @ObservedObject var controller: CrispController
    @ObservedObject var bridge: AudioBridge
    @Binding var expanded: Side?
    private var side: Side { bridge.side }
    private var settings: Binding<AudioSettings> { $controller.settings }
    private var enabled: Binding<Bool> { side == .mic ? settings.micEnabled : settings.speakerEnabled }
    private var accent: Binding<Bool> { side == .mic ? settings.micAccent : settings.speakerAccent }
    private var mix: Binding<Mix> { side == .mic ? settings.micMix : settings.speakerMix }
    private var uid: Binding<String> { side == .mic ? settings.micUID : settings.speakerUID }
    private var tunable: Bool { controller.engines.supportsMix(controller.settings, side) }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: side.symbol).foregroundStyle(CrispStyle.green)
                    .font(.system(size: 15, weight: .semibold)).frame(width: 21)
                Text(side.title).font(.system(size: 14, weight: .semibold))
                Text(side.direction).font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text(accent.wrappedValue ? "Accent Conversion" : "Noise Cancellation")
                    .font(.system(size: 11, weight: .medium))
                Toggle(side.title + (accent.wrappedValue ? " accent conversion" : " noise cancellation"), isOn: enabled)
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .help("Off keeps audio flowing through Crisp unchanged.")
            }
            deviceMenu
            Spectrogram(meter: bridge.spectrum, status: bridge.status, active: bridge.running,
                        bypass: bridge.bypass, showReduction: enabled.wrappedValue && !accent.wrappedValue)
            HStack(spacing: 10) {
                if tunable {
                    MixSlider(title: "Strength", value: mix.strength, range: 20...100)
                        .disabled(!enabled.wrappedValue)
                } else {
                    Text(accent.wrappedValue ? controller.settings.mode.label : "Compatibility mode")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                }
                Button {
                    expanded = expanded == side ? nil : side
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "slider.horizontal.3")
                        Text(tunable ? "Gate & EQ" : "Controls")
                        Image(systemName: expanded == side ? "chevron.up" : "chevron.down").font(.caption2)
                    }
                }
                .controlSize(.small)
                .accessibilityLabel(side.title + " controls")
                .accessibilityValue(expanded == side ? "Expanded" : "Collapsed")
            }
            if expanded == side {
                Divider()
                if tunable {
                    QuickMix(mix: mix, side: side, showStrength: false)
                        .disabled(!enabled.wrappedValue)
                }
                Toggle("Experimental accent conversion", isOn: accent)
                    .font(.callout).toggleStyle(.switch).controlSize(.mini)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help("Replaces noise cancellation. Changing models reconnects this route.")
            }
            if let message = bridge.error { ErrorDetail(message: message) }
        }.card()
    }

    private var deviceMenu: some View {
        let devices = side == .mic ? controller.snapshot.eligibleMics : controller.snapshot.eligibleSpeakers
        let current = controller.resolved(side)?.name ?? "Choose a device"
        return Menu {
            Picker("Physical " + side.title, selection: uid) {
                Text("Automatic · Follow Mac").tag("auto")
                if uid.wrappedValue != "auto" && controller.resolved(side) == nil {
                    Text("Disconnected").tag(uid.wrappedValue)
                }
                Divider()
                ForEach(devices) { device in
                    Text(device.name).tag(device.uid)
                }
            }.pickerStyle(.inline)
        } label: {
            Text((uid.wrappedValue == "auto" ? "Auto · " : "") + current)
                .lineLimit(1).truncationMode(.middle)
        }
        .menuStyle(.borderlessButton).menuIndicator(.visible).tint(CrispStyle.green)
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8).frame(height: 24)
        .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityLabel("Physical " + side.title).accessibilityValue(current)
    }
}

struct MixSlider: View {
    let title: String
    @Binding var value: Double
    var range: ClosedRange<Double> = -6...6
    var unit = "dB"
    var body: some View {
        HStack(spacing: 5) {
            Text(title).frame(width: 52, alignment: .leading)
            Slider(value: Binding(get: { value }, set: { value = $0.rounded() }), in: range)
                .accessibilityLabel(title).accessibilityValue("\(Int(value)) \(unit)")
                .accessibilityAdjustableAction { direction in
                    value = min(range.upperBound, max(range.lowerBound, value + (direction == .increment ? 1 : -1)))
                }
                .controlSize(.small)
            Text((range.upperBound == 6 && value > 0 ? "+" : "") + "\(Int(value)) \(unit)")
                .monospacedDigit().frame(width: unit == "dB" ? 45 : 64, alignment: .trailing)
                .foregroundStyle(.secondary)
        }.font(.callout)
    }
}

struct QuickMix: View {
    @Binding var mix: Mix
    let side: Side
    let showStrength: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if showStrength { MixSlider(title: "Strength", value: $mix.strength, range: 20...100) }
            HStack(spacing: 12) {
                Toggle("Gate", isOn: $mix.gate).help("Reduce sound below the threshold during pauses.")
                if side == .mic { Toggle("Focus", isOn: $mix.focus).help("Prioritize nearby voices.") }
                Toggle("Auto-Gain", isOn: $mix.agc).help("Lift quiet voices automatically.")
                Spacer(minLength: 0)
                Button("Reset") { mix = Mix(focus: side == .mic) }.help("Restore default sound for this device.")
            }
            .toggleStyle(.switch).controlSize(.mini).font(.callout)
            if mix.gate {
                MixSlider(title: "Gate", value: $mix.threshold, range: -70 ... -25, unit: "dBFS")
                    .help("Quiet signals below this level fade down after a short pause.")
            }
            MixSlider(title: "Bass", value: $mix.bass)
            MixSlider(title: "Mid", value: $mix.mid)
            MixSlider(title: "Treble", value: $mix.treble)
        }.tint(CrispStyle.button)
    }
}
