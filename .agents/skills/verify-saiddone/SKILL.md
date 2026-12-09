---
name: verify-saiddone
description: "Verify SaidDone (macOS SwiftUI menu-bar app, saiddone-cli, local WhisperKit/Qwen3-ASR/MLX engines, CoreAudio/Pasteboard/AX integrations, and packaging/CI scripts) end to end. Reach for this skill whenever proving SaidDone behavior, running UI/HUD snapshot or panel geometry checks, exercising CLI dictation/translation/ask pipelines, or verifying app bundle/DMG builds before shipping."
---

# Verify SaidDone

This skill drives SaidDone the way a user does and captures surviving proof artifacts without damaging the operator's live installation or personal data.

Read [the Feature Map](features/README.md) before driving a feature. It maps every user-facing entry point to exact commands, preconditions, proof expectations, and gotchas.

## Surfaces & Isolation

SaidDone exposes five verification surfaces:

1. **CLI (`saiddone-cli`)** — runs the real `SaidDoneCore` + `SaidDoneEngines` pipeline on audio files (`run`, `download`, `models`) with no microphone, Accessibility, or UI dependency.
2. **macOS SwiftUI menu-bar app (`dist/SaidDone.app`)** — menu-bar status item, main window (8 sidebar panes), Setup Assistant, bottom floating `VoiceBar` HUD, centered `AnswerPanel`, global `CGEventTap` hotkeys, microphone capture, and Accessibility paste/selection/site-tone integration.
3. **Local & cloud engines (`SaidDoneEngines`)** — on-device `WhisperKit` (Core ML), experimental `Qwen3-ASR` (`uv` + `mlx-audio`), on-device `MLX` Qwen chat (requires full Xcode + `MetalToolchain`), OpenAI-compatible cloud endpoints, Volcengine, and Tavily web search.
4. **System integrations (`SaidDoneApp`)** — `AVAudioEngine` / CoreAudio capture and output muting, `NSPasteboard` promised-paste & snapshot restoration, `AXUIElement` focus/selection/browser-URL probes, and `CorrectionWatcher`.
5. **Packaging & CI scripts (`scripts/`, `.github/workflows/`)** — `test.sh`, `e2e.sh`, `verify-live.sh`, `bundle.sh`, `release.sh`, `notarize.sh`.

### Hard Isolation Rules

- **Never touch `/Applications/SaidDone.app`.** Never run `scripts/install.sh` during verification (it calls `killall SaidDone` and overwrites `/Applications/SaidDone.app`). Always build and verify against `dist/SaidDone.app` and `.build/debug/saiddone-cli`.
- **Never mutate user Keychain (`service: "SaidDone", account: "credentials"`).** Pass cloud keys to `saiddone-cli` via `SAIDDONE_KEY_<VENDOR>` or `SAIDDONE_KEY` env vars, or use `scripts/stub-cloud.py`. Swift Testing suites use `Vault(item: nil)` (in-memory only).
- **Never mutate `~/Library/Application Support/SaidDone/`.** Swift Testing suites (`RenderTests`, `DictationFlowTests`, `StoreTests`, `AppBehaviorTests`) pass isolated temp `AppPaths(root:)` directories and named `NSPasteboard(name:)` instances. Do **not** run `saiddone-cli download` during isolated verification because `ModelFiles.standard` writes directly into `~/Library/Application Support/SaidDone/Models/`.
- **Shared-state warning for live `dist/SaidDone.app` launches:** `Sources/SaidDoneApp/main.swift` initializes `AppRoot()` with `AppPaths.standard` (`~/Library/Application Support/SaidDone/`) and the real `KeychainItem()` — there is **no** environment variable override for the live app's data directory. Therefore:
  1. Run `.agents/skills/verify-saiddone/scripts/doctor.sh --for-live-app` first. **Refuse to launch `dist/SaidDone.app`** if `/Applications/SaidDone.app` or another `SaidDone` process is already running (double-driving shares SQLite/JSON stores, Keychain, global hotkeys, and menu bar state).
  2. Keep any live `dist/SaidDone.app` launch strictly read-only (launch, inspect window/HUD/unified logs, quit tracked PID). Do not edit settings, trigger downloads, complete onboarding, or delete history in a live launch.
  3. Prefer `saiddone-cli`, `scripts/e2e.sh`, `scripts/test.sh`, and `SAIDDONE_UI=1` tests for repeatable automated verification.

