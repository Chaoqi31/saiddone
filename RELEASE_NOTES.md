# SaidDone v2.2.0

## New

- **Streaming speech pre-decoding while you talk.** On-device WhisperKit now detects natural pauses with an adaptive noise-floor VAD and pre-decodes completed clauses in the background while you keep speaking, locking auto-detected language early and skipping silent trailing tails so post-stop wait drops dramatically on multi-clause speech.
- **Volcengine (Doubao) bidirectional WebSocket streaming.** Volcengine speech now streams 200 ms PCM frames live over SAUC WebSocket (`bigmodel_async`) with automatic transparent fallback to HTTP `recognize/flash` when a console key only enables file recognition.
- **Screen and cursor context via Accessibility (zero screenshots, zero new permissions).** Under **Settings → Personalization → Screen context**, choose **Off**, **Cursor & window** (default), or **Visible window**, plus a separate **Use with cloud AI** toggle. SaidDone reads bounded text around your cursor and window title as soon as recording starts, feeds extracted names and code identifiers into both ASR vocabulary and AI polish, always skips password fields and password managers, redacts secret/key shapes at the boundary, and discards context immediately after insertion.
- **Live streaming Ask Anything answers.** Cloud OpenAI-compatible endpoints (SSE) and local MLX Qwen models now stream Ask responses token-by-token straight into the floating Markdown panel instead of waiting for the full reply to finish.

## Improved

- **On-device MLX KV prefix caching.** Local Qwen models reuse the prefilled system-prompt KV cache across dictations by trimming every transformer layer back to the shared token prefix, avoiding repeated 1,300+ token prefill work.
- **Side Notes and out-of-order dictation polish.** Voice Input polish rules now separate verbal background context and reorganize rambling thoughts while preserving every point, keeping dynamic `<context>` strictly in the user message so cloud and local prompt-prefix caches stay hot.

# SaidDone v2.1.0

## New

