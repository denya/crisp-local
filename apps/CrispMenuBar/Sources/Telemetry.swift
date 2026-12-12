import Combine
import Foundation
import CoreGraphics

struct Metric: Decodable {
    let inRms, outRms: Double
    let lsnr: Double?
    let bypass: Bool
    let inBands, outBands: [Double]?
    var activityOnly: Bool? = nil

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
                      inBands: nil, outBands: nil, activityOnly: true)
    }

    static func level(_ rms: Double) -> Double {
        min(1, max(0, (20 * log10(max(1e-6, rms)) + 60) / 54))
    }

}

// Four seconds of log-frequency bins. Each frame advances time on receipt,
// never on a free-running idle timer. Old scalar-only helpers get a level trace.
@MainActor
final class Spectrum: ObservableObject {
    private static let width = 80
    private var columns = Array<Metric?>(repeating: nil, count: width)
    private var lastTick: Int?
    private var powerIn = 0.0, powerOut = 0.0
    private(set) var hasBands = false
    private(set) var inputDB: Int?
    private(set) var outputDB: Int?
    private(set) var reduction: Int?
    private(set) var noiseFloor: Int?
    @Published private(set) var timestamp = Date.distantPast
    private(set) var input: [Double] = []
    private(set) var output: [Double] = []
    private var lastReadout = Date.distantPast

    func feed(_ metric: Metric, at now: Date = Date()) {
        let tick = Int(now.timeIntervalSinceReferenceDate * 20)
        let bins = metric.inBands?.count == 16 && metric.outBands?.count == 16
        let delta = tick - (lastTick ?? tick)
        if hasBands != bins || delta < 0 || delta >= Self.width {
            columns = Array(repeating: nil, count: Self.width)
        } else if delta > 0 {
            columns.removeFirst(delta)
            // Stretch slow model frames across their measured duration, not a long outage.
            columns.append(contentsOf: repeatElement(delta <= 15 ? metric : nil, count: delta))
        }
        columns[Self.width - 1] = metric
        hasBands = bins
        input = metric.inBands ?? []
        output = metric.outBands ?? []
        timestamp = now
        lastTick = tick
        powerIn += 0.22 * (metric.inRms * metric.inRms - powerIn)
        powerOut += 0.22 * (metric.outRms * metric.outRms - powerOut)
        if now.timeIntervalSince(lastReadout) >= 0.2 || metric.bypass && reduction != nil {
            lastReadout = now
            func db(_ power: Double) -> Int? {
                power > 1e-9 ? Int((10 * log10(power)).rounded()) : nil
            }
            inputDB = metric.activityOnly == true ? nil : db(powerIn)
            outputDB = metric.activityOnly == true ? nil : db(powerOut)
            // Estimate only when the model has actually observed quiet frames.
            let quiet = columns.compactMap { item -> Double? in
                guard let item, item.inBands != nil, !item.bypass,
                      let snr = item.lsnr, snr < 0, item.inRms > 0 else { return nil }
                return item.inRms
            }.sorted()
            noiseFloor = quiet.count >= 5 ? db(pow(quiet[quiet.count / 4], 2)) : nil
            if let inputDB, !metric.bypass, inputDB > -65, let outputDB, outputDB < inputDB {
                reduction = outputDB - inputDB
            } else { reduction = nil }
        }
    }

    func expire() {
        lastTick = nil
        noiseFloor = nil
        columns = Array(repeating: nil, count: Self.width)
        timestamp = .distantPast
        lastReadout = .distantPast
        inputDB = nil
        outputDB = nil
        reduction = nil
        powerIn = 0
        powerOut = 0
        input = []
        output = []
    }

    // One small raster per row, scaled with interpolation instead of thousands
    // of SwiftUI shapes. Low frequencies sit at the bottom.
    func raster(input isInput: Bool) -> CGImage? {
        guard lastTick != nil else { return nil }
        var pixels = [UInt8](repeating: 0, count: Self.width * 16 * 4)
        for (x, column) in columns.enumerated() {
            guard let column else { continue }
            let bands = isInput ? column.inBands : column.outBands
            let level = Metric.level(isInput ? column.inRms : column.outRms)
            for y in 0..<16 {
                let v: Double
                if hasBands, let bands {
                    v = sqrt(max(0, min(1, bands[y])))
                } else {
                    v = min(1, max(0, level * 8 - abs(Double(y) - 7.5) + 0.5))
                }
                let i = ((15 - y) * Self.width + x) * 4
                pixels[i] = UInt8(v * v * v * (isInput ? 190 : 142))
                pixels[i + 1] = UInt8(v * 255)
                pixels[i + 2] = UInt8(v * (isInput ? 160 : 197))
                pixels[i + 3] = UInt8(v * 255)
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: Self.width, height: 16, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: Self.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil,
                       shouldInterpolate: true, intent: .defaultIntent)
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
    func start(root: String, mergeOutput: Bool = false, input: Pipe? = nil, onLine: @escaping @MainActor (String) -> Void,
               onExit: @escaping @MainActor (Int32) -> Void) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        if !root.isEmpty, FileManager.default.fileExists(atPath: root) {
            process.currentDirectoryURL = URL(fileURLWithPath: root)
        }
        // Optional developer engines must not fetch extra weights behind
        // the download manager, including when restoring saved routes.
        if args.contains("--speaker-gate") || path.contains("/live-accent/") {
            var environment = ProcessInfo.processInfo.environment
            environment["HF_HUB_OFFLINE"] = "1"
            environment["TRANSFORMERS_OFFLINE"] = "1"
            process.environment = environment
        }
        process.arguments = args
        if let input { process.standardInput = input }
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
    let pid = process.processIdentifier
    if getpgid(pid) == pid { kill(-pid, SIGTERM) } else { process.terminate() }
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) {
        if process.isRunning {
            if getpgid(pid) == pid { kill(-pid, SIGKILL) } else { kill(pid, SIGKILL) }
        }
    }
}

func stopProcessSync(_ process: Process?, timeout: TimeInterval = 0.35) {
    guard let process, process.isRunning else { return }
    let pid = process.processIdentifier
    let isGroupLeader = getpgid(pid) == pid
    if isGroupLeader { kill(-pid, SIGTERM) } else { process.terminate() }
    let deadline = Date().addingTimeInterval(timeout)
    while process.isRunning && Date() < deadline {
        usleep(10_000)
    }
    if process.isRunning {
        if isGroupLeader { kill(-pid, SIGKILL) } else { kill(pid, SIGKILL) }
    }
}
