export const title = "PushEventLiveSession.stop() drain";

export const colors = { waiting: "blue", settling: "teal", ended: "yellow", failed: "orange" };

export const state = (v) => {
  if (v.result === "transcript") return "Returned transcript";
  if (v.result === "timeout") return v.terminal ? "Timed out despite terminal" : "Timed out";
  if (v.result === "failed") return "Failed (connection dropped)";
  if (v.conn !== "open") return `Socket closed (${v.conn})`;
  return v.terminal ? "Settling after terminal" : "Waiting for terminal";
};

export const group = (v) => {
  if (v.result === "transcript") return "ended";
  if (v.result !== "waiting") return "failed";
  return v.terminal ? "settling" : "waiting";
};

export const step = (action) =>
  action === "Done"
    ? null
    : ({
        ProviderSendsTerminal: "terminal event",
        ProviderSendsTrailingFinal: "trailing final",
        SocketCloses: "socket closes",
        Tick: "0.5 s passes",
        Poll: "poll ends the wait",
      })[action] ?? action;
