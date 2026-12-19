export const title = "WhistleTranscriptionActor Reentrancy (process vs unload)";

export const colors = {
  ready: "blue",
  streaming: "teal",
  unloading: "yellow",
  race: "orange",
};

export const state = (v) => {
  if (v.unloadRace) return "Race: unloadModels() during process(chunk:)";
  if (v.inUnload) return "Unloading runtime";
  if (!v.runtimeLoaded) return v.inProcess !== 0 ? "Unloaded while process in flight" : "Unloaded";
  if (v.inProcess !== 0) return "Processing chunk in native runtime";
  if (v.activeID !== 0) return "Stream active";
  return "Ready (no stream)";
};

export const group = (v) => {
  if (v.unloadRace) return "race";
  if (v.inUnload) return "unloading";
  if (v.inProcess !== 0 || v.activeID !== 0) return "streaming";
  return "ready";
};

export const step = (action, from, to) => {
  switch (action) {
    case "StartStream":
      return "make stream session";
    case "BeginProcessChunk":
      return "enter process(chunk:)";
    case "FinishProcessChunk":
      return "finish process(chunk:)";
    case "StopStream":
      return "stop stream";
    case "BeginUnload":
      return "unload() enters";
    case "FinishUnload":
      return "unload() completes";
    case "Done":
      return null;
    default:
      return action;
  }
};