## Doctor

Run this single read-only check before any build or drive (and whenever anything looks off):

```bash
.agents/skills/verify-saiddone/scripts/doctor.sh
```

Before a live `dist/SaidDone.app` smoke launch, enforce zero running `SaidDone` processes:

```bash
.agents/skills/verify-saiddone/scripts/doctor.sh --for-live-app
```

`doctor.sh` inspects without modifying any files or Keychain secrets:

- Repo root (`Package.swift`), current git branch, HEAD SHA, and working-tree status.
- Active developer directory (`xcode-select -p`), `swift --version`, `xcrun --find metal` (reports whether MLX Metal shaders can compile), `python3`, `uv`, and `screencapture`.
- Code-signing identity (`SaidDone Dev` vs ad-hoc `-`) and existing `.build/debug/saiddone-cli` / `dist/SaidDone.app` validity (`codesign --verify --deep --strict`).
- Installed on-device models under `~/Library/Application Support/SaidDone/Models/` (`.saiddone-complete` markers and Qwen3-ASR symlink/weights) and macOS TTS voices (`Tingting`, `Samantha`).
- Stray processes (`SaidDone`, `stub-cloud.py`) and whether `${SAIDDONE_STUB_PORT:-8765}` is free.
- Surviving evidence directory `/tmp/saiddone-verify-evidence`.

Exit `0` means the environment is ready to drive; exit `1` names the exact blocker.

## Launch

SaidDone has two buildable targets (CLI + macOS `.app` bundle) and an optional local stub server for zero-key E2E runs. Create a run-scoped scratch folder for PIDs and temporary files, and create the surviving evidence directory:

```bash
RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"
SCRATCH="/tmp/saiddone-verify-scratch-${RUN_ID}"
EVIDENCE="/tmp/saiddone-verify-evidence"
mkdir -p "$SCRATCH" "$EVIDENCE"
```

### 1. Build `saiddone-cli` (CLI surface — fast, isolated)

```bash
swift build --product saiddone-cli
```

Readiness check:

```bash
test -x .build/debug/saiddone-cli
.build/debug/saiddone-cli --help >/dev/null
```

### 2. Optional local stub cloud server (`stub-cloud.py`)

`scripts/e2e.sh --ci`, `scripts/e2e.sh --stub`, and `scripts/verify-live.sh` manage their own stub server automatically. If you drive `saiddone-cli run` manually without cloud keys, start a tracked stub on a free port:

```bash
STUB_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
python3 scripts/stub-cloud.py "$STUB_PORT" 2>"$SCRATCH/stub.log" &
STUB_PID=$!
echo "$STUB_PID" >> "$SCRATCH/pids"
```

Readiness check (usable, not just process alive):

```bash
for _ in $(seq 1 50); do
  kill -0 "$STUB_PID" 2>/dev/null || { cat "$SCRATCH/stub.log" >&2; exit 1; }
  curl -fsS --max-time 1 "http://127.0.0.1:${STUB_PORT}/v1/models" | grep -q '"stub"' && break
  sleep 0.1
done
```

### 3. Build `dist/SaidDone.app` (Desktop app & packaging surface)

```bash
./scripts/bundle.sh debug    # or ./scripts/bundle.sh for release (strips local symbols)
```

To fail instead of shipping without on-device MLX Metal shaders (requires full Xcode + `xcodebuild -downloadComponent MetalToolchain`):

```bash
SAIDDONE_REQUIRE_METAL=1 ./scripts/bundle.sh
```

Readiness check for the bundle:

```bash
test -x dist/SaidDone.app/Contents/MacOS/SaidDone
plutil -lint dist/SaidDone.app/Contents/Info.plist
codesign --verify --deep --strict --verbose=2 dist/SaidDone.app
```

### 4. Live `dist/SaidDone.app` launch (only when verifying live desktop behavior)

Verify `.agents/skills/verify-saiddone/scripts/doctor.sh --for-live-app` exits `0` first. Launch the built binary directly so its exact PID is tracked (never launch `/Applications/SaidDone.app`):

