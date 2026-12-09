import Foundation

/// Every user setting except secrets (Vault), dictionary terms (DictionaryStore) and launch at login (the system
/// owns that). Loaded leniently: a missing or unreadable key falls back to its default without touching the others.
public struct Preferences: Codable, Equatable, Sendable {
    public var shortcuts: Shortcuts = .default
    public var spokenLanguage: SpokenLanguage = .fixed(.chinese)
    public var translationTarget: Language = .english
    public var speech: SpeechEngine = .whisper(.recommended)
    public var ai: AIEngine = .cloud(CloudPreset.deepseek.defaultEndpoint)
    public var proxy: Proxy?
    /// Download models through hf-mirror.com (Hugging Face is slow or blocked in some regions).
    public var downloadMirror = false
    public var microphone: MicrophoneChoice = .automatic
    public var muteWhileRecording = false
    public var sounds = true
    public var showInDock = true
    public var appearance: Appearance = .system
    public var interfaceLanguage: InterfaceLanguage = .system
    public var historyRetention: Retention = .forever
    public var learnFromCorrections = true
    /// A daily, data-free version ping to GitHub. Off makes a fully local install reach no one.
    public var checkForUpdates = true
    public var personalization = Personalization()
    public var screenContext: ScreenContextMode = .cursor
    public var shareContextWithCloud = true
    public var onboardingCompleted = false

    public var allowsScreenContext: Bool {
        screenContext != .off && (ai.isLocal || shareContextWithCloud)
    }

    public init() {}

    /// Decodes each top-level key on its own, so a setting written by another version (or damaged by hand) resets
    /// only itself. Unparseable data yields the defaults.
    public static func decode(_ data: Data) -> Preferences {
        let defaults = Preferences()
        guard let file = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              var merged = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(defaults))) as? [String: Any]
        else { return defaults }
        for (key, value) in file {
            var candidate = merged
            candidate[key] = value
            if decodes(candidate) { merged = candidate }
        }
        return (try? JSONSerialization.data(withJSONObject: merged))
            .flatMap { try? JSONDecoder().decode(Preferences.self, from: $0) } ?? defaults
    }

    private static func decodes(_ object: [String: Any]) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return false }
        return (try? JSONDecoder().decode(Preferences.self, from: data)) != nil
    }
}

/// The language the user speaks. Auto-detect is a value, not `nil`, so it survives the lenient decode.
public enum SpokenLanguage: Codable, Hashable, Sendable {
    case detect
    case fixed(Language)

    public var language: Language? {
        if case let .fixed(language) = self { language } else { nil }
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = raw == "auto" ? .detect : .fixed(Language(rawValue: raw))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(language?.rawValue ?? "auto")
    }
}

public enum SpeechEngine: Codable, Hashable, Sendable {
    case whisper(WhisperModel)
    case qwenASR(QwenASRModel)
    case cloud(CloudEndpoint)
    /// Volcengine (Doubao) file recognition, its own protocol. Consoles created before 2025 issue an App ID plus an
    /// access token; newer ones issue a single API key, so `appID` is empty.
    case volcengine(appID: String)

    /// Whose credential it needs. nil = on device.
    public var vendor: VendorID? {
        switch self {
        case .whisper, .qwenASR: nil
        case let .cloud(endpoint): endpoint.vendor
        case .volcengine: .volcengine
        }
    }

    public var localModel: LocalModel? {
        switch self {
        case let .whisper(model): .whisper(model)
        case let .qwenASR(model): .qwenASR(model)
        case .cloud, .volcengine: nil
        }
    }
}

public enum AIEngine: Codable, Hashable, Sendable {
    case qwen(QwenModel)
    case cloud(CloudEndpoint)

    public var vendor: VendorID? {
        if case let .cloud(endpoint) = self { endpoint.vendor } else { nil }
    }

    public var localModel: LocalModel? {
        if case let .qwen(model) = self { .qwen(model) } else { nil }
    }

    public var isLocal: Bool { localModel != nil }
}

public struct Proxy: Codable, Hashable, Sendable {
    public var host: String
    public var port: Int

    public init(host: String, port: Int) {
        self.host = host
        self.port = port
    }
}

public enum Appearance: String, Codable, CaseIterable, Sendable {
    case system, light, dark
}

public enum InterfaceLanguage: String, Codable, CaseIterable, Sendable {
    case system
    case english = "en"
    case simplifiedChinese = "zh-Hans"
}

public struct Personalization: Codable, Equatable, Sendable {
    /// Who the user is, for terminology: "iOS engineer; mixes English tech terms into Chinese".
    public var profile = ""
    public var defaultTone = ""
    /// Bundle identifier → tone.
    public var toneByApp: [String: String] = [:]
    /// Site host ("github.com") → tone. A rule also covers its subdomains, so a browser tab on
    /// gist.github.com matches "github.com"; the longest matching host wins.
    public var toneBySite: [String: String] = [:]

