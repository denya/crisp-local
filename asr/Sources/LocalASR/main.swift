import Foundation
import FluidAudio
import AVFoundation

struct Segment: Codable { let start: Double; let end: Double; let text: String }
struct Failure: LocalizedError { let why: String; var errorDescription: String? { why } }
struct WorkerRequest: Decodable { let wav: String }
struct WorkerReady: Encodable { let ready: Bool; let loadMs: Double }
struct WorkerReply: Encodable { let ok: Bool; let text: String?; let ms: Double?; let error: String? }

func writeLine<T: Encodable>(_ value: T) throws {
    var data = try JSONEncoder().encode(value)
    data.append(0x0A)
    FileHandle.standardOutput.write(data)
}

func runWorker(modelDir: String) async throws {
    let t0 = ContinuousClock.now
    let models = try AsrModels.loadLocal(from: URL(fileURLWithPath: modelDir), version: .v3)
    let manager = AsrManager(config: .default)
    try await manager.loadModels(models)
    let decoderLayers = await manager.decoderLayerCount
    let loadDur = ContinuousClock.now - t0
    let loadMs = (Double(loadDur.components.seconds) * 1000.0 + Double(loadDur.components.attoseconds) / 1e15)
    try writeLine(WorkerReady(ready: true, loadMs: (loadMs * 10.0).rounded() / 10.0))

    let decoder = JSONDecoder()
    while let line = readLine(strippingNewline: true) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { continue }
        do {
            let req = try decoder.decode(WorkerRequest.self, from: Data(trimmed.utf8))
            let input = URL(fileURLWithPath: req.wav)
            let wav = try AVAudioFile(forReading: input)
            guard wav.length > 0 else {
                try writeLine(WorkerReply(ok: true, text: "", ms: 0.0, error: nil))
                continue
            }
            let ts = ContinuousClock.now
            var state = TdtDecoderState.make(decoderLayers: decoderLayers)
            let result = try await manager.transcribe(input, decoderState: &state)
            let dur = ContinuousClock.now - ts
            let ms = (Double(dur.components.seconds) * 1000.0 + Double(dur.components.attoseconds) / 1e15)
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            try writeLine(WorkerReply(ok: true, text: text, ms: (ms * 10.0).rounded() / 10.0, error: nil))
        } catch {
            try writeLine(WorkerReply(ok: false, text: nil, ms: nil, error: error.localizedDescription))
        }
    }
}

func transcribe() async throws {
    let args = CommandLine.arguments
    if args.count == 3 && args[1] == "--worker" {
        try await runWorker(modelDir: args[2])
        return
    }
    guard args.count == 4 else { throw Failure(why: "usage: LocalASR MODEL_DIR INPUT_WAV OUTPUT_JSON | LocalASR --worker MODEL_DIR") }
    let input = URL(fileURLWithPath: args[2]); let wav = try AVAudioFile(forReading: input)
    let duration = Double(wav.length) / wav.fileFormat.sampleRate
    guard duration > 0 else { throw Failure(why: "Empty audio file") }
    let models = try AsrModels.loadLocal(from: URL(fileURLWithPath: args[1]), version: .v3)
    let manager = AsrManager(config: .default)
    try await manager.loadModels(models)
    var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
    let result = try await manager.transcribe(input, decoderState: &state)
    let words = buildWordTimings(from: result.tokenTimings ?? [])
    if words.isEmpty && !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        throw Failure(why: "Decoder returned text without timestamps; refusing to invent evidence anchors")
    }
    // Group word-time spans at natural pauses/sentence boundaries, with a ceiling for long monologues.
    var segments: [Segment] = []; var phrase: [String] = []; var first = 0.0, last = 0.0
    func flush() {
        if !phrase.isEmpty { segments.append(Segment(start: first, end: max(first, last), text: phrase.joined(separator: " "))); phrase.removeAll(keepingCapacity: true) }
    }
    for w in words {
        guard w.startTime.isFinite && w.endTime.isFinite else { throw Failure(why: "Invalid decoder timestamps") }
        let t = min(duration, max(0, w.startTime)); let e = min(duration, max(t, w.endTime))
        if !phrase.isEmpty && (t - last >= 0.75 || e - first >= 16) { flush() }
        if phrase.isEmpty { first = t; last = e }
        phrase.append(w.word); last = max(last, e)
        if let c = w.word.last, ".!?…".contains(c) { flush() }
    }
    flush()
    let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(segments).write(to: URL(fileURLWithPath: args[3]), options: .atomic)
}
do { try await transcribe() } catch { FileHandle.standardError.write(Data("LocalASR: \(error.localizedDescription)\n".utf8)); exit(1) }
