export const title = "EventTapManager Lifecycle & Observer Ordering";

export const colors = {
  stopped: "blue",
  active: "teal",
  stale: "orange",
};

export const state = (v) => {
  const queueLen = Object.keys(v.obsQueue || {}).length;
  if (queueLen === 0 && v.lastObserved !== v.lifecycle) {
    return `Observer stale (${v.lastObserved} != ${v.lifecycle})`;
  }
  if (v.lifecycle === "stopped") {
    return queueLen > 0 ? "Stopped (observer callbacks pending)" : "Stopped";
  }
  if (v.lifecycle === "starting") return "Starting";
  if (!v.tapEnabled) return v.keyState === "pressed" ? "Tap disabled (key pressed)" : "Tap disabled";
  if (v.keyState === "pressed" && v.physicalKey === "up") return "Stuck key";
  return v.keyState === "pressed" ? "Running (key pressed)" : "Running";
};

export const group = (v) => {
  const queueLen = Object.keys(v.obsQueue || {}).length;
  if (queueLen === 0 && v.lastObserved !== v.lifecycle) return "stale";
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
    case "TapDisabled":
      return "macOS disables tap";
    case "Reenable":
      return "processTapDisabled()";
    case "DeliverNextObs":
      return `observer(.${to.lastObserved}) fires`;
    case "Done":
      return null;
    default:
      return action;
  }
};
