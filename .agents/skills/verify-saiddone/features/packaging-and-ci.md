# Packaging and CI

SaidDone builds, signs inside-out, verifies, and packages an Apple Silicon `dist/SaidDone.app` bundle and distributable `dist/SaidDone.dmg` across both Command Line Tools and full Xcode (with MLX Metal shaders), backed by GitHub Actions CI (`ci.yml`) and tag-triggered Release (`release.yml`) workflows.

## Sub-features

- `ci-strict-build-and-tests` runs zero-warning compilation (`-warnings-as-errors`), Swift Testing via `scripts/test.sh` (including CLT Swift Testing module shimming), `SAIDDONE_UI=1` PanelTests + RenderTests, and `scripts/e2e.sh --ci`.
- `app-bundle-and-signing` packages `dist/SaidDone.app` via `scripts/bundle.sh [debug]` (using `xcodebuild` when Xcode + `metal` are available, or SwiftPM fallback on CLT), strips release local symbols, generates `AppIcon.icns`, writes `Info.plist`, copies `Resources/*.lproj`, signs inside-out (`SaidDone Dev` or ad-hoc `-`), and verifies `codesign --verify --deep --strict`.
- `metal-shader-enforcement` enforces `SAIDDONE_REQUIRE_METAL=1` so release builds fail fast rather than shipping without `default.metallib` or `mlx.metallib` for on-device MLX Qwen AI.
- `dmg-release-and-notarization` builds an ad-hoc signed UDZO `dist/SaidDone.dmg` via `scripts/release.sh` (containing `SaidDone.app`, `/Applications` symlink, and `READ ME FIRST — 先读我.txt`), and supports hardened-runtime Developer ID notarization + stapling via `scripts/notarize.sh`.
- `live-bundle-launch-smoke` verifies `dist/SaidDone.app` launches cleanly, stays resident, emits no startup errors on `com.saiddone.app`, and shuts down cleanly on `SIGTERM` without touching `/Applications/SaidDone.app`.

## How to get to it (user POV)

- Run `./scripts/bundle.sh` (or `./scripts/bundle.sh debug`) to produce `dist/SaidDone.app`.
- Run `./scripts/release.sh` to produce `dist/SaidDone.dmg` (or `./scripts/notarize.sh` with Apple Developer ID env vars for a notarized DMG).
- Run `./scripts/verify-live.sh` before opening a PR or cutting a release.
- Open a pull request against `main` to run `.github/workflows/ci.yml`, or push a `v*` tag to trigger `.github/workflows/release.yml`.

## Driving it with the harness

Preconditions:

- `.agents/skills/verify-saiddone/scripts/doctor.sh` reports `doctor: READY`.
- Never run `scripts/install.sh` during verification (it calls `killall SaidDone` and overwrites `/Applications/SaidDone.app`).
- Check `metal=` in `doctor.sh` output before asserting MLX shader inclusion.

- **Reproduce GitHub Actions CI locally.** Run in order:
  1. `swift build -Xswiftc -warnings-as-errors`
  2. `./scripts/test.sh`
  3. `SAIDDONE_UI=1 ./scripts/test.sh --filter "PanelTests|RenderTests"`
  4. `SAIDDONE_STUB_PORT=18767 ./scripts/e2e.sh --ci`
  Every step exits `0`; `/tmp/saiddone-render/` holds the fresh UI snapshots.
- **Build and verify `dist/SaidDone.app`.** Run `./scripts/bundle.sh debug` (or `./scripts/bundle.sh` for release). Confirm exit code `0` and output `Built dist/SaidDone.app (...)`, then verify:
  - `plutil -lint dist/SaidDone.app/Contents/Info.plist` exits `0`
  - `/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' dist/SaidDone.app/Contents/Info.plist` prints `com.saiddone.app`
  - `codesign --verify --deep --strict --verbose=2 dist/SaidDone.app` exits `0`
  - `find dist/SaidDone.app/Contents/Resources \( -name 'default.metallib' -o -name 'mlx.metallib' \)` reports the Metal shader bundle on full Xcode hosts (or empty on CLT hosts, which must be reported explicitly).
- **Verify `SAIDDONE_REQUIRE_METAL=1` gate.** Run `SAIDDONE_REQUIRE_METAL=1 ./scripts/bundle.sh debug`. On a full Xcode + `MetalToolchain` host it exits `0` with `default.metallib`/`mlx.metallib` bundled; on a CLT-only host it exits non-zero and prints `SAIDDONE_REQUIRE_METAL=1 requires full Xcode and the Metal toolchain`.
- **Optional DMG packaging verification.** Run `./scripts/release.sh`, verify `hdiutil verify dist/SaidDone.dmg` exits `0`, and check staged contents read-only (`MOUNT="$(mktemp -d)" && hdiutil attach -nobrowse -readonly -mountpoint "$MOUNT" dist/SaidDone.dmg && ls -la "$MOUNT" && hdiutil detach "$MOUNT" && rmdir "$MOUNT"`), confirming `SaidDone.app`, `Applications` symlink, and `READ ME FIRST — 先读我.txt`.
- **Optional live `dist/SaidDone.app` launch/quit smoke.** Confirm `.agents/skills/verify-saiddone/scripts/doctor.sh --for-live-app` exits `0` (zero running `SaidDone` processes). Launch `dist/SaidDone.app/Contents/MacOS/SaidDone >"$SCRATCH/app.stdout.log" 2>"$SCRATCH/app.stderr.log" &`, record `$!` in `$SCRATCH/pids`, wait 2s, assert `kill -0 "$APP_PID"`, capture `log show --style compact --last 1m --predicate 'subsystem == "com.saiddone.app" OR subsystem == "com.saiddone.engines"'`, then stop only `$APP_PID` via `kill -TERM "$APP_PID"` and wait for clean exit (bounded 2s shutdown in `AppRoot.applicationWillTerminate`).
- **Proof.** Save the CI step logs, `codesign --verify` output, `Info.plist` dump, Metal check, optional `hdiutil verify` output, and optional unified log excerpt into `/tmp/saiddone-verify-evidence/packaging-and-ci/`.

## Gotchas

- **Never invoke `scripts/install.sh` during verification:** it runs `killall SaidDone` and overwrites `/Applications/SaidDone.app`.
- On hosts where `xcode-select -p` is `/Library/Developer/CommandLineTools`, `scripts/bundle.sh` succeeds via SwiftPM **without** `mlx-swift_Cmlx.bundle`, disabling on-device Qwen AI (`MLXChatModel.canRun == false`). Always report CLT vs full Xcode + Metal status; never claim release-grade Metal readiness from a CLT build.
- With full Xcode, `scripts/bundle.sh` defaults `SAIDDONE_DERIVED_DATA` to `/tmp/dd-saiddone`. Set `SAIDDONE_DERIVED_DATA="$SCRATCH/dd"` when running concurrent builds so worktrees do not contend on derived data.
- `scripts/notarize.sh` requires external Apple Developer credentials (`DEVID`, `APPLE_ID`, `TEAM_ID`, `APP_PW`) and network submission to Apple; skip unless explicitly testing signed notarization and report the unmet credentials.
- Launching `dist/SaidDone.app` reads and shares the user's real `~/Library/Application Support/SaidDone/` (`AppPaths.standard`) and Keychain (`KeychainItem()`). Keep live smoke launches strictly read-only and refuse to launch while `/Applications/SaidDone.app` is running.
