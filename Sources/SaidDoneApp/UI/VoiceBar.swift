import SaidDoneCore
import SwiftUI

/// The floating Dynamic-Capsule HUD at the bottom of the screen: live recording, in-flight processing, and notices.
struct VoiceBar: View {
    let root: AppRoot

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var retainedPhase: Dictation.Phase = .idle
    @State private var retainedNotice: Notice?

    private var dictation: Dictation { root.dictation }
    private var isActive: Bool { dictation.phase != .idle || dictation.notice != nil }
    private var visiblePhase: Dictation.Phase { isActive ? dictation.phase : retainedPhase }
    private var visibleNotice: Notice? { isActive ? dictation.notice : retainedNotice }

    private var morphAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.84)
    }

    private var pillTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94))
    }

    var body: some View {
        Group {
            if visiblePhase != .idle || visibleNotice != nil {
                VStack(spacing: 8) {
                    if let notice = visibleNotice {
                        NoticeRow(notice: notice, root: root)
                            .modifier(PillSurface(shape: .rounded, accent: notice.accentColor))
                            .transition(pillTransition)
                    }
                    if visiblePhase != .idle {
                        phaseContent
                            .modifier(PillSurface(shape: .capsule, accent: visiblePhase.accentColor))
                            .transition(pillTransition)
                    }
                }
                .scaleEffect(isActive || reduceMotion ? 1.0 : 0.96)
                .frame(width: 440, alignment: .bottom)
                .padding(.top, 16)
                .padding(.bottom, 22)
            }
        }
        .animation(morphAnimation, value: visiblePhase)
        .animation(morphAnimation, value: visibleNotice)
        .animation(morphAnimation, value: dictation.waiting)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isActive)
        .onAppear {
            if isActive {
                retainedPhase = dictation.phase
                retainedNotice = dictation.notice
            }
        }
        .onChange(of: dictation.phase) { _, newPhase in
            if isActive { retainedPhase = newPhase }
        }
        .onChange(of: dictation.notice) { _, newNotice in
            if isActive { retainedNotice = newNotice }
        }
        .task(id: isActive) {
            if isActive {
                retainedPhase = dictation.phase
                retainedNotice = dictation.notice
                return
            }
            // Hold the last frame while FloatingPanel finishes its 0.14s fade-out, then unmount cleanly.
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled, !isActive else { return }
            retainedPhase = .idle
            retainedNotice = nil
        }
    }

    @ViewBuilder private var phaseContent: some View {
        switch visiblePhase {
        case .idle:
            EmptyView()
        case let .recording(mode, style, since):
            RecordingRow(root: root, mode: mode, style: style, since: since, isPaused: !isActive)
                .transition(pillTransition)
        case let .processing(stage):
            ProcessingRow(stage: stage, waiting: dictation.waiting, isPaused: !isActive, cancel: dictation.cancel)
                .transition(pillTransition)
        }
    }
}

/// Obsidian frosted glass surface shared by the VoiceBar pills. Always renders in dark glass for crisp contrast
/// over both light and dark desktop windows.
struct PillSurface: ViewModifier {
    enum ShapeKind {
        case capsule
        case rounded
    }

    var shape: ShapeKind = .capsule
    var accent: Color = .clear

