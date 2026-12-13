import Combine
import Foundation

enum OptionalModel: String, CaseIterable, Identifiable, Sendable {
    case speakerGate = "speaker-gate", accentFast = "accent-fast", accentCloned = "accent-cloned"
    var id: String { rawValue }

    var title: String {
        switch self {
        case .speakerGate: "My Voice Lock (Speaker Gate)"
        case .accentFast: "Fast Streaming Accent (Seed-VC v1)"
        case .accentCloned: "Cloned Voice + Accent (Seed-VC v2)"
        }
    }

    var subtitle: String {
        switch self {
        case .speakerGate: "CAMPPlus speaker verification model · Ducks other voices nearby"
        case .accentFast: "Real-time English accent conversion weights"
        case .accentCloned: "High-fidelity cloned-voice accent conversion weights"
        }
    }

    var sizeLabel: String {
        switch self {
        case .speakerGate: "~28 MB"
        case .accentFast: "~142 MB"
        case .accentCloned: "~353 MB"
        }
    }

    var repository: String { self == .speakerGate ? "funasr/campplus" : "Plachta/Seed-VC" }

    struct File: Sendable {
        let path: String
        let bytes: Int64
        let sourceOverride: URL?
        var name: String { URL(fileURLWithPath: path).lastPathComponent }

        init(_ path: String, _ bytes: Int64, sourceOverride: String? = nil) {
            self.path = path
            self.bytes = bytes
            self.sourceOverride = sourceOverride.flatMap(URL.init(string:))
        }
    }

    // Estimates in the catalog are for display. Weight progress by actual
    // resolve sizes, replacing estimates with Content-Length as files arrive.
    var files: [File] {
        switch self {
        case .speakerGate:
            return [File("campplus_cn_common.bin", 28_036_335)]
        case .accentFast:
            return [File("DiT_uvit_tat_xlsr_ema.pth", 142_112_203),
                    File("config_dit_mel_seed_uvit_xlsr_tiny.yml", 2_100)]
        case .accentCloned:
            // Current upstream names used by Seed-VC's vc_wrapper and engine.py.
            return [File("v2/cfm_small.pth", 353_349_694),
                    File("configs/v2/vc_wrapper.yaml", 2_895,
                         sourceOverride: "https://raw.githubusercontent.com/Plachtaa/seed-vc/main/configs/v2/vc_wrapper.yaml")]
        }
    }

    func source(_ file: File) -> URL {
        file.sourceOverride ?? URL(string: "https://huggingface.co/\(repository)/resolve/main/\(file.path)")!
    }
}

private struct ModelStorage: Sendable {
    let directory: URL
    let root: String
    let cacheRoots: [URL]
    var models: URL { directory.appendingPathComponent("models", isDirectory: true) }
    var recordings: URL { directory.appendingPathComponent("studio-test", isDirectory: true) }
    func folder(_ model: OptionalModel) -> URL { models.appendingPathComponent(model.id, isDirectory: true) }

    static func isLink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
    }

    var unfinishedTakes: [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return entries.filter { url in
            let name = url.lastPathComponent
            return name.hasPrefix(".take-") && UUID(uuidString: String(name.dropFirst(6))) != nil
        }
    }

    func checkParents() throws {
        if Self.isLink(directory) || Self.isLink(models) { throw CocoaError(.fileWriteNoPermission) }
    }

    static func bytes(_ url: URL) -> Int64 {
        guard !isLink(url), let entries = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else { return 0 }
        var result: Int64 = 0
        for case let file as URL in entries {
            if let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               values.isRegularFile == true { result += Int64(values.fileSize ?? 0) }
        }
        return result
    }

    static func fileSize(_ url: URL) -> Int64 {
        guard let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else { return 0 }
        return Int64(values.fileSize ?? 0)
    }

    private func completeSize(_ files: [URL]) -> Int64? {
        let sizes = files.map(Self.fileSize)
        return sizes.allSatisfy { $0 > 0 } ? sizes.reduce(0, +) : nil
    }

    // Developer and shared HF caches are read-only and never reclaimable.
    private func externalSize(_ model: OptionalModel) -> Int64? {
        let vendor = URL(fileURLWithPath: root).appendingPathComponent("audio/live-accent/.vendor/seed-vc")
        var caches = cacheRoots
        if !root.isEmpty {
            let checkpoints = vendor.appendingPathComponent("checkpoints")
            caches += [checkpoints, URL(fileURLWithPath: root + "/audio/live-accent/.cache/hf/hub")]
            for location in [checkpoints, URL(fileURLWithPath: root + "/audio/live-df"),
                             URL(fileURLWithPath: root + "/models/" + model.id)] {
                if let size = completeSize(model.files.map { location.appendingPathComponent($0.name) }) { return size }
            }
        }
        for cache in caches {
            let name = "models--" + model.repository.replacingOccurrences(of: "/", with: "--")
            let snapshots = cache.appendingPathComponent(name + "/snapshots")
            for snapshot in (try? FileManager.default.contentsOfDirectory(at: snapshots, includingPropertiesForKeys: nil)) ?? [] {
                if let size = completeSize(model.files.map { snapshot.appendingPathComponent($0.path) }) { return size }
                if model == .accentCloned, !root.isEmpty,
                   let size = completeSize([snapshot.appendingPathComponent("v2/cfm_small.pth"),
                                            vendor.appendingPathComponent("configs/v2/vc_wrapper.yaml")]) { return size }
            }
        }
        return nil
    }

    struct Usage: Sendable {
        var local: [OptionalModel: Int64] = [:]
        var installed: [OptionalModel: Int64] = [:]
        var external: Set<OptionalModel> = []
        var recordings: Int64 = 0
    }

    func scan() -> Usage {
        var result = Usage()
        if !Self.isLink(directory) {
            result.recordings = unfinishedTakes.reduce(Self.bytes(recordings)) { $0 + Self.bytes($1) }
        }
        let safe = (try? checkParents()) != nil
        for model in OptionalModel.allCases {
            let location = folder(model)
            if safe && !Self.isLink(location) {
                result.local[model] = Self.bytes(location)
                let files = model.files.map { location.appendingPathComponent($0.name) }
                if !files.contains(where: Self.isLink), completeSize(files) != nil {
                    result.installed[model] = result.local[model]
                    continue
                }
            }
            if let size = externalSize(model) {
                result.external.insert(model)
                result.installed[model] = size
            }
        }
        return result
    }
}

