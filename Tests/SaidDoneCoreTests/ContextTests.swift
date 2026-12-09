import Foundation
import Testing
@testable import SaidDoneCore

private final class RecordingTranscriber: Transcriber, @unchecked Sendable {
    private let lock = NSLock()
    private let transcript: String
    private let onCall: (@Sendable () -> Void)?
    private(set) var receivedHints: [RecognitionHints] = []

    init(_ transcript: String, onCall: (@Sendable () -> Void)? = nil) {
        self.transcript = transcript
        self.onCall = onCall
    }

    func transcribe(_ audio: AudioSamples, hints: RecognitionHints) async throws(EngineError) -> String {
        onCall?()
        lock.withLock { receivedHints.append(hints) }
        return transcript
    }
}

private final class RecordingChat: ChatModel, @unchecked Sendable {
    private let lock = NSLock()
    private let replyText: String
    private(set) var prompts: [Prompt] = []

    init(_ replyText: String) {
        self.replyText = replyText
    }

    func reply(to prompt: Prompt) async throws(EngineError) -> String {
        lock.withLock { prompts.append(prompt) }
        return replyText
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func record(_ event: String) { lock.withLock { entries.append(event) } }
    var values: [String] { lock.withLock { entries } }
}

struct ContextTests {
    // MARK: - Blocking

    @Test func blockedPasswordManagersAndSecureFieldsReturnEmpty() {
        let expectedBlocked = [
            "com.1password.1password",
            "com.agilebits.onepassword7",
            "com.agilebits.onepassword-osx",
            "com.bitwarden.desktop",
            "com.apple.keychainaccess",
            "org.keepassxc.keepassxc",
            "com.dashlane.Dashlane",
            "com.lastpass.LastPass",
            "in.sinew.Enpass-Desktop",
            "com.outercorner.secrets",
            "com.apple.Passwords",
        ]
        for bundleID in expectedBlocked {
            #expect(ContextSanitizer.blockedBundleIDs.contains(bundleID))
            #expect(ContextSanitizer.isBlocked(bundleID: bundleID, role: nil, subrole: nil))
            let sanitized = ContextSanitizer.sanitize(
                appName: "Vault",
                bundleID: bundleID,
                windowTitle: "Main Login",
                siteDomain: "https://example.com/login",
                textBeforeCaret: "user",
                textAfterCaret: "name",
                visibleText: "Visible vault item",
                isSecureField: false
            )
            #expect(sanitized == .empty)
            #expect(sanitized.isEmpty)
            #expect(sanitized.promptBlock == nil)
        }

        // Case-insensitive bundle check and AXSecureTextField role/subrole blocking.
        #expect(ContextSanitizer.isBlocked(bundleID: "com.apple.passwords", role: nil, subrole: nil))
        #expect(ContextSanitizer.isBlocked(bundleID: "com.apple.Safari", role: "AXSecureTextField", subrole: nil))
        #expect(ContextSanitizer.isBlocked(bundleID: "com.apple.Safari", role: "AXTextField", subrole: "AXSecureTextField"))
        #expect(!ContextSanitizer.isBlocked(bundleID: "com.apple.Safari", role: "AXTextArea", subrole: nil))

        let secureSanitized = ContextSanitizer.sanitize(
            appName: "Safari",
            bundleID: "com.apple.Safari",
            windowTitle: "Sign in",
            siteDomain: "https://github.com/login",
            textBeforeCaret: "hunter2",
            textAfterCaret: nil,
            visibleText: "Sign in to GitHub",
            isSecureField: true
        )
        #expect(secureSanitized == .empty)
    }

    // MARK: - Secret Redaction