```bash
dist/SaidDone.app/Contents/MacOS/SaidDone >"$SCRATCH/app.stdout.log" 2>"$SCRATCH/app.stderr.log" &
APP_PID=$!
echo "$APP_PID" >> "$SCRATCH/pids"
sleep 2
kill -0 "$APP_PID"
```

Teardown is performed in [Cleanup](#cleanup) using `$SCRATCH/pids` only.

## Drive

Match the surface you are changing to its exact commands (see [features/README.md](features/README.md) for full user journeys):

### Strict Compile & Automated Test Suites

```bash
# Zero-warning build across all targets
swift build -Xswiftc -warnings-as-errors

# Full non-UI Swift Testing suite (handles both Xcode and CommandLineTools)
./scripts/test.sh

# Targeted suite examples
./scripts/test.sh --filter "PipelineTests|ASRCleanupTests|LexiconTests|SessionMachineTests"
./scripts/test.sh --filter "PromptTests|AskIntentTests|SearchGateTests|TavilySearchTests"
./scripts/test.sh --filter "TapIsolationTests|RecorderStateTests|InserterBehaviorTests|BrowserSiteTests|CorrectionWatcherTests"
```

### CLI End-to-End Pipelines

```bash
# Zero-model CI E2E: synthetic WAVs + stub speech, AI & Tavily search
# Exercises: bad spec rejection, list (zh dictate), english (en dictate), translate:en, ask (+Sources), ask-edit (replaceSelection)
SAIDDONE_STUB_PORT="$STUB_PORT" ./scripts/e2e.sh --ci

# Local Whisper + stub AI & search (needs whisper:compact + Tingting/Samantha voices; no cloud key)
SAIDDONE_STUB_PORT="$STUB_PORT" ./scripts/e2e.sh --stub

# Live pre-ship lever: strict build + test.sh + e2e --ci + conditional real Whisper short-speech & >32s VAD checks
./scripts/verify-live.sh

# Single-clip CLI drive (dictate / translate:<lang> / ask)
.build/debug/saiddone-cli run "$CLIP" \
  --mode dictate --language zh --terms "SaidDone,Vercel=Verso|vessel" \
  --speech "http://127.0.0.1:${STUB_PORT}/v1#stub-list" \
  --ai "http://127.0.0.1:${STUB_PORT}/v1#stub"

# Live cloud example (never commit or log API keys)
SAIDDONE_KEY_DEEPSEEK="$DEEPSEEK_KEY" .build/debug/saiddone-cli run "$CLIP" \
  --mode ask --language zh --speech whisper:compact --ai deepseek:deepseek-flash --search tavily
```

### UI, Floating Panel Geometry & Bilingual Renders (`SAIDDONE_UI=1`)

Requires an active macOS GUI session (WindowServer):

```bash
# FloatingPanel bottom-anchoring, horizontal centering, and dismiss->re-present cancellation
SAIDDONE_UI=1 ./scripts/test.sh --filter PanelTests

# Every screen in en + zh-Hans, light + dark, onboarding, 8 VoiceBar states, AnswerPanel, full Engines pane
# Writes PNGs to /tmp/saiddone-render/*.png and asserts distinctColors > 8 on each
SAIDDONE_UI=1 ./scripts/test.sh --filter RenderTests

# Both together (matches .github/workflows/ci.yml)
SAIDDONE_UI=1 ./scripts/test.sh --filter "PanelTests|RenderTests"
```

### Live `dist/SaidDone.app` Unified Log Check & Optional `screencapture` Motion Capture

After launching `dist/SaidDone.app` with tracked `$APP_PID`:

```bash
# Unified logs emitted by SaidDoneApp and SaidDoneEngines (never logs dictated text/transcripts)
log show --style compact --last 2m \
  --predicate 'subsystem == "com.saiddone.app" OR subsystem == "com.saiddone.engines"'

# Optional static screenshot (requires Screen Recording permission; -x disables shutter sound)
screencapture -x "$EVIDENCE/live-desktop.png"

# Optional motion capture of HUD enter/waveform/fade transitions (5-second video)
screencapture -v -V 5 "$EVIDENCE/hud-motion.mov"
```

Terminate `$APP_PID` cleanly when done (`kill -TERM "$APP_PID"` in Cleanup) and confirm zero crash/error diagnostics in the unified log.

## Evidence

Store all surviving proof artifacts under **`/tmp/saiddone-verify-evidence/`** (organized by run or feature, e.g. `/tmp/saiddone-verify-evidence/<feature>/`).

### Proof Standards

1. **Exercise the real user path.** Do not poke internal private setters or bypass `Pipeline`, `FloatingPanel`, or `saiddone-cli`.
2. **Capture action, output, and side effects.**
   - **CLI / test proofs:** save the exact command, stdout, stderr, and exit code (`*.log` + `*.exit`).
   - **UI / HUD proofs:** copy rendered PNGs from `/tmp/saiddone-render/` into `/tmp/saiddone-verify-evidence/<feature>/` alongside the `SAIDDONE_UI=1` test transcript (or `screencapture` PNG/MOV + unified log excerpt for live-app checks).
   - **Packaging proofs:** save `codesign --verify --deep --strict --verbose=2` output, `Info.plist` version check, Metal shader check, and `hdiutil verify` output (if DMG built).
3. **Be explicit about what stub/CI modes skip.**
   - `scripts/e2e.sh --ci` proves audio loading, multipart HTTP encoding, pipeline stages, prompt dispatch, output parsing, and CLI exit codes, while stubbing speech recognition, AI inference, and Tavily network calls.
   - `scripts/e2e.sh --stub` exercises real local `WhisperKit` on real macOS TTS speech, while stubbing AI and search.
   - Command Line Tools builds omit `mlx-swift_Cmlx.bundle`; never claim on-device MLX Qwen AI was verified unless `default.metallib` or `mlx.metallib` is present.
4. **Never report a skipped entry point as verified via another path.** Record any unmet precondition (missing model, missing voice, missing Metal toolchain, missing Screen Recording permission, or running `/Applications/SaidDone.app`) verbatim in the run report and the feature's `Gotchas`.

## Cleanup

Clean up after **every** run — including failed iterations — so no stub server, stray `dist/SaidDone.app` process, or temp WAV directory is stranded.

1. **Kill ONLY PIDs started by this run** (recorded in `$SCRATCH/pids`). **Never** run `killall SaidDone`, `pkill SaidDone`, or `pkill -f python` (they would kill the user's `/Applications/SaidDone.app` or unrelated processes).
2. **Remove only scratch state** (`$SCRATCH`, plus `/tmp/saiddone-render` *only after* copying needed PNGs to `$EVIDENCE`).
3. **Never delete `/tmp/saiddone-verify-evidence/`.** Confirm the proof artifacts still exist after cleanup.

```bash
if [[ -f "$SCRATCH/pids" ]]; then
  while IFS= read -r pid; do
    [[ -n "$pid" ]] || continue
    if kill -0 "$pid" 2>/dev/null; then
      kill -TERM "$pid" 2>/dev/null || true
      for _ in $(seq 1 30); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
      done
      kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null || true
    fi
  done < "$SCRATCH/pids"
fi
rm -rf "$SCRATCH"

# Post-cleanup verification: evidence survived, zero stray verification processes
ls -la "$EVIDENCE"
pgrep -fl 'stub-cloud\.py|dist/SaidDone\.app' || echo "clean: 0 stray verification processes"
```

## Helpers

| Helper | Purpose | Invocation |
|---|---|---|
| [`scripts/doctor.sh`](scripts/doctor.sh) | Read-only environment, toolchain, model, voice, signing, git, and process check | `.agents/skills/verify-saiddone/scripts/doctor.sh [--for-live-app]` |

Sample expected summary on a healthy Command Line Tools Mac with `whisper:compact` installed:

```text
doctor: READY (warnings=1, repo=8101046, swift=6.2.3, metal=missing, signing=SaidDone Dev, stray_procs=0)
```

## Keeping the Map Honest

When SaidDone gains new modes, shortcuts, engines, panes, or scripts, run `/maintain-verification-skill` to reconcile `SKILL.md` and `features/*.md` against the codebase.
