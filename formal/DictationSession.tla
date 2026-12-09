-------------------------- MODULE DictationSession --------------------------
(*
 * Faithful TLA+ model of SaidDone's concurrent dictation lifecycle at commit 4df48c6.
 *
 * Covered Swift files & functions:
 * - Sources/SaidDoneCore/SessionMachine.swift:
 *     SessionMachine.handle(_:), begin(_:by:style:), finish(_:as:), cancel()
 * - Sources/SaidDoneApp/Dictation.swift:
 *     Dictation.raise(_:), perform(_:), begin(_:_:), end(_:_:_:), execute(_:)
 * - Sources/SaidDoneApp/Input/Recorder.swift:
 *     Recorder.start(_:), stop(), discard(), startMeter(_:), runMeter(_:),
 *     stopMeter(), beginTransition(for:), listen(_:keep:generation:),
 *     handleCaptureLost(for:), stopEngine(clearCapture:)
 *     AudioEngineController.start(...), stop(generation:), attemptRouteRecoveryLocked(...)
 * - Sources/SaidDoneApp/Stores/HistoryStore.swift:
 *     HistoryStore.openPendingWithAudio(_:audio:), enqueueAudio(_:for:),
 *     finishAudioSave(_:token:saved:), awaitPendingAudioSave(for:),
 *     close(_:transcript:outcome:retention:now:)
 *
 * Scope & bounds:
 * - Models one dictation recording/job attempt (sessionUsed) interleaved with at most
 *   one Settings level-meter attempt (meterUsed), matching the real actor/MainActor
 *   suspension boundaries in Swift.
 * - Covers both direct finish (`dictation`/`translation`) and pre-submit suspension
 *   (`ask` awaiting `pendingSelection`) plus detached `openPendingWithAudio` running
 *   concurrently with `Dictation.execute` and awaited before `HistoryStore.close`.
 * - Excludes multi-job FIFO queueing (2+ jobs) and `HistoryStore.reopen`/retry.
 *)

EXTENDS TLC

VARIABLES
    \* SessionMachine.swift
    machineRec,         \* "none" | "active"   (SessionMachine.recording != nil)
    jobQueue,           \* "empty" | "saving" | "running" | "dropped" | "ended"
    sessionUsed,        \* BOOLEAN: bounds model to 1 dictation attempt

    \* Dictation.swift
    startTask,          \* "none" | "queued" | "awaiting" | "done"  (Dictation.begin Task)
    startSuperseded,    \* BOOLEAN: generation superseded while awaiting backend.start
    endPhase,           \* "none" | "opening" | "enqueuing" | "done" (Dictation.end Task)
    cancelledSet,       \* BOOLEAN: job \in Dictation.cancelled
    execPhase,          \* "none" | "running" | "closing" | "done"  (Dictation.execute Task)

    \* Recorder.swift & AudioEngineController
    recState,           \* "idle" | "starting_rec" | "recording" | "starting_meter" | "metering"
    backendMode,        \* "off" | "recording" | "metering"
    meterTask,          \* "none" | "awaiting" | "done"
    meterUsed,          \* BOOLEAN: bounds model to 1 Settings meter attempt
    captureHasSpeech,   \* BOOLEAN: Recorder.capture holds non-silent speech samples
    captureLostPending, \* BOOLEAN: AudioEngineController queued handleCaptureLost on MainActor

    \* HistoryStore.swift
    histRow,            \* "none" | "open" | "closed"
    histHasAudio,       \* BOOLEAN: HistoryEntry.hasAudio in SQLite
    audioSave,          \* "none" | "saving" | "done"  (HistoryStore.pendingAudioSaves[job])

    \* Spec-level observation variables (for invariants; never read by guards)
    speechFinished,     \* BOOLEAN: a recording with captured speech finished (not user-discarded)
    jobCancelled        \* BOOLEAN: user invoked cancel() after recording ended

vars == <<
    machineRec, jobQueue, sessionUsed,
    startTask, startSuperseded, endPhase, cancelledSet, execPhase,
    recState, backendMode, meterTask, meterUsed, captureHasSpeech, captureLostPending,
    histRow, histHasAudio, audioSave,
    speechFinished, jobCancelled
>>

