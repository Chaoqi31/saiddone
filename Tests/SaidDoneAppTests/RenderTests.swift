import AppKit
import SaidDoneCore
import SwiftUI
import Testing
@testable import SaidDoneApp

/// Draws every screen to PNGs in /tmp/saiddone-render for review, in English and Chinese. Opt in with
/// SAIDDONE_UI=1; each render must also contain more than a blank background.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["SAIDDONE_UI"] != nil))
struct RenderTests {
    private static let output = URL(fileURLWithPath: "/tmp/saiddone-render")
    private static let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Resources")

    private let root: AppRoot

    init() async throws {
        _ = NSApplication.shared
        try FileManager.default.createDirectory(at: Self.output, withIntermediateDirectories: true)
        let folder = FileManager.default.temporaryDirectory.appending(path: "SaidDoneRender-\(UUID().uuidString)")
        root = AppRoot(paths: AppPaths(root: folder), keychain: nil)
        root.settings.prefs.onboardingCompleted = true
        root.dictionary.lexicon.add("Vercel", misheard: ["Verso", "vessel"], at: .now)
        root.dictionary.lexicon.add("SaidDone", at: .now)
        root.dictionary.lexicon.learn([Correction(heard: "get hub", meant: "GitHub")], at: .now)
        let samples = AudioSamples(samples: [Float](repeating: 0.1, count: 16_000))
        let jobs: [(Request, String, Outcome)] = [
            (.dictate, "嗯那个我们周五下午三点开会吧", .delivered("我们周五下午三点开会吧。", .inserted)),
            (.translate(to: .english), "明天见", .delivered("See you tomorrow.", .inserted)),
            (.ask(selection: ""), "what is the capital of australia", .delivered("Canberra.", .answered)),
            (.dictate, "deploy it on verso", .failed(.offline)),
        ]
        for (index, job) in jobs.enumerated() {
            let entry = HistoryEntry(id: UUID(), created: .now.addingTimeInterval(Double(index - 10) * 600),
                                     request: job.0, app: "com.apple.TextEdit", audioSeconds: 4, hasAudio: false)
            await root.history.open(entry, audio: samples)
            await root.history.close(entry.id, transcript: job.1, outcome: job.2, retention: .forever)
            await root.history.recordUsage(job.1, spokenSeconds: 4)
        }
        try await Task.sleep(for: .milliseconds(300))
    }

    @Test(arguments: ["en", "zh-Hans"])
    func mainWindow(_ language: String) throws {
        use(language)
        for pane in Pane.allCases {
            root.navigation.pane = pane
            try render(MainView(root: root), "main-\(pane.rawValue)-\(language)", CGSize(width: 900, height: 640))
        }
    }

    /// Every pane once in dark appearance, where a stray hard-coded color would vanish into the background.
    @Test(arguments: ["en", "zh-Hans"])
    func mainWindowDark(_ language: String) throws {
        use(language)
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        defer { NSApplication.shared.appearance = nil }
        for pane in Pane.allCases {
            root.navigation.pane = pane
            try render(MainView(root: root), "dark-\(pane.rawValue)-\(language)", CGSize(width: 900, height: 640))
        }
    }

    @Test(arguments: ["en", "zh-Hans"])
    func onboarding(_ language: String) throws {
        use(language)
        root.settings.prefs.onboardingCompleted = false
        for step in OnboardingView.Step.allCases {
            try render(OnboardingView(root: root, step: step), "onboarding-\(step)-\(language)",
                       CGSize(width: 680, height: 560))
        }
    }

