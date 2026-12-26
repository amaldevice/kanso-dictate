export const title = "WhistleTranscriptionActor native call exclusivity";

export const colors = { ready: "blue", busy: "teal", unloading: "yellow", race: "orange" };

const list = (x) => (Array.isArray(x) ? x : Object.values(x || {}));
const native = (v) => list(v.running).filter((o) => o.real);

const afterUnload = (v) => native(v).some((o) => list(v.unloaded).includes(o.rt));

export const state = (v) => {
  const ops = native(v).map((o) => o.kind).sort();
  if (ops.length > 1) return `Race: ${ops.join(" + ")}`;
  if (afterUnload(v)) return `Race: ${ops[0]} after unload`;
  if (!v.loaded && !v.loading && !ops.length) return "Unloaded";
  if (v.loading && !ops.length) return "Switching runtime";
  const base = ops.length ? `Native ${ops[0]}` : v.activeID !== 0 ? "Stream open, idle" : "Ready";
  return list(v.queue).length ? `${base}, callers queued` : base;
};

export const group = (v) => {
  const ops = native(v);
  if (ops.length > 1 || afterUnload(v)) return "race";
  if (!v.loaded) return "unloading";
  return ops.length ? "busy" : "ready";
};

export const step = (action) =>
  ({
    Transcribe: "transcribe()",
    MakeStream: "makeStreamSession()",
    ProcessChunk: "process(chunk:)",
    StopStream: "stop stream",
    StopStaleHandle: "stop via old handle",
    Unload: "unload()",
    UnloadWhileLoading: "unload() cancels the load",
    BeginLoad: "initialize() with another variant",
    LoadTaskStarts: "load task asks for the runtime",
    NativeReturns: "native call returns",
    Return: "native call returns",
    Done: null,
  })[action] ?? (action === "Done" ? null : action);