TypeOK ==
    /\ machineRec \in {"none", "active"}
    /\ jobQueue \in {"empty", "saving", "running", "dropped", "ended"}
    /\ sessionUsed \in BOOLEAN
    /\ startTask \in {"none", "queued", "awaiting", "done"}
    /\ startSuperseded \in BOOLEAN
    /\ endPhase \in {"none", "opening", "enqueuing", "done"}
    /\ cancelledSet \in BOOLEAN
    /\ execPhase \in {"none", "running", "closing", "done"}
    /\ recState \in {"idle", "starting_rec", "recording", "starting_meter", "metering"}
    /\ backendMode \in {"off", "recording", "metering"}
    /\ meterTask \in {"none", "awaiting", "done"}
    /\ meterUsed \in BOOLEAN
    /\ captureHasSpeech \in BOOLEAN
    /\ captureLostPending \in BOOLEAN
    /\ histRow \in {"none", "open", "closed"}
    /\ histHasAudio \in BOOLEAN
    /\ audioSave \in {"none", "saving", "done"}
    /\ speechFinished \in BOOLEAN
    /\ jobCancelled \in BOOLEAN

Init ==
    /\ machineRec = "none"
    /\ jobQueue = "empty"
    /\ sessionUsed = FALSE
    /\ startTask = "none"
    /\ startSuperseded = FALSE
    /\ endPhase = "none"
    /\ cancelledSet = FALSE
    /\ execPhase = "none"
    /\ recState = "idle"
    /\ backendMode = "off"
    /\ meterTask = "none"
    /\ meterUsed = FALSE
    /\ captureHasSpeech = FALSE
    /\ captureLostPending = FALSE
    /\ histRow = "none"
    /\ histHasAudio = FALSE
    /\ audioSave = "none"
    /\ speechFinished = FALSE
    /\ jobCancelled = FALSE

\* Helper: Recorder.ownsRecording (Recorder.swift:87-89)
OwnsRecording == recState \in {"starting_rec", "recording"}

\* ---------------------------------------------------------------------------
\* Settings level meter (Recorder.swift:113-140)
\* ---------------------------------------------------------------------------

\* SettingsPanes.onAppear -> Recorder.startMeter -> runMeter enters beginTransition(.metering)
StartMeter ==
    /\ ~meterUsed
    /\ ~OwnsRecording
    /\ meterTask = "none"
    /\ recState = "idle"
    /\ meterUsed' = TRUE
    /\ meterTask' = "awaiting"
    /\ recState' = "starting_meter"
    /\ UNCHANGED <<machineRec, jobQueue, sessionUsed, startTask, startSuperseded,
                   endPhase, cancelledSet, execPhase, backendMode, captureHasSpeech,
                   captureLostPending, histRow, histHasAudio, audioSave,
                   speechFinished, jobCancelled>>

\* AudioEngineController.start finishes for metering; Recorder.runMeter sets state = .metering
MeterBackendStarts ==
    /\ meterTask = "awaiting"
    /\ recState = "starting_meter"
    /\ meterTask' = "done"
    /\ recState' = "metering"
    /\ backendMode' = "metering"
    /\ UNCHANGED <<machineRec, jobQueue, sessionUsed, startTask, startSuperseded,
                   endPhase, cancelledSet, execPhase, meterUsed, captureHasSpeech,
                   captureLostPending, histRow, histHasAudio, audioSave,
                   speechFinished, jobCancelled>>

\* SettingsPanes.onDisappear -> Recorder.stopMeter (Recorder.swift:135-140)
StopMeter ==
    /\ recState \in {"starting_meter", "metering"}
    /\ meterTask' = "done"
    /\ recState' = "idle"
    /\ backendMode' = IF backendMode = "metering" THEN "off" ELSE backendMode
    /\ UNCHANGED <<machineRec, jobQueue, sessionUsed, startTask, startSuperseded,
                   endPhase, cancelledSet, execPhase, meterUsed, captureHasSpeech,
                   captureLostPending, histRow, histHasAudio, audioSave,
                   speechFinished, jobCancelled>>

\* ---------------------------------------------------------------------------
\* Dictation start & Recorder startup (SessionMachine.swift + Dictation.swift:181-238)
\* ---------------------------------------------------------------------------