- **Ask Anything searches the web.** With a free [Tavily](https://app.tavily.com) key (Settings → Speech & AI), questions that need today's information are answered from real pages, with sources. "搜一下 X" without a named site is answered inline too; naming a site ("在B站搜索…") still opens it. Without a key everything works exactly as before.
- **A tone per website.** Personalization can set a tone for a site (technical on `github.com`, casual elsewhere) in Safari and Chrome-family browsers. A rule covers its subdomains and beats the app's own tone.
- **Answers structure themselves.** Ask replies past three paragraphs use numbered points and short headings, and the floating answer panel renders Markdown headings, lists, and code cleanly.
- **Experimental on-device Qwen3-ASR (1.7B 8-bit).** Available under **Settings → Speech & AI** for Chinese and mixed Chinese-English dictation; requires [uv](https://docs.astral.sh/uv/) to provision its `mlx-audio` worker.
- **Update notices.** SaidDone tells you when GitHub has a newer release, and the daily version check can be turned off (General), leaving a fully local install reaching no one.

## Improved

- **Redesigned floating HUD and motion.** Dynamic-Capsule obsidian voice bar on a fixed transparent stage (zero window-resize jitter), with a 60 fps organic waveform, stage-tinted thinking wave, and screen-lock-safe transitions.
- **Faster local pipeline and Direct AX insertion.** Native macOS text controls now insert directly through Accessibility without touching the clipboard, and the intermediate text, audio, and WAV stages were optimized up to 80× (`<1 ms` local overhead).
- **Leaner polish prompt and Zhipu `glm-5.3-flash`.** Cut polish prompt tokens by 54% while improving instruction adherence, and added `glm-5.3-flash` to the Zhipu GLM preset.
- **Bluetooth headsets work with Automatic microphone.** **Automatic** now follows the Mac's current system input (including AirPods and Bluetooth headsets), and audio engine setup runs off the main thread so Bluetooth handoffs don't freeze the UI.
- **Lower memory footprint and faster prompt caching.** On-device models cap GPU cache, unload automatically when idle or under macOS memory pressure, and load speech and AI engines concurrently. Static prompt rules now precede dynamic per-app context for better prompt cache hit rates.
- **Smaller Release binary.** Release builds strip local symbols before signing (~45% smaller app binary) and enforce that MLX's Metal shaders are bundled.
- **Smarter speech cleanup and Ask budgeting.** Real short replies ("好", "谢谢", "thanks") are no longer discarded as filler or subtitle hallucinations; Ask mode gets a longer timeout budget, skips web search on drafting prompts, and no longer flashes a searching state without a search key.
- **Safer pasting and correction learning.** SaidDone verifies the focused target is editable before pasting, skips sending `⌘C` in Ask mode when nothing is selected (preventing full-line copies in editors like VS Code), keeps the original clipboard intact across rapid back-to-back pastes, marks temporary clipboard writes as transient for clipboard managers, and learns CJK proper-noun corrections locally.
- **Smarter first-run setup.** New installs initialize language, translation target, and mirror defaults from macOS locale and region, and onboarding offers an inline `hf-mirror.com` retry if a model download fails.

## Fixed

- A concurrency assert in the microphone tap that could quit local 2.0.0-development builds on the first audio buffer of a recording.
- A microphone that disappears mid-recording (AirPods into the case, a USB interface unplugged) now ends the recording with the speech already captured, instead of silently recording nothing until you stop.
- Model downloads through hf-mirror.com that fail on missing file metadata now fall back to Hugging Face directly, so the first-run download works in mainland-China networks.
- Per-site tone matching now reads browser tab URLs reliably across Safari and Chromium accessibility trees and accepts bare domains like `github.com`.
- Floating voice bar and Ask answer panel center accurately on first open and follow the active screen.
- Sub-second spoken replies (such as "谢谢" or "thanks") are no longer clipped as silence by WhisperKit's default 1-second window, and broken local model symlinks recover cleanly on reinstall.
- Six formally modeled (`TLA+`) session and clipboard concurrency races (including rapid paste restoration, password `ConcealedType` preservation, and user `⌘C` collision) are resolved.
- Cloud chat endpoints fail fast on offline/DNS errors, retry only transient failures, and handle models that reject reasoning parameters without silently turning thinking back on for reasoning models.
- `saiddone-cli` reports an unknown `--speech` or `--ai` vendor by name instead of an audio error, and a custom speech endpoint reads the right key.
- The test suite runs cleanly on macOS Bash 3.2 (both full Xcode and Command Line Tools), CI runs UI snapshots and zero-model end-to-end smoke checks, and `scripts/notarize.sh` stages a proper DMG with inside-out signing.

# SaidDone v2.0.0

SaidDone 2 is a rewrite. It adds the `fn` key, hands-free and hold-to-talk recording, a durable history with retry, and a dictionary that learns from your corrections.

## New

- **The `fn` key.** `fn` starts Voice Input, `fn` `⇧` Translation, and `fn` `⌃` Ask Anything. `⌃⌥D`, `⌃⌥T` and `⌃⌥A` still work.
- **Tap or hold.** Tap a shortcut to talk hands-free, or hold it and let go to finish. While holding `fn`, add `⇧` or `⌃` to switch modes.
- **Any shortcut.** Each mode takes several shortcuts: `fn` combinations, right-side modifier keys, key combinations, function keys, and mouse buttons.
- **No waiting.** A new recording can start while the previous one is processing. Results arrive in order.
- **Durable history.** Each recording is saved with its audio before any engine runs. A crash, quit or network failure keeps it, and **Run Again** processes it later.
- **A dictionary that learns.** When you fix a word right after SaidDone types it, the fix is added. Words you add can list the ways they get misheard. CSV import and export.
- **Better on-device recognition of your words.** Dictionary terms reach Whisper as a sentence in the language you speak, which fixes terms like "bug" without breaking punctuation or switching Chinese to Traditional characters.
- **Voice bar.** Shows the live level, the elapsed time, the processing stage, and what happened, with **Retry** and **Copy text** when a job fails.
- **Ask Anything answers** open in a floating panel with **Copy** and **Insert**. Spoken searches, such as "search swift actors on YouTube", open the results page.
- **Stats.** Words dictated, typing time saved, and words per minute.
- **Engines.** OpenAI GPT-5.6 and `gpt-transcribe`, DeepSeek `deepseek-flash`, Zhipu GLM-5.2, Volcengine (Doubao) speech with a single API key, and a **Test** button for each engine.
- **Interface language** switches between English and Simplified Chinese without a restart.
- **Mute other audio** while recording, and a Bluetooth headset no longer drops to call quality: **Automatic** uses the Mac's own microphone instead.

## Changed

- Models now live in `~/Library/Application Support/SaidDone/Models`, next to history and settings.
- API keys are stored in one Keychain item, so macOS asks at most once after an update.
- **Show in Dock** is on by default.
- History keeps failed entries for at least a day, whatever the retention setting.

## Removed

- Fast draft insertion, voice commands, settings export and import, editing and reinserting history entries, and the AI timeout setting. SaidDone sets the AI time limit from the recording's length.
- Reading keys from a `.env` file.
- Migration from 1.x. See the [upgrade notes](INSTALL.md#upgrade-from-saiddone-1x).
