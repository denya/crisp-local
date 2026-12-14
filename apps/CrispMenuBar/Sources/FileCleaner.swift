import SwiftUI
import AudioToolbox
import CryptoKit
import os
import UniformTypeIdentifiers

enum FileCleaner {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    private static let size = 480
    private static let delay = 3
    private static let context = 60 * size
    private static let minimum = 1_000 * size
    static let automaticWorkers = min(ProcessInfo.processInfo.activeProcessorCount, 12)

    // Share only the immutable entry points. A state never leaves its worker.
    private struct Filter: Sendable {
        typealias State = UnsafeMutableRawPointer
        let path: String
        let create: @convention(c) (UnsafePointer<CChar>, Float, UnsafePointer<CChar>?) -> State?
        let length: @convention(c) (State) -> Int
        let process: @convention(c) (State, UnsafePointer<Float>, UnsafeMutablePointer<Float>) -> Float
        let free: @convention(c) (State) -> Void

        func withState<T>(_ body: (State) throws -> T) throws -> T {
            try Task.checkCancellation()
            guard let state = create(path, 60, nil) else { throw Failure("Couldn’t start the noise filter.") }
            defer { free(state) }
            guard length(state) == size else { throw Failure("Unsupported filter frame size.") }
            return try body(state)
        }
    }

    // File length is only a hint for choosing the streaming path. Count actual decoded samples.
    private static func canSplit(_ source: ExtAudioFileRef) -> Bool {
        var length: Int64 = 0
        var format = AudioStreamBasicDescription()
        var bytes = UInt32(MemoryLayout.size(ofValue: length))
        guard ExtAudioFileGetProperty(source, kExtAudioFileProperty_FileLengthFrames, &bytes, &length) == noErr,
              length > 0 else { return true }
        bytes = UInt32(MemoryLayout.size(ofValue: format))
        guard ExtAudioFileGetProperty(source, kExtAudioFileProperty_FileDataFormat, &bytes, &format) == noErr,
              format.mSampleRate > 0 else { return true }
        return Double(length) >= 20 * format.mSampleRate
    }