\* Shortcut press -> SessionMachine.begin -> Dictation.begin spawns async Task { recorder.start }
\* Note: Dictation.begin returns synchronously BEFORE the Task enters recorder.start(choice).
BeginRecording ==
    /\ ~sessionUsed
    /\ machineRec = "none"
    /\ sessionUsed' = TRUE
    /\ machineRec' = "active"
    /\ startTask' = "queued"
    /\ UNCHANGED <<jobQueue, startSuperseded, endPhase, cancelledSet, execPhase,
                   recState, backendMode, meterTask, meterUsed, captureHasSpeech,
                   captureLostPending, histRow, histHasAudio, audioSave,
                   speechFinished, jobCancelled>>

\* Queued Task from Dictation.begin (Dictation.swift:235-237) checks
\* `guard !Task.isCancelled, machine.recording?.id == id else { return }` BEFORE
\* calling recorder.start(choice). Recorder.start cancels meterTask and calls
\* beginTransition(for: .recording).
StartTaskCallsRecorderStart ==
    /\ startTask = "queued"
    /\ IF machineRec = "active" THEN
           /\ startTask' = "awaiting"
           /\ startSuperseded' = FALSE
           /\ meterTask' = IF meterTask = "awaiting" THEN "done" ELSE meterTask
           /\ recState' = "starting_rec"
           /\ captureHasSpeech' = FALSE
       ELSE
           /\ startTask' = "done"
           /\ UNCHANGED <<startSuperseded, meterTask, recState, captureHasSpeech>>
    /\ UNCHANGED <<machineRec, jobQueue, sessionUsed, endPhase, cancelledSet, execPhase,
                   backendMode, meterUsed, captureLostPending, histRow, histHasAudio,
                   audioSave, speechFinished, jobCancelled>>

\* AudioEngineController.start returns .started -> Recorder.start sets state = .recording
\* (Recorder.swift:100-102), then Dictation.swift:239-245 checks
\* `guard !Task.isCancelled, machine.recording?.id == id` and calls recorder.discard()
\* if machine.recording == nil while recorder still holds a recording state.
RecorderStartSucceeds ==
    /\ startTask = "awaiting"
    /\ startTask' = "done"
    /\ IF ~startSuperseded /\ recState = "starting_rec" THEN
           IF machineRec = "active" THEN
               /\ recState' = "recording"
               /\ backendMode' = "recording"
           ELSE
               /\ recState' = "idle"
               /\ backendMode' = "off"
       ELSE
           /\ UNCHANGED <<recState, backendMode>>
    /\ UNCHANGED <<machineRec, jobQueue, sessionUsed, startSuperseded,
                   endPhase, cancelledSet, execPhase, meterTask, meterUsed,
                   captureHasSpeech, captureLostPending, histRow, histHasAudio,
                   audioSave, speechFinished, jobCancelled>>

\* AudioEngineController.start returns .failed -> Recorder resets state = .idle & throws;
\* Dictation.swift:211-220 checks `guard machine.recording?.id == id` and raises .captureFailed.
RecorderStartFails ==
    /\ startTask = "awaiting"
    /\ ~startSuperseded
    /\ recState = "starting_rec"
    /\ startTask' = "done"
    /\ recState' = "idle"
    /\ backendMode' = IF backendMode = "recording" THEN "off" ELSE backendMode
    /\ machineRec' = "none"
    /\ UNCHANGED <<jobQueue, sessionUsed, startSuperseded, endPhase, cancelledSet,
                   execPhase, meterTask, meterUsed, captureHasSpeech,
                   captureLostPending, histRow, histHasAudio, audioSave,
                   speechFinished, jobCancelled>>

\* ---------------------------------------------------------------------------
\* Speaking, discarding, route loss, and finishing (Recorder.swift + Dictation.swift)
\* ---------------------------------------------------------------------------

\* Audio tap accumulates non-silent speech samples into Recorder.capture (Capture.append).
UserSpeaks ==
    /\ machineRec = "active"
    /\ recState = "recording"
    /\ backendMode = "recording"
    /\ ~captureHasSpeech
    /\ captureHasSpeech' = TRUE
    /\ UNCHANGED <<machineRec, jobQueue, sessionUsed, startTask, startSuperseded,
                   endPhase, cancelledSet, execPhase, recState, backendMode,
                   meterTask, meterUsed, captureLostPending, histRow, histHasAudio,
                   audioSave, speechFinished, jobCancelled>>

