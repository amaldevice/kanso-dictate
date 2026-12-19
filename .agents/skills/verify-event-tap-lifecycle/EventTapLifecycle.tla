---------------------- MODULE EventTapLifecycle ----------------------
(*
 * TLA+ model of EventTapManager lifecycle state transitions, key-press reset,
 * and unlocked onLifecycleStateChange observer notifications.
 *
 * Maps to:
 *   - Sources/KansoCore/Hotkey/EventTapManager.swift
 *       startInternal(expectedWaitingGeneration:), stop(),
 *       runWorker(session:generation:), processFlagsChanged(keyCode:flags:)
 *
 * Bound: 1 start -> stop cycle (plus optional worker start), 1 key press.
 *)
EXTENDS Naturals, Integers

VARIABLES
    lifecycle,         \* "stopped" | "starting" | "running"
    keyState,          \* "released" | "pressed"
    startedOnce,       \* TRUE after start() was invoked
    stoppedOnce,       \* TRUE after stop() was invoked
    pendingStartObs,   \* TRUE if start()'s unlocked observer?(.starting) has not fired yet
    pendingRunObs,     \* TRUE if runWorker()'s unlocked observer?(.running) has not fired yet
    pendingStopObs,    \* TRUE if stop()'s unlocked observer?(.stopped) has not fired yet
    lastObserved       \* Last state delivered to onLifecycleStateChange

vars == <<lifecycle, keyState, startedOnce, stoppedOnce,
          pendingStartObs, pendingRunObs, pendingStopObs, lastObserved>>

Init ==
    /\ lifecycle = "stopped"
    /\ keyState = "released"
    /\ startedOnce = FALSE
    /\ stoppedOnce = FALSE
    /\ pendingStartObs = FALSE
    /\ pendingRunObs = FALSE
    /\ pendingStopObs = FALSE
    /\ lastObserved = "stopped"

Start ==
    /\ lifecycle = "stopped"
    /\ startedOnce = FALSE
    /\ lifecycle' = "starting"
    /\ startedOnce' = TRUE
    /\ pendingStartObs' = TRUE
    /\ UNCHANGED <<keyState, stoppedOnce, pendingRunObs, pendingStopObs, lastObserved>>

RunWorker ==
    /\ lifecycle = "starting"
    /\ lifecycle' = "running"
    /\ pendingRunObs' = TRUE
    /\ UNCHANGED <<keyState, startedOnce, stoppedOnce, pendingStartObs, pendingStopObs, lastObserved>>

Stop ==
    /\ lifecycle \in {"starting", "running"}
    /\ stoppedOnce = FALSE
    /\ lifecycle' = "stopped"
    /\ keyState' = "released"
    /\ stoppedOnce' = TRUE
    /\ pendingStopObs' = TRUE
    /\ UNCHANGED <<startedOnce, pendingStartObs, pendingRunObs, lastObserved>>

KeyDown ==
    /\ lifecycle = "running"
    /\ keyState = "released"
    /\ keyState' = "pressed"
    /\ UNCHANGED <<lifecycle, startedOnce, stoppedOnce, pendingStartObs, pendingRunObs, pendingStopObs, lastObserved>>

KeyUp ==
    /\ lifecycle = "running"
    /\ keyState = "pressed"
    /\ keyState' = "released"
    /\ UNCHANGED <<lifecycle, startedOnce, stoppedOnce, pendingStartObs, pendingRunObs, pendingStopObs, lastObserved>>

DeliverStartObs ==
    /\ pendingStartObs = TRUE
    /\ pendingStartObs' = FALSE
    /\ lastObserved' = "starting"
    /\ UNCHANGED <<lifecycle, keyState, startedOnce, stoppedOnce, pendingRunObs, pendingStopObs>>

DeliverRunObs ==
    /\ pendingRunObs = TRUE
    /\ pendingRunObs' = FALSE
    /\ lastObserved' = "running"
    /\ UNCHANGED <<lifecycle, keyState, startedOnce, stoppedOnce, pendingStartObs, pendingStopObs>>

DeliverStopObs ==
    /\ pendingStopObs = TRUE
    /\ pendingStopObs' = FALSE
    /\ lastObserved' = "stopped"
    /\ UNCHANGED <<lifecycle, keyState, startedOnce, stoppedOnce, pendingStartObs, pendingRunObs>>

Done ==
    /\ stoppedOnce = TRUE
    /\ ~pendingStartObs
    /\ ~pendingRunObs
    /\ ~pendingStopObs
    /\ UNCHANGED vars

Next ==
    \/ Start
    \/ RunWorker
    \/ Stop
    \/ KeyDown
    \/ KeyUp
    \/ DeliverStartObs
    \/ DeliverRunObs
    \/ DeliverStopObs
    \/ Done

TypeOK ==
    /\ lifecycle \in {"stopped", "starting", "running"}
    /\ keyState \in {"released", "pressed"}
    /\ lastObserved \in {"stopped", "starting", "running"}

(* Invariant 1: Stopping the tap never leaves a stuck pressed key state. *)
KeyReleasedWhenStopped ==
    lifecycle = "stopped" => keyState = "released"

(* Invariant 2: Once all unlocked observer callbacks drain, observer state matches lifecycle. *)
ObserverMatchesLifecycleWhenQuiescent ==
    (~pendingStartObs /\ ~pendingRunObs /\ ~pendingStopObs)
        => lastObserved = lifecycle

=============================================================================