    func body(content: Content) -> some View {
        let clip = PillShape(kind: shape)
        content
            .environment(\.colorScheme, .dark)
            .background {
                ZStack {
                    clip.fill(.ultraThinMaterial)
                    clip.fill(Color(red: 0.08, green: 0.085, blue: 0.10).opacity(0.88))
                    clip.fill(
                        LinearGradient(
                            colors: [.white.opacity(0.055), .clear, .black.opacity(0.14)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    if accent != .clear {
                        clip.fill(
                            RadialGradient(
                                colors: [accent.opacity(0.14), .clear],
                                center: .leading,
                                startRadius: 2,
                                endRadius: 96
                            )
                        )
                    }
                }
                .clipShape(clip)
                .environment(\.colorScheme, .dark)
            }
            .overlay {
                ZStack {
                    clip.strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.22), .white.opacity(0.10), .white.opacity(0.06)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.8
                    )
                    if accent != .clear {
                        clip.strokeBorder(
                            LinearGradient(
                                colors: [accent.opacity(0.30), accent.opacity(0.04)],
                                startPoint: .leading,
                                endPoint: .trailing
                            ),
                            lineWidth: 0.8
                        )
                    }
                }
                .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
            .shadow(color: .black.opacity(0.14), radius: 2, y: 1)
    }
}

private struct PillShape: InsettableShape {
    let kind: PillSurface.ShapeKind
    var insetAmount: CGFloat = 0

    func inset(by amount: CGFloat) -> Self {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        let insetRect = rect.insetBy(dx: insetAmount, dy: insetAmount)
        switch kind {
        case .capsule:
            return Capsule(style: .continuous).path(in: insetRect)
        case .rounded:
            return RoundedRectangle(cornerRadius: max(0, 20 - insetAmount), style: .continuous).path(in: insetRect)
        }
    }
}

struct RecordingRow: View {
    let root: AppRoot
    let mode: Mode
    let style: RecordingStyle
    let since: Date
    var levelsOverride: [Float]? = nil
    var isPaused = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var activeLevels: [Float] { levelsOverride ?? root.recorder.levels }

    private var recentEnergy: CGFloat {
        let tail = activeLevels.suffix(4)
        guard !tail.isEmpty else { return 0 }
        let average = tail.reduce(0, +) / Float(tail.count)
        return CGFloat(min(1, max(0, average)))
    }

    var body: some View {
        HStack(spacing: 10) {
            modeOrb
                .help(mode.title)

            if mode == .translation {
                TargetMenu(settings: root.settings)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.92)))
            }

            OrganicWaveform(levels: activeLevels, colors: mode.gradientColors, isPaused: isPaused)

            TimelineView(.periodic(from: since, by: 1)) { context in
                Text(Duration.seconds(max(0, context.date.timeIntervalSince(since))).formatted(.time(pattern: .minuteSecond)))
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.62))
                    .fixedSize()
            }

            Capsule()
                .fill(.white.opacity(0.12))
                .frame(width: 1, height: 15)

            HStack(spacing: 4) {
                HoverCircleButton(symbol: "checkmark", emphasis: .primary, action: root.dictation.finish)
                    .help(hint)
                    .accessibilityLabel(tr("Finish"))
                HoverCircleButton(symbol: "xmark", emphasis: .subtle, action: root.dictation.cancel)
                    .help(tr("Cancel (Esc)"))
                    .accessibilityLabel(tr("Cancel"))
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 42)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var modeOrb: some View {
        let energy = recentEnergy
        return ZStack {
            if !reduceMotion && !isPaused {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                mode.accentColor.opacity(0.38 + 0.30 * energy),
                                mode.accentColor.opacity(0.12 + 0.14 * energy),
                                .clear,
                            ],
                            center: .center,
                            startRadius: 8,
                            endRadius: 20
                        )
                    )
                    .frame(width: 40, height: 40)
                    .scaleEffect(0.92 + 0.16 * energy)
                    .animation(.easeOut(duration: 0.12), value: energy)
            }
            Circle()
                .fill(
                    LinearGradient(
                        colors: mode.gradientColors,
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 26, height: 26)
                .overlay(
                    Circle().strokeBorder(.white.opacity(0.28), lineWidth: 0.6)
                )
            Image(systemName: mode.symbol)
                .font(.system(size: mode == .translation ? 12 : 11.5, weight: .semibold))
                .foregroundStyle(.white)
                .contentTransition(.symbolEffect(.replace))
        }
        .frame(width: 26, height: 26)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(mode.title)
    }

    private var hint: String {
        guard style == .toggle else { return tr("Release to finish") }
        let trigger = root.settings.prefs.shortcuts.triggers(for: mode).first
        return trigger.map { tr("Press %@ to finish", $0.label) } ?? tr("Click ✓ to finish")
    }
}

/// Where a translation goes. Read when the recording ends, so it can change mid-sentence.
private struct TargetMenu: View {
    @Bindable var settings: SettingsStore
    @State private var isHovering = false

    private let sky = Color(red: 0.220, green: 0.741, blue: 0.973)

