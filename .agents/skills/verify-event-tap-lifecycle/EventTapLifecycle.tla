---------------------- MODULE EventTapLifecycle ----------------------
(*
 * TLA+ model of EventTapManager lifecycle state transitions, key-press reset,
 * and FIFO-serialized unlocked onLifecycleStateChange observer notifications.
 *
 * Maps to:
 *   - Sources/KansoCore/Hotkey/EventTapManager.swift
 *       startInternal(expectedWaitingGeneration:), stop(),
 *       runWorker(session:generation:), processFlagsChanged(keyCode:flags:),
 *       enqueueLifecycleLocked(_:), drainLifecycleQueue(),
 *       processTapDisabled(), resyncModifierState()
 *
 * Bound: 1 start -> stop cycle (plus optional worker start), 1 key press.
 *)
EXTENDS Naturals, Integers, Sequences

CONSTANT ResyncOnReenable \* processTapDisabled() re-reads the keyboard

VARIABLES
    lifecycle,         \* "stopped" | "starting" | "running"
    keyState,          \* "released" | "pressed"
    physicalKey,       \* the real key: "up" | "down"
    tapEnabled,        \* FALSE while macOS has disabled the tap (events are lost)
    startedOnce,       \* TRUE after start() was invoked
    stoppedOnce,       \* TRUE after stop() was invoked
    obsQueue,          \* FIFO queue of EventTapLifecycleState notifications
    lastObserved       \* Last state delivered to onLifecycleStateChange

vars == <<lifecycle, keyState, physicalKey, tapEnabled, startedOnce, stoppedOnce, obsQueue, lastObserved>>

Init ==
    /\ lifecycle = "stopped"
    /\ keyState = "released"
    /\ physicalKey = "up"
    /\ tapEnabled = TRUE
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
    /\ UNCHANGED <<keyState, physicalKey, tapEnabled, stoppedOnce, lastObserved>>

RunWorker ==
    /\ lifecycle = "starting"
    /\ lifecycle' = "running"
    /\ obsQueue' = Append(obsQueue, "running")
    /\ UNCHANGED <<keyState, physicalKey, tapEnabled, startedOnce, stoppedOnce, lastObserved>>

Stop ==
    /\ lifecycle \in {"starting", "running"}
    /\ stoppedOnce = FALSE
    /\ lifecycle' = "stopped"
    /\ keyState' = "released"
    /\ stoppedOnce' = TRUE
    /\ obsQueue' = Append(obsQueue, "stopped")
    /\ UNCHANGED <<physicalKey, tapEnabled, startedOnce, lastObserved>>

\* Seen only while the tap is enabled and running.
KeyDown ==
    /\ lifecycle = "running"
    /\ physicalKey = "up"
    /\ physicalKey' = "down"
    /\ keyState' = IF tapEnabled THEN "pressed" ELSE keyState
    /\ UNCHANGED <<lifecycle, tapEnabled, startedOnce, stoppedOnce, obsQueue, lastObserved>>

KeyUp ==
    /\ lifecycle = "running"
    /\ physicalKey = "down"
    /\ physicalKey' = "up"
    /\ keyState' = IF tapEnabled THEN "released" ELSE keyState
    /\ UNCHANGED <<lifecycle, tapEnabled, startedOnce, stoppedOnce, obsQueue, lastObserved>>

\* macOS disables a slow tap, then tells it so with one last event.
TapDisabled ==
    /\ lifecycle = "running" /\ tapEnabled
    /\ tapEnabled' = FALSE
    /\ UNCHANGED <<lifecycle, keyState, physicalKey, startedOnce, stoppedOnce, obsQueue, lastObserved>>

Reenable ==
    /\ lifecycle = "running" /\ ~tapEnabled
    /\ tapEnabled' = TRUE
    /\ keyState' = IF ResyncOnReenable /\ physicalKey = "up" THEN "released" ELSE keyState
    /\ UNCHANGED <<lifecycle, physicalKey, startedOnce, stoppedOnce, obsQueue, lastObserved>>

DeliverNextObs ==
    /\ obsQueue # <<>>
    /\ lastObserved' = Head(obsQueue)
    /\ obsQueue' = Tail(obsQueue)
    /\ UNCHANGED <<lifecycle, keyState, physicalKey, tapEnabled, startedOnce, stoppedOnce>>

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
    \/ TapDisabled
    \/ Reenable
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

(* Invariant 3: a working tap never believes a released key is still held
 * (in hold mode that would leave the microphone recording). *)
NoMissedRelease ==
    (lifecycle = "running" /\ tapEnabled /\ keyState = "pressed") => physicalKey = "down"

=============================================================================
