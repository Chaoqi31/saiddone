export const title = "SaidDone Dictation Session and Recorder Lifecycle";

export const state = (v) => {
  // Distinct bug states (never merge states that break different rules)
  if (v.speechFinished && !v.jobCancelled && v.jobQueue === "dropped") {
    return "Speech lost on mic disconnect";
  }
  if ((v.recState === "starting_rec" || v.recState === "recording") && v.machineRec === "none") {
    return "Zombie live mic";
  }
  if (v.jobQueue === "running" && v.cancelledSet) {
    return "Cancelled job running";
  }
  if (v.histRow === "closed" && !v.histHasAudio && !v.jobCancelled) {
    return "History closed without audio";
  }
  if (
    v.machineRec === "active" &&
    (v.recState === "starting_meter" || v.recState === "metering") &&
    v.startTask !== "queued"
  ) {
    return "Meter preempted active recording";
  }

  // Normal lifecycle states
  if (v.machineRec === "active") {
    if (v.captureLostPending) return "Mic lost mid-recording";
    if (v.recState === "recording") return "Recording";
    if (v.recState === "starting_rec") return "Starting mic";
    return "Session queued";
  }
  if (v.jobQueue === "saving") {
    return v.endPhase === "enqueuing" && v.cancelledSet
      ? "Cancel queued in enqueue"
      : "Saving to history";
  }
  if (v.jobQueue === "running") {
    return "Processing and closing";
  }
  if (v.jobQueue === "ended") {
    return "Completed";
  }
  if (v.recState === "starting_meter" || v.recState === "metering") {
    return "Settings meter";
  }
  return v.sessionUsed ? "Ended or discarded" : "Idle";
};

export const group = (v) => {
  if (
    (v.speechFinished && !v.jobCancelled && v.jobQueue === "dropped") ||
    ((v.recState === "starting_rec" || v.recState === "recording") && v.machineRec === "none") ||
    (v.jobQueue === "running" && v.cancelledSet) ||
    (v.histRow === "closed" && !v.histHasAudio && !v.jobCancelled)
  ) {
    return "bug";
  }
  if (v.machineRec === "active") return "recording";
  if (v.jobQueue === "saving" || v.jobQueue === "running") return "processing";
  if (v.recState === "starting_meter" || v.recState === "metering") return "metering";
  return "idle";
};

export const colors = {
  idle: "tan",
  metering: "purple",
  recording: "blue",
  processing: "teal",
  bug: "pink",
};

export const step = (action, from, to) => {
  if (action === "Settled") return null;

  switch (action) {
    case "StartMeter":
      return "open settings meter";
    case "MeterBackendStarts":
      return "meter ready";
    case "StopMeter":
      return "close settings meter";
    case "BeginRecording":
      return "press dictation shortcut";
    case "StartTaskCallsRecorderStart":
      return from.machineRec === "active" ? "start task opens mic" : "stale start task exits";
    case "RecorderStartSucceeds":
      return "mic starts";
    case "RecorderStartFails":
      return "mic fails to open";
    case "UserSpeaks":
      return "user speaks";
    case "DiscardRecording":
      return "press Esc to discard";
    case "BackendCaptureLost":
      return "mic disconnects";
    case "RecorderHandleCaptureLost":
      return from.captureHasSpeech ? "handle mic loss (preserves speech)" : "handle mic loss";
    case "UserFinishRecording":
      return from.captureHasSpeech ? "finish recording (with speech)" : "finish recording (silent)";
    case "EndOpenPendingAndCheckCancel":
      return from.cancelledSet ? "drop cancelled job" : "history row opened";
    case "EndEnqueueAudioAndReady":
      return from.cancelledSet ? "drop cancelled job before run" : "audio enqueued, job ready";
    case "CancelQueuedOrRunningJob":
      return "press Esc to cancel job";
    case "HistoryFinishAudioSave":
      return "audio file saved";
    case "ExecuteEnterClose":
      return "pipeline finishes";
    case "HistoryCloseAndEndJob":
      return "history closed";
    default:
      return action;
  }
};