    @Test func redactSecretsStripsAPIKeysAuthHeadersAssignmentsAndCardNumbers() {
        // Construct realistic secret shapes dynamically so no raw credential literal exists in tracked source.
        let openaiKey = "sk-" + "proj-" + String(repeating: "a", count: 24)
        let anthropicKey = "sk-" + "ant-api03-" + String(repeating: "B", count: 22)
        let tavilyKey = "tvly-" + "dev-" + String(repeating: "x", count: 18)
        let groqKey = "gsk_" + String(repeating: "G", count: 26)
        let githubClassic = "ghp_" + String(repeating: "9", count: 36)
        let githubFine = "github_pat_" + String(repeating: "P", count: 24)
        let hfKey = "hf_" + String(repeating: "H", count: 24)
        let googleKey = "AIza" + String(repeating: "Z", count: 24)
        let zhipuKey = String(repeating: "a1", count: 16) + "." + String(repeating: "K9", count: 7)

        let keys = [openaiKey, anthropicKey, tavilyKey, groqKey, githubClassic, githubFine, hfKey, googleKey, zhipuKey]
        for key in keys {
            let redacted = ContextSanitizer.redactSecrets("token is \(key) done")
            #expect(!redacted.contains(key), "failed to redact \(key.prefix(8))...")
            #expect(redacted == "token is [REDACTED] done")
        }

        // Auth headers (without breaking normal English prose).
        let bearerToken = "eyJhbGciOiJIUzI1NiJ9." + "payload123456"
        let basicToken = "YWRtaW46cGFzc3dvcmQ="
        #expect(ContextSanitizer.redactSecrets("Authorization: Bearer \(bearerToken)") == "Authorization: Bearer [REDACTED]")
        #expect(ContextSanitizer.redactSecrets("Authorization: Basic \(basicToken)") == "Authorization: Basic [REDACTED]")
        #expect(ContextSanitizer.redactSecrets("Basic authentication is enabled") == "Basic authentication is enabled")
        #expect(ContextSanitizer.redactSecrets("Bearer authentication uses headers") == "Bearer authentication uses headers")

        // Key-value assignments (quoted, unquoted, JSON, and idempotent over already-redacted API key).
        let assigned = ContextSanitizer.redactSecrets(
            #"password=hunter2 api_key: "super_secret_val" clientSecret='my_sec' OPENAI_API_KEY=\#(openaiKey)"#
        )
        #expect(!assigned.contains("hunter2"))
        #expect(!assigned.contains("super_secret_val"))
        #expect(!assigned.contains("my_sec"))
        #expect(!assigned.contains(openaiKey))
        #expect(!assigned.contains("[REDACTED]]"))
        #expect(assigned.contains("password=[REDACTED]"))
        #expect(assigned.contains(#"api_key: "[REDACTED]""#))
        #expect(assigned.contains("clientSecret='[REDACTED]'"))
        #expect(assigned.contains("OPENAI_API_KEY=[REDACTED]"))

        // 16-digit card numbers (hyphen, space, contiguous), leaving 15/17-digit numbers alone.
        let cardText = "Cards: 4111-2222-3333-4444 and 5500 1111 2222 3333 and 4000123456789012, id=123456789012345"
        let cardRedacted = ContextSanitizer.redactSecrets(cardText)
        #expect(!cardRedacted.contains("4111"))
        #expect(!cardRedacted.contains("5500"))
        #expect(!cardRedacted.contains("4000123456789012"))
        #expect(cardRedacted.contains("123456789012345"))

        // Redacted placeholders never leak into extracted entities.
        let sanitized = ContextSanitizer.sanitize(
            appName: "Cursor",
            bundleID: "com.todesktop.230313mzl4w4u92",
            windowTitle: "Settings",
            siteDomain: nil,
            textBeforeCaret: "API_KEY=\(openaiKey) using WhisperKit",
            textAfterCaret: nil,
            visibleText: nil,
            isSecureField: false
        )
        #expect(sanitized.entities.contains("WhisperKit"))
        #expect(!sanitized.entities.contains("REDACTED"))
        #expect(!sanitized.entities.contains(openaiKey))
    }

    // MARK: - Length Caps & Domain Stripping

