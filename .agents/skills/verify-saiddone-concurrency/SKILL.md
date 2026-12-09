---
name: verify-saiddone-concurrency
description: "Formally model-check SaidDone's two highest-risk concurrent state machines — DictationSession (SessionMachine + Dictation + Recorder + HistoryStore) and ClipboardPaste (Inserter 600ms restore window, rapid bursts, user Cmd+C, ConcealedType, Ask selectedText) — using TLA+/TLC and /statechart. Use whenever editing SessionMachine.swift, Dictation.swift, Recorder.swift, HistoryStore.swift, or Inserter.swift."
---

# Verify SaidDone Concurrency

Model-check SaidDone's concurrent dictation lifecycle and clipboard paste/restore window across all actor/MainActor interleavings with TLA+ and TLC, and read every result with `/statechart`.

**Why TLA+/TLC**: Both targets fail on specific async interleavings across `@MainActor`, `HistoryStore` actor, `AudioEngineController`'s audio queue, `NSPasteboardItemDataProvider`, and `Task.sleep` windows. Unit tests check only the schedules someone thought to write; TLC exhaustively explores every step order within small bounds (<= 500 states per model) in seconds.

## Sync Commit and Coverage Map

- **Sync commit**: `8101046` (`optimize/v2.1-hardening`)
- **Rule**: Move the sync commit forward **only** after confirming that `formal/DictationSession.tla` and `formal/ClipboardPaste.tla` faithfully match the Swift code at the new commit. If covered Swift files drifted without rechecking, run `/maintain-formal-verification-skill`.

Check whether your change touches verified code:

```sh
git diff --stat 8101046 -- \
  Sources/SaidDoneCore/SessionMachine.swift \
  Sources/SaidDoneApp/Dictation.swift \
  Sources/SaidDoneApp/Input/Recorder.swift \
  Sources/SaidDoneApp/Stores/HistoryStore.swift \
  Sources/SaidDoneApp/Output/Inserter.swift
```

### Model 1 — `formal/DictationSession.tla` (`formal/DictationSession.cfg`, `formal/DictationSession.view.mjs`)

| Swift file | Covered functions / state |
| --- | --- |
| `Sources/SaidDoneCore/SessionMachine.swift` | `SessionMachine.handle(_:)`, `begin(_:by:style:)`, `finish(_:as:)`, `cancel()`, `recording`, `jobs` |
| `Sources/SaidDoneApp/Dictation.swift` | `Dictation.raise(_:)`, `perform(_:)`, `begin(_:_:)`, `end(_:_:_:)`, `execute(_:)`, `cancelled`, `running` |
| `Sources/SaidDoneApp/Input/Recorder.swift` | `Recorder.start(_:)`, `stop()`, `discard()`, `startMeter(_:)`, `runMeter(_:)`, `stopMeter()`, `beginTransition(for:)`, `listen(_:keep:generation:)`, `handleCaptureLost(for:)`, `stopEngine()`, `AudioEngineController.start(...)`, `stop(generation:)`, `attemptRouteRecoveryLocked(...)` |
| `Sources/SaidDoneApp/Stores/HistoryStore.swift` | `HistoryStore.openPending(_:)`, `enqueueAudio(_:for:)`, `finishAudioSave(_:token:saved:)`, `close(_:transcript:outcome:retention:now:)`, `pendingAudioSaves` |

### Model 2 — `formal/ClipboardPaste.tla` (`formal/ClipboardPaste.cfg`, `formal/ClipboardPaste.view.mjs`)

| Swift file | Covered functions / state |
| --- | --- |
| `Sources/SaidDoneApp/Output/Inserter.swift` | `Inserter.paste(_:)`, `Inserter.selectedText()`, `pendingOriginalSnapshot`, `lastPasteChangeCount`, `restoreGeneration`, `restoreTask`, `PasteboardSnapshot.init(_:maxTypeBytes:maxTotalBytes:)`, `PasteboardSnapshot.restore(to:ifChangeCountEquals:)`, `PromisedPasteText.pasteboard(_:item:provideDataForType:)`, `ReadReceipt.markDelivered()`, `ReadReceipt.wait(timeout:)` |

