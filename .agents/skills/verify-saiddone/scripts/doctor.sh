#!/usr/bin/env bash
# Read-only verification doctor for SaidDone.
# Checks toolchain, Metal availability, installed on-device models, macOS TTS voices,
# git state, code-signing identity, build artifacts, stray processes, and evidence dir.
# Never mutates repo files, /Applications/SaidDone.app, ~/Library/Application Support/SaidDone,
# or Keychain credentials.
#
# Usage:
#   .agents/skills/verify-saiddone/scripts/doctor.sh
#   .agents/skills/verify-saiddone/scripts/doctor.sh --for-live-app
set -euo pipefail

FOR_LIVE_APP=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --for-live-app)
      FOR_LIVE_APP=1
      shift
      ;;
    -h|--help)
      sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "doctor: FAIL — unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
cd "$REPO_ROOT"

BLOCKERS=0
WARNINGS=0

pass() { printf '  [PASS] %s\n' "$1"; }
warn() { printf '  [WARN] %s\n' "$1"; WARNINGS=$((WARNINGS + 1)); }
fail() { printf '  [FAIL] %s\n' "$1"; BLOCKERS=$((BLOCKERS + 1)); }
info() { printf '  [INFO] %s\n' "$1"; }

echo "== SaidDone Verification Doctor =="
echo "Repo: $REPO_ROOT"

# 1. Repository & Git
echo "-- Repository & Git"
if [[ -f Package.swift ]] && grep -q 'name: "SaidDone"' Package.swift; then
  pass "Package.swift matches SaidDone"
else
  fail "Package.swift for SaidDone not found in $REPO_ROOT"
fi

BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)"
HEAD_SHA="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
DIRTY_COUNT="$(git status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
info "branch=${BRANCH} head=${HEAD_SHA} dirty_entries=${DIRTY_COUNT}"
if [[ "$DIRTY_COUNT" -gt 0 ]]; then
  git status --short | sed 's/^/         /'
fi

# 2. Toolchain
echo "-- Toolchain"
DEV_DIR="$(xcode-select -p 2>/dev/null || echo MISSING)"
if [[ "$DEV_DIR" == "MISSING" ]]; then
  fail "xcode-select -p failed (no Swift toolchain active)"
else
  pass "xcode-select: $DEV_DIR"
fi

SWIFT_VER="missing"
if command -v swift >/dev/null 2>&1; then
  SWIFT_LINE="$(swift --version 2>&1 | head -n 1)"
  SWIFT_VER="$(printf '%s' "$SWIFT_LINE" | sed -nE 's/.*Apple Swift version ([0-9.]+).*/\1/p')"
  SWIFT_VER="${SWIFT_VER:-present}"
  pass "swift: $SWIFT_LINE"
else
  fail "swift not found on PATH"
fi

METAL_STATUS="missing"
if [[ "$DEV_DIR" != *CommandLineTools* ]] && xcrun --find metal >/dev/null 2>&1; then
  METAL_STATUS="available"
  pass "metal compiler: $(xcrun --find metal)"
else
  warn "metal compiler unavailable (xcode-select=${DEV_DIR}); SwiftPM builds work, but on-device MLX Qwen AI is disabled"
fi

if command -v python3 >/dev/null 2>&1; then
  pass "python3: $(python3 --version 2>&1)"
else
  fail "python3 not found on PATH (required for scripts/stub-cloud.py and e2e --ci)"
fi

if command -v uv >/dev/null 2>&1; then
  info "uv: $(command -v uv) (available for experimental qwen3-asr)"
else
  info "uv: not found (only needed for experimental qwen3-asr)"
fi

if command -v screencapture >/dev/null 2>&1; then
  info "screencapture: $(command -v screencapture)"
else
  info "screencapture: not found"
fi

# 3. Code Signing & Build Artifacts
echo "-- Code Signing & Build Artifacts"
SIGNING_ID="ad-hoc (-)"
if security find-identity -v -p codesigning 2>/dev/null | grep -q '"SaidDone Dev"'; then
  SIGNING_ID="SaidDone Dev"
  pass "codesigning identity: SaidDone Dev (keeps Accessibility TCC across rebuilds)"
