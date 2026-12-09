# Translation and Ask Anything

Translation cleans and translates spoken input into a chosen target language in a single pass, while Ask Anything either edits selected text in place, answers open questions in a non-activating floating Answer Panel with optional live web search citations, or opens named-site search URLs directly.

## Sub-features

- `translate-inline` cleans spoken input and translates it into any of the 12 supported targets (`en`, `zh`, `zh-Hant`, `ja`, `ko`, `es`, `fr`, `de`, `ru`, `pt`, `it`, `ar`), including mid-recording target switching from the floating bar chip.
- `ask-selection-edit` reads selected text (or `--selection` in CLI), routes `EDIT:` replies to `replaceSelection`, and falls back safely to `answer` if the model omits `EDIT:` so user selections are never clobbered by chatty prose.
- `ask-open-and-live-search` answers open questions in the floating `AnswerPanel` (with Markdown rendering, Copy feedback, Insert, and `Esc` dismiss), and when web search is configured (`--search` or Tavily key) enters `searching` for live-info questions and appends `Sources:`.
- `ask-direct-site-open` routes explicit site searches (Google, YouTube, Bing, Baidu, Bilibili, GitHub, Amazon — e.g. "search swift actors on YouTube" or "在百度上搜一下天气") directly to `.open(URL)` without calling the chat model.
- `ask-mode-switch-mid-hold` lets a user holding `fn` press `⇧` (Translation) or `⌃` (Ask Anything) mid-recording to switch modes on the fly and trigger selection capture when entering Ask.

## How to get to it (user POV)

- **Translation:** tap or hold `fn ⇧` (or `⌃⌥T`), click the menu bar waveform icon → **Translation**, or add `⇧` while holding `fn`; switch the destination language via the `→ <Language>` pill on the floating bar or in **Settings → General**.
- **Ask Anything:** optionally highlight text in any Mac app, then tap or hold `fn ⌃` (or `⌃⌥A`), click the menu bar waveform icon → **Ask Anything**, or add `⌃` while holding `fn`; interact with the floating Answer Panel via **Copy**, **Insert**, `×`, or `Esc`.
- **CLI:** run `.build/debug/saiddone-cli run <audio> --mode translate:<lang>` or `.build/debug/saiddone-cli run <audio> --mode ask [--selection "<text>"] [--search <tavily|http://...>]`.

## Driving it with the harness

Preconditions:

- `.agents/skills/verify-saiddone/scripts/doctor.sh` reports `doctor: READY`.
- `.build/debug/saiddone-cli` is built (`swift build --product saiddone-cli`).
- An unused localhost port is chosen for `SAIDDONE_STUB_PORT` (for example `18766`).

- **End-to-end Translation, Ask + live search, and Ask selection edit.** Run `SAIDDONE_STUB_PORT=18766 ./scripts/e2e.sh --ci`. Exit code is `0`; stdout shows:
  - `== translate (translate:en, zh)` with `stage: translating` and `output: insert("Remind me to email the client tomorrow morning.")`.
  - `== ask (ask, zh)` with `stage: searching`, `stage: answering`, and `output: answer(...)` containing `Sources:` and `[Swift 6.2 Released](https://swift.org/blog/swift-6-2)`.
  - `== ask-edit (ask, zh)` with `--selection "明天开会"`, `stage: answering`, and `output: replaceSelection("请确认明天的会议议程，谢谢。")`.
- **Direct site-open intents, SearchGate rules, prompt parsing, and AnswerPanel state.** Run `./scripts/test.sh --filter "PromptTests|AskIntentTests|SearchGateTests|TavilySearchTests|AnswerPanelTests|FirstRunAndPolishTests/answerPanel|DictationFlowTests/escapeBetweenRecordingsOnlyClosesTheAnswerPanel|DictationFlowTests/answerPanelInsertFallbackSurfacesCopiedNotice"`. Exit code is `0`; every filtered suite passes (covering named-site URL generation, drafting-prompt suppression in `SearchGate`, Markdown block parsing, Copy confirmation state, `Esc` dismissal, and Insert fallback to clipboard `.copied`).
- **Answer Panel visual renders (light + dark, English + Chinese).** Run `SAIDDONE_UI=1 ./scripts/test.sh --filter "RenderTests/voiceBarAndAnswer"`. Exit code is `0`; `/tmp/saiddone-render/` contains non-blank `answer-en.png`, `answer-dark-en.png`, `answer-zh-Hans.png`, and `answer-dark-zh-Hans.png` (plus `voicebar-translating-*.png` and `voicebar-ask-recording-*.png`).
- **Optional live cloud / Tavily verification (only when operator supplies keys via env).** With `SAIDDONE_KEY_DEEPSEEK` (and optionally `SAIDDONE_KEY_TAVILY`) set in the shell environment, run `.build/debug/saiddone-cli run "$CLIP" --mode ask --language zh --speech whisper:compact --ai deepseek:deepseek-flash --search tavily`. Confirm `output: answer(...)` or `output: open(...)` with exit code `0`. Never echo or write API keys into evidence logs.
- **Proof.** Copy `e2e-ci.log`, `tests.log`, and the rendered `answer-*.png` / `voicebar-translating-*.png` / `voicebar-ask-recording-*.png` PNGs into `/tmp/saiddone-verify-evidence/translation-and-ask/`.

## Gotchas

- An unnamed search utterance ("搜一下 Swift 最新版本") enters `.searching` and answers inline ONLY when a search engine is configured (`--search` or a Tavily key); with `NoSearch`, `Pipeline` returns `.open(https://www.google.com/search?q=...)` immediately and never calls the AI model.
- `SearchGate.needsLiveInfo` intentionally suppresses live web search on drafting/editing requests containing temporal words (such as "帮我起草一封今天开会的邮件") unless an explicit lookup phrase is also present.
- `scripts/e2e.sh --stub` runs only 4 clips (`list`, `english`, `translate`, `ask`) and does **not** run `ask-edit`. Drive `.build/debug/saiddone-cli run <clip> --mode ask --selection "<text>" ...` explicitly when verifying selection editing outside `--ci`.
- Passing `--search tavily` to `saiddone-cli` when both `SAIDDONE_KEY_TAVILY` and `SAIDDONE_KEY` are unset silently produces `NoSearch` instead of throwing an error.
- Clicking **Insert** on `AnswerPanel` falls back to clipboard copy and posts a `.copied` notice on `VoiceBar` whenever Accessibility is untrusted or the frontmost element is not editable.