\* Esc while recording -> SessionMachine.cancel -> perform(.discardRecording) -> recorder.discard()
\* (SessionMachine.swift:160-163, Dictation.swift:168-173, Recorder.swift:111, 203-210)
DiscardRecording ==
    /\ machineRec = "active"
    /\ machineRec' = "none"
    /\ recState' = "idle"
    /\ backendMode' = "off"
    /\ captureHasSpeech' = FALSE
    /\ captureLostPending' = FALSE
    /\ startSuperseded' = IF startTask = "awaiting" THEN TRUE ELSE startSuperseded
    /\ meterTask' = IF meterTask = "awaiting" THEN "done" ELSE meterTask
    /\ UNCHANGED <<jobQueue, sessionUsed, startTask, endPhase, cancelledSet, execPhase,
                   meterUsed, histRow, histHasAudio, audioSave,
                   speechFinished, jobCancelled>>

\* Microphone vanishes mid-recording -> AudioEngineController.attemptRouteRecoveryLocked
\* exhausts retries, calls teardownLocked(), and dispatches handleCaptureLost to MainActor
\* (Recorder.swift:436-444).
BackendCaptureLost ==
    /\ recState = "recording"
    /\ backendMode = "recording"
    /\ ~captureLostPending
    /\ backendMode' = "off"
    /\ captureLostPending' = TRUE
    /\ UNCHANGED <<machineRec, jobQueue, sessionUsed, startTask, startSuperseded,
                   endPhase, cancelledSet, execPhase, recState, meterTask, meterUsed,
                   captureHasSpeech, histRow, histHasAudio, audioSave,
                   speechFinished, jobCancelled>>

\* Recorder.handleCaptureLost(for:) runs on MainActor (Recorder.swift:198-204):
\* Calls stopEngine(clearCapture: false) BEFORE onCaptureLost?() so `capture` stays
\* intact until Dictation.end calls recorder.stop(), harvesting every recorded sample.
RecorderHandleCaptureLost ==
    /\ captureLostPending
    /\ recState = "recording"
    /\ captureLostPending' = FALSE
    /\ recState' = "idle"
    /\ backendMode' = "off"
    /\ captureHasSpeech' = FALSE
    /\ IF machineRec = "active" THEN
           /\ machineRec' = "none"
           /\ IF captureHasSpeech THEN
                  /\ speechFinished' = TRUE
                  /\ jobQueue' = "saving"
                  /\ endPhase' = "opening"
              ELSE
                  /\ speechFinished' = speechFinished
                  /\ jobQueue' = "dropped"
                  /\ endPhase' = "done"
       ELSE
           /\ UNCHANGED <<machineRec, jobQueue, endPhase, speechFinished>>
    /\ UNCHANGED <<sessionUsed, startTask, startSuperseded, cancelledSet,
                   execPhase, meterTask, meterUsed, histRow, histHasAudio,
                   audioSave, jobCancelled>>

\* User finishes recording (release hold / tap / ✓) -> SessionMachine.finish -> Dictation.end
\* (SessionMachine.swift:149-157, Dictation.swift:240-252, Recorder.swift:105-109).
UserFinishRecording ==
    /\ machineRec = "active"
    /\ machineRec' = "none"
    /\ recState' = "idle"
    /\ backendMode' = "off"
    /\ captureHasSpeech' = FALSE
    /\ captureLostPending' = FALSE
    /\ startSuperseded' = IF startTask = "awaiting" THEN TRUE ELSE startSuperseded
    /\ meterTask' = IF meterTask = "awaiting" THEN "done" ELSE meterTask
    /\ IF captureHasSpeech THEN
           /\ speechFinished' = TRUE
           /\ jobQueue' = "saving"
           /\ endPhase' = "opening"
       ELSE
           \* audio.isEffectivelySilent -> raise(.jobDropped(job)), show(.nothingHeard)
           /\ speechFinished' = speechFinished
           /\ jobQueue' = "dropped"
           /\ endPhase' = "done"
    /\ UNCHANGED <<sessionUsed, startTask, cancelledSet, execPhase, meterUsed,
                   histRow, histHasAudio, audioSave, jobCancelled>>

