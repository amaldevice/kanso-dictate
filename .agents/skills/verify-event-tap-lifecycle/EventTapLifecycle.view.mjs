export const title = "EventTapManager Lifecycle & Observer Ordering";

export const colors = {
  stopped: "blue",
  active: "teal",
  stale: "orange",
};

export const state = (v) => {
  const anyPending = v.pendingStartObs || v.pendingRunObs || v.pendingStopObs;
  if (!anyPending && v.lastObserved !== v.lifecycle) {
    return `Observer stale (${v.lastObserved} != ${v.lifecycle})`;
  }
  if (v.lifecycle === "stopped") {
    return anyPending ? "Stopped (observer callbacks pending)" : "Stopped";
  }
  if (v.lifecycle === "starting") return "Starting";
  return v.keyState === "pressed" ? "Running (key pressed)" : "Running";
};

export const group = (v) => {
  const anyPending = v.pendingStartObs || v.pendingRunObs || v.pendingStopObs;
  if (!anyPending && v.lastObserved !== v.lifecycle) return "stale";
  if (v.lifecycle === "stopped") return "stopped";
  return "active";
};

export const step = (action, from, to) => {
  switch (action) {
    case "Start":
      return "start()";
    case "RunWorker":
      return "worker attaches tap";
    case "Stop":
      return "stop()";
    case "KeyDown":
      return "key down";
    case "KeyUp":
      return "key up";
    case "DeliverStartObs":
      return "observer(.starting) fires";
    case "DeliverRunObs":
      return "observer(.running) fires";
    case "DeliverStopObs":
      return "observer(.stopped) fires";
    case "Done":
      return null;
    default:
      return action;
  }
};
