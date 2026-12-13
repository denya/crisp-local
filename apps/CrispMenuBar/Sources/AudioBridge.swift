import Combine
import Foundation

@MainActor
final class AudioBridge: ObservableObject {
    let side: Side
    let spectrum = Spectrum()
    @Published private(set) var status = "Waiting for call"
    @Published private(set) var running = false
    @Published private(set) var bypass = false
    @Published private(set) var error: String?
    private var helper: Process?
    private var controls: FileHandle?
    private var mix: Mix?
    private var sentMix: Mix?
    private var raw: AudioCapture?
    private var pipeline: Pipeline?
    private var appName: String?
    private var lastUse = Date.distantPast
    private var retry = Date.distantPast
    private var lastLine = ""
    private var desiredBypass = false
    private var sentBypass = false
    private var lastSignal = Date.distantPast
    private var receivedMetric = false
    private var generation = UUID()
    private var launched = Date.distantPast
    private let root: String

    init(_ side: Side, root: String) {
        self.side = side
        self.root = root
    }

    var pid: pid_t? { helper?.processIdentifier }

    func reconcile(_ next: Pipeline, enabled: Bool, needed: Bool, app: String?, mix: Mix? = nil) {
        self.mix = mix
        if spectrum.timestamp != .distantPast && -spectrum.timestamp.timeIntervalSinceNow > 1.65 {
            spectrum.expire()
        }
        if !needed && appName == "Mic preview" { lastUse = .distantPast }
        appName = app
        desiredBypass = !enabled
        if needed { lastUse = Date() }
        if !needed && -lastUse.timeIntervalSinceNow > 4 {
            stop("Waiting for call")
            return
        }
        if pipeline != next {
            stop("Connecting…")
            if needed { lastUse = Date() }
            pipeline = next
            retry = .distantPast
        }
        guard Date() >= retry else { return }
        // An opted-in accent model can take seconds to load. An off route
        // should be audible immediately even before the first model frame.
        if desiredBypass && (!next.signalBypass || (next.accent && !receivedMetric)) {
            if raw == nil { startRaw(next) }
            return
        }
        if helper == nil {
            start(next)
        } else if (!running || raw != nil) && -launched.timeIntervalSinceNow > (next.accent ? 180 : 20) {
            fail(lastLine.isEmpty ? "The audio engine did not start in time." : lastLine)
        } else {
            applySwitch()
            applyMix()
            updateStatus()
        }
    }

    private func applyMix() {
        guard let mix, mix != sentMix, let controls, helper?.isRunning == true else { return }
        // A single short atomic write. If the pipe is full, reconcile retries
        // the latest complete state without blocking the main thread.
        let data = Data((mix.json + "\n").utf8)
        let count = data.withUnsafeBytes { Darwin.write(controls.fileDescriptor, $0.baseAddress!, data.count) }
        if count == data.count { sentMix = mix }
    }

    private func start(_ next: Pipeline) {
        var command = next.launch(mix: mix, root: root)
        let input = mix == nil ? nil : Pipe()
        controls = input?.fileHandleForWriting
        sentMix = mix
        if let fd = controls?.fileDescriptor {
            _ = fcntl(fd, F_SETNOSIGPIPE, 1)
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        }
        if desiredBypass { command.args.append("--bypass") }
        sentBypass = desiredBypass
        receivedMetric = false
        lastLine = ""
        error = nil
        launched = Date()
        status = next.accent ? "Loading voice model…" : "Connecting…"
        let token = UUID()
        generation = token
        do {
            helper = try command.start(root: root, input: input) { [weak self] line in
                guard let self, self.generation == token else { return }
                self.receive(line)
            } onExit: { [weak self] code in
                guard let self, self.generation == token else { return }
                self.fail(self.lastLine.isEmpty ? "Audio engine exited (\(code))." : self.lastLine)
            }
        } catch { fail(error.localizedDescription) }
    }

    private func receive(_ line: String) {
        if let metric = Metric.parse(line) {
            if line.contains("METRIC ") {
                receivedMetric = true
                if bypass != metric.bypass { bypass = metric.bypass }
                applySwitch()
            } else if receivedMetric {
                return // Do not overwrite fresh spectrum data with the 1 Hz log.
            }
            if !running || raw != nil { markReady() }
            spectrum.feed(metric)
            updateStatus()
        } else if line.hasPrefix("LIVE") && pipeline?.signalBypass != true {
            markReady()
            updateStatus()
        } else if !line.isEmpty {
            lastLine = line
            if line.hasPrefix("ERROR:") { error = line }
        }
    }

    private func applySwitch() {
        // SIGUSR1/2 have a fatal default action. The first METRIC proves the
        // live loop installed its handlers. Coalesce any earlier clicks.
        guard receivedMetric, pipeline?.signalBypass == true,
              desiredBypass != sentBypass || (bypass != desiredBypass && -lastSignal.timeIntervalSinceNow > 0.5),
              let helper, helper.isRunning else { return }
        if kill(helper.processIdentifier, desiredBypass ? SIGUSR1 : SIGUSR2) == 0 {
            sentBypass = desiredBypass
            lastSignal = Date()
        } else {
            error = String(cString: strerror(errno))
        }
    }

    private func updateStatus() {
        guard running else { return }
        let label = bypass ? "Bypass (Pass-through)" : appName.map { "Active · " + $0 } ?? "Active"
        if status != label { status = label }
    }

    private func markReady() {
        if pipeline?.signalBypass != true {
            if desiredBypass { return }
            bypass = false
        }
        raw?.stop()
        raw = nil
        running = true
    }

    // Older Werman/DF builds cannot switch in place. Keep the previous path
    // until the replacement has actually delivered its first block.
    private func startRaw(_ next: Pipeline) {
        let capture = AudioCapture()
        raw = capture
        capture.start(source: side == .mic ? next.device : next.virtualUID,
                      destination: side == .mic ? next.virtualUID : next.device) { [weak self, weak capture] _, level in
            guard let self, let capture, self.raw === capture else { return }
            if self.desiredBypass && self.helper != nil {
                self.generation = UUID()
                stopProcess(self.helper)
                self.helper = nil
            }
            if !self.running { self.running = true }
            if !self.bypass { self.bypass = true }
            self.updateStatus()
            self.spectrum.feed(Metric(inRms: level, outRms: level, lsnr: nil, bypass: true,
                                      inBands: nil, outBands: nil))
        } failure: { [weak self, weak capture] message in
            guard let self, let capture, self.raw === capture else { return }
            self.raw = nil
            if self.helper == nil { self.running = false; self.status = "Couldn’t start audio" }
            self.error = message
            self.retry = Date().addingTimeInterval(5)
        }
    }

    private func fail(_ message: String) {
        generation = UUID()
        stopProcess(helper)
        helper = nil
        running = raw != nil
        if !running { spectrum.expire() }
        error = message
        status = running ? "Bypass (Pass-through)" : "Couldn’t start audio"
        retry = Date().addingTimeInterval(pipeline?.nativeControls == true ? 1 : 5)
    }

    func stop(_ message: String, sync: Bool = false) {
        if helper != nil || raw != nil {
            generation = UUID()
            if sync { stopProcessSync(helper) } else { stopProcess(helper) }
            helper = nil
            raw?.stop()
            raw = nil
            spectrum.expire()
        }
        controls = nil
        pipeline = nil
        lastUse = .distantPast
        receivedMetric = false
        if status != message { status = message }
        if running { running = false }
        if bypass { bypass = false }
        if error != nil { error = nil }
    }
}
