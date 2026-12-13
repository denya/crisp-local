import AudioToolbox
import Accelerate
import AVFoundation

// Core Audio converts the chosen devices to a common mono float format. The
// compatibility bridge uses a bounded pool and never saves its audio. All
// mutable state, including Core Audio callbacks, is confined to queue.
final class AudioCapture: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.crisp-local.capture", qos: .userInitiated)
    private var input: AudioQueueRef?
    private var output: AudioQueueRef?
    private var free: [AudioQueueBufferRef] = []
    private var samples = [Float]()
    private var frames = 0
    private var started = false
    private let rate = 48000
    private let bytes: UInt32 = 480 * 4
    private var stopped = false

    typealias Update = @MainActor (_ elapsed: Double, _ rms: Double) -> Void
    typealias Failure = @MainActor (String) -> Void

    func start(source: String, destination: String? = nil,
               update: @escaping Update, failure: @escaping Failure) {
        queue.async { [self] in
            guard !stopped else { return }
            do {
                var format = AudioStreamBasicDescription(mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
                    mFormatFlags: kAudioFormatFlagsNativeFloatPacked, mBytesPerPacket: 4, mFramesPerPacket: 1,
                    mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
                if let destination {
                    try check(AudioQueueNewOutputWithDispatchQueue(&output, &format, 0, queue) { [weak self] _, buffer in
                        self?.free.append(buffer)
                    })
                    if let output { try configure(output, uid: destination, playback: true) }
                } else {
                    samples.reserveCapacity(rate * 8)
                }
                try check(AudioQueueNewInputWithDispatchQueue(&input, &format, 0, queue) {
                    [weak self] stream, buffer, _, _, _ in
                    guard let self, !self.stopped else { return }
                    do {
                        try self.consume(buffer, update: update)
                        try self.check(AudioQueueEnqueueBuffer(stream, buffer, 0, nil))
                    } catch {
                        self.stop()
                        DispatchQueue.main.async { failure(error.localizedDescription) }
                    }
                })
                if let input {
                    try configure(input, uid: source, playback: false)
                    try check(AudioQueueStart(input, nil))
                }
            } catch {
                stop()
                DispatchQueue.main.async { failure(error.localizedDescription) }
            }
        }
    }

    private func check(_ code: OSStatus) throws {
        if code != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(code)) }
    }

    private func configure(_ stream: AudioQueueRef, uid: String, playback: Bool) throws {
        let device = uid as CFString
        try withExtendedLifetime(device) {
            var value = Unmanaged.passUnretained(device)
            try check(AudioQueueSetProperty(stream, kAudioQueueProperty_CurrentDevice, &value,
                                            UInt32(MemoryLayout.size(ofValue: value))))
        }
        for _ in 0..<6 {
            var buffer: AudioQueueBufferRef?
            try check(AudioQueueAllocateBuffer(stream, bytes, &buffer))
            guard let buffer else { throw CocoaError(.fileReadUnknown) }
            if playback { free.append(buffer) }
            else { try check(AudioQueueEnqueueBuffer(stream, buffer, 0, nil)) }
        }
    }

    private func consume(_ buffer: AudioQueueBufferRef, update: @escaping Update) throws {
        let size = buffer.pointee.mAudioDataByteSize
        let count = Int(size) / 4
        guard count > 0 else { return }
        let audio = buffer.pointee.mAudioData.assumingMemoryBound(to: Float.self)
        if let output {
            if let next = free.popLast() {
                memcpy(next.pointee.mAudioData, audio, Int(size))
                next.pointee.mAudioDataByteSize = size
                try check(AudioQueueEnqueueBuffer(output, next, 0, nil))
                if !started && free.count <= 4 {
                    try check(AudioQueueStart(output, nil))
                    started = true
                }
            }
        } else {
            let size = min(count, 8 * rate - samples.count)
            samples.append(contentsOf: UnsafeBufferPointer(start: audio, count: size))
        }
        frames += count
        if frames % (rate / 25) < count {
            var rms: Float = 0
            vDSP_rmsqv(audio, 1, &rms, vDSP_Length(count))
            let elapsed = Double(frames) / Double(rate)
            let value = Double(rms)
            DispatchQueue.main.async { update(elapsed, value) }
        }
    }

    func stop(saveTo url: URL? = nil, completion: (@MainActor (Result<Double, Error>) -> Void)? = nil) {
        queue.async { [self] in
            guard !stopped else { return }
            stopped = true
            // Transfer sole ownership to the disposal queue. No callback
            // uses these handles after stopped is set on the capture queue.
            struct Disposal: @unchecked Sendable {
                let streams: [AudioQueueRef]
                func dispose() { streams.forEach { AudioQueueDispose($0, true) } }
            }
            let disposal = Disposal(streams: [input, output].compactMap { $0 })
            input = nil
            output = nil
            // Synchronous disposal can wait for an outstanding callback.
            DispatchQueue.global().async { disposal.dispose() }
            guard let url, let completion else { return }
            let result = Result { try writeClip(url) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func writeClip(_ url: URL) throws -> Double {
        try Self.validateTake(samples, rate: rate)
        return try Self.writePCM16WAV(samples: samples, sampleRate: rate, to: url)
    }

    enum TakeError: LocalizedError {
        case short, silent
        var errorDescription: String? {
            switch self {
            case .short: return "Recording too short. Speak for at least 0.1 seconds and try again."
            case .silent: return "No audio received. Check microphone access, the input device and mute."
            }
        }
    }

    static func validateTake(_ samples: [Float], rate: Int) throws {
        guard samples.count >= rate / 10 else { throw TakeError.short }
        guard samples.contains(where: { $0.isFinite && abs($0) >= 0.5 / 32767 }) else { throw TakeError.silent }
    }

    static func writePCM16WAV(samples: [Float], sampleRate: Int, to url: URL) throws -> Double {
        guard !samples.isEmpty, sampleRate > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
            throw CocoaError(.fileWriteNoPermission)
        }
        let dataBytes = UInt32(samples.count * MemoryLayout<Int16>.size)
        let byteRate = UInt32(sampleRate * MemoryLayout<Int16>.size)
        var wav = Data()
        wav.reserveCapacity(44 + Int(dataBytes))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) }
        }
        wav.append(contentsOf: "RIFF".utf8)
        appendLE(UInt32(36) &+ dataBytes)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(UInt16(1))
        appendLE(UInt32(sampleRate))
        appendLE(byteRate)
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        wav.append(contentsOf: "data".utf8)
        appendLE(dataBytes)
        for sample in samples {
            let clamped = sample.isFinite ? max(-1.0, min(1.0, sample)) : 0.0
            let scaled = (clamped * 32767.0).rounded()
            let pcm = Int16(max(-32768.0, min(32767.0, scaled)))
            appendLE(pcm)
        }
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tmp) }
        try wav.write(to: tmp, options: [])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
        _ = try fm.replaceItemAt(url, withItemAt: tmp, options: .usingNewMetadataOnly)
        return Double(samples.count) / Double(sampleRate)
    }
}
