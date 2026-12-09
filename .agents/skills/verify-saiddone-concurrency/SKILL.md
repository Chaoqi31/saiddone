---
name: verify-saiddone-concurrency
description: "Formally model-check SaidDone's two highest-risk concurrent state machines — DictationSession (SessionMachine + Dictation + Recorder + HistoryStore) and ClipboardPaste (Inserter 600ms restore window, rapid bursts, user Cmd+C, ConcealedType, Ask selectedText) — using TLA+/TLC and /statechart. Use whenever editing SessionMachine.swift, Dictation.swift, Recorder.swift, HistoryStore.swift, or Inserter.swift."
---

# Verify SaidDone Concurrency

Model-check SaidDone's concurrent dictation lifecycle and clipboard paste/restore window across all actor/MainActor interleavings with TLA+ and TLC, and read every result with `/statechart`.

**Why TLA+/TLC**: Both targets fail on specific async interleavings across `@MainActor`, `HistoryStore` actor, `AudioEngineController`'s audio queue, `NSPasteboardItemDataProvider`, and `Task.sleep` windows. Unit tests check only the schedules someone thought to write; TLC exhaustively explores every step order within small bounds (<= 500 states per model) in seconds.

## Sync Commit and Coverage Map

- **Sync commit**: `4df48c6` (`optimize/v2.1-hardening`)
- **Rule**: Move the sync commit forward **only** after confirming that `formal/DictationSession.tla` and `formal/ClipboardPaste.tla` faithfully match the Swift code at the new commit. If covered Swift files drifted without rechecking, run `/maintain-formal-verification-skill`.

Check whether your change touches verified code:

