# Floating HUD and motion

SaidDone floats an obsidian frosted-glass Dynamic-Capsule `VoiceBar` at the bottom center of the active display and a centered `AnswerPanel` without taking keyboard focus from the user's app, alongside bilingual light and dark Main and Setup Assistant windows with spring morphing, smooth fades, and Reduce Motion support.

## Sub-features

- `hud-non-activating-anchor` keeps `FloatingPanel` (`level: .statusBar`, `canBecomeKey == false`, `canBecomeMain == false`, draggable by background) horizontally centered on the cursor's screen and anchors its bottom edge as content grows upward.
- `hud-dismiss-reenter-race` ensures re-presenting a panel immediately after `dismiss()` cancels the pending `0.14s` fade-out completion handler and fallback timer so the panel stays visible at full opacity.
- `hud-states-and-notices` renders distinct capsules for `recording` (dictation/translation/ask palettes, 17-bar `OrganicWaveform`, elapsed clock, `✓`/`×`), `processing` (5-bar `ThinkingWave`, `ShimmerLabel`, queue counter badge), and rounded `NoticeRow` banners (`copied`, `nothingHeard`, `failed`, `setupNeeded`, `microphoneFailed`, `microphoneMissing`, `learned`).
- `hud-bilingual-and-dark-renders` renders all 8 main window panes (light and dark), onboarding steps, full-height Speech & AI pane, all 8 VoiceBar rows, and light/dark AnswerPanel non-blank in both English (`en`) and Simplified Chinese (`zh-Hans`).
- `hud-live-motion-capture` captures live window/HUD rendering and compositor motion from `dist/SaidDone.app` using `screencapture` and unified logs when desktop motion changes need visual sign-off.

## How to get to it (user POV)

- Press any dictation, translation, or ask shortcut (`fn`, `fn ⇧`, `fn ⌃`, `⌃⌥D`, `⌃⌥T`, `⌃⌥A`) or pick a mode from the menu bar icon to show the bottom floating capsule (`VoiceBar`).
- Drag the floating capsule or Answer Panel by its background to reposition it; click `✓` to finish, `×` or `Esc` to cancel/dismiss.
- Click the menu bar waveform icon → **Open SaidDone** to navigate across `Home`, `History`, `Dictionary`, `General`, `Shortcuts`, `Microphone`, `Speech & AI`, and `Personalization`, and switch **Appearance** (`System` / `Light` / `Dark`) or **Language** (`English` / `简体中文`) under **Settings → General**.

## Driving it with the harness

Preconditions:

- `.agents/skills/verify-saiddone/scripts/doctor.sh` reports `doctor: READY`.
- The command runs in an active macOS GUI desktop session (unlocked display with WindowServer available so `NSScreen.main` and AppKit layout run cleanly).

- **FloatingPanel geometry, bottom-anchoring, and rapid dismiss/re-present race.** Run `SAIDDONE_UI=1 ./scripts/test.sh --filter PanelTests`. Exit code is `0`; both tests pass: `growingContentKeepsTheBottomEdgeAndStaysCentered` prints `panel before ... after ... expectedMidX ...` confirming `width == 300`, `height 40 -> 120`, `midX` within `1.5pt`, and `minY` delta `< 1pt`; `presentImmediatelyAfterDismissCancelsPendingOrderOut` confirms the panel remains `isVisible` with `alphaValue >= 0.99` after `dismiss()` + immediate `present(at: .bottom)`, then hides cleanly after final `dismiss()`.
- **Full bilingual light/dark UI and HUD snapshot suite.** Run `SAIDDONE_UI=1 ./scripts/test.sh --filter RenderTests`. Exit code is `0`; `/tmp/saiddone-render/` contains PNGs for `main-*-{en,zh-Hans}.png`, `dark-*-{en,zh-Hans}.png`, `onboarding-*-{en,zh-Hans}.png`, `engines-full-{en,zh-Hans}.png`, `voicebar-*-{en,zh-Hans}.png` (8 states each), and `answer-{,dark-}{en,zh-Hans}.png`, each passing `#expect(distinctColors > 8)`.
- **Localization and bundle switching.** Run `./scripts/test.sh --filter LocalizationTests`. Exit code is `0`; verifies English and Simplified Chinese string lookup without restarting the app.
- **Optional live desktop & motion capture (only when verifying live WindowServer transitions).** First confirm `.agents/skills/verify-saiddone/scripts/doctor.sh --for-live-app` exits `0`. Build `./scripts/bundle.sh debug`, launch `dist/SaidDone.app/Contents/MacOS/SaidDone &` recording `$!` into `$SCRATCH/pids`, wait 2s, capture a static frame (`screencapture -x /tmp/saiddone-verify-evidence/floating-hud-and-motion/live-desktop.png`) or 5-second motion clip (`screencapture -v -V 5 /tmp/saiddone-verify-evidence/floating-hud-and-motion/hud-motion.mov`), collect `log show --style compact --last 2m --predicate 'subsystem == "com.saiddone.app"'`, and terminate only the tracked PID in Cleanup.
- **Proof.** Save `panel-tests.log` + `panel-tests.exit` (and `render-tests.log` plus copied PNGs from `/tmp/saiddone-render/` when `RenderTests` ran) into `/tmp/saiddone-verify-evidence/floating-hud-and-motion/`. Visually inspect key PNGs (such as `voicebar-recording-en.png`, `voicebar-processing-zh-Hans.png`, `answer-dark-en.png`) when HUD styling or layout changed.

## Gotchas

- `PanelTests` and `RenderTests` are gated by `.enabled(if: ProcessInfo.processInfo.environment["SAIDDONE_UI"] != nil)`. Running `./scripts/test.sh` without `SAIDDONE_UI=1` silently skips both suites and proves zero UI/HUD behavior.
- `RenderTests` always writes to `/tmp/saiddone-render/` and overwrites prior files. Copy PNGs into `/tmp/saiddone-verify-evidence/floating-hud-and-motion/` before deleting `/tmp/saiddone-render/` or running another pass.
- `RenderTests` isolates all stores (`AppPaths(root: temporaryDirectory/SaidDoneRender-...)`, `keychain: nil`), whereas launching `dist/SaidDone.app` shares the real `~/Library/Application Support/SaidDone/` and Keychain.
- `PanelTests` anchors to the display containing `NSEvent.mouseLocation` and runs real AppKit animations (`NSAnimationContext`). Running while the screen is locked or asleep causes WindowServer to pause display-link animations, and running over a headless non-GUI session leaves `NSScreen.main` nil.
- `screencapture` requires Screen Recording permission for the calling terminal/host; if macOS denies capture or produces only wallpaper, report the unmet Screen Recording permission instead of treating it as a clean visual pass.