## Properties Checked (Plain English)

### `DictationSession` (155 states at `8101046`)

- **`NoLostFinishedSpeech`**: Finished non-silent speech that the user did not cancel is never dropped without a durable History entry and saved audio. *Harm if broken*: the user speaks a full dictation and loses every word with a spurious "nothing heard" notice.
- **`SingleActiveRecorderMode`**: `Recorder` and `AudioEngineController` stay in one mode coherent with `SessionMachine` — never live-recording without an active session, never preempted by the Settings level meter once recording owns the mic, and never mismatched between `Recorder.state` and audio backend mode. *Harm if broken*: zombie open microphone after cancel/end (orange mic indicator stuck on, Bluetooth HFP stuck, meter blocked) or Settings meter killing an active recording.
- **`CloseWaitsForAudioOrCancelled`**: A closed `HistoryStore` row either waited for its async audio encode (`pendingAudioSaves`) to persist `hasAudio = true`, or was cancelled before `enqueueAudio` ran. *Harm if broken*: failed jobs close with `hasAudio = false` and cannot be retried.
- **`CancelledJobNeverStarts`**: A job cancelled by the user while saving must not subsequently enter `Dictation.execute(_:)`. *Harm if broken*: a cancelled dictation still transcribes, calls the LLM, and pastes text into the user's app.
- **`NoDeadlock`**: Every reachable active state can progress cleanly to a settled idle state. *Harm if broken*: stuck spinner or permanently blocked recording/processing queue.

### `ClipboardPaste` (114 states at `8101046`)

- **`NeverClobberUserMidGraceCopy`**: Once the user presses `⌘C` during a paste wait/grace window, `Inserter` never restores stale pre-copy data over it, and once restore/probe activity settles the user's new copy stays on the clipboard. *Harm if broken*: user copies a link or password right after dictating and SaidDone silently wipes it.
- **`BackToBackRestoresPreBurstOriginal`**: After a single paste or rapid back-to-back paste burst with no external user `⌘C`, settling restores the pre-burst original clipboard instead of leaving SaidDone's transient dictation text behind. *Harm if broken*: rapid dictations overwrite the user's clipboard with earlier dictated text.
- **`ConcealedItemStaysConcealed`**: A clipboard item carrying `org.nspasteboard.ConcealedType` (such as a password-manager entry) keeps its concealed marker across every snapshot and restore. *Harm if broken*: restoring a secret strips `ConcealedType` and leaks the password into clipboard-history managers.
- **`NoDeadlock`**: Every active paste, grace, and Ask-probe state can settle back to idle. *Harm if broken*: stuck paste restore task or hung Ask selection probe.

## How to Run

### 1. Read results and charts with `/statechart` (preferred)

Invoke the `/statechart` skill on each model with its matching config and view:

- `formal/DictationSession.tla` with config `formal/DictationSession.cfg` and view `formal/DictationSession.view.mjs`
- `formal/ClipboardPaste.tla` with config `formal/ClipboardPaste.cfg` and view `formal/ClipboardPaste.view.mjs`

Always direct output into a scratch directory outside the repo (for example `/tmp/saiddone-statecharts/<ModelName>`). `/statechart` checks every rule with TLC, reports the shortest plain-English counterexample for every failing rule, and renders the full Mermaid statechart (`chart.mmd`) whenever the model stays within the 500-state budget.

### 2. Single-command raw TLC rerun (CI / terminal quick check)

With Java 11+ and `tla2tools.jar` v1.7.4 (`TLC 2.19`, SHA-256 `936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88`) pointed to by `TLA2TOOLS`:

```sh
for m in DictationSession ClipboardPaste; do
  java -cp "${TLA2TOOLS:?Set TLA2TOOLS to tla2tools.jar}" tlc2.TLC \
    -workers 1 -fp 0 -lncheck final -metadir "/tmp/tlc-meta-$m" \
    -config "formal/$m.cfg" "formal/$m.tla"
done
```

