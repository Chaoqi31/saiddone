import Foundation
import SaidDoneCore

/// Where on-device models live, which are complete, and how they get there. Everything sits under Application
/// Support: a model under ~/Documents would trigger the Documents privacy prompt on every load.
public struct ModelFiles: Sendable {
    /// Hugging Face snapshot layout: `<root>/models/<repo id>/…`.
    public let root: URL
    /// Link a Qwen3-ASR snapshot that is already in another local Hugging Face cache, instead of downloading it again.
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

    public func isInstalled(_ model: LocalModel) -> Bool {
        if case let .qwenASR(asr) = model {
            // A symlink into an already-downloaded snapshot has no marker: writing one would touch that cache.
            _ = linkExternal(asr)
            let folder = folder(model)
            return FileManager.default.fileExists(atPath: marker(model).path)
                || (Self.isSymlink(folder) && Self.hasWeights(folder))
        }
        return FileManager.default.fileExists(atPath: marker(model).path)
    }

    /// The directory mlx-audio should load, once `isInstalled` is true.
    func qwenASRDirectory(_ model: QwenASRModel) -> URL? {
        guard isInstalled(.qwenASR(model)) else { return nil }
        return folder(.qwenASR(model)).resolvingSymlinksInPath()
    }

    public func installed() -> Set<LocalModel> { Set(LocalModel.all.filter(isInstalled)) }

    /// Idempotent: finished files are not downloaded again. A model counts as installed only once every file is in.
    public func download(_ model: LocalModel, mirror: Bool,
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
            switch model {
            case let .whisper(whisper):
                try await WhisperKitTranscriber.download(whisper, into: self, endpoint: endpoint, progress: progress)
            case let .qwen(qwen):
                try await MLXChatModel.download(qwen, into: self, endpoint: endpoint, progress: progress)
            case let .qwenASR(asr):
                try await Qwen3ASRTranscriber.download(asr, into: self, endpoint: endpoint, progress: progress)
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
                return try await download(model, mirror: false, progress: progress)
            }
            throw failure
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
            // Remember the removal. Otherwise the next install check links the external snapshot straight back.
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

    /// Points our folder at a snapshot another app already finished. Copying the weights would spend another 2.3 GB.
    @discardableResult
    private func linkExternal(_ model: QwenASRModel) -> Bool {
        let folder = folder(.qwenASR(model))
        if Self.isSymlink(folder), Self.hasWeights(folder) { return true }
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

    private static func hasWeights(_ folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.appending(path: "model.safetensors").path)
    }

    private static func isSymlink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }
}

/// Hugging Face hub caches that may already hold a Qwen3-ASR snapshot (`models--org--name/snapshots/<rev>`).
struct QwenASRLocator: Sendable {
    var roots: [URL]

    static let standard = QwenASRLocator(roots: [
        URL.applicationSupportDirectory.appending(path: "SGLang Omni/models"),
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cache/huggingface/hub"),
        URL.cachesDirectory.appending(path: "huggingface/hub"),
    ])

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
            for directory in ordered where FileManager.default.fileExists(atPath: directory.appending(path: "model.safetensors").path) {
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
