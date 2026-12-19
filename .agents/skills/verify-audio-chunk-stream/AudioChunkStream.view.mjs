export const title = "AudioRecorder Chunk Stream & onTermination Lifecycle";

export const colors = {
  idle: "blue",
  streaming: "teal",
  broken: "orange",
};

export const state = (v) => {
  if (v.killedNewStream) return "New stream killed by stale onTermination";
  const anyTerm = v.pendingTerm[1] || v.pendingTerm[2];
  if (v.activeStream === 0) {
    return anyTerm ? "No active stream (termination pending)" : "No active stream";
  }
  if (anyTerm) return `S${v.activeStream} active (old termination pending)`;
  return v.bufferHasData ? `S${v.activeStream} buffering` : `S${v.activeStream} active`;
};

export const group = (v) => {
  if (v.killedNewStream) return "broken";
  if (v.activeStream === 0) return "idle";
  return "streaming";
};

export const step = (action, from, to) => {
  switch (action) {
    case "MakeChunkStream":
      return "make new chunk stream";
    case "TapAppendsChunk":
      return "audio tap appends chunk";
    case "FinishCurrentStream":
      return "finish current stream";
    case "RunOnTermination":
      return "old onTermination fires";
    case "Done":
      return null;
    default:
      return action;
  }
};