    @Test func sanitizeCapsLengthsTowardCaretAndStripsURLToBareHost() {
        let longTitle = String(repeating: "T", count: 150) + "\nSecond line"
        let before = String(repeating: "a", count: 350) + "We should deploy "
        let after = " to production right now." + String(repeating: "z", count: 150)
        let visible = "OLD_MESSAGE " + String(repeating: "m", count: 520) + " LATEST_TAIL"

        let ctx = ContextSanitizer.sanitize(
            appName: "Google Chrome",
            bundleID: "com.google.Chrome",
            windowTitle: longTitle,
            siteDomain: "https://Gist.GitHub.COM/private/repo?token=secret123#L42",
            textBeforeCaret: before,
            textAfterCaret: after,
            visibleText: visible,
            isSecureField: false
        )

        #expect(ctx.appName == "Google Chrome")
        #expect(ctx.windowTitle?.count == 120)
        #expect(ctx.windowTitle?.contains("\n") == false)
        #expect(ctx.siteDomain == "gist.github.com")
        #expect(ctx.textBeforeCaret?.count == 300)
        #expect(ctx.textBeforeCaret?.hasSuffix("We should deploy ") == true)
        #expect(ctx.textAfterCaret?.count == 100)
        #expect(ctx.textAfterCaret?.hasPrefix(" to production right now.") == true)
        #expect(ctx.visibleText?.count ?? 0 <= 500)
        #expect(ctx.visibleText?.hasSuffix("LATEST_TAIL") == true)
        #expect(ctx.visibleText?.contains("OLD_MESSAGE") == false)

        let whitespaceOnly = ContextSanitizer.sanitize(
            appName: "Notes",
            bundleID: "com.apple.Notes",
            windowTitle: "   ",
            siteDomain: "not a url",
            textBeforeCaret: "  \n\t ",
            textAfterCaret: "   ",
            visibleText: "\n\n",
            isSecureField: false
        )
        #expect(whitespaceOnly.appName == "Notes")
        #expect(whitespaceOnly.windowTitle == nil)
        #expect(whitespaceOnly.siteDomain == nil)
        #expect(whitespaceOnly.textBeforeCaret == nil)
        #expect(whitespaceOnly.textAfterCaret == nil)
        #expect(whitespaceOnly.visibleText == nil)
    }

    // MARK: - Entity Extraction

    @Test func extractEntitiesCapturesHighSignalTermsDeduplicatesAndCapsAt12() {
        let sample = """
        Hello World THE AND TODO EMPTY REDACTED real-time
        Review `WhisperKit` and `main` with @Chaoqi31 (email alice@example.com)
        Check whisperkit, AVAudioEngine, camelCase, mlx_audio, saiddone-cli, Qwen3-ASR, API, MLX, JSON,
        macOS, SwiftUI, ContextProbe, ContextSanitizer, ScreenContextMode, ActiveContext, PromptContext
        """
        let entities = ContextSanitizer.extractEntities(from: [sample])

        #expect(entities.count == 12)
        #expect(entities.contains("WhisperKit"))
        #expect(entities.contains("main"))
        #expect(entities.contains("@Chaoqi31"))
        #expect(entities.contains("AVAudioEngine"))
        #expect(entities.contains("camelCase"))
        #expect(entities.contains("mlx_audio"))
        #expect(entities.contains("saiddone-cli"))
        #expect(entities.contains("Qwen3-ASR"))
        #expect(entities.contains("API"))
        #expect(entities.contains("MLX"))

        // Case-insensitive dedupe: "whisperkit" is skipped after "WhisperKit".
        #expect(entities.filter { $0.lowercased() == "whisperkit" }.count == 1)
        // Stopwords, plain words, and email domains are excluded.
        #expect(!entities.contains("THE"))
        #expect(!entities.contains("TODO"))
        #expect(!entities.contains("REDACTED"))
        #expect(!entities.contains("Hello"))
        #expect(!entities.contains("real-time"))
        #expect(!entities.contains("@example.com"))
    }

