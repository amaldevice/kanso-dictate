export const title = "DictationCoordinator pipeline: supersede and engine switch";

export const colors = { idle: "blue", recording: "teal", finishing: "yellow", broken: "orange" };

const list = (x) => (Array.isArray(x) ? x : Object.values(x || {}));
const owned = (v) => list(v.tasks).some((t) => t.gen === v.gen);

export const state = (v) => {
  if (v.staleDelivery) return "Superseded dictation delivered";
  if (v.duplicatePaste) return "Same words pasted twice";
  const waiting = v.pending !== 0 ? ", switch deferred" : "";
  if (v.state === "idle") return `Idle${waiting}`;
  if (v.state === "transcribing") return owned(v) ? `Finishing${waiting}` : "Stuck transcribing";
  if (!v.loop) return `Recording (batch)${waiting}`;
  return (v.inserted ? "Recording (live text pasted)" : "Recording (live)") + waiting;
};

export const group = (v) => {
  if (v.staleDelivery || v.duplicatePaste || (v.state === "transcribing" && !owned(v))) return "broken";
  return v.state === "transcribing" ? "finishing" : v.state;
};

export const step = (action) =>
  action === "Done"
    ? null
    : ({
        StartDictation: "start dictation",
        LiveInsertsDelta: "paste live delta",
        SwitchEngine: "setEngine(other)",
        StopDictation: "stop dictation",
        AbortRecording: "abort (micro-tap or error)",
        Finish: "finish task resumes",
        FinishTask: "finish task resumes",
      })[action] ?? action;
