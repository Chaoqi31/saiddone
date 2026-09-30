#!/usr/bin/env bash
# End-to-end check without the microphone or the UI: macOS voices speak three sample sentences, and each one runs
# through the real engines with saiddone-cli, printing what was heard and what would be typed.
#
#   scripts/e2e.sh                                          # on-device Whisper + DeepSeek (SAIDDONE_KEY_DEEPSEEK)
#   scripts/e2e.sh --speech whisper:compact --ai ollama:qwen3   # any `saiddone-cli run` options
#   scripts/e2e.sh --stub                                   # no cloud key needed: AI and search answered by scripts/stub-cloud.py
#
# Needs the Tingting and Samantha voices (System Settings → Accessibility → Spoken Content) and, for on-device
# speech, a downloaded model: `swift run saiddone-cli download whisper` (default stub run uses the compact one).
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ "${1:-}" == "--stub" ]]; then
  shift
  python3 scripts/stub-cloud.py 8765 2>/tmp/saiddone-stub.log &
  STUB=$!
  set -- --speech whisper:compact --ai "http://127.0.0.1:8765/v1#stub" --search http://127.0.0.1:8765/v1/search "$@"
fi

CLIPS="$(mktemp -d)"
trap 'rm -rf "$CLIPS"; [[ -n "${STUB:-}" ]] && kill $STUB 2>/dev/null' EXIT
say -v Tingting -o "$CLIPS/list.aiff" "嗯，我今天要做的事情，首先修复登录页面的 bug，然后写单元测试，最后把新版本部署到生产环境。"
say -v Tingting -o "$CLIPS/ask.aiff" "搜一下 Swift 最新版本"
say -v Tingting -o "$CLIPS/translate.aiff" "明天早上提醒我给客户发邮件"
say -v Samantha -o "$CLIPS/english.aiff" "Um, so I think we should, like, move the meeting to Friday. Actually no, let's do Monday morning instead."

swift build --product saiddone-cli
# Argument smoke: bad engine specs must be rejected with a message, not a crash.
rejection="$(.build/debug/saiddone-cli run /dev/null --speech nonsense 2>&1 || true)"
if grep -q "Unknown vendor" <<<"$rejection"; then
  echo "cli: rejects a bad speech spec"
else
  echo "cli: FAIL — a bad speech spec was not rejected" >&2
  exit 1
fi
for clip in "$CLIPS"/*.aiff; do
  echo "== $(basename "$clip" .aiff)"
  mode="dictate"
  language="zh"
  case "$(basename "$clip")" in
    ask.aiff) mode="ask" ;;
    translate.aiff) mode="translate:en" ;;
    english.aiff) language="en" ;;
  esac
  .build/debug/saiddone-cli run "$clip" --mode "$mode" --language "$language" --terms "API,bug" "$@" || true
done
