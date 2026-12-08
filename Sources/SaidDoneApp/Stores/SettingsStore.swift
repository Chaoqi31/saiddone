import Foundation
import Observation
import os
import SaidDoneCore

/// The only in-memory copy of the user's preferences. Views bind to `prefs` directly; critical toggles write
/// immediately while free-form text edits debounce 300 ms and flush cleanly on quit or deinit.
@MainActor @Observable
final class SettingsStore {
    var prefs: Preferences {
        didSet {
            guard prefs != oldValue else { return }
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

    /// Writes any pending preference changes immediately.
    func flush() {
        saveTask?.cancel()
        saveTask = nil
        guard let writer else { return }
        if let data = Self.encode(prefs) {
            writer.stage(data)
            writer.flush()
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
            self.saveTask = nil
        }
    }

    private static func encode(_ prefs: Preferences) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(prefs)
    }

    /// Debounce only rapid text-field edits (personalization strings, proxy host/port, cloud model/URL, Volcengine
    /// App ID); discrete toggles, shortcuts, pickers, and onboarding completion flush immediately.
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

        // Switching speech/AI engine kind or vendor is a discrete action; editing model/URL/App ID is text entry.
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
        // Turning proxy on/off is a toggle; editing host/port while on is text entry.
        if (old.proxy == nil) != (new.proxy == nil) { return false }
        return true
    }
}

/// Holds staged JSON bytes and guarantees a synchronous atomic flush on `deinit` (safe under Swift 6 `nonisolated deinit`).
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

/// The personal dictionary, saved on every change. An unreadable file is backed up aside instead of silently overwritten.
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
