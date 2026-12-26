---------------------- MODULE LiveBridgeDrain ----------------------
(*
 * PushEventLiveSession.stop(): after the close messages are sent, wait for
 * the provider's terminal event, a settle window for trailing finals, a
 * socket close, or the stop timeout, whichever the code honours first.
 *
 * Maps to Sources/KansoCore/Engines/PushEventLiveSession.swift
 *   stop(), waitForDrain(timeout:), PushEventBridgeState.isDrainComplete,
 *   the receive loop, WebSocketAbnormalCloseError handling.
 *
 * Time is counted in units of 0.5 s: Timeout 6 = 3 s and Settle 3 = 1.5 s,
 * the values Gemini and ElevenLabs use. Bound: 2 trailing finals.
 *)
EXTENDS Naturals

CONSTANTS
    TerminalAtDeadline, \* at the deadline, a seen terminal means success
    ExtendSettle,       \* a trailing final restarts the settle window (#76)
    CloseFails          \* an abnormal close fails the session (#73)

Timeout == 6
Settle == 3

VARIABLES
    now,
    conn,      \* "open" | "clean" | "abnormal"
    terminal,  \* terminalSeen
    anchor,    \* settleAnchorAt
    lastEvent, \* when the provider last sent anything after the terminal
    finals,
    result     \* "waiting" | "transcript" | "timeout" | "failed"

vars == <<now, conn, terminal, anchor, lastEvent, finals, result>>

Init ==
    /\ now = 0
    /\ conn = "open"
    /\ terminal = FALSE
    /\ anchor = 0
    /\ lastEvent = 0
    /\ finals = 0
    /\ result = "waiting"

Drained == conn # "open" \/ (terminal /\ now >= anchor + Settle)

ProviderSendsTerminal ==
    /\ result = "waiting" /\ conn = "open" /\ ~terminal
    /\ terminal' = TRUE
    /\ anchor' = now
    /\ lastEvent' = now
    /\ UNCHANGED <<now, conn, finals, result>>

ProviderSendsTrailingFinal ==
    /\ result = "waiting" /\ conn = "open" /\ terminal /\ finals < 2
    /\ finals' = finals + 1
    /\ lastEvent' = now
    /\ anchor' = IF ExtendSettle THEN now ELSE anchor
    /\ UNCHANGED <<now, conn, terminal, result>>

SocketCloses ==
    /\ result = "waiting" /\ conn = "open"
    /\ conn' \in {"clean", "abnormal"}
    /\ UNCHANGED <<now, terminal, anchor, lastEvent, finals, result>>

\* waitForDrain polls: isDrainComplete first, then the deadline.
Poll ==
    /\ result = "waiting"
    /\ Drained \/ now = Timeout
    /\ result' = IF conn = "abnormal" /\ CloseFails THEN "failed"
                 ELSE IF Drained \/ (TerminalAtDeadline /\ terminal) THEN "transcript"
                 ELSE "timeout"
    /\ UNCHANGED <<now, conn, terminal, anchor, lastEvent, finals>>

\* The poll interval (10 ms) is far below one unit, so no unit passes while
\* the wait is already over.
Tick ==
    /\ result = "waiting" /\ ~Drained /\ now < Timeout
    /\ now' = now + 1
    /\ UNCHANGED <<conn, terminal, anchor, lastEvent, finals, result>>

Done == result # "waiting" /\ UNCHANGED vars

Next ==
    \/ ProviderSendsTerminal
    \/ ProviderSendsTrailingFinal
    \/ SocketCloses
    \/ Poll
    \/ Tick
    \/ Done

\* A transcript the provider completed is never reported as a timeout.
TerminalNeverTimesOut == result = "timeout" => ~terminal

\* A dropped connection is never presented as a complete transcript.
AbnormalCloseNeverSucceeds == (result = "transcript") => conn # "abnormal"

\* On an open socket, stop() leaves only after a full quiet window or the deadline.
TrailingFinalsGetFullWindow ==
    (result = "transcript" /\ conn = "open" /\ now < Timeout) => now >= lastEvent + Settle

StopIsBounded == now <= Timeout

=============================================================================