Raw TLC stops on the first broken invariant per spec; run `/statechart` to enumerate all broken rules, shortest plain-English paths, and Mermaid diagrams.

## Baseline Findings at Sync Commit `8101046`

These are **real bugs in SaidDone's Swift code at `8101046`**, not modeling artifacts. Do not weaken invariants to silence them; fix the Swift code and update the model only when the code changes.

1. **`DictationSession` — `SingleActiveRecorderMode` breaks (3 steps)** (`Sources/SaidDoneApp/Dictation.swift:206-209`):
   `Dictation.begin` spawns an unstructured `Task { try await recorder.start(choice) }` without checking `machine.recording?.id == id` before calling `recorder.start`. If the user discards (`Esc`) or ends the recording before that `Task` starts executing on `@MainActor`, `recorder.discard()` bumps generation from `0 -> 1`, and then the stale `Task` runs `recorder.start`, bumps generation `1 -> 2`, opens the live microphone (`state = .recording`), hits `guard machine.recording?.id == id else { return }` at line 209, and returns without stopping the recorder — leaving a zombie live mic while `machine.recording == nil`.
2. **`DictationSession` — `NoLostFinishedSpeech` breaks (6 steps)** (`Sources/SaidDoneApp/Input/Recorder.swift:197-201` + `Sources/SaidDoneApp/Dictation.swift:191,242`):
   When a microphone disconnects mid-recording and route recovery fails, `Recorder.handleCaptureLost(for:)` calls `stopEngine()` (which sets `capture = nil` at line 207) **before** calling `onCaptureLost?()` (`Dictation.raise(.finish)`). `Dictation.end` then calls `recorder.stop()`, reads `capture?.take() ?? []`, sees `isEffectivelySilent == true`, drops the job, and shows `.nothingHeard` — deterministically losing 100% of captured speech.
3. **`DictationSession` — `CancelledJobNeverStarts` breaks (8 steps)** (`Sources/SaidDoneApp/Dictation.swift:262-269`):
   `Dictation.end`'s async `Task` checks `if cancelled.remove(job) != nil` at line 262 **before** `await history.enqueueAudio(audio, for: job)` at line 267, and never checks `cancelled` again after that actor-hop suspension. Pressing `Esc` while suspended at line 267 inserts `job` into `cancelled` (`perform(.cancelJob)`), yet line 269 still calls `raise(.jobReady(job))`, executing the cancelled job to completion and leaking `job` in `cancelled`.
4. **`ClipboardPaste` — `BackToBackRestoresPreBurstOriginal` breaks (4 steps)** (`Sources/SaidDoneApp/Output/Inserter.swift:57-95,119-128`):
   If Ask mode triggers `Inserter.selectedText()` (AX fallback `⌘C`) during `Inserter.paste`'s restore window, `selectedText()` snapshots the current pasteboard (SaidDone's transient `PromisedPasteText`, triggering `ReadReceipt.markDelivered()` and starting the 180ms grace timer!) instead of preserving `pendingOriginalSnapshot`, then polls `pasteboard.changeCount != before` for 300ms (`15 * 20ms`). Because `180ms < 300ms`, when nothing is selected, `paste`'s restore task fires mid-poll and restores the original clipboard (`changeCount` increments), which `selectedText()` mistakes for its own `⌘C` — reading the user's original clipboard (including a concealed password!) as the Ask selection and restoring SaidDone's transient paste back over it. Even when the target app does answer `⌘C`, `selectedText()` restores the transient paste (`changeCount` changes), causing `paste`'s restore task to skip restoring `pendingOriginalSnapshot`.