\* ---------------------------------------------------------------------------
\* Dictation.end async save & HistoryStore (Dictation.swift:254-270, HistoryStore.swift:35-85)
\* ---------------------------------------------------------------------------

\* Dictation.end pre-submit suspension (Ask `await pendingSelection.value`) and
\* `submit` cancel check (Dictation.swift:294-334):
\* Checks `cancelled.remove(job) != nil` BEFORE opening history or raising `.jobReady(job)`.
EndOpenPendingAndCheckCancel ==
    /\ endPhase = "opening"
    /\ IF cancelledSet THEN
           \* Cancelled before submit: drop job without opening history or starting execution.
           /\ cancelledSet' = FALSE
           /\ jobQueue' = "dropped"
           /\ endPhase' = "done"
           /\ UNCHANGED histRow
       ELSE
           \* Not cancelled: proceed to submit / openPendingWithAudio.
           /\ histRow' = "open"
           /\ cancelledSet' = FALSE
           /\ jobQueue' = jobQueue
           /\ endPhase' = "enqueuing"
    /\ UNCHANGED <<machineRec, sessionUsed, startTask, startSuperseded, execPhase,
                   recState, backendMode, meterTask, meterUsed, captureHasSpeech,
                   captureLostPending, histHasAudio, audioSave,
                   speechFinished, jobCancelled>>

\* Dictation.end `submit` + `perform(.runJob)` (Dictation.swift:187-201, 294-309):
\* Re-checks `cancelled.remove(job) != nil` after any suspension and before starting
\* `execute(job)`, so a cancelled job NEVER enters execution or leaks in `cancelled`.
EndEnqueueAudioAndReady ==
    /\ endPhase = "enqueuing"
    /\ IF cancelledSet THEN
           /\ cancelledSet' = FALSE
           /\ histRow' = "closed"
           /\ jobQueue' = "dropped"
           /\ endPhase' = "done"
           /\ UNCHANGED <<audioSave, execPhase>>
       ELSE
           /\ audioSave' = "saving"
           /\ endPhase' = "done"
           /\ jobQueue' = "running"
           /\ execPhase' = "running"
           /\ UNCHANGED <<cancelledSet, histRow>>
    /\ UNCHANGED <<machineRec, sessionUsed, startTask, startSuperseded,
                   recState, backendMode, meterTask, meterUsed, captureHasSpeech,
                   captureLostPending, histHasAudio,
                   speechFinished, jobCancelled>>

\* Esc / ✕ after recording ended -> SessionMachine.cancel emits .cancelJob(head)
\* (SessionMachine.swift:165-166, Dictation.swift:176-177).
CancelQueuedOrRunningJob ==
    /\ machineRec = "none"
    /\ jobQueue \in {"saving", "running"}
    /\ ~jobCancelled
    /\ jobCancelled' = TRUE
    /\ IF jobQueue = "saving" THEN
           \* running?.id != id -> cancelled.insert(id)
           cancelledSet' = TRUE
       ELSE
           \* running?.id == id -> running?.task.cancel()
           cancelledSet' = cancelledSet
    /\ UNCHANGED <<machineRec, jobQueue, sessionUsed, startTask, startSuperseded,
                   endPhase, execPhase, recState, backendMode, meterTask, meterUsed,
                   captureHasSpeech, captureLostPending, histRow, histHasAudio,
                   audioSave, speechFinished>>

\* Detached Task in HistoryStore.enqueueAudio finishes encoding and runs
\* HistoryStore.finishAudioSave(_:token:saved: true) (HistoryStore.swift:44-70).
HistoryFinishAudioSave ==
    /\ audioSave = "saving"
    /\ audioSave' = "done"
    /\ histHasAudio' = IF histRow = "open" THEN TRUE ELSE histHasAudio
    /\ UNCHANGED <<machineRec, jobQueue, sessionUsed, startTask, startSuperseded,
                   endPhase, cancelledSet, execPhase, recState, backendMode,
                   meterTask, meterUsed, captureHasSpeech, captureLostPending,
                   histRow, speechFinished, jobCancelled>>

