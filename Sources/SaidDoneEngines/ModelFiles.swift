import Darwin
import Foundation
import SaidDoneCore

/// Where on-device models live, which are complete, and how they get there. Everything sits under Application
/// Support: a model under ~/Documents would trigger the Documents privacy prompt on every load.
public struct ModelFiles: Sendable {
    /// Hugging Face snapshot layout: `<root>/models/<repo id>/…`.
    public let root: URL
    let adoptsExternalModels: Bool
    let externalASR: QwenASRLocator

    public init(root: URL, adoptsExternalModels: Bool = false) {
        self.init(root: root, adoptsExternalModels: adoptsExternalModels, externalASR: .standard)
    }

    init(root: URL, adoptsExternalModels: Bool, externalASR: QwenASRLocator) {
        self.root = root
        self.adoptsExternalModels = adoptsExternalModels
        self.externalASR = externalASR
    }

    public static let standard = ModelFiles(
        root: URL.applicationSupportDirectory.appending(path: "SaidDone/Models", directoryHint: .isDirectory),
        adoptsExternalModels: true)

    /// Every large-v3 variant uses this tokenizer.
    static let whisperTokenizer = "openai/whisper-large-v3"

    /// Pure read-only install check: never creates directories or symlinks on disk.
    public func isInstalled(_ model: LocalModel) -> Bool {
        if case let .qwenASR(asr) = model {
            return qwenASRDirectory(asr) != nil
        }
        return FileManager.default.fileExists(atPath: marker(model).path)
    }

    func qwenASRDirectory(_ model: QwenASRModel) -> URL? {
        let localModel = LocalModel.qwenASR(model)
        let folder = folder(localModel)
        if FileManager.default.fileExists(atPath: marker(localModel).path) {
            return folder.resolvingSymlinksInPath()
        }
        if Self.isSymlink(folder), Self.hasWeights(folder) {
            return folder.resolvingSymlinksInPath()
        }
        if adoptsExternalModels, !isDismissed(model),
           let snapshot = externalASR.snapshot(repoID: model.rawValue) {
            return snapshot
        }
        return nil
    }

    /// Explicitly links an existing external Qwen3-ASR snapshot into SaidDone's model folder.
    @discardableResult
    public func adoptExternal(_ model: QwenASRModel) -> Bool {
        clearDismissed(model)
        return linkExternal(model)
    }

    public func installed() -> Set<LocalModel> { Set(LocalModel.all.filter(isInstalled)) }

