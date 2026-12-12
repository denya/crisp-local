import Combine
import Foundation

struct Metric: Decodable {
    let inRms, outRms: Double
    let lsnr: Double?
    let bypass: Bool
    let inBands, outBands: [Double]?

    static func parse(_ line: String) -> Metric? {
        if let tag = line.range(of: "METRIC ") {
            return try? JSONDecoder().decode(Self.self, from: Data(line[tag.upperBound...].utf8))
        }
        // Older helpers print a carriage-return-delimited dB meter or just local SNR.
        func number(_ key: String) -> Double? {
            guard let start = line.range(of: key)?.upperBound,
                  let field = line[start...].split(whereSeparator: \.isWhitespace).first,
                  let value = Double(field), value.isFinite else { return nil }
            return value
        }
        let snr = number("LSNR ")
        if let outDB = number("out ") {
            return Metric(inRms: pow(10, min(0, number("in ") ?? outDB) / 20),
                          outRms: pow(10, min(0, outDB) / 20), lsnr: snr, bypass: false,
                          inBands: nil, outBands: nil)
        }
        guard let snr else { return nil }
        // SNR-only reports are an activity indicator, never a reduction measurement.
        let level = pow(10, min(0, snr - 25) / 20)
        return Metric(inRms: level, outRms: level, lsnr: snr, bypass: false,
                      inBands: nil, outBands: nil)
    }

    static func level(_ rms: Double) -> Double {
        min(1, max(0, (20 * log10(max(1e-6, rms)) + 60) / 54))
    }

    static func bars(_ bands: [Double]?, rms: Double) -> [Double] {
        if let bands, bands.count == 16 {
            return bands.map { max(0, min(1, $0)) }
        }
        // For scalar-only telemetry, draw a horizontal segmented level meter.
        let fill = level(rms) * 16
        return (0..<16).map { min(1, max(0, fill - Double($0))) }
    }
}

@MainActor
final class Spectrum: ObservableObject {
    static let silence = Array(repeating: 0.0, count: 16)
    @Published private(set) var input = silence
    @Published private(set) var output = silence
    @Published private(set) var reduction: Int?
    private var targetIn = silence
    private var targetOut = silence
    private var lastUpdate = Date.distantPast
    private var hold = 0.3
    private var timer: Timer?

    func feed(_ metric: Metric) {
        targetIn = Metric.bars(metric.inBands, rms: metric.inRms)
        targetOut = Metric.bars(metric.outBands, rms: metric.outRms)
        lastUpdate = Date()
        hold = metric.inBands == nil ? 1.05 : 0.32
        if !metric.bypass && metric.inRms > 0.0001 {
            let delta = 20 * log10(max(0.000001, metric.outRms) / metric.inRms)
            reduction = delta < -0.5 ? Int(max(-100, delta.rounded())) : nil
        } else {
            reduction = nil
        }
        guard timer == nil else { return }
        let clock = Timer(timeInterval: 1 / 25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.advance() }
        }
        RunLoop.main.add(clock, forMode: .common)
        timer = clock
    }

    func expire() {
        lastUpdate = .distantPast
        reduction = nil
    }

    private func advance() {
        let idle = -lastUpdate.timeIntervalSinceNow > hold
        if idle {
            targetIn = Self.silence
            targetOut = Self.silence
            reduction = nil
        }
        func smooth(_ current: [Double], _ target: [Double]) -> [Double] {
            zip(current, target).map { old, new in
                let value = old + (new - old) * (new > old ? 0.55 : 0.19)
                return value < 0.002 ? 0 : value
            }
        }
        input = smooth(input, targetIn)
        output = smooth(output, targetOut)
        if idle && input == Self.silence && output == Self.silence {
            timer?.invalidate()
            timer = nil
        }
    }
}

// Read continuously off the UI thread, including the final unterminated error.
// Waiting for EOF before publishing exit keeps a fast failure from racing stderr.
struct LineBuffer {
    private var pending = Data()

    mutating func push(_ data: Data, eof: Bool = false) -> [String] {
        pending.append(data)
        var lines: [String] = []
        while let end = pending.firstIndex(where: { $0 == 10 || $0 == 13 }) {
            if end != pending.startIndex {
                lines.append(String(decoding: pending[..<end], as: UTF8.self))
            }
            pending.removeSubrange(...end)
        }
        if eof || pending.count > 262144 {
            if !pending.isEmpty { lines.append(String(decoding: pending, as: UTF8.self)) }
            pending.removeAll()
        }
        return lines
    }
}

struct Command: Equatable {
    let path: String
    var args: [String]

    @MainActor
    func start(root: String, mergeOutput: Bool = false, onLine: @escaping @MainActor (String) -> Void,
               onExit: @escaping @MainActor (Int32) -> Void) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.currentDirectoryURL = URL(fileURLWithPath: root)
        process.arguments = args
        let pipe = Pipe()
        if mergeOutput { process.standardOutput = pipe }
        else { process.standardOutput = FileHandle.nullDevice }
        process.standardError = pipe
        try process.run()
        DispatchQueue.global(qos: .userInitiated).async {
            let handle = pipe.fileHandleForReading
            var buffer = LineBuffer()
            while true {
                let data = handle.availableData
                let batch = buffer.push(data, eof: data.isEmpty)
                if !batch.isEmpty {
                    DispatchQueue.main.async { batch.forEach { onLine($0) } }
                }
                if data.isEmpty { break }
            }
            process.waitUntilExit()
            let status = process.terminationStatus
            DispatchQueue.main.async { onExit(status) }
        }
        return process
    }
}

func stopProcess(_ process: Process?) {
    guard let process, process.isRunning else { return }
    process.terminate()
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) {
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
}
