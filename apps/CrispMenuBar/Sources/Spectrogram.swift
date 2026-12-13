import SwiftUI

enum CrispStyle {
    static let greenColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.46, green: 0.94, blue: 0.70, alpha: 1)
            : NSColor(srgbRed: 0.02, green: 0.39, blue: 0.23, alpha: 1)
    }
    static let green = Color(nsColor: greenColor)
    static let errorColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 1, green: 0.58, blue: 0.55, alpha: 1)
            : NSColor(srgbRed: 0.68, green: 0.09, blue: 0.10, alpha: 1)
    }
    static let error = Color(nsColor: errorColor)
    static let button = green
    static let mint = Color(red: 0.61, green: 0.97, blue: 0.80)
    static let forest = Color(red: 0.046, green: 0.129, blue: 0.104)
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
        .background(CrispStyle.forest, in: RoundedRectangle(cornerRadius: 8))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .help("Live input vs output audio spectrum (last 4 seconds)")
    }

    private func row(_ title: String, input: Bool) -> some View {
        let image = meter.raster(input: input)
        return HStack(spacing: 0) {
            Text(title)
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(CrispStyle.mint.opacity(0.85))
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
                    Rectangle().fill(CrispStyle.mint.opacity(0.12)).frame(height: 1)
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