\* Dictation.execute finishes pipeline (delivered, failed, or cancelled) and enters
\* `await history.close(id, ...)` (Dictation.swift:314).
ExecuteEnterClose ==
    /\ execPhase = "running"
    /\ execPhase' = "closing"
    /\ UNCHANGED <<machineRec, jobQueue, sessionUsed, startTask, startSuperseded,
                   endPhase, cancelledSet, recState, backendMode, meterTask, meterUsed,
                   captureHasSpeech, captureLostPending, histRow, histHasAudio,
                   audioSave, speechFinished, jobCancelled>>

\* HistoryStore.close(_:transcript:outcome:retention:now:) (HistoryStore.swift:73-85):
\* Awaits `pendingAudioSaves[id].task.value` (guard `audioSave /= "saving"`), then saves
\* final outcome; Dictation.execute's defer runs `raise(.jobEnded(id))`.
HistoryCloseAndEndJob ==
    /\ execPhase = "closing"
    /\ audioSave /= "saving"
    /\ histRow' = IF histRow = "open" THEN "closed" ELSE histRow
    /\ execPhase' = "done"
    /\ jobQueue' = "ended"
    /\ UNCHANGED <<machineRec, sessionUsed, startTask, startSuperseded, endPhase,
                   cancelledSet, recState, backendMode, meterTask, meterUsed,
                   captureHasSpeech, captureLostPending, histHasAudio, audioSave,
                   speechFinished, jobCancelled>>

\* Valid terminal / idle self-loop so TLC checks NoDeadlock strictly on active states.
Settled ==
    /\ sessionUsed
    /\ machineRec = "none"
    /\ startTask \in {"none", "done"}
    /\ meterTask \in {"none", "done"}
    /\ endPhase \in {"none", "done"}
    /\ execPhase \in {"none", "done"}
    /\ audioSave \in {"none", "done"}
    /\ ~captureLostPending
    /\ UNCHANGED vars

Next ==
    \/ StartMeter
    \/ MeterBackendStarts
    \/ StopMeter
    \/ BeginRecording
    \/ StartTaskCallsRecorderStart
    \/ RecorderStartSucceeds
    \/ RecorderStartFails
    \/ UserSpeaks
    \/ DiscardRecording
    \/ BackendCaptureLost
    \/ RecorderHandleCaptureLost
    \/ UserFinishRecording
    \/ EndOpenPendingAndCheckCancel
    \/ EndEnqueueAudioAndReady
    \/ CancelQueuedOrRunningJob
    \/ HistoryFinishAudioSave
    \/ ExecuteEnterClose
    \/ HistoryCloseAndEndJob
    \/ Settled

Spec == Init /\ [][Next]_vars

\* ---------------------------------------------------------------------------
\* Invariants
\* ---------------------------------------------------------------------------

\* 1. Finished non-silent speech (not cancelled by the user) must never be dropped
\*    without a durable History entry.
NoLostFinishedSpeech ==
    (speechFinished /\ ~jobCancelled) =>
        (jobQueue /= "dropped" /\ (jobQueue = "ended" => (histRow = "closed" /\ histHasAudio)))

\* 2. Recorder & AudioEngineController must stay in a single valid mode coherent with
\*    SessionMachine: never live-recording without an active session, never preempted by
\*    the Settings meter once recorder.start has claimed the mic, and never mismatched
\*    between Recorder.state and backendMode.
SingleActiveRecorderMode ==
    /\ (recState \in {"starting_rec", "recording"} => machineRec = "active")
    /\ (machineRec = "active" /\ startTask \in {"awaiting", "done"} => recState \notin {"starting_meter", "metering"})
    /\ (recState = "recording" => backendMode /= "metering")
    /\ (recState = "metering" => backendMode /= "recording")

\* 3. A closed HistoryStore row must either have waited for its audio save to finish
\*    (hasAudio = TRUE) or have been cancelled by the user before enqueueAudio ran.
CloseWaitsForAudioOrCancelled ==
    histRow = "closed" => ((audioSave = "done" /\ histHasAudio) \/ (audioSave = "none" /\ jobCancelled))

\* 4. A job cancelled by the user while saving must not subsequently enter execution.
CancelledJobNeverStarts ==
    (jobQueue = "running" /\ execPhase /= "done") => ~cancelledSet

=============================================================================