@MainActor
final class ModelManager: ObservableObject {
    enum State: Equatable {
        case notInstalled, downloading(progress: Double, detail: String), installed(bytes: Int64), failed(String)
    }

    @Published private(set) var states: [OptionalModel: State] = [:]
    @Published private(set) var scanned = false
    @Published private var usage = ModelStorage.Usage()
    @Published var storageError: String?
    var onDelete: ((OptionalModel) -> Void)?
    var beforeClearRecordings: (() -> Void)?
    private let storage: ModelStorage
    private let supported: Set<OptionalModel>
    private let configuration: URLSessionConfiguration
    private var active: [OptionalModel: ModelDownload] = [:]
    private var revision = 0
    var directory: URL { storage.directory }
    var modelBytes: Int64 { usage.local.values.reduce(0, +) }
    var recordingBytes: Int64 { usage.recordings }
    var totalBytes: Int64 { modelBytes + recordingBytes }
    var downloading: Bool { !active.isEmpty }

    init(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("CrispLocal", isDirectory: true),
         root: String = "", supported: Set<OptionalModel> = [], cacheRoots: [URL]? = nil, configuration: URLSessionConfiguration = .ephemeral) {
        let env = ProcessInfo.processInfo.environment
        let home = env["HF_HOME"] ?? NSHomeDirectory() + "/.cache/huggingface"
        let cache = env["HF_HUB_CACHE"] ?? env["HUGGINGFACE_HUB_CACHE"] ?? home + "/hub"
        storage = ModelStorage(directory: directory, root: root, cacheRoots: cacheRoots ?? [URL(fileURLWithPath: cache)])
        self.configuration = configuration
        self.supported = supported
        refreshSizes()
    }

    func state(_ model: OptionalModel) -> State { states[model] ?? .notInstalled }
    func localBytes(_ model: OptionalModel) -> Int64 { usage.local[model] ?? 0 }
    func isExternal(_ model: OptionalModel) -> Bool { usage.external.contains(model) }
    func installed(_ model: OptionalModel) -> Bool {
        if case .installed = state(model) { return true }
        return false
    }

    static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    @discardableResult
    func refreshSizes() -> Task<Void, Never> {
        revision += 1
        let version = revision
        return Task { [weak self, storage] in
            guard version == self?.revision else { return }
            let snapshot = await Task.detached(priority: .utility) { storage.scan() }.value
            guard let self, version == self.revision else { return }
            self.usage = snapshot
            for model in OptionalModel.allCases where self.active[model] == nil {
                if let size = snapshot.installed[model] { self.states[model] = .installed(bytes: size) }
                else if case .failed = self.state(model) { continue }
                else { self.states[model] = .notInstalled }
            }
            self.scanned = true
        }
    }

    func canDownload(_ model: OptionalModel) -> Bool { supported.contains(model) }

    func prepareDirectory() throws -> URL {
        guard !ModelStorage.isLink(directory) else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }

    func download(_ model: OptionalModel) {
        guard canDownload(model), scanned, !installed(model), active[model] == nil else { return }
        let folder = storage.folder(model)
        do {
            try storage.checkParents()
            if ModelStorage.isLink(folder) { throw CocoaError(.fileWriteNoPermission) }
            try removeIfPresent(folder)
            usage.local[model] = 0
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { states[model] = .failed(error.localizedDescription); return }
        let transfer = ModelDownload(model: model, folder: folder, owner: self)
        active[model] = transfer
        transfer.start(configuration)
    }

    fileprivate func report(_ transfer: ModelDownload, state: State) {
        let model = transfer.model
        guard active[model] === transfer else { return }
        states[model] = state
        if case .downloading = state { return }
        active[model] = nil
        if case .failed = state { removeFolder(model) }
        if case .installed(let bytes) = state { usage.local[model] = bytes }
        refreshSizes()
    }

    func cancel(_ model: OptionalModel) {
        guard let transfer = active.removeValue(forKey: model) else { return }
        transfer.cancel()
        states[model] = .notInstalled
        removeFolder(model)
        refreshSizes()
    }

    private func removeIfPresent(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch CocoaError.fileNoSuchFile { }
    }

    private func removeFolder(_ model: OptionalModel) {
        do {
            try storage.checkParents()
            try removeIfPresent(storage.folder(model))
            usage.local[model] = 0
        } catch { storageError = error.localizedDescription }
    }

    func delete(_ model: OptionalModel) {
        if active[model] != nil { cancel(model); return }
        if isExternal(model) {
            if localBytes(model) > 0 { removeFolder(model); refreshSizes() }
            return
        }
        onDelete?(model)
        states[model] = .notInstalled
        removeFolder(model)
        refreshSizes()
    }

    func clearTestRecordings() {
        beforeClearRecordings?()
        do {
            guard !ModelStorage.isLink(directory) else { throw CocoaError(.fileWriteNoPermission) }
            try removeIfPresent(storage.recordings)
            for take in storage.unfinishedTakes { try removeIfPresent(take) }
            usage.recordings = 0
        } catch { storageError = error.localizedDescription }
        refreshSizes()
    }

    func clearAllModels() {
        for model in OptionalModel.allCases {
            active.removeValue(forKey: model)?.cancel()
            if !isExternal(model) {
                if installed(model) { onDelete?(model) }
                states[model] = .notInstalled
            }
            removeFolder(model)
        }
        clearTestRecordings()
    }
}

// Each feature has one serial session. Delivering callbacks on the main queue
// orders cancellation, final renames and retries without cross-task file races.
@MainActor
private final class ModelDownload: NSObject, @preconcurrency URLSessionDownloadDelegate {
    let model: OptionalModel
    private let folder: URL
    private weak var owner: ModelManager?
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var index = 0
    private var completed: Int64 = 0
    private var lastDetail = ""
    private var file: OptionalModel.File { model.files[index] }

    init(model: OptionalModel, folder: URL, owner: ModelManager) {
        self.model = model
        self.folder = folder
        self.owner = owner
    }

    func start(_ configuration: URLSessionConfiguration) {
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
        next(model.source(file))
    }

    private func next(_ url: URL) {
        task = session?.downloadTask(with: url)
        progress(0, expected: file.bytes)
        task?.resume()
    }

    func cancel() {
        task?.cancel()
        task = nil
        session?.invalidateAndCancel()
        session = nil
    }

    private func finish(_ state: ModelManager.State) {
        task = nil
        session?.finishTasksAndInvalidate()
        session = nil
        owner?.report(self, state: state)
    }

    private func progress(_ bytes: Int64, expected: Int64) {
        let remaining = model.files.dropFirst(index + 1).reduce(Int64(0)) { $0 + $1.bytes }
        let total = completed + max(bytes, expected > 0 ? expected : file.bytes) + remaining
        let fraction = min(1, max(0, Double(completed + bytes) / Double(total)))
        let detail = String(format: "Downloading · %d%% (%.1f / %.1f MB)", Int(fraction * 100),
                            Double(completed + bytes) / 1e6, Double(total) / 1e6)
        guard detail != lastDetail else { return }
        lastDetail = detail
        owner?.report(self, state: .downloading(progress: fraction, detail: detail))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard task === downloadTask, (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else { return }
        progress(totalBytesWritten, expected: totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard task === downloadTask else { return }
        guard let response = downloadTask.response as? HTTPURLResponse else {
            finish(.failed("Invalid server response.")); return
        }
        guard response.statusCode == 200 else {
            finish(.failed("Couldn’t download \(file.name) (HTTP \(response.statusCode)).")); return
        }
        let size = ModelStorage.fileSize(location)
        guard size > 0, response.mimeType != "text/html",
              response.expectedContentLength <= 0 || response.expectedContentLength == size ||
              response.value(forHTTPHeaderField: "Content-Encoding") != nil else {
            finish(.failed("Invalid or incomplete file: \(file.name)")); return
        }
        do {
            let partial = folder.appendingPathComponent(file.name + ".part")
            try FileManager.default.moveItem(at: location, to: partial)
            try FileManager.default.moveItem(at: partial, to: folder.appendingPathComponent(file.name))
            completed += size
            index += 1
            if index < model.files.count { next(model.source(file)) }
            else { finish(.installed(bytes: completed)) }
        } catch { finish(.failed(error.localizedDescription)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard self.task === task, let error else { return }
        finish(.failed(error.localizedDescription))
    }
}