5. **`ClipboardPaste` — `NeverClobberUserMidGraceCopy` breaks (5 steps)** (`Sources/SaidDoneApp/Output/Inserter.swift:122-128`):
   While `Inserter.selectedText()` is polling `pasteboard.changeCount == before`, an external user `⌘C` increments `changeCount`; `selectedText()` wakes, treats that foreign `changeCount` as `copiedChangeCount`, and calls `saved.restore(to: pasteboard, ifChangeCountEquals: copiedChangeCount)`, clobbering the user's fresh `⌘C` copy with its stale snapshot.

**Baseline passing rules at `8101046`**:
- `DictationSession`: `TypeOK`, `CloseWaitsForAudioOrCancelled`, `NoDeadlock` (proven able to fail by dropping `pendingAudioSaves` await in `HistoryStore.close` and dropping `!ownsRecording` in `Recorder.startMeter`).
- `ClipboardPaste`: `TypeOK`, `ConcealedItemStaysConcealed`, `NoDeadlock` (and all 4 invariants pass when `selectedText()` overlap is removed; proven able to fail by dropping the `changeCount == ours` check in restore, unconditionally overwriting `pendingOriginalSnapshot` on back-to-back paste, or stripping `ConcealedType` in `PasteboardSnapshot.init`).

## Telling a Real Bug from a Modeling Error

Whenever TLC reports a counterexample:

1. Read the shortest step-by-step trace from `/statechart`'s `report.md`.
2. Replay **each step one-for-one** against the real Swift lines cited in the `.tla` comments (or write a focused Swift test in `Tests/SaidDoneAppTests/`).
3. If every step is reachable in the real Swift code (for example, an `await` suspension point allows `@MainActor` reentrancy, or a guard runs after a state mutation), it is a **real bug** — fix the Swift code, keep the invariant intact, and add a regression test.
4. If a transition in `.tla` is impossible in the real Swift code (for example, a missing guard or a Swift synchronous block modeled as two steps), it is a **modeling error** — tighten the TLA+ action to match the Swift code and re-run `/statechart`.

## Updating the Verification After an Intended Change

1. Update the corresponding Swift code and verify unit tests (`./scripts/test.sh`).
2. Update `formal/DictationSession.tla` or `formal/ClipboardPaste.tla` (and `.view.mjs` if new user-visible states were added) so every action still matches one indivisible Swift step.
3. Keep each model's TLC state count `<= 500` so `/statechart` continues to draw the full Mermaid graph.
4. Run `/statechart` on the updated spec and verify the expected properties pass (and any remaining failures are documented findings).
5. Prove the updated guard is **able to fail** on a scratch mutation (temporarily break the guard in a `/tmp` copy, confirm TLC catches it, then discard the scratch copy).
6. Only after steps 1–5 succeed, update the **Sync commit** SHA in this file to the new commit.

## Scope, Bounds, and Exclusions

- **`DictationSession` bounds**: 1 recording/job attempt (`sessionUsed`) interleaved with at most 1 Settings level-meter attempt (`meterUsed`). **Not covered**: multi-job FIFO queueing of 2+ simultaneous jobs (`SessionMachine.jobs.count >= 2`), `HistoryStore.reopen` / Retry racing with `HistoryStore.close` (note: an additional unmodeled actor-reentrancy risk exists in `HistoryStore.swift:74-76,91-94` where `close` pops `pendingAudioSaves[id]` before `await pending.task.value`), `CorrectionWatcher`, and `MuteToken` timing.
- **`ClipboardPaste` bounds**: At most 2 `paste` calls (rapid burst), 1 external user `⌘C` copy, and 1 Ask-mode `selectedText()` fallback `⌘C`; initial clipboard holds a concealed item (`ConcealedType = TRUE`). Uses exact bisimilar booleans (`ccMatchesPaste`, `ccMatchesAsk`) for strictly monotonic `NSPasteboard.changeCount`. **Not covered**: `Inserter.copy(_:)` non-editable fallback path, multi-item pasteboards where item 0 is non-concealed and item 1 is concealed, or `PasteboardSnapshot` byte-limit truncation (`maxTypeBytes` / `maxTotalBytes`).