    var body: some View {
        let chip = Capsule(style: .circular)
        Menu {
            Picker(tr("Translate into"), selection: $settings.prefs.translationTarget) {
                ForEach(Language.translationTargets) { Text($0.endonym).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: "→")
                    .foregroundStyle(sky)
                Text(verbatim: settings.prefs.translationTarget.endonym)
                    .foregroundStyle(.white.opacity(0.92))
                Image(systemName: "chevron.down")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.55))
            }
            .font(.system(size: 11.5, weight: .medium))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(chip.fill(.white.opacity(isHovering ? 0.16 : 0.10)))
            .overlay(chip.strokeBorder(sky.opacity(isHovering ? 0.48 : 0.24), lineWidth: 0.75))
            .contentShape(chip)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) { isHovering = hovering }
        }
        .help(tr("Translate into"))
    }
}

/// 17 center-weighted symmetric bell-curve bars with 60fps organic breathing and smooth neighbor phase lag.
private struct OrganicWaveform: View {
    let levels: [Float]
    let colors: [Color]
    var isPaused = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let barCount = 17
    private static let barWidth: CGFloat = 2.5
    private static let gap: CGFloat = 3.0

    var body: some View {
        let frozen = reduceMotion || isPaused
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: frozen)) { context in
            let time = frozen ? 0.0 : context.date.timeIntervalSinceReferenceDate
            Canvas { graphics, size in
                draw(in: graphics, size: size, time: time, animated: !frozen)
            }
        }
        .frame(width: CGFloat(Self.barCount) * Self.barWidth + CGFloat(Self.barCount - 1) * Self.gap, height: 24)
        .accessibilityHidden(true)
    }

    private func draw(in context: GraphicsContext, size: CGSize, time: TimeInterval, animated: Bool) {
        let midY = size.height / 2
        let maxHeight = size.height - 2
        let center = Double(Self.barCount - 1) / 2.0
        let step = Self.barWidth + Self.gap

        for index in 0 ..< Self.barCount {
            let offsetFromCenter = abs(Double(index) - center)
            let normDist = offsetFromCenter / center
            let bell = 0.24 + 0.76 * pow(cos(normDist * .pi * 0.5), 1.35)

            let smoothed = sampledLevel(for: index, offsetFromCenter: offsetFromCenter, center: center)
            let perceptual = pow(min(1.0, max(0.0, Double(smoothed))), 0.72)

            let breathPhase = animated ? (time * 2.4 - Double(index) * 0.42) : (Double(index) * 0.48 + 0.5)
            let breath = 0.5 + 0.5 * sin(breathPhase)
            let idleHeight = (3.4 + 2.2 * breath) * (0.64 + 0.36 * bell)

            let shimmer = animated
                ? (0.88 + 0.12 * sin(time * 7.2 - offsetFromCenter * 0.75 + Double(index) * 0.2))
                : 1.0
            let voiceHeight = perceptual * bell * shimmer * maxHeight
            let height = min(maxHeight, max(idleHeight, idleHeight * 0.52 + voiceHeight))

            let x = CGFloat(index) * step
            let rect = CGRect(x: x, y: midY - height / 2, width: Self.barWidth, height: height)
            let energy = min(1.0, max(0.0, (height - 3.2) / (maxHeight - 3.2)))
            let opacity = 0.56 + 0.44 * energy
            let gradient = Gradient(colors: colors.map { $0.opacity(opacity) })
            let shading = GraphicsContext.Shading.linearGradient(
                gradient,
                startPoint: CGPoint(x: rect.midX, y: rect.minY),
                endPoint: CGPoint(x: rect.midX, y: rect.maxY)
            )
            context.fill(Path(roundedRect: rect, cornerRadius: Self.barWidth / 2), with: shading)
        }
    }

    private func sampledLevel(for index: Int, offsetFromCenter: Double, center: Double) -> Float {
        guard !levels.isEmpty else { return 0 }
        let lag = Int(round(offsetFromCenter * 1.4))
        let sideShift = index < Int(center) ? 1 : 0
        let target = max(0, min(levels.count - 1, levels.count - 1 - lag - sideShift))
        let prev = levels[max(0, target - 1)]
        let curr = levels[target]
        let next = levels[min(levels.count - 1, target + 1)]
        return prev * 0.25 + curr * 0.50 + next * 0.25
    }
}

struct ProcessingRow: View {
    let stage: Stage
    let waiting: Int
    var isPaused = false
    let cancel: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var started = Date.now

