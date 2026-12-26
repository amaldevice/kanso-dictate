export const title = "Live Insertion Clipboard Ownership (DictationCoordinator + LiveTextInjectorSession)";

export const colors = {
  idle: "blue",
  recording: "teal",
  restoring: "yellow",
  corrupted: "orange",
};

export const state = (v) => {
  const anyPending = v.pendingRestore[1] || v.pendingRestore[2] || v.oneShot === "pending";
  const snapBad =
    (v.sessState[1] !== "unused" && ["delta1", "delta2", "dictated"].includes(v.sessSnap[1])) ||
    (v.sessState[2] !== "unused" && ["delta1", "delta2", "dictated"].includes(v.sessSnap[2]));

  if (snapBad) {
    if (v.currentSess === 0 && !anyPending && !v.userCopied && v.pbContent !== "original") {
      return `Idle, clipboard corrupted (${v.pbContent})`;
    }
    return v.currentSess > 0
      ? "Session captured transient delta"
      : "Ended after capturing transient delta";
  }

  if (v.userCopied) {
    return v.currentSess > 0
      ? "User copied mid-session"
      : "Idle, user copy preserved";
  }

  if (v.currentSess === 0) {
    return anyPending
      ? "Idle, delayed restore pending"
      : "Idle, original clipboard";
  }

  const s = v.currentSess;
  const st = v.sessState[s];
  if (st === "paused") return "Session paused";
  if (v.sessStagedChange[s] !== -1) return "Session staged delta";
  return "Session active";
};

export const group = (v) => {
  const anyPending = v.pendingRestore[1] || v.pendingRestore[2] || v.oneShot === "pending";
  const snapBad =
    (v.sessState[1] !== "unused" && ["delta1", "delta2", "dictated"].includes(v.sessSnap[1])) ||
    (v.sessState[2] !== "unused" && ["delta1", "delta2", "dictated"].includes(v.sessSnap[2]));
  if (snapBad) return "corrupted";
  if (v.currentSess === 0 && !anyPending) return "idle";
  if (v.currentSess === 0 && anyPending) return "restoring";
  return "recording";
};

export const step = (action, from, to) => {
  switch (action) {
    case "StartSession":
      return "start dictation";
    case "AppendDelta":
      if (to.sessState[to.currentSess] === "paused") return "append refused";
      return "append delta";
    case "FinishSession":
      return "finish (schedule restore)";
    case "RunScheduledRestore":
      if (from.pbContent !== to.pbContent) return "restore writes snapshot";
      return "restore skipped";
    case "OneShotInject":
      return "one-shot paste";
    case "OneShotRestore":
      return from.pbContent !== to.pbContent ? "restore writes snapshot" : "restore skipped";
    case "UserCopies":
      return "user copies";
    case "SwitchApp":
      return null;
    case "Done":
      return null;
    default:
      return action;
  }
};
