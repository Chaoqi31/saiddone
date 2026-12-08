#!/usr/bin/env bash
# End-to-end check without the microphone or the UI: runs sample audio clips through saiddone-cli
# and asserts non-empty transcripts and mode-appropriate outputs.
#
#   scripts/e2e.sh                                          # macOS voices + on-device Whisper + DeepSeek
#   scripts/e2e.sh --speech whisper:compact --ai ollama:qwen3   # any `saiddone-cli run` options
#   scripts/e2e.sh --stub                                   # macOS voices + local Whisper + stub AI & search (no cloud key)
#   scripts/e2e.sh --ci                                     # zero-model smoke: synthetic WAVs + stub speech, AI & search
#
# Override the stub port with SAIDDONE_STUB_PORT (default 8765).
# Non-CI modes need the Tingting and Samantha voices (System Settings → Accessibility → Spoken Content)
# and, for on-device speech, a downloaded model (`swift run saiddone-cli download whisper`).
set -euo pipefail
cd "$(dirname "$0")/.."

MODE="real"
case "${1:-}" in
  --ci)
    MODE="ci"
    shift
    ;;
  --stub)
    MODE="stub"
    shift
    ;;
esac

PORT="${SAIDDONE_STUB_PORT:-8765}"
STUB=""
STUB_LOG=""
CLIPS="$(mktemp -d)"

cleanup() {
  rm -rf "$CLIPS"
  if [[ -n "$STUB" ]]; then
    kill "$STUB" 2>/dev/null || true
    wait "$STUB" 2>/dev/null || true
  fi
  if [[ -n "$STUB_LOG" ]]; then
    rm -f "$STUB_LOG"
  fi
}
trap cleanup EXIT

start_stub() {
  STUB_LOG="$(mktemp)"
  python3 scripts/stub-cloud.py "$PORT" 2>"$STUB_LOG" &
  STUB=$!
  local i
  for i in $(seq 1 50); do
    if ! kill -0 "$STUB" 2>/dev/null; then
      echo "stub: FAIL — stub-cloud.py exited early:" >&2
      cat "$STUB_LOG" >&2
      exit 1
    fi
    if curl -fsS --max-time 1 "http://127.0.0.1:${PORT}/v1/models" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.1
  done
  echo "stub: FAIL — stub-cloud.py did not become ready on port $PORT within 5s" >&2
  cat "$STUB_LOG" >&2
  exit 1
}

if [[ "$MODE" == "ci" || "$MODE" == "stub" ]]; then
  start_stub
fi

if [[ "$MODE" == "ci" ]]; then
  python3 - "$CLIPS" <<'PY'
import math, os, struct, sys, wave

out_dir = sys.argv[1]
rate = 16000
frames = int(rate * 0.35)
samples = [int(0.25 * 32767 * math.sin(2.0 * math.pi * 440.0 * i / rate)) for i in range(frames)]
pcm = struct.pack(f"<{frames}h", *samples)

for name in ("list", "ask", "ask-edit", "translate", "english"):
    with wave.open(os.path.join(out_dir, f"{name}.wav"), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(rate)
        wf.writeframes(pcm)
PY
  EXT="wav"
else
  say -v Tingting -o "$CLIPS/list.aiff" "嗯，我今天要做的事情，首先修复登录页面的 bug，然后写单元测试，最后把新版本部署到生产环境。"
  say -v Tingting -o "$CLIPS/ask.aiff" "搜一下 Swift 最新版本"
  say -v Tingting -o "$CLIPS/translate.aiff" "明天早上提醒我给客户发邮件"
  say -v Samantha -o "$CLIPS/english.aiff" "Um, so I think we should, like, move the meeting to Friday. Actually no, let's do Monday morning instead."
  EXT="aiff"
fi

if [[ "$MODE" == "stub" ]]; then
  set -- --speech whisper:compact --ai "http://127.0.0.1:${PORT}/v1#stub" --search "http://127.0.0.1:${PORT}/v1/search" "$@"
fi

swift build --product saiddone-cli

# Argument smoke: bad engine specs must be rejected with a message, not a crash.
rejection="$(.build/debug/saiddone-cli run /dev/null --speech nonsense 2>&1 || true)"
if grep -q "Unknown vendor" <<<"$rejection"; then
  echo "cli: rejects a bad speech spec"
else
  echo "cli: FAIL — a bad speech spec was not rejected" >&2
  exit 1
fi

run_clip() {
  local name="$1"
  shift
  local clip="$CLIPS/${name}.${EXT}"
  local mode="dictate"
  local language="zh"
  local expected="insert"
  local -a extra=()

  case "$name" in
    ask)
      mode="ask"
      expected="answer"
      ;;
    ask-edit)
      mode="ask"
      expected="replaceSelection"
      extra+=(--selection "明天开会")
      ;;
    translate)
      mode="translate:en"
      expected="insert"
      ;;
    english)
      language="en"
      expected="insert"
      ;;
  esac

  if [[ "$MODE" == "ci" ]]; then
    extra+=(
      --speech "http://127.0.0.1:${PORT}/v1#stub-${name}"
      --ai "http://127.0.0.1:${PORT}/v1#stub"
      --search "http://127.0.0.1:${PORT}/v1/search"
    )
  fi

  echo "== $name ($mode, $language)"
  local out
  if (( ${#extra[@]} )); then
    if ! out="$(.build/debug/saiddone-cli run "$clip" --mode "$mode" --language "$language" --terms "API,bug" "${extra[@]}" "$@" 2>&1)"; then
      printf '%s\n' "$out" >&2
      echo "e2e: FAIL — saiddone-cli failed on $name" >&2
      exit 1
    fi
  else
    if ! out="$(.build/debug/saiddone-cli run "$clip" --mode "$mode" --language "$language" --terms "API,bug" "$@" 2>&1)"; then
      printf '%s\n' "$out" >&2
      echo "e2e: FAIL — saiddone-cli failed on $name" >&2
      exit 1
    fi
  fi
  printf '%s\n' "$out"

  if ! grep -qE '^transcript: .+' <<<"$out"; then
    echo "e2e: FAIL — empty transcript for $name" >&2
    exit 1
  fi
  if [[ "$MODE" == "real" && "$name" == "ask" ]]; then
    if ! grep -qE '^output: (answer|open)\(.+\)' <<<"$out"; then
      echo "e2e: FAIL — unexpected ask output for $name" >&2
      exit 1
    fi
  else
    if ! grep -qE "^output: ${expected}\(\".+\"\)" <<<"$out"; then
      echo "e2e: FAIL — expected non-empty ${expected}(...) output for $name" >&2
      exit 1
    fi
    if [[ "$name" == "ask" ]] && ! grep -q 'Sources:' <<<"$out"; then
      echo "e2e: FAIL — expected web search Sources in ask answer for $name" >&2
      exit 1
    fi
  fi
}

if [[ "$MODE" == "ci" ]]; then
  for name in list english translate ask ask-edit; do
    run_clip "$name" "$@"
  done
else
  for name in list english translate ask; do
    run_clip "$name" "$@"
  done
fi

echo "e2e: PASS ($MODE)"
