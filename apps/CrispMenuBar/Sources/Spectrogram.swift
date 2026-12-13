import AppKit
import SwiftUI

enum CrispStyle {
    static let greenColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.45, green: 0.94, blue: 0.70, alpha: 1)
            : NSColor(srgbRed: 0.043, green: 0.415, blue: 0.29, alpha: 1)
    }
    static let amberColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.98, green: 0.76, blue: 0.34, alpha: 1)
            : NSColor(srgbRed: 0.54, green: 0.30, blue: 0.02, alpha: 1)
    }
    static let errorColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 1, green: 0.56, blue: 0.53, alpha: 1)
            : NSColor(srgbRed: 0.68, green: 0.09, blue: 0.10, alpha: 1)
    }
    static let surfaceColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.135, green: 0.142, blue: 0.140, alpha: 0.92)
            : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.80)
    }
    static let canvasColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.095, green: 0.100, blue: 0.098, alpha: 1.0)
            : NSColor(srgbRed: 0.955, green: 0.962, blue: 0.960, alpha: 1.0)
    }
    static let strokeColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 1.0, alpha: 0.09)
            : NSColor(white: 0.0, alpha: 0.08)
    }
    static let mutedColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 0.74, alpha: 1)
            : NSColor(white: 0.35, alpha: 1)
    }
    static let mintColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 110 / 255, green: 231 / 255, blue: 183 / 255, alpha: 1)
            : NSColor(srgbRed: 11 / 255, green: 110 / 255, blue: 79 / 255, alpha: 1)
    }

    static let green = Color(nsColor: greenColor)
    static let amber = Color(nsColor: amberColor)
    static let error = Color(nsColor: errorColor)
    static let surface = Color(nsColor: surfaceColor)
    static let canvas = Color(nsColor: canvasColor)
    static let stroke = Color(nsColor: strokeColor)
    static let muted = Color(nsColor: mutedColor)
    static let button = green
    static let mint = Color(nsColor: mintColor)
    static let signal = Color(red: 110 / 255, green: 231 / 255, blue: 183 / 255)
    static let forest = Color(red: 0.055, green: 0.098, blue: 0.082)
}

struct CrispSwitch: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var isOn: Bool
    var tint: Color = CrispStyle.green
    var label: String

    var body: some View {
        Button {
            withAnimation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.78)) {
                isOn.toggle()
            }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? tint : Color.primary.opacity(0.18))
                    .frame(width: 36, height: 20)
                    .overlay(
                        Capsule()
                            .strokeBorder(isOn ? tint.opacity(0.55) : Color.primary.opacity(0.10), lineWidth: 0.75)
                    )
                Circle()
                    .fill(Color.white)
                    .frame(width: 16, height: 16)
                    .shadow(color: .black.opacity(0.28), radius: 1.5, x: 0, y: 1)
                    .padding(2)
            }
        }
        .buttonStyle(CrispPressStyle())
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(.isButton)
    }
}

private struct CrispPressFeedback: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false
    let pressed: Bool

    func body(content: Content) -> some View {
        content
            .scaleEffect(pressed && !reduceMotion ? 0.97 : 1)
            .brightness(hovering && enabled ? 0.045 : 0)
            .opacity(enabled ? (pressed ? 0.85 : 1) : 0.56)
            .animation(.easeOut(duration: reduceMotion ? 0.15 : 0.12), value: pressed)
            .animation(.easeOut(duration: 0.12), value: hovering)
            .onHover { hovering = $0 }
    }
}

struct CrispPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(CrispPressFeedback(pressed: configuration.isPressed))
    }
}

struct CrispPrimaryButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.controlSize) private var controlSize

    private var metrics: (font: CGFloat, horizontal: CGFloat, vertical: CGFloat) {
        switch controlSize {
        case .mini: (10.5, 8, 3)
        case .small: (11.5, 10, 5)
        case .regular: (12.5, 12, 7)
        case .large: (14, 16, 9)
        case .extraLarge: (16, 20, 11)
        @unknown default: (12.5, 12, 7)
        }
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: metrics.font, weight: .semibold))
            .foregroundStyle(scheme == .dark ? Color(red: 7 / 255, green: 26 / 255, blue: 18 / 255) : .white)
            .padding(.horizontal, metrics.horizontal)
            .padding(.vertical, metrics.vertical)
            .background(
                scheme == .dark ? CrispStyle.signal : Color(red: 14 / 255, green: 122 / 255, blue: 85 / 255),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .modifier(CrispPressFeedback(pressed: configuration.isPressed))
    }
}

struct CrispBreathingDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    let color: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: reduced)) { time in
            let wave = reduced ? 0 : (1 + sin(time.date.timeIntervalSinceReferenceDate * .pi / 1.1)) / 2
            Circle().fill(color).frame(width: 6, height: 6)
                .shadow(color: color.opacity(0.25 + 0.5 * wave), radius: 1 + 3 * wave)
        }
    }
}

struct CrispStatusPill: View {
    let text: String
    let color: Color

    var body: some View {
        HStack(spacing: 4) {
            if text == "LIVE" {
                CrispBreathingDot(color: color)
            } else {
                Circle().fill(color).frame(width: 5.5, height: 5.5)
            }
            Text(text)
                .font(.system(size: 10, weight: .semibold))
                .monospacedDigit()
        }
        .foregroundStyle(color)
        .padding(.horizontal, 7.5)
        .padding(.vertical, 3)
        .background(color.opacity(0.14), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(0.28), lineWidth: 0.75))
    }
}

struct Spectrogram: View {
    @ObservedObject var meter: Spectrum
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let active: Bool
    let bypass: Bool

    var body: some View {
        VStack(spacing: 0) {
            row("IN", input: true)
            Rectangle().fill(.white.opacity(0.08)).frame(height: 0.5)
            row("OUT", input: false)
        }
        .background(CrispStyle.forest, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(CrispStyle.signal.opacity(0.12), lineWidth: 0.75)
        )
        .help("Live input vs output audio spectrum (last 4 seconds)")
    }

    private func row(_ title: String, input: Bool) -> some View {
        let image = meter.raster(input: input)
        return HStack(spacing: 0) {
            Text(title)
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(CrispStyle.signal.opacity(0.85))
                .frame(width: 28)
            ZStack {
                if let image {
                    let tick = floor(meter.timestamp.timeIntervalSinceReferenceDate * 20)
                    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !active || reduceMotion)) { time in
                        let step = min(1, max(0, time.date.timeIntervalSinceReferenceDate * 20 - tick))
                        GeometryReader { proxy in
                            let width = proxy.size.width / CGFloat(image.width - 1)
                            Image(decorative: image, scale: 1)
                                .resizable()
                                .interpolation(.high)
                                .frame(width: proxy.size.width + width, height: proxy.size.height)
                                .offset(x: -width * (reduceMotion ? 1 : step))
                        }
                        .clipped()
                    }
                } else {
                    Rectangle().fill(CrispStyle.signal.opacity(0.14)).frame(height: 1)
                }
            }
            .opacity(active ? (bypass ? 0.65 : 1.0) : 0.45)
            .frame(maxWidth: .infinity)
        }
        .frame(height: 22)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(input ? "Input spectrum" : "Output spectrum")
    }
}