    private static func read(_ source: ExtAudioFileRef, into buffer: inout [Float], total: inout Int) throws -> Int {
        var used = 0
        while used < buffer.count {
            try Task.checkCancellation()
            var count = UInt32(buffer.count - used)
            let status = buffer.withUnsafeMutableBufferPointer { data in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 1, mDataByteSize: count * 4, mData: data.baseAddress! + used))
                return ExtAudioFileRead(source, &count, &list)
            }
            guard status == noErr else { throw Failure("Couldn’t decode the recording.") }
            if count == 0 { break }
            used += Int(count)
        }
        total += used
        guard total > 0 else { throw Failure("The recording is empty.") }
        guard total < (Int(UInt32.max) - 4096) / 2 else { throw Failure("Recording exceeds the WAV size limit.") }
        for i in buffer.indices where i >= used || !buffer[i].isFinite { buffer[i] = 0 }
        return used
    }

    private static func write(_ samples: ArraySlice<Float>, to sink: ExtAudioFileRef) throws {
        try samples.withUnsafeBufferPointer { data in
            for offset in stride(from: 0, to: data.count, by: 32_768) {
                try Task.checkCancellation()
                let n = UInt32(min(32_768, data.count - offset))
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 1, mDataByteSize: n * 4,
                    mData: UnsafeMutableRawPointer(mutating: data.baseAddress! + offset)))
                guard ExtAudioFileWrite(sink, n, &list) == noErr else {
                    throw Failure("Couldn’t write WAV. Check free disk space.")
                }
            }
        }
    }

    private static func stream(_ source: ExtAudioFileRef, _ sink: ExtAudioFileRef, _ filter: Filter) throws {
        try filter.withState { state in
            var frame = [Float](repeating: 0, count: size)
            var filtered = frame
            var total = 0, written = 0, warmup = delay
            var eof = false
            while !eof || written < total {
                try Task.checkCancellation()
                if eof {
                    frame = [Float](repeating: 0, count: size)
                } else {
                    eof = try read(source, into: &frame, total: &total) < size
                }
                _ = filter.process(state, frame, &filtered)
                if warmup > 0 { warmup -= 1; continue }
                let n = min(size, total - written)
                for i in filtered.indices where !filtered[i].isFinite { filtered[i] = 0 }
                try write(filtered.prefix(n), to: sink)
                written += n
            }
        }
    }

    static func chunks(_ samples: [Float], start: Int = 0, workers: Int) throws -> [Range<Int>] {
        let count = max(1, min(workers, (samples.count - start) / minimum))
        let frames = (samples.count - start) / size
        var cuts = [start]
        for i in 1..<count {
            try Task.checkCancellation()
            let ideal = start / size + i * frames / count
            let low = max(cuts.last! / size + minimum / size, ideal - 100)
            let high = min(samples.count / size - (count - i) * (minimum / size), ideal + 100)
            var best = min(high, max(low, ideal))
            var least = Double.infinity
            // Search ±1 s in 20 ms steps, cutting at the center of the quietest 100 ms.
            for f in stride(from: low, through: high - 10, by: 2) {
                var energy = 0.0
                for j in (f * size)..<((f + 10) * size) {
                    let x = Double(samples[j])
                    energy += x * x
                }
                if energy < least { least = energy; best = f + 5 }
            }
            cuts.append(best * size)
        }
        cuts.append(samples.count)
        return zip(cuts, cuts.dropFirst()).map { $0..<$1 }
    }

    // Each noninitial result includes the aligned frame just before its cut for the splice.
    private static func render(_ range: Range<Int>, samples: [Float], filter: Filter,
                               stopped: () -> Bool) throws -> [Float] {
        try filter.withState { state in
            let first = max(0, range.lowerBound - size)
            var result = [Float]()
            result.reserveCapacity(range.upperBound - first)
            var frame = [Float](repeating: 0, count: size)
            var tail = frame
            try samples.withUnsafeBufferPointer { input in
                let begin = max(0, range.lowerBound - context)
                for pos in stride(from: begin, to: range.upperBound + delay * size, by: size) {
                    try Task.checkCancellation()
                    if stopped() { throw CancellationError() }
                    // Use real lookahead across internal cuts. Pad only at the end of the recording.
                    if pos + size <= input.count {
                        _ = filter.process(state, input.baseAddress! + pos, &frame)
                    } else {
                        for i in tail.indices { tail[i] = pos + i < input.count ? input[pos + i] : 0 }
                        _ = filter.process(state, tail, &frame)
                    }
                    let aligned = pos - delay * size
                    if aligned < first { continue }
                    for i in frame.indices where !frame[i].isFinite { frame[i] = 0 }
                    result.append(contentsOf: frame.prefix(min(size, range.upperBound - aligned)))
                }
            }
            return result
        }
    }

    private static func renderBatch(_ ranges: [Range<Int>], samples: [Float], filter: Filter) throws -> [[Float]] {
        let group = DispatchGroup()
        let outputs = OSAllocatedUnfairLock(initialState: [[Float]](repeating: [], count: ranges.count))
        let failure = OSAllocatedUnfairLock<Error?>(initialState: nil)
        for (index, range) in ranges.enumerated() {
            DispatchQueue.global(qos: .userInitiated).async(group: group) {
                do {
                    if failure.withLock({ $0 != nil }) { return }
                    let output = try render(range, samples: samples, filter: filter) {
                        failure.withLock { $0 != nil }
                    }
                    outputs.withLock { $0[index] = output }
                } catch {
                    failure.withLock { if $0 == nil { $0 = error } }
                }
            }
        }
        // GCD workers don't inherit the caller's Swift task. Relay cancellation and
        // always join before returning so no worker can outlive the dlopen handle.
        while group.wait(timeout: .now() + .milliseconds(10)) == .timedOut {
            if Task.isCancelled {
                failure.withLock { $0 = CancellationError() }
                group.wait()
                break
            }
        }
        try Task.checkCancellation()
        if let error = failure.withLock({ $0 }) { throw error }
        return outputs.withLock { $0 }
    }

    private static func parallel(_ source: ExtAudioFileRef, _ sink: ExtAudioFileRef,
                                 _ filter: Filter, workers: Int) throws {
        var samples = [Float](), pending = [Float]()
        var block = [Float](repeating: 0, count: 100 * size)
        var total = 0, start = 0
        while true {
            // Bound input and output buffers to about five minutes each. When full,
            // leave one whole chunk for the next batch, including its 600 ms history.
            var eof = false
            while samples.count - start <= 300 * 48_000 {
                let n = try read(source, into: &block, total: &total)
                samples.append(contentsOf: block.prefix(n))
                if n < block.count { eof = true; break }
            }
            var ranges = try chunks(samples, start: start, workers: workers + (eof ? 0 : 1))
            if !eof { ranges.removeLast() }
            let outputs = try renderBatch(ranges, samples: samples, filter: filter)
            for output in outputs {
                let skip = pending.count
                if skip > 0 {
                    for i in 0..<size {
                        let alpha = Float(i) / Float(size)
                        pending[i] = (1 - alpha) * pending[i] + alpha * output[i]
                    }
                    try write(pending[...], to: sink)
                }
                try write(output.dropFirst(skip).dropLast(size), to: sink)
                pending = Array(output.suffix(size))
            }
            if eof {
                try write(pending[...], to: sink)
                return
            }
            samples = Array(samples[(ranges.last!.upperBound - context)...])
            start = context
        }
    }

    static func clean(_ input: URL, to output: URL,
                      library: URL? = Bundle.main.privateFrameworksURL,
                      resources: URL? = Bundle.main.resourceURL,
                      workers: Int = automaticWorkers) throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        guard input.isFileURL, output.isFileURL, input.standardizedFileURL != output.standardizedFileURL,
              !fm.fileExists(atPath: output.path) else {
            throw Failure("Choose a new file name. Existing files are kept intact.")
        }
        guard let library, let resources else { throw Failure("Missing audio resources.") }
        let model = resources.appendingPathComponent("DeepFilterNet3_onnx.tar.gz")
        let digest = SHA256.hash(data: try Data(contentsOf: model))
        guard digest.map({ String(format: "%02x", $0) }).joined() ==
                "c94d91f70911001c946e0fabb4aa9adc37045f45a03b56008cb0c8244cb63616",
              let handle = dlopen(library.appendingPathComponent("libdeepfilter.dylib").path, RTLD_NOW | RTLD_LOCAL)
        else { throw Failure("Couldn’t load the noise filter. Reinstall the app.") }
        defer { dlclose(handle) }
        func symbol<T>(_ name: String) throws -> T {
            guard let pointer = dlsym(handle, name) else { throw Failure("Incomplete noise filter.") }
            return unsafeBitCast(pointer, to: T.self)
        }
        let filter = try Filter(path: model.path, create: symbol("df_create"), length: symbol("df_get_frame_length"),
                                process: symbol("df_process_frame"), free: symbol("df_free"))

        var source: ExtAudioFileRef?
        guard ExtAudioFileOpenURL(input as CFURL, &source) == noErr, let source else {
            throw Failure("Can’t read this recording. Try WAV, MP3, M4A or AIFF.")
        }
        defer { ExtAudioFileDispose(source) }
        var pcm = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4,
            mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        let client = kExtAudioFileProperty_ClientDataFormat
        let bytes = UInt32(MemoryLayout.size(ofValue: pcm))
        guard ExtAudioFileSetProperty(source, client, bytes, &pcm) == noErr else {
            throw Failure("Unsupported audio format.")
        }

        // Publish only a finalized file. A concurrent save must never replace another recording.
        let scratch = output.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }
        let temp = scratch.appendingPathComponent("audio.wav")
        var disk = pcm
        disk.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
        disk.mBitsPerChannel = 16
        disk.mBytesPerFrame = 2
        disk.mBytesPerPacket = 2
        var sink: ExtAudioFileRef?
        guard ExtAudioFileCreateWithURL(temp as CFURL, kAudioFileWAVEType, &disk, nil, 0, &sink) == noErr,
              let sink else { throw Failure("Can’t create WAV in this folder.") }
        var closed = false
        defer { if !closed { ExtAudioFileDispose(sink) } }
        guard ExtAudioFileSetProperty(sink, client, bytes, &pcm) == noErr else {
            throw Failure("Can’t configure WAV output.")
        }
        if workers > 1 && canSplit(source) {
            try parallel(source, sink, filter, workers: min(12, workers))
        } else {
            try stream(source, sink, filter)
        }
        closed = true
        guard ExtAudioFileDispose(sink) == noErr else { throw Failure("Couldn’t finish WAV.") }
        try Task.checkCancellation()
        try fm.moveItem(at: temp, to: output)
    }
}

