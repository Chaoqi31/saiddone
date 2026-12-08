import Foundation
import Observation
import os
import SaidDoneCore

@MainActor @Observable
final class SettingsStore {
    var prefs: Preferences {
        didSet {
            guard prefs != oldValue else { return }
            dirty = true
            if Self.shouldDebounce(from: oldValue, to: prefs) {
                scheduleSave()
            } else {
                flush()
            }
        }
    }

    @ObservationIgnored private let writer: PendingDiskWriter?
    @ObservationIgnored private let debounce: Duration
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var dirty = false

    /// `url` nil keeps everything in memory (tests, previews).
    init(
        url: URL?,
        languages: [String] = Locale.preferredLanguages,
        region: String? = Locale.current.region?.identifier,
        debounce: Duration = .milliseconds(300)
    ) {
        writer = url.map { PendingDiskWriter(url: $0) }
        self.debounce = debounce
        if let url, let data = try? Data(contentsOf: url) {
            prefs = Preferences.decode(data)
        } else {
            prefs = Preferences.firstRun(languages: languages, region: region)
        }
    }

    func flush() {
        saveTask?.cancel()
        saveTask = nil
        guard dirty, let writer else { return }
        if let data = Self.encode(prefs) {
            writer.stage(data)
            writer.flush()
            dirty = false
        }
    }

    private func scheduleSave() {
        guard let writer, let data = Self.encode(prefs) else { return }
        writer.stage(data)
        saveTask?.cancel()
        let delay = debounce
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.writer?.flush()
            self.dirty = false
            self.saveTask = nil
        }
    }

    private static func encode(_ prefs: Preferences) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(prefs)
    }

    private static func shouldDebounce(from old: Preferences, to new: Preferences) -> Bool {
        guard old.shortcuts == new.shortcuts,
              old.spokenLanguage == new.spokenLanguage,
              old.translationTarget == new.translationTarget,
              old.downloadMirror == new.downloadMirror,
              old.microphone == new.microphone,
              old.muteWhileRecording == new.muteWhileRecording,
              old.sounds == new.sounds,
              old.showInDock == new.showInDock,
              old.appearance == new.appearance,
              old.interfaceLanguage == new.interfaceLanguage,
              old.historyRetention == new.historyRetention,
              old.learnFromCorrections == new.learnFromCorrections,
              old.checkForUpdates == new.checkForUpdates,
              old.onboardingCompleted == new.onboardingCompleted
        else { return false }

        if old.speech != new.speech {
            switch (old.speech, new.speech) {
            case let (.cloud(a), .cloud(b)) where a.vendor == b.vendor: break
            case (.volcengine, .volcengine): break
            default: return false
            }
        }
        if old.ai != new.ai {
            switch (old.ai, new.ai) {
            case let (.cloud(a), .cloud(b)) where a.vendor == b.vendor: break
            default: return false
            }
        }
        if (old.proxy == nil) != (new.proxy == nil) { return false }
        return true
    }
}

private final class PendingDiskWriter: @unchecked Sendable {
    private let url: URL
    private let pending = OSAllocatedUnfairLock<Data?>(initialState: nil)

    init(url: URL) { self.url = url }

    func stage(_ data: Data) {
        pending.withLock { $0 = data }
    }

    func flush() {
        let data = pending.withLock { current -> Data? in
            defer { current = nil }
            return current
        }
        data?.writeAtomically(to: url)
    }

    deinit {
        flush()
    }
}

@MainActor @Observable
final class DictionaryStore {
    var lexicon: Lexicon {
        didSet { if lexicon != oldValue { save() } }
    }

    @ObservationIgnored private let url: URL?

    init(url: URL?) {
        self.url = url
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let url, let data = try? Data(contentsOf: url) {
            if let decoded = try? decoder.decode(Lexicon.self, from: data) {
                lexicon = decoded
            } else {
                let aside = url.deletingLastPathComponent()
                    .appending(path: "dictionary-\(Int(Date().timeIntervalSince1970)).unreadable.json")
                try? FileManager.default.moveItem(at: url, to: aside)
                log.error("dictionary: unreadable file moved aside to \(aside.lastPathComponent, privacy: .public)")
                lexicon = Lexicon()
            }
        } else {
            lexicon = Lexicon()
        }
    }

    private func save() {
        guard let url else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        (try? encoder.encode(lexicon))?.writeAtomically(to: url)
    }
}