    /// Idempotent: finished files are not downloaded again. A model counts as installed only once every file is in.
    public func download(_ model: LocalModel, mirror: Bool, proxy: Proxy? = nil,
                         progress: @escaping @Sendable (Double) -> Void) async throws(DownloadError) {
        if case let .qwenASR(asr) = model {
            clearDismissed(asr)
            if linkExternal(asr) {
                progress(1)
                return
            }
        }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let free = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage ?? .max
            if free < model.approximateBytes + 500_000_000 { throw DownloadError.notEnoughSpace(needed: model.approximateBytes) }

            let endpoint = mirror ? "https://hf-mirror.com" : "https://huggingface.co"
            prepareFolder(for: model)
            if let proxy {
                let session = HTTP.downloadSession(proxy: proxy)
                defer { session.finishTasksAndInvalidate() }
                try await downloadViaSession(model, endpoint: endpoint, session: session, progress: progress)
            } else {
                switch model {
                case let .whisper(whisper):
                    try await WhisperKitTranscriber.download(whisper, into: self, endpoint: endpoint, progress: progress)
                case let .qwen(qwen):
                    try await MLXChatModel.download(qwen, into: self, endpoint: endpoint, progress: progress)
                case let .qwenASR(asr):
                    try await Qwen3ASRTranscriber.download(asr, into: self, endpoint: endpoint, progress: progress)
                }
            }
            try Task.checkCancellation()
            try Data().write(to: marker(model))
            progress(1)
        } catch {
            let failure = Self.map(error)
            // The mirror sometimes answers file HEADs without the size and location the Hub client needs, which
            // fails mid-download and leaves partial files the direct path then chokes on too. Wipe the folder and
            // start over from Hugging Face itself.
            if case let .failed(text) = failure, mirror, text.contains("metadata") {
                try? remove(model)
                return try await download(model, mirror: false, proxy: proxy, progress: progress)
            }
            throw failure
        }
    }

    func downloadViaSession(_ model: LocalModel, endpoint: String, session: URLSession,
                            progress: @escaping @Sendable (Double) -> Void) async throws {
        prepareFolder(for: model)
        switch model {
        case let .whisper(whisper):
            let repo = "argmaxinc/whisperkit-coreml"
            let destination = root.appending(path: "models/\(repo)", directoryHint: .isDirectory)
            let all = try await HubProxyDownloader.listFiles(repoID: repo, endpoint: endpoint, session: session)
            var matched = HubProxyDownloader.filter(all, matching: ["*\(whisper.rawValue)/*"])
            let topFolders = Set(matched.compactMap { $0.split(separator: "/").first.map(String.init) })
            if topFolders.count > 1 {
                matched = HubProxyDownloader.filter(all, matching: ["*openai*\(whisper.rawValue)/*"])
            }
            guard !matched.isEmpty else {
                throw DownloadError.failed("No WhisperKit files matched \(whisper.rawValue)")
            }
            try await HubProxyDownloader.downloadFiles(matched, repoID: repo, endpoint: endpoint,
                                                       into: destination, session: session) { fraction in
                progress(fraction * 0.99)
            }
            try await HubProxyDownloader.downloadSnapshot(
                repoID: Self.whisperTokenizer, endpoint: endpoint,
                matching: ["config.json", "tokenizer.json", "tokenizer_config.json"],
                into: root.appending(path: "models/\(Self.whisperTokenizer)", directoryHint: .isDirectory),
                session: session, progress: { _ in })
        case let .qwen(qwen):
            try await HubProxyDownloader.downloadSnapshot(
                repoID: qwen.rawValue, endpoint: endpoint,
                matching: ["*.safetensors", "*.json", "*.jinja"],
                into: folder(.qwen(qwen)), session: session, progress: progress)
        case let .qwenASR(asr):
            try await HubProxyDownloader.downloadSnapshot(
                repoID: asr.rawValue, endpoint: endpoint,
                matching: ["*.safetensors", "*.json", "*.txt"],
                into: folder(.qwenASR(asr)), session: session, progress: progress)
        }
    }

    private static func map(_ error: Error) -> DownloadError {
        switch error {
        case let error as DownloadError: error
        case is CancellationError: .cancelled
        case let error as URLError: error.code == .cancelled ? .cancelled : .offline
        default: Task.isCancelled ? .cancelled : .failed(error.localizedDescription)
        }
    }

    public func remove(_ model: LocalModel) throws {
        if case let .qwenASR(asr) = model {
            let dismissed = dismissedMarker(asr)
            try FileManager.default.createDirectory(at: dismissed.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: dismissed, options: .atomic)
        }
        let folder = folder(model)
        if FileManager.default.fileExists(atPath: folder.path) || Self.isSymlink(folder) {
            try FileManager.default.removeItem(at: folder)
        }
    }

    public func folder(_ model: LocalModel) -> URL {
        switch model {
        case let .whisper(whisper):
            root.appending(path: "models/argmaxinc/whisperkit-coreml/\(whisper.rawValue)", directoryHint: .isDirectory)
        case let .qwen(qwen):
            root.appending(path: "models/\(qwen.rawValue)", directoryHint: .isDirectory)
        case let .qwenASR(asr):
            root.appending(path: "models/\(asr.rawValue)", directoryHint: .isDirectory)
        }
    }

    private func marker(_ model: LocalModel) -> URL { folder(model).appending(path: ".saiddone-complete") }

    private func dismissedMarker(_ model: QwenASRModel) -> URL { folder(.qwenASR(model)).appendingPathExtension("dismissed") }

    private func isDismissed(_ model: QwenASRModel) -> Bool {
        FileManager.default.fileExists(atPath: dismissedMarker(model).path)
    }

    private func clearDismissed(_ model: QwenASRModel) {
        try? FileManager.default.removeItem(at: dismissedMarker(model))
    }

    func prepareFolder(for model: LocalModel) {
        let dir = folder(model)
        if Self.isBrokenSymlink(dir) {
            try? FileManager.default.removeItem(at: dir)
        } else if case .qwenASR = model, Self.isSymlink(dir), !Self.hasWeights(dir) {
            try? FileManager.default.removeItem(at: dir)
        }
        if case .whisper = model {
            let repoDir = root.appending(path: "models/argmaxinc/whisperkit-coreml", directoryHint: .isDirectory)
            let tokenizerDir = root.appending(path: "models/\(Self.whisperTokenizer)", directoryHint: .isDirectory)
            if Self.isBrokenSymlink(repoDir) { try? FileManager.default.removeItem(at: repoDir) }
            if Self.isBrokenSymlink(tokenizerDir) { try? FileManager.default.removeItem(at: tokenizerDir) }
        }
    }

    /// Points our folder at a snapshot another app already finished. Copying the weights would spend another 2.3 GB.
    @discardableResult
    private func linkExternal(_ model: QwenASRModel) -> Bool {
        let folder = folder(.qwenASR(model))
        if Self.isSymlink(folder) {
            if Self.hasWeights(folder) { return true }
            try? FileManager.default.removeItem(at: folder)
        }
        guard adoptsExternalModels, !isDismissed(model),
              let snapshot = externalASR.snapshot(repoID: model.rawValue) else { return false }
        if FileManager.default.fileExists(atPath: folder.path) { return false }
        do {
            try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: snapshot)
            return Self.hasWeights(folder)
        } catch {
            return false
        }
    }

    static func hasWeights(_ folder: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.appending(path: "config.json").path) else { return false }
        return fm.fileExists(atPath: folder.appending(path: "model.safetensors").path)
            || fm.fileExists(atPath: folder.appending(path: "model.safetensors.index.json").path)
    }

    static func isSymlink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    static func isBrokenSymlink(_ url: URL) -> Bool {
        guard isSymlink(url) else { return false }
        var isDir: ObjCBool = false
        return !(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue)
    }
}

