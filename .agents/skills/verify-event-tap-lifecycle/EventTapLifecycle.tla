---------------------- MODULE EventTapLifecycle ----------------------
(*
 * TLA+ model of EventTapManager lifecycle state transitions, key-press reset,
 * and FIFO-serialized unlocked onLifecycleStateChange observer notifications.
 *
 * Maps to:
 *   - Sources/KansoCore/Hotkey/EventTapManager.swift
 *       startInternal(expectedWaitingGeneration:), stop(),
 *       runWorker(session:generation:), processFlagsChanged(keyCode:flags:),
 *       enqueueLifecycleLocked(_:), drainLifecycleQueue()
 *
 * Bound: 1 start -> stop cycle (plus optional worker start), 1 key press.
 *)
EXTENDS Naturals, Integers, Sequences

VARIABLES
    lifecycle,         \* "stopped" | "starting" | "running"
    keyState,          \* "released" | "pressed"
    startedOnce,       \* TRUE after start() was invoked
    stoppedOnce,       \* TRUE after stop() was invoked
    obsQueue,          \* FIFO queue of EventTapLifecycleState notifications
    lastObserved       \* Last state delivered to onLifecycleStateChange

vars == <<lifecycle, keyState, startedOnce, stoppedOnce, obsQueue, lastObserved>>

Init ==
    /\ lifecycle = "stopped"
    /\ keyState = "released"
    /\ startedOnce = FALSE
    /\ stoppedOnce = FALSE
    /\ obsQueue = <<>>
    /\ lastObserved = "stopped"

Start ==
    /\ lifecycle = "stopped"
    /\ startedOnce = FALSE
    /\ lifecycle' = "starting"
    /\ startedOnce' = TRUE
    /\ obsQueue' = Append(obsQueue, "starting")
    /\ UNCHANGED <<keyState, stoppedOnce, lastObserved>>

RunWorker ==
    /\ lifecycle = "starting"
    /\ lifecycle' = "running"
    /\ obsQueue' = Append(obsQueue, "running")
    /\ UNCHANGED <<keyState, startedOnce, stoppedOnce, lastObserved>>

Stop ==
    /\ lifecycle \in {"starting", "running"}
    /\ stoppedOnce = FALSE
    /\ lifecycle' = "stopped"
    /\ keyState' = "released"
    /\ stoppedOnce' = TRUE
    /\ obsQueue' = Append(obsQueue, "stopped")
    /\ UNCHANGED <<startedOnce, lastObserved>>

KeyDown ==
    /\ lifecycle = "running"
    /\ keyState = "released"
    /\ keyState' = "pressed"
    /\ UNCHANGED <<lifecycle, startedOnce, stoppedOnce, obsQueue, lastObserved>>

KeyUp ==
    /\ lifecycle = "running"
    /\ keyState = "pressed"
    /\ keyState' = "released"
    /\ UNCHANGED <<lifecycle, startedOnce, stoppedOnce, obsQueue, lastObserved>>

DeliverNextObs ==
    /\ obsQueue # <<>>
    /\ lastObserved' = Head(obsQueue)
    /\ obsQueue' = Tail(obsQueue)
    /\ UNCHANGED <<lifecycle, keyState, startedOnce, stoppedOnce>>

Done ==
    /\ stoppedOnce = TRUE
    /\ obsQueue = <<>>
    /\ UNCHANGED vars

Next ==
    \/ Start
    \/ RunWorker
    \/ Stop
    \/ KeyDown
    \/ KeyUp
    \/ DeliverNextObs
    \/ Done

TypeOK ==
    /\ lifecycle \in {"stopped", "starting", "running"}
    /\ keyState \in {"released", "pressed"}
    /\ lastObserved \in {"stopped", "starting", "running"}

(* Invariant 1: Stopping the tap never leaves a stuck pressed key state. *)
KeyReleasedWhenStopped ==
    lifecycle = "stopped" => keyState = "released"

(* Invariant 2: Once the FIFO observer queue drains, observer state matches lifecycle. *)
ObserverMatchesLifecycleWhenQuiescent ==
    (obsQueue = <<>>) => lastObserved = lifecycle

=============================================================================
