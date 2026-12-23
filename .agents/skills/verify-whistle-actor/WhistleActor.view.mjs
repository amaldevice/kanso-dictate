export const title = "WhistleTranscriptionActor Reentrancy (native calls vs reload/unload)";

export const colors = {
  ready: "blue",
  streaming: "teal",
  unloading: "yellow",
  race: "orange",
};

export const state = (v) => {
  if (v.unloadRace) return "Race: unload/load during native call";
  if (v.inUnload) return v.loadingVariant !== 0 ? `Reloading variant ${v.loadingVariant}` : "Unloading runtime";
  if (!v.runtimeLoaded) return v.inProcess !== 0 ? "Draining native call before reload/unload" : "Unloaded";
  if (v.inProcess === 1) return `Transcribing (variant ${v.loadedVariant})`;
  if (v.inProcess === 2) return `Processing stream (variant ${v.loadedVariant})`;
  if (v.activeID !== 0) return `Stream active (variant ${v.loadedVariant})`;
  return `Ready (variant ${v.loadedVariant}, no stream)`;
};

export const group = (v) => {
  if (v.unloadRace) return "race";
  if (v.inUnload || v.loadingVariant !== 0) return "unloading";
  if (v.inProcess !== 0 || v.activeID !== 0) return "streaming";
  return "ready";
};

export const step = (action, from, to) => {
  switch (action) {
    case "StartStream":
      return "make stream session";
    case "BeginTranscribe":
      return "enter transcribe()";
    case "BeginProcessChunk":
      return "enter process(chunk:)";
    case "FinishProcessCall":
      return "finish native call";
    case "StopStream":
      return "stop stream";
    case "BeginVariantReload":
      return "reload variant enters";
    case "FinishVariantReload":
      return "reload variant completes";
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