/// Minimal Hugging Face snapshot downloader over an explicit `URLSession` (used when an HTTP/HTTPS proxy is configured,
/// since `swift-transformers` `HubApi` and `WhisperKit.download` use `URLSession.shared` / `.default`).
enum HubProxyDownloader {
    private struct SiblingsResponse: Decodable {
        struct Sibling: Decodable { let rfilename: String }
        let siblings: [Sibling]
    }

    static func downloadSnapshot(repoID: String, endpoint: String, matching globs: [String],
                                 into destination: URL, session: URLSession,
                                 progress: @escaping @Sendable (Double) -> Void) async throws {
        let all = try await listFiles(repoID: repoID, endpoint: endpoint, session: session)
        let matched = filter(all, matching: globs)
        guard !matched.isEmpty else {
            throw DownloadError.failed("No matching model files found in \(repoID)")
        }
        try await downloadFiles(matched, repoID: repoID, endpoint: endpoint,
                                into: destination, session: session, progress: progress)
    }

    static func listFiles(repoID: String, endpoint: String, session: URLSession) async throws -> [String] {
        let base = endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/api/models/\(repoID)/revision/main") else {
            throw DownloadError.failed("Invalid Hugging Face URL for \(repoID)")
        }
        var request = URLRequest(url: url)
        applyAuth(to: &request)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DownloadError.failed("Invalid response listing \(repoID)")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw DownloadError.failed("HTTP \(http.statusCode) listing \(repoID)")
        }
        return try JSONDecoder().decode(SiblingsResponse.self, from: data).siblings.map(\.rfilename)
    }

    static func filter(_ filenames: [String], matching globs: [String]) -> [String] {
        guard !globs.isEmpty else { return filenames }
        return filenames.filter { name in
            globs.contains { pattern in
                fnmatch(pattern, name, 0) == 0
            }
        }
    }

    static func downloadFiles(_ filenames: [String], repoID: String, endpoint: String,
                              into destination: URL, session: URLSession,
                              progress: @escaping @Sendable (Double) -> Void) async throws {
        let base = endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let fm = FileManager.default
        if ModelFiles.isBrokenSymlink(destination) {
            try fm.removeItem(at: destination)
        }
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let total = max(1, filenames.count)
        for (index, relative) in filenames.enumerated() {
            try Task.checkCancellation()
            let target = destination.appending(path: relative)
            let parent = target.deletingLastPathComponent()
            if ModelFiles.isBrokenSymlink(parent) {
                try fm.removeItem(at: parent)
            }
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            let encoded = relative
                .split(separator: "/", omittingEmptySubsequences: false)
                .map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
                .joined(separator: "/")
            guard let url = URL(string: "\(base)/\(repoID)/resolve/main/\(encoded)") else {
                throw DownloadError.failed("Invalid file URL for \(relative)")
            }
            var request = URLRequest(url: url)
            applyAuth(to: &request)
            let (tempURL, response) = try await session.download(for: request)
            defer { try? fm.removeItem(at: tempURL) }
            guard let http = response as? HTTPURLResponse else {
                throw DownloadError.failed("Invalid response downloading \(relative)")
            }
            guard (200..<300).contains(http.statusCode) else {
                throw DownloadError.failed("HTTP \(http.statusCode) downloading \(relative)")
            }
            if fm.fileExists(atPath: target.path) || ModelFiles.isSymlink(target) {
                try fm.removeItem(at: target)
            }
            try fm.moveItem(at: tempURL, to: target)
            progress(Double(index + 1) / Double(total))
        }
    }

    private static func applyAuth(to request: inout URLRequest) {
        let env = ProcessInfo.processInfo.environment
        if let token = env["HF_TOKEN"] ?? env["HUGGING_FACE_HUB_TOKEN"], !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
    }
}

