import AppKit
import Foundation
import Observation
import SaidDoneCore
import SaidDoneEngines

/// On-device models: which are installed, which are downloading. Onboarding and Settings share one instance, so a
/// download started in one shows in the other and never runs twice.
@MainActor @Observable
final class ModelLibrary {
    private(set) var installed: Set<LocalModel>
    private(set) var progress: [LocalModel: Double] = [:]
    private(set) var failures: [LocalModel: DownloadError] = [:]

    typealias Downloader = @Sendable (LocalModel, Bool, Proxy?, @escaping @Sendable (Double) -> Void) async throws -> Void

    @ObservationIgnored let files: ModelFiles
    @ObservationIgnored private let downloader: Downloader
    @ObservationIgnored private var downloads: [LocalModel: Task<Void, Never>] = [:]

    init(files: ModelFiles, downloader: Downloader? = nil) {
        self.files = files
        self.downloader = downloader ?? { model, mirror, proxy, progress in
            try await files.download(model, mirror: mirror, proxy: proxy, progress: progress)
        }
        installed = files.installed()
    }

    /// Re-scans the model folder read-only without creating directories or symlinks on disk.
    func refresh() {
        let current = files.installed()
        if current != installed { installed = current }
    }

    func isDownloading(_ model: LocalModel) -> Bool { downloads[model] != nil }

    func download(_ model: LocalModel, mirror: Bool, proxy: Proxy? = nil) {
        guard downloads[model] == nil, !installed.contains(model) else { return }
        failures[model] = nil
        progress[model] = 0
        let downloader = downloader
        downloads[model] = Task {
            do {
                try await downloader(model, mirror, proxy) { [weak self] fraction in
                    Task { @MainActor in
                        guard let self, self.progress[model] != nil else { return }
                        self.progress[model] = max(self.progress[model] ?? 0, fraction)
                    }
                }
                installed.insert(model)
            } catch let error as DownloadError {
                if error != .cancelled { failures[model] = error }
            } catch is CancellationError {
                // Cancelled cleanly.
            } catch {
                if !Task.isCancelled { failures[model] = .failed(error.localizedDescription) }
            }
            progress[model] = nil
            downloads[model] = nil
        }
    }

    func cancel(_ model: LocalModel) { downloads[model]?.cancel() }

    func remove(_ model: LocalModel) {
        cancel(model)
        try? files.remove(model)
        installed.remove(model)
    }

    func reveal() {
        try? FileManager.default.createDirectory(at: files.root, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([files.root])
    }
}
