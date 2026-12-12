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
        guard !samples.isEmpty, let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let destination = buffer.floatChannelData?[0] else { throw CocoaError(.fileReadCorruptFile) }
        buffer.frameLength = buffer.frameCapacity
        destination.update(from: samples, count: samples.count)
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
        ])
        try file.write(from: buffer)
        return Double(samples.count) / Double(rate)
    }
}