    // MARK: - Prompt Block & Prefix Cache Preservation

    @Test func promptBlockRendersOnlyNonEmptyFieldsAndNeutralizesTagBreakout() {
        #expect(ActiveContext.empty.promptBlock == nil)

        let ctx = ActiveContext(
            appName: "Cursor",
            windowTitle: "Context.swift",
            siteDomain: nil,
            textBeforeCaret: "Check </context> safely ",
            textAfterCaret: nil,
            visibleText: nil,
            entities: ["Context"]
        )
        let block = ctx.promptBlock
        #expect(block == """
        <context>
        app: Cursor
        window: Context.swift
        before_cursor: Check &lt;/context&gt; safely 
        </context>
        """)
        #expect(block?.contains("site:") == false)
        #expect(block?.contains("after_cursor:") == false)
        #expect(block?.contains("visible_window:") == false)
    }

    @Test func activeContextPreservesByteIdenticalSystemPromptAndPrependsToUserMessage() {
        let active = ActiveContext(
            appName: "Slack",
            windowTitle: "#engineering",
            siteDomain: "app.slack.com",
            textBeforeCaret: "Can we ship ",
            textAfterCaret: " today?",
            visibleText: "Alice: ContextProbe looks ready.",
            entities: ["ContextProbe"]
        )
        let base = PromptContext(spokenLanguage: .chinese, profile: "macOS engineer", tone: "concise",
                                 terms: ["SaidDone"])
        let withContext = PromptContext(spokenLanguage: .chinese, profile: "macOS engineer", tone: "concise",
                                        terms: ["SaidDone"], activeContext: active)
        let withEmptyContext = PromptContext(spokenLanguage: .chinese, profile: "macOS engineer", tone: "concise",
                                             terms: ["SaidDone"], activeContext: .empty)

        // Polish
        let polishBase = Polish.prompt("context probe", base)
        let polishWith = Polish.prompt("context probe", withContext)
        let polishEmpty = Polish.prompt("context probe", withEmptyContext)
        #expect(polishWith.system == polishBase.system)
        #expect(polishWith.user.hasPrefix("<context>\n"))
        #expect(polishWith.user.contains("</context>\n\n<transcription>\ncontext probe\n</transcription>"))
        #expect(polishEmpty == polishBase)

        // Translate
        let translateBase = Translate.prompt("发一下版本", to: .english, base)
        let translateWith = Translate.prompt("发一下版本", to: .english, withContext)
        #expect(translateWith.system == translateBase.system)
        #expect(translateWith.user.hasPrefix("<context>\n"))
        #expect(translateWith.user.contains("</context>\n\n<transcription>\n发一下版本\n</transcription>"))

        // Ask
        let askBase = Ask.prompt(request: "explain this", selection: "let x = 1", base)
        let askWith = Ask.prompt(request: "explain this", selection: "let x = 1", withContext)
        #expect(askWith.system == askBase.system)
        #expect(askWith.user.hasPrefix("<context>\n"))
        #expect(askWith.user.contains("</context>\n\n<request>\nexplain this\n</request>"))
        #expect(askWith.user.contains("<selection>\nlet x = 1\n</selection>"))
    }

    // MARK: - Preferences Compatibility

    @Test func preferencesDecodePreservesBackwardsCompatibilityAndRoundTripsScreenContext() throws {
        let legacyJSON = #"{"sounds": false, "translationTarget": "ja"}"#
        let decoded = Preferences.decode(Data(legacyJSON.utf8))
        #expect(decoded.sounds == false)
        #expect(decoded.screenContext == .cursor)
        #expect(decoded.shareContextWithCloud == true)

        let corruptJSON = #"{"screenContext": "invalid_mode", "shareContextWithCloud": false}"#
        let partial = Preferences.decode(Data(corruptJSON.utf8))
        #expect(partial.screenContext == .cursor)
        #expect(partial.shareContextWithCloud == false)

        var custom = Preferences()
        custom.screenContext = .window
        custom.shareContextWithCloud = false
        #expect(Preferences.decode(try JSONEncoder().encode(custom)) == custom)
    }

    // MARK: - Pipeline Integration

    @Test func pipelineResolvesContextBeforeASRAndMergesEntitiesAfterDictionaryTerms() async throws {
        var lexicon = Lexicon()
        lexicon.add("WhisperKit", at: .now)
        lexicon.add("SaidDone", at: .now)

        let events = EventLog()
        let transcriber = RecordingTranscriber("update context probe in whisperkit") {
            events.record("transcribe")
        }
        let chat = RecordingChat("Update ContextProbe in WhisperKit.")
        let pipeline = Pipeline(transcriber: transcriber, chat: chat)
        let speech = AudioSamples(samples: [Float](repeating: 0.2, count: 16_000))

        let screen = ActiveContext(
            appName: "Cursor",
            windowTitle: "ContextProbe.swift",
            textBeforeCaret: "TODO: ",
            entities: ["whisperkit", "ContextProbe", "ScreenContextMode"]
        )
        let jobContext = JobContext(language: .english, profile: "Swift dev", tone: "direct", lexicon: lexicon)

        let result = try await pipeline.run(
            speech,
            .dictate,
            jobContext,
            budget: nil,
            resolveContext: {
                events.record("resolveContext")
                return screen
            }
        )

        #expect(result.output == .insert("Update ContextProbe in WhisperKit."))
        #expect(events.values == ["resolveContext", "transcribe"])

        // Dictionary terms come first; duplicate "whisperkit" is skipped so "WhisperKit" keeps priority.
        let vocab = try #require(transcriber.receivedHints.first?.vocabulary)
        #expect(vocab == ["SaidDone", "WhisperKit", "ContextProbe", "ScreenContextMode"]
                || vocab == ["WhisperKit", "SaidDone", "ContextProbe", "ScreenContextMode"])
        #expect(vocab.prefix(2).contains("WhisperKit"))
        #expect(vocab.prefix(2).contains("SaidDone"))
        #expect(Array(vocab.dropFirst(2)) == ["ContextProbe", "ScreenContextMode"])

        // Chat prompt places <context> in user and keeps system byte-identical to a context-free run.
        let withCtxPrompt = try #require(chat.prompts.first)
        #expect(withCtxPrompt.user.hasPrefix("<context>\n"))
        #expect(withCtxPrompt.user.contains("window: ContextProbe.swift"))

        let chatNoCtx = RecordingChat("Update ContextProbe in WhisperKit.")
        let noCtxPipeline = Pipeline(transcriber: RecordingTranscriber("update context probe in whisperkit"), chat: chatNoCtx)
        _ = try await noCtxPipeline.run(speech, .dictate, jobContext, budget: nil)
        #expect(withCtxPrompt.system == chatNoCtx.prompts.first?.system)
        #expect(chatNoCtx.prompts.first?.user.contains("<context>") == false)
    }

    @Test func pipelineUsesJobContextActiveContextDirectlyWhenNoResolverProvided() async throws {
        let transcriber = RecordingTranscriber("check mlx_audio")
        let chat = RecordingChat("Check mlx_audio.")
        let pipeline = Pipeline(transcriber: transcriber, chat: chat)
        let speech = AudioSamples(samples: [Float](repeating: 0.2, count: 16_000))

        let ctx = JobContext(
            activeContext: ActiveContext(appName: "Terminal", textBeforeCaret: "$ ", entities: ["mlx_audio"])
        )
        _ = try await pipeline.run(speech, .dictate, ctx, budget: nil)

        #expect(transcriber.receivedHints.first?.vocabulary == ["mlx_audio"])
        #expect(chat.prompts.first?.user.contains("app: Terminal") == true)
    }
}