```sh
git diff --stat 4df48c6 -- \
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
| `Sources/SaidDoneApp/Dictation.swift` | `Dictation.raise(_:)`, `perform(_:)`, `begin(_:_:)`, `end(_:_:_:)`, `execute(_:)`, `startRecordingTask`, `cancelled`, `running` |
| `Sources/SaidDoneApp/Input/Recorder.swift` | `Recorder.start(_:)`, `stop()`, `discard()`, `startMeter(_:)`, `runMeter(_:)`, `stopMeter()`, `beginTransition(for:)`, `listen(_:keep:generation:)`, `handleCaptureLost(for:)`, `stopEngine(clearCapture:)`, `AudioEngineController.start(...)`, `stop(generation:)`, `attemptRouteRecoveryLocked(...)` |
| `Sources/SaidDoneApp/Stores/HistoryStore.swift` | `HistoryStore.openPendingWithAudio(_:audio:)`, `enqueueAudio(_:for:)`, `finishAudioSave(_:token:saved:)`, `awaitPendingAudioSave(for:)`, `close(_:transcript:outcome:retention:now:)`, `reopen(_:)`, `pendingAudioSaves` |

### Model 2 — `formal/ClipboardPaste.tla` (`formal/ClipboardPaste.cfg`, `formal/ClipboardPaste.view.mjs`)

| Swift file | Covered functions / state |
| --- | --- |
| `Sources/SaidDoneApp/Output/Inserter.swift` | `Inserter.paste(_:)`, `Inserter.copy(_:)`, `Inserter.flushPendingRestore()`, `Inserter.selectedText()`, `Inserter.containsProtectedMarker(_:)`, `pendingOriginalSnapshot`, `lastPasteChangeCount`, `restoreGeneration`, `internalWriteGeneration`, `selectionProbeGeneration`, `activeSelectionRestore`, `restoreTask`, `PasteboardSnapshot.init(_:maxTypeBytes:maxTotalBytes:)`, `PasteboardSnapshot.restore(to:ifChangeCountEquals:)`, `PromisedPasteText.pasteboard(_:item:provideDataForType:)`, `ReadReceipt.markDelivered()`, `ReadReceipt.wait(timeout:)` |

## Properties Checked (Plain English)

### `DictationSession` (116 states at `4df48c6`, 0 broken invariants)

- **`NoLostFinishedSpeech`**: Finished non-silent speech that the user did not cancel is never dropped without a durable History entry and saved audio. *Harm if broken*: the user speaks a full dictation and loses every word with a spurious "nothing heard" notice.
- **`SingleActiveRecorderMode`**: `Recorder` and `AudioEngineController` stay in one mode coherent with `SessionMachine` — never live-recording without an active session, never preempted by the Settings level meter once recording owns the mic, and never mismatched between `Recorder.state` and audio backend mode. *Harm if broken*: zombie open microphone after cancel/end (orange mic indicator stuck on, Bluetooth HFP stuck, meter blocked) or Settings meter killing an active recording.
- **`CloseWaitsForAudioOrCancelled`**: A closed `HistoryStore` row either waited for its async audio encode (`pendingAudioSaves`) to persist `hasAudio = true`, or was cancelled before `enqueueAudio` ran. *Harm if broken*: failed jobs close with `hasAudio = false` and cannot be retried.
- **`CancelledJobNeverStarts`**: A job cancelled by the user while saving must not subsequently enter `Dictation.execute(_:)`. *Harm if broken*: a cancelled dictation still transcribes, calls the LLM, and pastes text into the user's app.
- **`NoDeadlock`**: Every reachable active state can progress cleanly to a settled idle state. *Harm if broken*: stuck spinner or permanently blocked recording/processing queue.

### `ClipboardPaste` (41 states at `4df48c6`, 0 broken invariants)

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

## Verification Status at Sync Commit `4df48c6`

All 6 concurrency bugs discovered at `8101046` have been fixed in `4df48c6` with behavior replay tests in `Tests/SaidDoneAppTests/ConcurrencyRegressionTests.swift`, and **both models pass TLC with exit 0 and 0 broken invariants** (without weakening any invariant):

1. **Fixed (`DictationSession` — `SingleActiveRecorderMode`)**: `Dictation.begin` now tracks `startRecordingTask` (cancelled on discard/end), guards `!Task.isCancelled && machine.recording?.id == id` **before** calling `recorder.start(choice)`, and discards any stale recording state if `machine.recording == nil` after `await recorder.start(choice)` returns.
2. **Fixed (`DictationSession` — `NoLostFinishedSpeech`)**: `Recorder.handleCaptureLost(for:)` now calls `stopEngine(clearCapture: false)` so `capture` stays intact until `Dictation.end()` calls `recorder.stop()` and harvests every recorded sample (still cleared on `stop()`, `discard()`, or next `start()`).
3. **Fixed (`DictationSession` — `CancelledJobNeverStarts`)**: `Dictation.end`, `perform(.runJob)`, and `execute` re-check `cancelled.remove(job) != nil` (and `Task.isCancelled`) before `raise(.jobReady(job))`, before starting `execute`, after `vault.loaded()`, and before `deliver(...)`, preventing cancelled jobs from executing or leaking in `cancelled`.
4. **Fixed (`ClipboardPaste` — `BackToBackRestoresPreBurstOriginal`)**: `Inserter.selectedText()` now calls `flushPendingRestore()` before snapshotting the pasteboard (restoring `pendingOriginalSnapshot` immediately if unchanged and cancelling `restoreTask`), and `Inserter.paste(_:)` inherits `activeSelectionRestore.snapshot` while bumping `internalWriteGeneration` to abort any overlapping `selectedText()` poll.
5. **Fixed (`ClipboardPaste` — `NeverClobberUserMidGraceCopy`)**: Flushing pending paste restores before Ask polling, aborting `selectedText()` on `internalWriteGeneration` changes, and skipping `ConcealedType` / `TransientType` / `AutoGeneratedType` items in `selectedText()` prevent stale snapshots from overwriting a user's `⌘C` or leaking password-manager entries.
6. **Fixed (`HistoryStore` — `close` / `reopen` race)**: `HistoryStore.awaitPendingAudioSave(for:)` keeps `pendingAudioSaves[id]` in the map throughout `await pending.task.value` so concurrent `close` and `reopen` callers await the same in-flight audio save rather than failing with `.retryUnavailable`, and `Dictation.execute` surfaces `.failed` Retry notices only after `history.close` completes.

**Passing rules at `4df48c6` (verified via `/statechart` + mutation-catch proofs)**:
- `DictationSession` (116 states, 279 steps): `TypeOK`, `NoLostFinishedSpeech`, `SingleActiveRecorderMode`, `CloseWaitsForAudioOrCancelled`, `CancelledJobNeverStarts`, `NoDeadlock` — **0 broken invariants**.
- `ClipboardPaste` (41 states, 88 steps): `TypeOK`, `NeverClobberUserMidGraceCopy`, `BackToBackRestoresPreBurstOriginal`, `ConcealedItemStaysConcealed`, `NoDeadlock` — **0 broken invariants**.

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

- **`DictationSession` bounds**: 1 recording/job attempt (`sessionUsed`) interleaved with at most 1 Settings level-meter attempt (`meterUsed`). **Not covered**: multi-job FIFO queueing of 2+ simultaneous jobs (`SessionMachine.jobs.count >= 2`), `HistoryStore.reopen` / Retry racing with `HistoryStore.close` (covered by `ConcurrencyRegressionTests.concurrentCloseAndReopenWaitForSameInFlightAudioSave`), `CorrectionWatcher`, and `MuteToken` timing.
- **`ClipboardPaste` bounds**: At most 2 `paste` calls (rapid burst), 1 external user `⌘C` copy, and 1 Ask-mode `selectedText()` fallback `⌘C`; initial clipboard holds a concealed item (`ConcealedType = TRUE`). Uses exact bisimilar booleans (`ccMatchesPaste`, `ccMatchesAsk`) for strictly monotonic `NSPasteboard.changeCount`. **Not covered**: `Inserter.copy(_:)` non-editable fallback path, multi-item pasteboards where item 0 is non-concealed and item 1 is concealed, or `PasteboardSnapshot` byte-limit truncation (`maxTypeBytes` / `maxTotalBytes`).