/// Hugging Face hub caches that may already hold a Qwen3-ASR snapshot (`models--org--name/snapshots/<rev>`).
struct QwenASRLocator: Sendable {
    var roots: [URL]

    static var standard: QwenASRLocator { standard() }

    static func standard(environment: [String: String] = ProcessInfo.processInfo.environment) -> QwenASRLocator {
        var roots: [URL] = []
        func appendPath(_ raw: String?, suffix: String? = nil) {
            guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return }
            let expanded = NSString(string: raw).expandingTildeInPath
            var url = URL(fileURLWithPath: expanded, isDirectory: true)
            if let suffix { url = url.appending(path: suffix, directoryHint: .isDirectory) }
            roots.append(url)
        }
        appendPath(environment["SAIDDONE_QWEN_ASR_CACHE_DIR"])
        if let hfHub = environment["HF_HUB_CACHE"], !hfHub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            appendPath(hfHub)
        } else {
            appendPath(environment["HF_HOME"], suffix: "hub")
        }
        roots.append(FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cache/huggingface/hub", directoryHint: .isDirectory))
        roots.append(URL.cachesDirectory.appending(path: "huggingface/hub", directoryHint: .isDirectory))
        return QwenASRLocator(roots: roots)
    }

    func snapshot(repoID: String) -> URL? {
        let folder = "models--" + repoID.replacingOccurrences(of: "/", with: "--")
        for root in roots {
            let repo = root.appending(path: folder, directoryHint: .isDirectory)
            let ref = (try? String(contentsOf: repo.appending(path: "refs/main"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var ordered: [URL] = []
            if let ref, !ref.isEmpty {
                ordered.append(repo.appending(path: "snapshots/\(ref)", directoryHint: .isDirectory))
            }
            if let found = try? FileManager.default.contentsOfDirectory(
                at: repo.appending(path: "snapshots", directoryHint: .isDirectory),
                includingPropertiesForKeys: nil) {
                ordered.append(contentsOf: found)
            }
            ordered.append(root.appending(path: repoID, directoryHint: .isDirectory))
            for directory in ordered where ModelFiles.hasWeights(directory) {
                return directory
            }
        }
        return nil
    }
}

public enum DownloadError: Error, Equatable, Sendable {
    case offline
    case notEnoughSpace(needed: Int64)
    case cancelled
    case failed(String)
}