    var body: some View {
        HStack(spacing: 10) {
            ThinkingWave(colors: stage.gradientColors, accent: stage.accentColor, isPaused: isPaused)
                .padding(.leading, 4)

            TimelineView(.periodic(from: started, by: 1)) { context in
                let showSlowLoad = stage == .preparing && context.date.timeIntervalSince(started) > 3
                VStack(alignment: .leading, spacing: 1) {
                    ShimmerLabel(text: stage.label, isPaused: isPaused)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: stage)
                    if showSlowLoad {
                        Text(tr("The first time a model loads takes a few minutes."))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.58))
                            .lineLimit(1)
                    }
                }
            }

            if waiting > 0 {
                Text(tr("%lld more waiting", waiting))
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.70))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule(style: .continuous).fill(.white.opacity(0.09)))
                    .fixedSize()
            }

            HoverCircleButton(symbol: "xmark", emphasis: .subtle, action: cancel)
                .help(tr("Cancel (Esc)"))
                .accessibilityLabel(tr("Cancel"))
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .frame(minHeight: 42)
        .fixedSize(horizontal: true, vertical: false)
        .task(id: stage) { started = .now }
    }
}

/// 5 slim vertical micro-bars gliding in a continuous sine phase wave, tinted by the active pipeline stage.
private struct ThinkingWave: View {
    let colors: [Color]
    let accent: Color
    var isPaused = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let barCount = 5
    private static let barWidth: CGFloat = 2.5
    private static let gap: CGFloat = 2.5

    var body: some View {
        let frozen = reduceMotion || isPaused
        ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [accent.opacity(0.28), accent.opacity(0.08), .clear],
                        center: .center,
                        startRadius: 2,
                        endRadius: 17
                    )
                )
                .frame(width: 34, height: 34)
            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: frozen)) { context in
                let time = frozen ? 0.0 : context.date.timeIntervalSinceReferenceDate
                Canvas { graphics, size in
                    let midY = size.height / 2
                    let step = Self.barWidth + Self.gap
                    for index in 0 ..< Self.barCount {
                        let phase = frozen
                            ? (Double(index) * 0.82 + 0.55)
                            : (time * 5.2 - Double(index) * 0.68)
                        let wave = 0.5 + 0.5 * sin(phase)
                        let height = 4.5 + 11.5 * pow(wave, 1.35)
                        let x = CGFloat(index) * step
                        let rect = CGRect(x: x, y: midY - height / 2, width: Self.barWidth, height: height)
                        let opacity = 0.48 + 0.52 * wave
                        let gradient = Gradient(colors: colors.map { $0.opacity(opacity) })
                        let shading = GraphicsContext.Shading.linearGradient(
                            gradient,
                            startPoint: CGPoint(x: rect.midX, y: rect.minY),
                            endPoint: CGPoint(x: rect.midX, y: rect.maxY)
                        )
                        graphics.fill(Path(roundedRect: rect, cornerRadius: Self.barWidth / 2), with: shading)
                    }
                }
            }
            .frame(width: CGFloat(Self.barCount) * Self.barWidth + CGFloat(Self.barCount - 1) * Self.gap, height: 18)
        }
        .frame(width: 24, height: 20)
        .accessibilityHidden(true)
    }
}

/// Crisp stage label with a subtle traveling luminance highlight, disabled under Reduce Motion.
private struct ShimmerLabel: View {
    let text: String
    var isPaused = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let base = Text(verbatim: text)
            .font(.system(size: 12.5, weight: .medium))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .contentTransition(.opacity)

        if reduceMotion || isPaused {
            base.foregroundStyle(.white.opacity(0.92))
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
                let cycle = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.2) / 2.2
                let band = -0.35 + cycle * 1.70
                let s0 = min(1.0, max(0.0, band - 0.22))
                let s1 = min(1.0, max(s0, band))
                let s2 = min(1.0, max(s1, band + 0.22))
                base
                    .foregroundStyle(.white.opacity(0.84))
                    .overlay {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: s0),
                                .init(color: .white.opacity(0.55), location: s1),
                                .init(color: .clear, location: s2),
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .mask(base)
                    }
            }
        }
    }
}

struct NoticeRow: View {
    let notice: Notice
    let root: AppRoot