    @Test(arguments: ["en", "zh-Hans"])
    func voiceBarAndAnswer(_ language: String) throws {
        use(language)
        root.settings.prefs.translationTarget = language == "en" ? .english : .chinese
        let dictationLevels: [Float] = [
            0.08, 0.12, 0.18, 0.25, 0.34, 0.28, 0.42, 0.56,
            0.48, 0.36, 0.52, 0.68, 0.74, 0.62, 0.45, 0.38,
            0.55, 0.72, 0.84, 0.78, 0.64, 0.50, 0.66, 0.80,
            0.72, 0.58, 0.64, 0.76, 0.86, 0.74, 0.62, 0.78,
        ]
        let translationLevels: [Float] = [
            0.10, 0.16, 0.22, 0.30, 0.40, 0.52, 0.44, 0.36,
            0.48, 0.62, 0.70, 0.58, 0.42, 0.50, 0.66, 0.78,
            0.68, 0.54, 0.46, 0.60, 0.74, 0.82, 0.68, 0.52,
            0.60, 0.72, 0.64, 0.56, 0.70, 0.80, 0.66, 0.58,
        ]
        let askLevels: [Float] = [
            0.06, 0.14, 0.24, 0.38, 0.46, 0.34, 0.28, 0.44,
            0.60, 0.72, 0.64, 0.48, 0.40, 0.56, 0.74, 0.82,
            0.70, 0.52, 0.44, 0.62, 0.76, 0.68, 0.54, 0.64,
            0.78, 0.85, 0.72, 0.58, 0.66, 0.74, 0.62, 0.70,
        ]

        let rows: [(String, AnyView, CGSize)] = [
            (
                "recording",
                AnyView(
                    RecordingRow(root: root, mode: .dictation, style: .toggle,
                                 since: .now.addingTimeInterval(-7), levelsOverride: dictationLevels)
                        .modifier(PillSurface(shape: .capsule, accent: Mode.dictation.accentColor))
                ),
                CGSize(width: 440, height: 86)
            ),
            (
                "translating",
                AnyView(
                    RecordingRow(root: root, mode: .translation, style: .undecided,
                                 since: .now.addingTimeInterval(-4), levelsOverride: translationLevels)
                        .modifier(PillSurface(shape: .capsule, accent: Mode.translation.accentColor))
                ),
                CGSize(width: 440, height: 86)
            ),
            (
                "ask-recording",
                AnyView(
                    RecordingRow(root: root, mode: .ask, style: .toggle,
                                 since: .now.addingTimeInterval(-3), levelsOverride: askLevels)
                        .modifier(PillSurface(shape: .capsule, accent: Mode.ask.accentColor))
                ),
                CGSize(width: 440, height: 86)
            ),
            (
                "processing",
                AnyView(
                    ProcessingRow(stage: .polishing, waiting: 0, cancel: {})
                        .modifier(PillSurface(shape: .capsule, accent: Stage.polishing.accentColor))
                ),
                CGSize(width: 440, height: 86)
            ),
            (
                "processing-queued",
                AnyView(
                    ProcessingRow(stage: .transcribing, waiting: 1, cancel: {})
                        .modifier(PillSurface(shape: .capsule, accent: Stage.transcribing.accentColor))
                ),
                CGSize(width: 440, height: 86)
            ),
            (
                "failed",
                AnyView(
                    NoticeRow(notice: .failed(.offline, entry: UUID(), transcript: "hello"), root: root)
                        .modifier(PillSurface(shape: .rounded, accent: Notice.failed(.offline, entry: UUID(), transcript: "hello").accentColor))
                ),
                CGSize(width: 440, height: 96)
            ),
            (
                "setup",
                AnyView(
                    NoticeRow(notice: .setupNeeded(.accessibilityNotAllowed), root: root)
                        .modifier(PillSurface(shape: .rounded, accent: Notice.setupNeeded(.accessibilityNotAllowed).accentColor))
                ),
                CGSize(width: 440, height: 96)
            ),
            (
                "learned",
                AnyView(
                    NoticeRow(notice: .learned(["Vercel"]), root: root)
                        .modifier(PillSurface(shape: .rounded, accent: Notice.learned(["Vercel"]).accentColor))
                ),
                CGSize(width: 440, height: 96)
            ),
        ]
        for (name, row, size) in rows {
            try render(
                row
                    .frame(width: size.width, alignment: .bottom)
                    .padding(.top, 16)
                    .padding(.bottom, 22)
                    .environment(\.controlActiveState, .key),
                "voicebar-\(name)-\(language)",
                size
            )
        }

        root.answers.showStreaming(question: "what's a good name for a cat",
                                   text: "**Miso** is short and warm. Other ideas:\n- Mochi")
        try render(
            AnswerPanelView(panel: root.answers).environment(\.controlActiveState, .key),
            "answer-streaming-\(language)",
            CGSize(width: 520, height: 280),
            appearance: .aqua
        )
        try render(
            AnswerPanelView(panel: root.answers).environment(\.controlActiveState, .key),
            "answer-streaming-dark-\(language)",
            CGSize(width: 520, height: 280),
            appearance: .darkAqua
        )

        root.answers.show(question: "what's a good name for a cat",
                          answer: "**Miso** is short and warm. Other ideas:\n- Mochi\n- Pepper\n- `Luna`")
        try render(
            AnswerPanelView(panel: root.answers).environment(\.controlActiveState, .key),
            "answer-\(language)",
            CGSize(width: 520, height: 280),
            appearance: .aqua
        )
        try render(
            AnswerPanelView(panel: root.answers).environment(\.controlActiveState, .key),
            "answer-dark-\(language)",
            CGSize(width: 520, height: 280),
            appearance: .darkAqua
        )
        root.answers.close()
    }

    /// The engines pane is the longest and scrolls out of the main-window render; give it the height to show all
    /// of it, web search section included.
    @Test(arguments: ["en", "zh-Hans"])
    func enginesPaneFullHeight(_ language: String) throws {
        use(language)
        root.navigation.pane = .engines
        try render(MainView(root: root), "engines-full-\(language)", CGSize(width: 900, height: 1_100))
    }

    private func use(_ language: String) {
        Localization.install("en")
        ForwardingBundle.target = Bundle(url: Self.resources.appending(path: "\(language).lproj"))
    }

    private func render(_ view: some View, _ name: String, _ size: CGSize,
                        appearance: NSAppearance.Name? = nil) throws {
        let baseView = view.frame(width: size.width, height: size.height)
            .environment(\.locale, Locale(identifier: ForwardingBundle.target?.bundleURL.deletingPathExtension()
                .lastPathComponent ?? "en"))
        let host: NSHostingView<AnyView> = if let appearance {
            NSHostingView(rootView: AnyView(baseView.environment(\.colorScheme, appearance == .darkAqua ? .dark : .light)))
        } else {
            NSHostingView(rootView: AnyView(baseView))
        }
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        if let appearance {
            window.appearance = NSAppearance(named: appearance)
        }
        window.contentView = host
        window.layoutIfNeeded()
        RunLoop.current.run(until: .now.addingTimeInterval(0.4))
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: Self.output.appending(path: "\(name).png"))
        #expect(Self.distinctColors(bitmap) > 8, "\(name) looks blank")
    }

    private static func distinctColors(_ bitmap: NSBitmapImageRep) -> Int {
        var colors: Set<UInt32> = []
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 3) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 3) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                colors.insert(UInt32(color.redComponent * 255) << 16 | UInt32(color.greenComponent * 255) << 8
                              | UInt32(color.blueComponent * 255))
            }
        }
        return colors.count
    }
}
