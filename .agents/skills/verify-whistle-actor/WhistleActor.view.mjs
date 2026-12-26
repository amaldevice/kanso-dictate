export const title = "WhistleTranscriptionActor native call exclusivity";

export const colors = { ready: "blue", busy: "teal", unloading: "yellow", race: "orange" };

const list = (x) => (Array.isArray(x) ? x : Object.values(x || {}));
const native = (v) => list(v.running).filter((o) => o.real);

export const state = (v) => {
  const ops = native(v).map((o) => o.kind).sort();
  if (ops.length > 1) return `Race: ${ops.join(" + ")}`;
  if (v.nativeUnloaded) return ops.length ? `Race: ${ops[0]} after unload` : "Unloaded";
  const base = ops.length ? `Native ${ops[0]}` : v.activeID !== 0 ? "Stream open, idle" : "Ready";
  return list(v.queue).length ? `${base}, callers queued` : base;
};

export const group = (v) => {
  const ops = native(v);
  if (ops.length > 1 || (v.nativeUnloaded && ops.length)) return "race";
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
    NativeReturns: "native call returns",
    Return: "native call returns",
    Done: null,
  })[action] ?? (action === "Done" ? null : action);
