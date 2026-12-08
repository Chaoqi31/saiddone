import AppKit
import Observation
import SwiftUI
import Testing
@testable import SaidDoneApp

@MainActor @Observable
private final class Height {
    var value: CGFloat = 40
}

private struct Bar: View {
    let height: Height
    var body: some View { Color.red.frame(width: 300, height: height.value) }
}

/// A FloatingPanel centers accurately on first present (never shifted right by half its width), is movable by window
/// background, and keeps its bottom edge where it was placed when content grows upward.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SAIDDONE_UI"] != nil))
struct PanelTests {
    @Test func growingContentKeepsTheBottomEdgeAndStaysCentered() throws {
        _ = NSApplication.shared
        let height = Height()
        let panel = FloatingPanel(Bar(height: height))
        #expect(panel.isMovableByWindowBackground)
        panel.present(at: .bottom)
        RunLoop.current.run(until: .now.addingTimeInterval(0.3))
        let before = panel.frame
        let mouse = NSEvent.mouseLocation
        let screen = try #require(NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main)
        let expectedMidX = screen.visibleFrame.midX

        height.value = 120
        RunLoop.current.run(until: .now.addingTimeInterval(0.3))
        let after = panel.frame
        print("panel before \(before) after \(after) expectedMidX \(expectedMidX)")
        #expect(before.width == 300)
        #expect(before.height == 40)
        #expect(abs(before.midX - expectedMidX) <= 1.5, "first present not centered: midX=\(before.midX), expected=\(expectedMidX)")
        #expect(after.height == 120)
        #expect(abs(after.minY - before.minY) < 1, "bottom moved from \(before.minY) to \(after.minY)")
        #expect(abs(after.midX - expectedMidX) <= 1.5, "grew off-center: midX=\(after.midX), expected=\(expectedMidX)")
    }
}