@MainActor
private final class FileJob: ObservableObject {
    static let shared = FileJob()
    @Published var busy = false
    @Published var result: URL?
    @Published var error: String?
    var worker: Task<Void, Error>?

    func choose() {
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url { save(url) }
    }

    func save(_ input: URL) {
        guard !busy else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        panel.nameFieldStringValue = input.deletingPathExtension().lastPathComponent + "-clean.wav"
        panel.title = "Save cleaned speech as a new WAV"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true
        error = nil
        result = nil
        let task = Task.detached(priority: .utility) { try FileCleaner.clean(input, to: url) }
        worker = task
        Task {
            defer { busy = false; worker = nil }
            do {
                try await task.value
                result = url
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
                let alert = NSAlert(error: error)
                alert.runModal()
            }
        }
    }
}

struct FileCleanerCard: View {
    @ObservedObject private var job = FileJob.shared
    @State private var targeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if job.busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Removing noise…")
                    Spacer()
                    Button("Cancel") { job.worker?.cancel() }
                }
            } else {
                Button(action: job.choose) {
                    Label("Drop audio or choose a file…", systemImage: "waveform.badge.plus")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
                if let error = job.error {
                    Text(error).font(.caption).foregroundStyle(.red)
                } else if let result = job.result {
                    Button("Show " + result.lastPathComponent) {
                        NSWorkspace.shared.activateFileViewerSelecting([result])
                    }.font(.caption).lineLimit(1)
                } else {
                    Text("Clean speech locally · Save as mono WAV").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .background(.primary.opacity(targeted ? 0.14 : 0.05), in: RoundedRectangle(cornerRadius: 12))
        .onDisappear { job.worker?.cancel() }
        .dropDestination(for: URL.self) { urls, _ in
            guard !job.busy, urls.count == 1, let url = urls.first, url.isFileURL else { return false }
            DispatchQueue.main.async { job.save(url) }
            return true
        } isTargeted: { targeted = $0 }
    }
}
