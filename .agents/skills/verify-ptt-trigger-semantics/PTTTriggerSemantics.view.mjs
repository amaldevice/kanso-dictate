export const title = "Push-To-Talk Trigger Semantics";

export const colors = {
  idle: "blue",
  recording: "teal",
  stale: "orange",
};

export const state = (v) => {
  if (v.badDoubleStart || v.badStopWhileIdle || v.badToggleBounce ||
      v.badHoldReleaseIgnored || v.badToggleKeyUpStop) {
    return "Invariant broken";
  }
  if (!v.recording) return `${v.mode} · idle`;
  return v.mode === "hold"
    ? "hold · recording (key held)"
    : "toggle · recording";
};

export const group = (v) => {
  if (v.badDoubleStart || v.badStopWhileIdle || v.badToggleBounce ||
      v.badHoldReleaseIgnored || v.badToggleKeyUpStop) {
    return "stale";
  }
  return v.recording ? "recording" : "idle";
};

export const step = (action, from, to) => {
  switch (action) {
    case "DecideDown":
      return "key down → resolve";
    case "ApplyDown":
      return "apply down action";
    case "DecideUp":
      return "key up → resolve";
    case "ApplyUp":
      return "apply up action";
    case "ExternalStop":
      return "duration cap / menu stop";
    case "Tick":
      return null;
    case "SetModeHold":
      return "trigger mode → hold";
    case "SetModeToggle":
      return "trigger mode → toggle";
    case "Done":
      return null;
    default:
      return action;
  }
};