    public init(profile: String = "", defaultTone: String = "", toneByApp: [String: String] = [:],
                toneBySite: [String: String] = [:]) {
        self.profile = profile
        self.defaultTone = defaultTone
        self.toneByApp = toneByApp
        self.toneBySite = toneBySite
    }

    /// The tab's site is the most specific, then the app, then the default tone.
    public func tone(for app: String?, site: String? = nil) -> String? {
        if let host = Self.host(site), let tone = toneBySite.hostTone(for: host) { return nonEmpty(tone) }
        if let app, let tone = toneByApp[app] { return nonEmpty(tone) }
        return nonEmpty(defaultTone)
    }

    private func nonEmpty(_ tone: String?) -> String? {
        let trimmed = tone?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// "https://Gist.GitHub.com/x/y?q=1" or "github.com" → "gist.github.com" / "github.com"; nil when invalid.
    public static func host(_ site: String?) -> String? {
        guard let trimmed = site?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !trimmed.contains(where: \.isWhitespace)
        else { return nil }

        let hadScheme = trimmed.contains("://")
        let candidate: String
        if hadScheme {
            candidate = trimmed
        } else {
            guard !trimmed.hasPrefix("/") else { return nil }
            if let colon = trimmed.firstIndex(of: ":") {
                let before = trimmed[..<colon]
                let after = trimmed[trimmed.index(after: colon)...]
                let port = after.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
                guard !before.isEmpty, !port.isEmpty, port.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            }
            candidate = "https://" + trimmed
        }

        guard let components = URLComponents(string: candidate),
              hadScheme || components.user == nil,
              let raw = components.host?.lowercased(),
              !raw.isEmpty
        else { return nil }

        let labels = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ !$0.isEmpty }) else { return nil }
        if !hadScheme, labels.count < 2, raw != "localhost" { return nil }
        return raw
    }
}

extension Dictionary where Key == String, Value == String {
    /// Exact host, else any key the host is a subdomain of. Longest key wins, so "github.com" beats "com".
    func hostTone(for host: String) -> String? {
        if let exact = self[host] { return exact }
        let inherited = keys.filter { host.hasSuffix(".\($0)") }
        return inherited.max { $0.count < $1.count }.flatMap { self[$0] }
    }
}

// MARK: - Microphone

public struct InputDevice: Identifiable, Hashable, Sendable {
    public enum Transport: Hashable, Sendable { case builtIn, bluetooth, usb, other }

    /// CoreAudio device UID: stable across reconnects, unlike AudioDeviceID.
    public let id: String
    public let name: String
    public let transport: Transport

    public init(id: String, name: String, transport: Transport) {
        self.id = id
        self.name = name
        self.transport = transport
    }
}

public enum MicrophoneChoice: Codable, Hashable, Sendable {
    /// The system default input, including a Bluetooth headset. That is the microphone the person is
    /// actually talking into; skipping it records the Mac’s own mic and hears nothing.
    case automatic
    /// The name is kept to say "Blue Yeti isn't connected".
    case device(uid: String, name: String)

    public struct Resolution: Equatable, Sendable {
        /// nil = let the audio engine open the system default.
        public var uid: String?
        /// The chosen device is not connected, so automatic was used instead.
        public var substituted: Bool
    }

    public func resolve(_ devices: [InputDevice], systemDefault: String?) -> Resolution {
        switch self {
        case let .device(uid, _):
            if devices.contains(where: { $0.id == uid }) { return Resolution(uid: uid, substituted: false) }
            return Resolution(uid: Self.automatic.resolve(devices, systemDefault: systemDefault).uid, substituted: true)
        case .automatic:
            guard let systemDefault, devices.contains(where: { $0.id == systemDefault }) else {
                return Resolution(uid: nil, substituted: false)
            }
            return Resolution(uid: systemDefault, substituted: false)
        }
    }
}

extension Preferences {
    /// Defaults for a new install, from the system's first language and its region: the language the user most
    /// likely speaks, Chinese ⇄ English translation, and the Hugging Face mirror where Hugging Face is blocked.
    public static func firstRun(languages: [String], region: String?) -> Preferences {
        var prefs = Preferences()
        let primary = languages.first.map { Locale(identifier: $0).language.languageCode?.identifier ?? $0 } ?? "en"
        prefs.spokenLanguage = Language.spoken.first { $0.rawValue == primary }.map(SpokenLanguage.fixed) ?? .detect
        prefs.translationTarget = primary == Language.english.rawValue ? .chinese : .english
        prefs.downloadMirror = region == "CN"
        return prefs
    }
}