    var body: some View {
        MaxWidthLayout(maxWidth: 392) {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(notice.accentColor.opacity(0.18))
                        .frame(width: 24, height: 24)
                    Image(systemName: symbol)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(notice.accentColor)
                }

                Text(verbatim: message)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                if hasActions {
                    HStack(spacing: 6) {
                        actions
                    }
                    .padding(.leading, 2)
                }

                HoverCircleButton(symbol: "xmark", emphasis: .subtle) {
                    root.dictation.dismissNotice()
                }
                .accessibilityLabel(tr("Dismiss"))
            }
            .padding(.leading, 10)
            .padding(.trailing, 8)
            .padding(.vertical, 9)
            .frame(minHeight: 44)
        }
    }

    private var hasActions: Bool {
        switch notice {
        case .copied, .nothingHeard, .retryUnavailable: false
        default: true
        }
    }

    @ViewBuilder private var actions: some View {
        switch notice {
        case let .failed(reason, entry, transcript):
            if let transcript, !transcript.isEmpty {
                Button(tr("Copy text")) {
                    root.inserter.copy(transcript)
                    root.dictation.dismissNotice()
                }
                .buttonStyle(GlassChipButtonStyle(emphasized: false))
            }
            switch reason {
            case .unauthorized, .unsupported, .missingCredential, .modelMissing:
                Button(tr("Speech & AI")) {
                    root.dictation.dismissNotice()
                    root.windows.showMain(.engines)
                }
                .buttonStyle(GlassChipButtonStyle(emphasized: true))
            default:
                Button(tr("Retry")) {
                    root.dictation.dismissNotice()
                    root.dictation.retry(entry)
                }
                .buttonStyle(GlassChipButtonStyle(emphasized: true))
            }
        case let .setupNeeded(issue):
            Button(tr("Fix")) {
                root.dictation.dismissNotice()
                root.fix(issue)
            }
            .buttonStyle(GlassChipButtonStyle(emphasized: true))
        case .microphoneFailed, .microphoneMissing:
            Button(tr("Settings")) {
                root.dictation.dismissNotice()
                root.windows.showMain(.microphone)
            }
            .buttonStyle(GlassChipButtonStyle(emphasized: true))
        case .learned:
            Button(tr("Undo")) {
                root.dictation.undoLastLearned()
            }
            .buttonStyle(GlassChipButtonStyle(emphasized: false))
        case .copied, .nothingHeard, .retryUnavailable:
            EmptyView()
        }
    }

    private var message: String {
        switch notice {
        case .copied: tr("Copied. Paste it with ⌘V.")
        case .nothingHeard: tr("Didn’t catch that.")
        case let .failed(reason, _, _): reason.message
        case .retryUnavailable: tr("The recording is no longer available.")
        case let .setupNeeded(issue): issue.title
        case let .microphoneFailed(error): error.message
        case let .microphoneMissing(name): tr("%@ isn’t connected. Using the default microphone.", name)
        case let .learned(terms): tr("Added to your dictionary: %@", terms.joined(separator: ", "))
        }
    }

    private var symbol: String {
        switch notice {
        case .copied: "doc.on.clipboard.fill"
        case .nothingHeard: "ear"
        case .failed, .setupNeeded, .microphoneFailed: "exclamationmark.triangle.fill"
        case .retryUnavailable, .microphoneMissing: "info.circle.fill"
        case .learned: "character.book.closed.fill"
        }
    }
}

/// 26×26 borderless circular hover button with tactile spring press feedback.
private struct HoverCircleButton: View {
    enum Emphasis {
        case primary
        case subtle
    }

    let symbol: String
    var emphasis: Emphasis = .subtle
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
        }
        .buttonStyle(HoverCircleButtonStyle(emphasis: emphasis))
    }
}

private struct HoverCircleButtonStyle: ButtonStyle {
    let emphasis: HoverCircleButton.Emphasis

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        let baseFill: Double = emphasis == .primary ? 0.11 : 0.04
        let hoverFill: Double = emphasis == .primary ? 0.22 : 0.13
        let pressedFill: Double = emphasis == .primary ? 0.26 : 0.18
        let fillOpacity = configuration.isPressed ? pressedFill : (isHovering ? hoverFill : baseFill)
        let fgOpacity: Double = emphasis == .primary ? 0.95 : (isHovering ? 0.94 : 0.68)