else
  warn "codesigning identity: ad-hoc (-) only (Accessibility TCC resets after each rebuild)"
fi

if [[ -x .build/debug/saiddone-cli ]]; then
  pass ".build/debug/saiddone-cli is built and executable"
else
  info ".build/debug/saiddone-cli not built yet (run: swift build --product saiddone-cli)"
fi

if [[ -d dist/SaidDone.app ]]; then
  if codesign --verify --deep --strict dist/SaidDone.app 2>/dev/null; then
    APP_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' dist/SaidDone.app/Contents/Info.plist 2>/dev/null || echo unknown)"
    APP_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' dist/SaidDone.app/Contents/Info.plist 2>/dev/null || echo unknown)"
    if [[ -n "$(find dist/SaidDone.app/Contents/Resources \( -name 'default.metallib' -o -name 'mlx.metallib' \) -print -quit 2>/dev/null)" ]]; then
      pass "dist/SaidDone.app v${APP_VER} (${APP_BUILD}) signature valid, Metal shaders bundled"
    else
      pass "dist/SaidDone.app v${APP_VER} (${APP_BUILD}) signature valid (no Metal shaders — CLT build)"
    fi
  else
    fail "dist/SaidDone.app exists but fails codesign --verify --deep --strict"
  fi
else
  info "dist/SaidDone.app not built yet (run: ./scripts/bundle.sh [debug])"
fi

if [[ -d /Applications/SaidDone.app ]]; then
  info "/Applications/SaidDone.app is installed — NEVER overwrite or kill it during verification"
fi

# 4. On-Device Models & Voices (read-only)
echo "-- On-Device Models & TTS Voices (read-only)"
APP_SUPPORT="$HOME/Library/Application Support/SaidDone"
MODELS_ROOT="$APP_SUPPORT/Models/models"
if [[ -d "$APP_SUPPORT" ]]; then
  info "live app store exists at ~/Library/Application Support/SaidDone (shared by live dist/SaidDone.app launches)"
else
  info "live app store not present yet at ~/Library/Application Support/SaidDone"
fi

check_marker() {
  local label="$1"
  local path="$2"
  if [[ -f "$path" ]]; then
    pass "model installed: $label"
  else
    info "model not installed: $label"
  fi
}

check_marker "whisper:turbo"   "$MODELS_ROOT/argmaxinc/whisperkit-coreml/openai_whisper-large-v3-v20240930_turbo/.saiddone-complete"
check_marker "whisper:compact" "$MODELS_ROOT/argmaxinc/whisperkit-coreml/openai_whisper-large-v3-v20240930_turbo_632MB/.saiddone-complete"
check_marker "whisper:large"   "$MODELS_ROOT/argmaxinc/whisperkit-coreml/openai_whisper-large-v3/.saiddone-complete"
check_marker "qwen:4b"         "$MODELS_ROOT/mlx-community/Qwen3-4B-Instruct-2507-4bit/.saiddone-complete"
check_marker "qwen:1.7b"       "$MODELS_ROOT/mlx-community/Qwen3-1.7B-4bit/.saiddone-complete"
check_marker "qwen:8b"         "$MODELS_ROOT/mlx-community/Qwen3-8B-4bit/.saiddone-complete"

QWEN_ASR_DIR="$MODELS_ROOT/mlx-community/Qwen3-ASR-1.7B-8bit"
if [[ -f "$QWEN_ASR_DIR/.saiddone-complete" ]] || { [[ -L "$QWEN_ASR_DIR" ]] && [[ -f "$QWEN_ASR_DIR/config.json" ]] && { [[ -f "$QWEN_ASR_DIR/model.safetensors" ]] || [[ -f "$QWEN_ASR_DIR/model.safetensors.index.json" ]]; }; }; then
  pass "model installed: qwen3-asr:1.7b"
elif [[ -L "$QWEN_ASR_DIR" && ! -d "$QWEN_ASR_DIR" ]]; then
  warn "model symlink broken (not installed): qwen3-asr:1.7b"
