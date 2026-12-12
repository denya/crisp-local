import SwiftUI

enum CrispStyle {
    static let green = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.46, green: 0.94, blue: 0.70, alpha: 1)
            : NSColor(srgbRed: 0.02, green: 0.44, blue: 0.26, alpha: 1)
    })
    static let button = Color(red: 0.03, green: 0.49, blue: 0.29)
    static let mint = Color(red: 0.61, green: 0.97, blue: 0.80)
    static let forest = Color(red: 0.046, green: 0.129, blue: 0.104)
    static let icon = Bundle.main.url(forResource: "Crisp", withExtension: "png").flatMap(NSImage.init(contentsOf:))
}

struct Spectrogram: View {
    @ObservedObject var meter: Spectrum
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let status: String
    let active: Bool
    let bypass: Bool
    let showReduction: Bool

    var body: some View {
        VStack(spacing: 5) {
            VStack(spacing: 0) {
                row("IN", input: true, value: meter.inputDB)
                Rectangle().fill(.white.opacity(0.10)).frame(height: 1)
                row("OUT", input: false, value: meter.outputDB)
            }
            .background(CrispStyle.forest, in: RoundedRectangle(cornerRadius: 9))
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .help("Last 4 seconds · low to high frequencies, bottom to top · levels in dBFS")
            HStack(spacing: 5) {
                Circle().fill(active ? (bypass ? Color.orange : CrispStyle.green) : .secondary.opacity(0.55))
                    .frame(width: 6, height: 6)
                Text(status).lineLimit(1)
                Spacer(minLength: 2)
                if showReduction, let floor = meter.noiseFloor {
                    Text("Noise ≈ \(floor) dBFS").monospacedDigit()
                        .help("Estimated input noise floor during quiet moments in the last four seconds")
                }
                if showReduction, let reduction = meter.reduction {
                    Text("Δ \(reduction) dB").monospacedDigit().foregroundStyle(CrispStyle.green)
                        .help("Average change in signal level from input to output")
                }
            }.font(.caption).foregroundStyle(.secondary)
        }
    }

    private func row(_ title: String, input: Bool, value: Int?) -> some View {
        let image = meter.raster(input: input)
        let label = value.map { "\($0) dBFS" } ?? "—"
        return HStack(spacing: 0) {
            Text(title).font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(CrispStyle.mint).frame(width: 36)
            ZStack {
                if let image {
                    let tick = floor(meter.timestamp.timeIntervalSinceReferenceDate * 20)
                    // Interpolate the latest single-column step, never synthesize
                    // energy or slide data across a gap in the stream.
                    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !active || reduceMotion)) { time in
                        let step = min(1, max(0, time.date.timeIntervalSinceReferenceDate * 20 - tick))
                        GeometryReader { proxy in
                            let width = proxy.size.width / CGFloat(image.width - 1)
                            Image(decorative: image, scale: 1).resizable().interpolation(.high)
                                .frame(width: proxy.size.width + width, height: proxy.size.height)
                                .offset(x: -width * (reduceMotion ? 1 : step))
                        }.clipped()
                    }
                } else {
                    Rectangle().fill(CrispStyle.mint.opacity(0.14)).frame(height: 1)
                }
            }.frame(maxWidth: .infinity)
            Text(label).font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.77)).frame(width: 62)
        }
        .frame(height: 31)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(input ? "Input level" : "Output level")
        .accessibilityValue(label)
    }
}