        configuration.label
            .foregroundStyle(.white.opacity(fgOpacity))
            .frame(width: 26, height: 26)
            .background(Circle().fill(.white.opacity(fillOpacity)))
            .overlay(
                Circle()
                    .strokeBorder(.white.opacity(emphasis == .primary ? 0.14 : (isHovering ? 0.10 : 0.0)), lineWidth: 0.6)
            )
            .contentShape(Circle())
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.90 : 1.0)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.74), value: configuration.isPressed)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovering)
            .onHover { isHovering = $0 }
    }
}

/// Translucent pill action chip for NoticeRow actions.
private struct GlassChipButtonStyle: ButtonStyle {
    let emphasized: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        let restFill = emphasized ? 0.17 : 0.09
        let hoverFill = emphasized ? 0.25 : 0.16
        let fillOpacity = configuration.isPressed ? hoverFill + 0.04 : (isHovering ? hoverFill : restFill)
        let chip = Capsule(style: .circular)

        configuration.label
            .font(.system(size: 11.5, weight: emphasized ? .semibold : .medium))
            .foregroundStyle(.white.opacity(emphasized ? 0.96 : 0.88))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(chip.fill(.white.opacity(fillOpacity)))
            .overlay(chip.strokeBorder(.white.opacity(emphasized ? 0.22 : 0.14), lineWidth: 0.75))
            .contentShape(chip)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1.0)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.74), value: configuration.isPressed)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovering)
            .onHover { isHovering = $0 }
    }
}

/// Constrains a child's maximum width without expanding narrower content to fill it (fit-content + max-width).
private struct MaxWidthLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let clampedWidth = min(proposal.width ?? maxWidth, maxWidth)
        return child.sizeThatFits(ProposedViewSize(width: clampedWidth, height: proposal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        child.place(
            at: CGPoint(x: bounds.midX, y: bounds.midY),
            anchor: .center,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

// MARK: - HUD Color Palettes

extension Mode {
    var gradientColors: [Color] {
        switch self {
        case .dictation:
            [Color(red: 1.00, green: 0.302, blue: 0.353), Color(red: 1.00, green: 0.478, blue: 0.349)]
        case .translation:
            [Color(red: 0.220, green: 0.741, blue: 0.973), Color(red: 0.376, green: 0.647, blue: 0.980)]
        case .ask:
            [Color(red: 0.655, green: 0.545, blue: 0.980), Color(red: 0.753, green: 0.518, blue: 0.988)]
        }
    }

    var accentColor: Color { gradientColors[0] }
}

extension Stage {
    var gradientColors: [Color] {
        switch self {
        case .preparing:
            [Color(red: 0.576, green: 0.773, blue: 0.992), Color(red: 0.647, green: 0.706, blue: 0.988)]
        case .transcribing:
            [Color(red: 0.220, green: 0.741, blue: 0.973), Color(red: 0.376, green: 0.647, blue: 0.980)]
        case .polishing:
            [Color(red: 0.655, green: 0.545, blue: 0.980), Color(red: 0.753, green: 0.518, blue: 0.988)]
        case .translating:
            [Color(red: 0.231, green: 0.510, blue: 0.965), Color(red: 0.220, green: 0.741, blue: 0.973)]
        case .searching:
            [Color(red: 0.176, green: 0.831, blue: 0.749), Color(red: 0.204, green: 0.827, blue: 0.600)]
        case .answering:
            [Color(red: 0.655, green: 0.545, blue: 0.980), Color(red: 0.910, green: 0.475, blue: 0.976)]
        }
    }

    var accentColor: Color { gradientColors[0] }
}

private extension Dictation.Phase {
    var accentColor: Color {
        switch self {
        case .idle: .clear
        case let .recording(mode, _, _): mode.accentColor
        case let .processing(stage): stage.accentColor
        }
    }
}

extension Notice {
    var accentColor: Color {
        switch self {
        case .failed, .setupNeeded, .microphoneFailed:
            Color(red: 0.984, green: 0.678, blue: 0.220)
        case .learned:
            Color(red: 0.204, green: 0.827, blue: 0.600)
        case .copied, .microphoneMissing:
            Color(red: 0.376, green: 0.647, blue: 0.980)
        case .nothingHeard, .retryUnavailable:
            Color.white.opacity(0.62)
        }
    }
}
