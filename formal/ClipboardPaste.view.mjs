export const title = "SaidDone Clipboard Paste and Restore Window";

export const state = (v) => {
  // Distinct bug states (never merge states that break different rules)
  if (v.pbContent === "orig" && !v.pbConcealed) {
    return "Concealed marker stripped";
  }
  if (
    v.userCopied &&
    (v.pbContent === "orig" ||
      (v.restorePhase === "idle" && v.askPhase === "idle" && v.pbContent !== "user_new"))
  ) {
    return "User Cmd+C clobbered";
  }
  if (
    !v.userCopied &&
    v.pastesDone > 0 &&
    v.restorePhase === "idle" &&
    v.askPhase === "idle" &&
    v.pbContent !== "orig"
  ) {
    return "Original clipboard lost";
  }

  // Ask selection probe overlapping paste window
  if (v.askPhase === "aborted") {
    return v.userCopied ? "Ask probe aborted (user copied)" : "Ask probe aborted by paste";
  }
  if (v.askPhase === "polling" && !v.askSawChange) {
    return "Ask probe polling";
  }
  if (v.askPhase === "copied" || (v.askPhase === "polling" && v.askSawChange)) {
    return "Ask probe ready to restore";
  }

  // Active paste wait / 180ms grace window
  if (v.restorePhase !== "idle") {
    return v.userCopied ? "Paste window (user copied)" : "Paste window active";
  }

  // Settled states
  if (v.pastesDone === 0) return "Idle (concealed original)";
  if (v.userCopied) return "Settled (user copy kept)";
  return "Settled (concealed original restored)";
};

export const group = (v) => {
  if (
    (v.pbContent === "orig" && !v.pbConcealed) ||
    (v.userCopied &&
      (v.pbContent === "orig" ||
        (v.restorePhase === "idle" && v.askPhase === "idle" && v.pbContent !== "user_new"))) ||
    (!v.userCopied &&
      v.pastesDone > 0 &&
      v.restorePhase === "idle" &&
      v.askPhase === "idle" &&
      v.pbContent !== "orig")
  ) {
    return "bug";
  }
  if (v.askPhase !== "idle") return "ask";
  if (v.restorePhase !== "idle") return "pasting";
  return "idle";
};

export const colors = {
  idle: "tan",
  pasting: "blue",
  ask: "purple",
  bug: "pink",
};

export const step = (action, from, to) => {
  if (action === "Settled") return null;

  switch (action) {
    case "PasteNext":
      return from.restorePhase !== "idle" ? "back-to-back paste" : "paste dictation";
    case "TargetReadsPaste":
      return "target app reads paste";
    case "RestoreWindowFinishes":
      return "restore window ends";
    case "UserMidGraceCopy":
      return "user presses Cmd+C";
    case "AskSelectedTextStart":
      return "Ask probe flushes paste & polls";
    case "AskTargetWritesSelection":
      return "target writes selection";
    case "AskSelectedTextRestore":
      return "Ask probe restores snapshot";
    case "AskSelectedTextTimeout":
      return "Ask probe times out";
    case "AskSelectedTextAbort":
      return "aborted Ask probe exits cleanly";
    default:
      return action;
  }
};
