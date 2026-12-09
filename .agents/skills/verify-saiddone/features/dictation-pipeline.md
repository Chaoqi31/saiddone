# Dictation pipeline

Voice Input turns spoken audio into cleaned, punctuated text by trimming silence, stripping ASR subtitle hallucinations, applying dictionary terms and personalization rules, and polishing away fillers, false starts, and self-corrections before pasting at the cursor or saving to History for retry.

## Sub-features

- `dictate-trigger-modes` starts and finishes Voice Input via tap-to-toggle or hold-to-talk shortcuts, the menu bar item, or `saiddone-cli run --mode dictate`.
- `dictate-cleanup-and-lexicon` trims silence, strips hallucinated subtitle outros, applies `--terms` / Dictionary canonical spellings, and formats spoken steps into clean text or numbered lists.
- `dictate-short-and-long-speech` retains brief utterances (such as `谢谢`, `好啊`, `Thank you`, and padded push-to-talk clips) without clipping and chunks audio longer than 30 seconds via WhisperKit VAD without losing the ending.
- `dictate-filler-and-silence-drop` drops effectively silent clips (`<0.15s` or `peakRMS < 0.0005`) and pure filler utterances (`嗯 那个 呃`) instead of inserting noise.
- `dictate-queue-and-retry` queues overlapping recordings in FIFO order, writes audio to History before engines run, and reruns failed entries via **Retry**.

## How to get to it (user POV)

- Tap or hold `fn` (or `⌃⌥D`, or any custom Voice Input shortcut configured in **Settings → Shortcuts**), speak, then tap again, release, or click `✓` on the bottom floating bar (`Esc` or `×` cancels).
- Click the menu bar waveform icon and choose **Voice Input**.
- Open **History** in the main window (or the floating failure notice) and click **Retry** on a saved recording.
- Run `.build/debug/saiddone-cli run <audio> --mode dictate --language <zh|en|auto> --terms "<Term>=<misheard>"` in a terminal.

## Driving it with the harness

Preconditions:

- `.agents/skills/verify-saiddone/scripts/doctor.sh` reports `doctor: READY`.
- `.build/debug/saiddone-cli` is built (`swift build --product saiddone-cli`).
- An unused localhost port is chosen for `SAIDDONE_STUB_PORT` (for example `18765`).
- For real local Whisper checks (`--stub` or `verify-live.sh`), `whisper:compact` and macOS `Tingting` + `Samantha` voices are installed; otherwise report the skip explicitly.

- **Zero-model end-to-end smoke.** Exercise CLI validation plus Chinese list dictation (`list`) and English self-correction (`english`) through the real pipeline and local stub server. Run `SAIDDONE_STUB_PORT=18765 ./scripts/e2e.sh --ci`. Exit code is `0`; stdout prints `cli: rejects a bad speech spec`, `== list (dictate, zh)` and `== english (dictate, en)` with `stage: transcribing`, `stage: polishing`, non-empty `transcript:`, `output: insert("...")`, and final line `e2e: PASS (ci)`.
- **Explicit dictionary term plumbing.** Start `python3 scripts/stub-cloud.py "$STUB_PORT"` (tracking its PID in `$SCRATCH/pids`), synthesize a 0.35s 16 kHz WAV clip in `$SCRATCH/clip.wav`, and run `.build/debug/saiddone-cli run "$SCRATCH/clip.wav" --mode dictate --language zh --terms "API,bug,Vercel=Verso|vessel" --speech "http://127.0.0.1:${STUB_PORT}/v1#stub-list" --ai "http://127.0.0.1:${STUB_PORT}/v1#stub"`. Exit code is `0`, `stage: transcribing` precedes `stage: polishing`, and `output: insert(...)` preserves `bug` in a numbered list.
- **Core pipeline, cleanup, lexicon, queue, and retry behavior.** Run `./scripts/test.sh --filter "PipelineTests|ASRCleanupTests|LexiconTests|SessionMachineTests|DictationFlowTests|WhisperKitOptionsTests"`. Exit code is `0` with all matching Swift Testing suites passing (including History retry rerunning saved audio and failing cleanly with `.modelMissing` when no model is installed in the isolated temp folder).
- **Real on-device Whisper short-speech and >32s VAD check (when preconditions met).** Run `./scripts/verify-live.sh` (or `SAIDDONE_STUB_PORT=18765 ./scripts/e2e.sh --stub`). Exit code is `0`; `verify-live.sh` prints non-empty `transcript:` and `output: insert(...)` for `thanks_zh`, `hao_a`, `najiu_haoa`, `thanks_en`, `ptt_thanks_zh`, and `long_vad` (confirming the ending sentinel `54321` / `五四三二一` / `测试完成` survives VAD chunking). If `whisper:compact` or voices are absent, record the exact `SKIP real WhisperKit checks` line rather than claiming live ASR coverage.
- **Proof.** Save the `e2e.sh --ci` transcript, exit code, and filtered `test.sh` transcript under `/tmp/saiddone-verify-evidence/dictation-pipeline/` (`e2e-ci.log`, `e2e-ci.exit`, `tests.log`, `tests.exit`), and note whether real Whisper checks ran or were skipped.

## Gotchas

- `scripts/e2e.sh --ci` feeds 440 Hz sine-wave WAVs to `stub-cloud.py`, which returns canned transcripts and replies. It proves audio decoding, HTTP multipart upload, stage transitions, prompt dispatch, reply parsing, and CLI exit behavior — NOT Whisper ASR accuracy or live LLM quality.
- `saiddone-cli run` defaults `--ai` to `deepseek:deepseek-flash` and reads `SAIDDONE_KEY_DEEPSEEK` (or `SAIDDONE_KEY`); running without `--ai <stub>` and without an env key fails with `missingCredential`.
- `scripts/e2e.sh` defaults `SAIDDONE_STUB_PORT` to `8765`; always set an unused port to avoid collisions across parallel runs.
- On-device Whisper reads from `~/Library/Application Support/SaidDone/Models/` (`ModelFiles.standard`). Never invoke `saiddone-cli download` during isolated verification because it writes gigabytes into the user's real Application Support folder.
- Short clips under `0.15s` or quieter than `peakRMS 0.0005` are rejected by `AudioSamples.isEffectivelySilent` before reaching any engine.
