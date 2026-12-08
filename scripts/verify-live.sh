#!/usr/bin/env bash
# Re-runnable verification lever: strict build, unit/behavior tests, zero-model CI E2E,
# and (when whisper:compact + macOS Tingting/Samantha voices are available) real WhisperKit
# short-speech retention and >32s VAD long-audio checks against the local stub AI server.
set -euo pipefail
cd "$(dirname "$0")/.."

WORK="$(mktemp -d)"
STUB=""
STUB_LOG=""

cleanup() {
  rm -rf "$WORK"
  if [[ -n "$STUB" ]]; then
    kill "$STUB" 2>/dev/null || true
    wait "$STUB" 2>/dev/null || true
  fi
  if [[ -n "$STUB_LOG" ]]; then
    rm -f "$STUB_LOG"
  fi
}
trap cleanup EXIT

pick_port() {
  python3 - <<'PY'
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
}

start_stub() {
  local port="$1"
  STUB_LOG="$(mktemp)"
  python3 scripts/stub-cloud.py "$port" 2>"$STUB_LOG" &
  STUB=$!
  local i
  for i in $(seq 1 50); do
    if ! kill -0 "$STUB" 2>/dev/null; then
      echo "verify-live: FAIL — stub-cloud.py exited early:" >&2
      cat "$STUB_LOG" >&2
      exit 1
    fi
    if curl -fsS --max-time 1 "http://127.0.0.1:${port}/v1/models" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.1
  done
  echo "verify-live: FAIL — stub-cloud.py did not become ready on port $port within 5s" >&2
  cat "$STUB_LOG" >&2
  exit 1
}

echo "== [1/4] swift build -Xswiftc -warnings-as-errors"
swift build -Xswiftc -warnings-as-errors

echo "== [2/4] ./scripts/test.sh"
./scripts/test.sh

echo "== [3/4] ./scripts/e2e.sh --ci"
CI_PORT="${SAIDDONE_STUB_PORT:-$(pick_port)}"
SAIDDONE_STUB_PORT="$CI_PORT" ./scripts/e2e.sh --ci

WHISPER_MARKER="$HOME/Library/Application Support/SaidDone/Models/models/argmaxinc/whisperkit-coreml/openai_whisper-large-v3-v20240930_turbo_632MB/.saiddone-complete"
HAS_TINGTING=0
HAS_SAMANTHA=0
if say -v '?' 2>/dev/null | grep -qE '^Tingting[[:space:]]'; then
  HAS_TINGTING=1
fi
if say -v '?' 2>/dev/null | grep -qE '^Samantha[[:space:]]'; then
  HAS_SAMANTHA=1
fi

if [[ ! -f "$WHISPER_MARKER" || "$HAS_TINGTING" -ne 1 || "$HAS_SAMANTHA" -ne 1 ]]; then
  echo "== [4/4] SKIP real WhisperKit checks (requires whisper:compact plus Tingting and Samantha voices)"
  echo "verify-live: PASS (build, tests, ci-e2e)"
  exit 0
fi

echo "== [4/4] Real WhisperKit short-speech retention + >32s VAD check (local stub AI)"
PORT="${SAIDDONE_VERIFY_PORT:-$(pick_port)}"
start_stub "$PORT"

say -v Tingting -o "$WORK/thanks_zh.aiff" "谢谢"
say -v Tingting -o "$WORK/hao_a.aiff" "好啊"
say -v Tingting -o "$WORK/najiu_haoa.aiff" "那就好啊"
say -v Samantha -o "$WORK/thanks_en.aiff" "Thank you"

afconvert -f WAVE -d LEI16@16000 -c 1 "$WORK/thanks_zh.aiff" "$WORK/thanks_zh.wav"
python3 - "$WORK/thanks_zh.wav" "$WORK/ptt_thanks_zh.wav" <<'PY'
import sys, wave

src, dst = sys.argv[1], sys.argv[2]
with wave.open(src, "rb") as rf:
    params = rf.getparams()
    frames = rf.readframes(rf.getnframes())
pad = b"\x00\x00" * int(params.framerate * 0.5)
with wave.open(dst, "wb") as wf:
    wf.setparams(params)
    wf.writeframes(pad + frames + pad)
PY

LONG_BODY="今天下午我们要一起复盘语音输入链路的性能优化，包括录音采集的延迟控制、静音裁剪边界以及长语音分段转写的稳定性。第一步我们检查了本地语音模型在短句场景下的解码窗口，确保像谢谢和好啊这样的短回复不会被误判为空语音。第二步我们确认了模型目录遇到失效软链接时能够自动清理并恢复下载，避免用户卡在报错界面。第三步我们验证了长音频在超过三十秒后自动切换到分段模式，保证整段口述内容完整保留，最终编号五四三二一，测试完成。"
say -v Tingting -o "$WORK/long_vad.aiff" "$LONG_BODY"
afconvert -f WAVE -d LEI16@16000 -c 1 "$WORK/long_vad.aiff" "$WORK/long_vad.wav"

LONG_DURATION="$(python3 - "$WORK/long_vad.wav" <<'PY'
import sys, wave
with wave.open(sys.argv[1], "rb") as wf:
    print(f"{wf.getnframes() / wf.getframerate():.2f}")
PY
)"
if ! python3 - "$LONG_DURATION" <<'PY'
import sys
sys.exit(0 if float(sys.argv[1]) > 32.0 else 1)
PY
then
  echo "verify-live: FAIL — long_vad.wav duration ${LONG_DURATION}s is not > 32s" >&2
  exit 1
fi

run_whisper_case() {
  local name="$1"
  local clip="$2"
  local language="$3"
  local out
  echo "-- $name ($language)"
  if ! out="$(.build/debug/saiddone-cli run "$clip" --mode dictate --language "$language" \
    --speech whisper:compact --ai "http://127.0.0.1:${PORT}/v1#stub" 2>&1)"; then
    printf '%s\n' "$out" >&2
    echo "verify-live: FAIL — saiddone-cli failed on $name" >&2
    exit 1
  fi
  printf '%s\n' "$out"
  if ! grep -qE '^transcript: .+' <<<"$out"; then
    echo "verify-live: FAIL — empty transcript on $name" >&2
    exit 1
  fi
  if ! grep -qE '^output: insert\(".+"\)' <<<"$out"; then
    echo "verify-live: FAIL — expected insert(...) output on $name" >&2
    exit 1
  fi
  if [[ "$name" == "long_vad" ]]; then
    if ! grep -qE '^transcript: .*(54321|五四三二一|测试完成)' <<<"$out"; then
      echo "verify-live: FAIL — long_vad transcript lost ending sentinel" >&2
      exit 1
    fi
  fi
}

run_whisper_case "thanks_zh" "$WORK/thanks_zh.aiff" "zh"
run_whisper_case "hao_a" "$WORK/hao_a.aiff" "zh"
run_whisper_case "najiu_haoa" "$WORK/najiu_haoa.aiff" "zh"
run_whisper_case "thanks_en" "$WORK/thanks_en.aiff" "en"
run_whisper_case "ptt_thanks_zh" "$WORK/ptt_thanks_zh.wav" "zh"
run_whisper_case "long_vad" "$WORK/long_vad.wav" "zh"

echo "verify-live: PASS (build, tests, ci-e2e, whisper-live ${LONG_DURATION}s vad)"
