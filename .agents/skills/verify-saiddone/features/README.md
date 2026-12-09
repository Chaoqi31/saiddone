# SaidDone verification map

This directory is the maintained source for verifying the user-facing behavior of SaidDone. Read this index before driving the app, then follow the matching feature file as the recipe.

## Baseline preconditions

- Run `.agents/skills/verify-saiddone/scripts/doctor.sh` from the repository root and confirm `doctor: READY`.
- Create a run-scoped scratch directory (`SCRATCH=/tmp/saiddone-verify-scratch-$RUN_ID`) for PID tracking and temp files, and keep surviving artifacts in `EVIDENCE=/tmp/saiddone-verify-evidence`.
- Build `.build/debug/saiddone-cli` (`swift build --product saiddone-cli`) before running CLI recipes, and build `dist/SaidDone.app` (`./scripts/bundle.sh [debug]`) before running bundle or live-app recipes.
- Pass an unused port via `SAIDDONE_STUB_PORT` whenever running `scripts/e2e.sh --ci`, `scripts/e2e.sh --stub`, or manual `scripts/stub-cloud.py` drives.
- Never overwrite `/Applications/SaidDone.app` (never run `scripts/install.sh`), never mutate user Keychain (`service: "SaidDone", account: "credentials"`), and never mutate `~/Library/Application Support/SaidDone/`.
- Before any live `dist/SaidDone.app` launch, run `.agents/skills/verify-saiddone/scripts/doctor.sh --for-live-app`; refuse to launch if `/Applications/SaidDone.app` or another `SaidDone` process is already running.

## Driving conventions

- Start every recipe from the baseline state unless its preconditions state otherwise.
- Treat every command, flag, and `--filter` expression as literal; do not weaken assertions to make a failing check pass.
- Use `./scripts/test.sh` (not raw `swift test`) so both full Xcode and Command Line Tools environments resolve Swift Testing consistently.
- Pass `SAIDDONE_UI=1` whenever verifying floating panels (`PanelTests`) or SwiftUI visual renders (`RenderTests`); without it those suites are disabled.
- Record every background PID started during the run in `$SCRATCH/pids` and tear down only those PIDs in Cleanup. Never remove `/tmp/saiddone-verify-evidence/`.

## Proof and skip reporting

- Capture the user action, the resulting output/state, and observable side effects (files written, exit codes, rendered PNGs, codesign verification, or unified logs).
- CLI and test proofs include the exact command, stdout/stderr log, and exit code.
- UI and HUD proofs include the `SAIDDONE_UI=1` test log plus the rendered PNGs copied from `/tmp/saiddone-render/` (or `screencapture` artifacts + unified log excerpt for live-app checks).
- Record the feature ID, sub-feature IDs, and entry points exercised alongside each artifact.
- Report any unreachable path with the attempted command and the exact unmet precondition (for example: missing `whisper:compact` model, missing `MetalToolchain`, missing Screen Recording permission, or `/Applications/SaidDone.app` already running).
- Do not report a skipped entry point as verified through a different path, and clearly distinguish stubbed (`--ci` / `--stub`) coverage from live engine coverage.

## Feature entry contract

Each feature file starts with an H1 title and one paragraph describing the user-visible behavior, followed by exactly four H2 sections in this order:

1. `Sub-features` lists short IDs with one line for each user-visible behavior.
2. `How to get to it (user POV)` lists every user entry point.
3. `Driving it with the harness` starts with `Preconditions:` and uses labeled bullets pairing each action with an exact command and observable result.
4. `Gotchas` lists environment, isolation, and verification traps that can waste or invalidate a run.

## Features

- [Dictation pipeline](./dictation-pipeline.md) covers Voice Input shortcuts and CLI execution, silence trimming, ASR cleanup, dictionary correction, AI polishing, short/long speech retention, queueing, and History retry.
- [Translation and Ask Anything](./translation-and-ask.md) covers one-pass speech translation, Ask selection editing (`EDIT:`), floating Answer Panel responses (`ANSWER:`), Tavily live web search with citations, and direct named-site search URLs.
- [Floating HUD and motion](./floating-hud-and-motion.md) covers the non-activating bottom `VoiceBar` capsule, centered `AnswerPanel`, panel anchoring and dismiss/re-present race safety, bilingual light/dark visual snapshots, and live motion capture.
- [Audio and clipboard integrations](./audio-and-clipboard.md) covers off-main-actor CoreAudio tap safety, microphone metering and mute handling, Accessibility focus/selection/browser-site probes, promised transient clipboard paste-and-restore, and post-paste correction learning.
- [Packaging and CI](./packaging-and-ci.md) covers strict zero-warning builds, local CI reproduction, `dist/SaidDone.app` inside-out signing, Metal shader enforcement, DMG creation, and isolated live-bundle launch checks.
