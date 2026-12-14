import AVFoundation
import Foundation

// Run from the repository root via Tests/run.sh. Pass --benchmark for full-file timings.
@main
struct FileCleanerTests {
    static let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    static let bundle = root.appendingPathComponent("Crisp.app/Contents")
    static let library = bundle.appendingPathComponent("Frameworks")
    static let resources = bundle.appendingPathComponent("Resources")
    static let directory = root.appendingPathComponent("apps/CrispMenuBar/.build/df3-" + UUID().uuidString)
    static let rate = 48_000
    static let frame = 480

    static func main() async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }
        if CommandLine.arguments.contains("--benchmark") {
            try benchmark()
            return
        }
        if CommandLine.arguments.contains("--stress") {
            try checkBatches()
            return
        }
        try checkCuts()
        let input = directory.appendingPathComponent("input.wav")
        let samples = signal(33 * rate + 137)
        try save(samples, input)
        try checkFilter(samples, input)
        try checkVoicedSignal(tonal: false)
        try checkVoicedSignal(tonal: true)
        try await checkCancellation(input)
        try checkFailures(input)
        print("PASS offline DF3 length, format, alignment, seams, attenuation, repeatability and cleanup")
    }

    static func signal(_ count: Int, tonal: Bool = true) -> [Float] {
        var seed: UInt32 = 123
        var result = [Float](repeating: 0, count: count)
        var phase = 0.0
        for i in result.indices {
            let t = Double(i) / Double(rate)
            phase += 2 * .pi * (180 + 37 * sin(4.3 * t)) / Double(rate)
            let voice = 0.13 * abs(sin(5 * t)) * (sin(phase) + 0.4 * sin(3 * phase))
            seed = seed &* 1664525 &+ 1013904223
            let noise = (Double(seed) / Double(UInt32.max) - 0.5) * 0.032
            result[i] = Float((tonal ? voice : 0) + noise)
        }
        return result
    }

    static func save(_ samples: [Float], _ url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(samples.count))!
        buffer.frameLength = buffer.frameCapacity
        buffer.floatChannelData![0].update(from: samples, count: samples.count)
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        try AVAudioFile(forWriting: url, settings: settings).write(from: buffer)
    }

    static func clean(_ input: URL, _ output: URL, workers: Int) throws {
        try FileCleaner.clean(input, to: output, library: library, resources: resources, workers: workers)
    }

    static func load(_ url: URL, count: Int) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let format = file.fileFormat.streamDescription.pointee
        precondition(format.mSampleRate == 48_000 && format.mChannelsPerFrame == 1 &&
                     format.mFormatID == kAudioFormatLinearPCM && format.mBitsPerChannel == 16 &&
                     format.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0)
        precondition(file.length == count, "Expected \(count) samples, got \(file.length)")
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(count))!
        try file.read(into: buffer)
        precondition(buffer.frameLength == count)
        let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: count))
        precondition(samples.allSatisfy(\.isFinite))
        return samples
    }

    static func checkCuts() throws {
        var samples = [Float](repeating: 0.1, count: 22 * rate + 17)
        let quiet = 1_146 * frame
        for i in quiet..<(quiet + 10 * frame) { samples[i] = 0 }
        let cuts = try FileCleaner.chunks(samples, workers: 12)
        precondition(cuts == [0..<(quiet + 5 * frame), (quiet + 5 * frame)..<samples.count])
        let short = try FileCleaner.chunks(Array(samples.prefix(20 * rate - 1)), workers: 12)
        precondition(short.count == 1)
        let exact = try FileCleaner.chunks(Array(samples.prefix(20 * rate)), workers: 12)
        precondition(exact.map(\.count) == [10 * rate, 10 * rate])
    }

    // Independent raw DF3 output: the fourth call must produce the first exported frame.
    static func checkDelay(_ samples: [Float], _ result: [Float]) {
        let handle = dlopen(library.appendingPathComponent("libdeepfilter.dylib").path, RTLD_NOW | RTLD_LOCAL)!
        defer { dlclose(handle) }
        typealias State = UnsafeMutableRawPointer
        typealias Create = @convention(c) (UnsafePointer<CChar>, Float, UnsafePointer<CChar>?) -> State?
        typealias Process = @convention(c) (State, UnsafePointer<Float>, UnsafeMutablePointer<Float>) -> Float
        typealias Free = @convention(c) (State) -> Void
        let create = unsafeBitCast(dlsym(handle, "df_create"), to: Create.self)
        let process = unsafeBitCast(dlsym(handle, "df_process_frame"), to: Process.self)
        let free = unsafeBitCast(dlsym(handle, "df_free"), to: Free.self)
        let state = create(resources.appendingPathComponent("DeepFilterNet3_onnx.tar.gz").path, 60, nil)!
        defer { free(state) }
        var output = [Float](repeating: 0, count: frame)
        samples.withUnsafeBufferPointer { pcm in
            for f in 0..<100 {
                _ = process(state, pcm.baseAddress! + f * frame, &output)
                if f < 3 { continue }
                for i in output.indices {
                    precondition(abs(output[i] - result[(f - 3) * frame + i]) < 3 / 32768,
                                 "Wrong DF3 delay or PCM conversion")
                }
            }
        }
        precondition(result.prefix(97 * frame).contains { abs($0) > 0.001 })
    }

    static func checkFilter(_ samples: [Float], _ input: URL) throws {
        func run(_ name: String, _ workers: Int) throws -> [Float] {
            let url = directory.appendingPathComponent(name + ".wav")
            try clean(input, url, workers: workers)
            return try load(url, count: samples.count)
        }
        let single = try run("single", 1)
        let parallel = try run("parallel", 12)
        checkDelay(samples, parallel)
        let repeated = try run("repeated", 12)
        let quantization: Float = 4 / 32768
        precondition(zip(parallel, repeated).allSatisfy { abs($0 - $1) <= quantization })
        let delta = 20 * log10(rms(parallel) / rms(single))
        // DF3 rejects most of this tonal fixture. Compare the residual in PCM16
        // units as well as dB, where a nearly silent floor magnifies small changes.
        precondition(delta.isFinite && abs(delta) < 1 && abs(rms(single) - rms(parallel)) < 2 / 32768)
        precondition(rms(parallel) < rms(samples) / 50)
        print("RMS single=\(rms(single)) parallel=\(rms(parallel)) difference=\(delta) dB")
        let ranges = try FileCleaner.chunks(samples, workers: 12)
        precondition(ranges.count == 3 && ranges.allSatisfy { $0.count >= 10 * rate })
        for range in ranges.dropFirst() {
            let cut = range.lowerBound
            let seam = (cut - frame)...cut
            func jump(_ values: [Float]) -> Float {
                seam.map { abs(values[$0] - values[$0 - 1]) }.max()!
            }
            print("seam \(cut) max step single=\(jump(single)) parallel=\(jump(parallel))")
            precondition(jump(parallel) <= 2 * jump(single) + quantization)
        }
        // Recreate the second worker independently and check every blend coefficient and phase.
        let cut = ranges[1].lowerBound
        let start = cut - 60 * frame
        let suffix = Array(samples[start..<(cut + rate)])
        let source = directory.appendingPathComponent("suffix.wav")
        let target = directory.appendingPathComponent("filtered.wav")
        try save(suffix, source)
        try clean(source, target, workers: 1)
        let right = try load(target, count: suffix.count)
        for i in (cut - frame)..<(cut + frame) {
            let alpha = min(1, Float(i - cut + frame) / Float(frame))
            let expected = single[i] * (1 - alpha) + right[i - start] * alpha
            precondition(abs(parallel[i] - expected) <= quantization, "Incorrect splice at \(i)")
        }
    }

    static func rms(_ values: [Float]) -> Double {
        sqrt(values.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(values.count))
    }

    static func checkVoicedSignal(tonal: Bool) throws {
        // Changing pitch, formants and syllable envelopes over the same noise floor.
        var samples = signal(23 * rate + 1, tonal: tonal)
        var phase = 0.0
        for i in samples.indices {
            let t = Double(i) / Double(rate)
            let pitch = 128 + 19 * sin(7 * t) + 10 * cos(13 * t)
            phase += 2 * .pi * pitch / Double(rate)
            var voice = 0.0
            let formant = 620 + 210 * sin(9 * t)
            for h in 1...20 {
                let f = Double(h) * pitch
                let low = (f - formant) / 110
                let high = (f - 1_500) / 180
                let weight = 1 / Double(h) + 0.6 / (1 + low * low) + 0.3 / (1 + high * high)
                voice += weight * sin(Double(h) * phase)
            }
            samples[i] += Float(0.09 * voice * max(0, sin(15 * t)))
        }
        let name = tonal ? "voiced-tonal" : "voiced"
        let input = directory.appendingPathComponent(name + ".wav")
        let reference = directory.appendingPathComponent(name + "-single.wav")
        let output = directory.appendingPathComponent(name + "-parallel.wav")
        try save(samples, input)
        try clean(input, reference, workers: 1)
        try clean(input, output, workers: 2)
        let single = try load(reference, count: samples.count)
        let parallel = try load(output, count: samples.count)
        let delta = 20 * log10(rms(parallel) / rms(single))
        print("\(name) RMS single=\(rms(single)) parallel=\(rms(parallel)) difference=\(delta) dB")
        // A sustained competing tone can be learned as noise over many seconds.
        // A fresh worker sees only the specified 600 ms of that history.
        precondition(rms(single) > 0.005 && abs(delta) < (tonal ? 2.0 : 0.5))
    }

    static func checkCancellation(_ input: URL) async throws {
        let fm = FileManager.default
        let target = directory.appendingPathComponent("cancelled.wav")
        let before = Set(try fm.contentsOfDirectory(atPath: directory.path))
        let task = Task.detached { try clean(input, target, workers: 3) }
        for _ in 0..<1_000 {
            if try fm.contentsOfDirectory(atPath: directory.path).contains(where: { $0.hasPrefix(".") }) { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        try await Task.sleep(for: .milliseconds(100))
        let during = try fm.contentsOfDirectory(atPath: directory.path)
        precondition(during.contains { $0.hasPrefix(".") } && !fm.fileExists(atPath: target.path))
        task.cancel()
        do { try await task.value; fatalError("Cancellation ignored") }
        catch is CancellationError {}
        let after = Set(try fm.contentsOfDirectory(atPath: directory.path))
        precondition(after == before)
    }

    static func checkFailures(_ input: URL) throws {
        let target = directory.appendingPathComponent("failed.wav")
        let fake = directory.appendingPathComponent("DeepFilterNet3_onnx.tar.gz")
        try Data("bad model".utf8).write(to: fake)
        do {
            try FileCleaner.clean(input, to: target, library: library, resources: directory)
            fatalError("Invalid checksum accepted")
        } catch is FileCleaner.Failure {}
        precondition(!FileManager.default.fileExists(atPath: target.path))
        let empty = directory.appendingPathComponent("empty.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        _ = try AVAudioFile(forWriting: empty, settings: settings)
        do { try clean(empty, target, workers: 3); fatalError("Empty file accepted") }
        catch is FileCleaner.Failure {}
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        precondition(!names.contains(target.lastPathComponent) && !names.contains { $0.hasPrefix(".") })
    }

    // Force two batches and concurrent creation/free of twelve independent DF3 states.
    static func checkBatches() throws {
        var samples = signal(301 * rate + 137)
        samples[frame] = .nan
        samples[rate] = .infinity
        let input = directory.appendingPathComponent("long.wav")
        try save(samples, input)
        let split = try FileCleaner.chunks(Array(samples.prefix(301 * rate)), workers: 13)[12].lowerBound
        var previous = [Float]()
        for run in 1...2 {
            let output = directory.appendingPathComponent("batch-\(run).wav")
            try clean(input, output, workers: 12)
            let result = try load(output, count: samples.count)
            if run == 2 {
                precondition(zip(result, previous).allSatisfy { abs($0 - $1) <= 4 / 32768 })
            }
            previous = result
        }
        // Verify the carry-over context and alignment just after the batch boundary.
        let suffix = Array(samples[(split - 60 * frame)...])
        let source = directory.appendingPathComponent("last.wav")
        let target = directory.appendingPathComponent("last-clean.wav")
        try save(suffix, source)
        try clean(source, target, workers: 1)
        let expected = try load(target, count: suffix.count)
        // The last batch can itself split. Check its first second before the next cut.
        for i in 0..<rate {
            precondition(abs(previous[split + i] - expected[60 * frame + i]) <= 4 / 32768)
        }
        print("PASS 12 workers, repeated multi-batch DF3, boundary at \(split), \(previous.count) samples")
    }

    static func benchmark() throws {
        print("Active processors \(ProcessInfo.processInfo.activeProcessorCount), auto \(FileCleaner.automaticWorkers)")
        for seconds in [60, 300] {
            let input = directory.appendingPathComponent("bench-\(seconds).wav")
            let samples = signal(seconds * rate)
            try save(samples, input)
            var baseline = 0.0
            for (name, limit) in [("single", 1), ("auto", FileCleaner.automaticWorkers), ("8", 8), ("12", 12)] {
                let output = directory.appendingPathComponent("bench-\(seconds)-\(name).wav")
                let count = try FileCleaner.chunks(samples, workers: limit).count
                let start = ProcessInfo.processInfo.systemUptime
                try clean(input, output, workers: limit)
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                if limit == 1 { baseline = elapsed }
                print(String(format: "%ds %@ workers=%d %.4fs %.3fx", seconds, name, count, elapsed, baseline / elapsed))
                _ = try load(output, count: samples.count)
                try FileManager.default.removeItem(at: output)
            }
        }
    }
}