else
  info "model not installed: qwen3-asr:1.7b"
fi

HAS_TINGTING=0
HAS_SAMANTHA=0
if command -v say >/dev/null 2>&1; then
  say -v '?' 2>/dev/null | grep -qE '^Tingting[[:space:]]' && HAS_TINGTING=1 || true
  say -v '?' 2>/dev/null | grep -qE '^Samantha[[:space:]]' && HAS_SAMANTHA=1 || true
fi
if [[ "$HAS_TINGTING" -eq 1 && "$HAS_SAMANTHA" -eq 1 ]]; then
  pass "macOS TTS voices available: Tingting, Samantha (ready for e2e --stub and verify-live.sh)"
else
  info "macOS TTS voices partial/missing (Tingting=${HAS_TINGTING}, Samantha=${HAS_SAMANTHA}); e2e --ci still works"
fi

# 5. Process & Port Hygiene
echo "-- Processes & Stub Port"
STRAY_PROCS=0

DIST_PROCS="$(pgrep -fl 'dist/SaidDone\.app/Contents/MacOS/SaidDone' 2>/dev/null || true)"
if [[ -n "$DIST_PROCS" ]]; then
  STRAY_PROCS=$((STRAY_PROCS + 1))
  fail "stray dist/SaidDone.app process running: $DIST_PROCS"
else
  pass "no stray dist/SaidDone.app processes"
fi

LIVE_PROCS="$(pgrep -fl '/Applications/SaidDone\.app/Contents/MacOS/SaidDone' 2>/dev/null || true)"
if [[ -n "$LIVE_PROCS" ]]; then
  if [[ "$FOR_LIVE_APP" -eq 1 ]]; then
    fail "/Applications/SaidDone.app is running — refusing live dist/SaidDone.app launch (shared AppPaths.standard & hotkeys)"
  else
    warn "/Applications/SaidDone.app is running — CLI/test verification is safe, but DO NOT launch dist/SaidDone.app"
  fi
else
  pass "no conflicting /Applications/SaidDone.app process"
fi

STUB_PROCS="$(pgrep -fl 'stub-cloud\.py' 2>/dev/null || true)"
if [[ -n "$STUB_PROCS" ]]; then
  STRAY_PROCS=$((STRAY_PROCS + 1))
  fail "stray stub-cloud.py process running: $STUB_PROCS"
else
  pass "no stray stub-cloud.py processes"
fi

STUB_PORT="${SAIDDONE_STUB_PORT:-8765}"
if command -v lsof >/dev/null 2>&1 && lsof -nP -iTCP:"$STUB_PORT" -sTCP:LISTEN >/dev/null 2>&1; then
  warn "default stub port ${STUB_PORT} is already in use; override with SAIDDONE_STUB_PORT=<free-port>"
else
  pass "stub port ${STUB_PORT} is free"
fi

# 6. Surviving Evidence Directory
echo "-- Evidence Directory"
EVIDENCE_DIR="/tmp/saiddone-verify-evidence"
if [[ -d "$EVIDENCE_DIR" ]]; then
  EVIDENCE_COUNT="$(find "$EVIDENCE_DIR" -maxdepth 3 -type f 2>/dev/null | wc -l | tr -d ' ')"
  info "$EVIDENCE_DIR exists (${EVIDENCE_COUNT} file(s))"
else
  info "$EVIDENCE_DIR not created yet"
fi

if [[ "$BLOCKERS" -gt 0 ]]; then
  echo "doctor: BLOCKED (blockers=${BLOCKERS}, warnings=${WARNINGS}, repo=${HEAD_SHA}, swift=${SWIFT_VER}, metal=${METAL_STATUS}, signing=${SIGNING_ID}, stray_procs=${STRAY_PROCS})"
  exit 1
fi

echo "doctor: READY (warnings=${WARNINGS}, repo=${HEAD_SHA}, swift=${SWIFT_VER}, metal=${METAL_STATUS}, signing=${SIGNING_ID}, stray_procs=${STRAY_PROCS})"
