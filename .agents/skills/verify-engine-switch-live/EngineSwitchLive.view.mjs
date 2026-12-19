export const title = "DictationCoordinator setEngine(_:) Mid-Live-Insertion";

export const colors = {
  idle: "blue",
  recording: "teal",
  switched: "yellow",
  duplicate: "orange",
};

export const state = (v) => {
  if (v.duplicatePaste) return "Done (full batch pasted over live text)";
  if (v.coordState === "idle") return "Idle";
  if (v.coordState === "done") return "Done (delivered once)";
  if (v.coordState === "transcribing") {
    return v.liveActive ? "Finishing live insertion" : "Batch transcribing full recording";
  }
  if (v.engineSwitched) {
    return v.alreadyInserted
      ? "Recording (engine switched, live text already pasted)"
      : "Recording (engine switched, nothing pasted)";
  }
  return v.alreadyInserted ? "Recording (live delta pasted)" : "Recording (live loop active)";
};

export const group = (v) => {
  if (v.duplicatePaste) return "duplicate";
  if (v.coordState === "idle" || v.coordState === "done") return "idle";
  if (v.engineSwitched) return "switched";
  return "recording";
};

export const step = (action, from, to) => {
  switch (action) {
    case "StartLiveRecording":
      return "start live dictation";
    case "LiveInsertsDelta":
      return "live loop pastes delta";
    case "SwitchEngineDifferent":
      return "setEngine(different provider)";
    case "StopDictation":
      return "stop dictation";
    case "FinishLive":
      return "finish live insertion";
    case "FinishBatchFullRecording":
      return "batch pastes full transcript";
    case "Done":
      return null;
    default:
      return action;
  }
};
