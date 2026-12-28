---------------------- MODULE PTTTriggerSemantics ----------------------
(*
 * TLA+ model of the Push-To-Talk trigger semantics shared by every
 * platform hotkey backend.
 *
 * Maps to:
 *   - Sources/KansoCore/Hotkey/HotkeyService.swift
 *       resolveTriggerAction(event:mode:state:now:lastToggleAt:debounceInterval:)
 *       HotkeyService.handleTriggerEvent(_:coordinator:)
 *       HotkeyService.setTriggerMode(_:defaults:)
 *   - The dedup contract existing backends already implement one layer
 *     down (EventTapManager.processFlagsChanged emits only on physical
 *     transitions): modeled here as `held`, because every future
 *     Windows/Linux backend must provide the same contract or OS
 *     key auto-repeat becomes forwarded key-down events.
 *
 * Modeling device: handleTriggerEvent resolves and applies one action
 * atomically on the MainActor. That single indivisible step is modeled
 * as two TLC actions (a Decide step then an Apply step) with the resolved action in
 * `pending`, so flag assignments never depend on a variable assigned
 * in the same action. No other action interleaves while phase # idle.
 *
 * Abstractions:
 *   - DictationState is collapsed to recording / not-recording. Every
 *     non-recording state resolves identically in resolveTriggerAction.
 *   - Time is discrete ticks with a debounce window of 2 ticks
 *     (standing in for debounceInterval = 0.25 s); the clock saturates
 *     at 4 so the state space stays finite. lastToggle = 99 means none.
 *   - ExternalStop stands for the coordinator duration cap and the
 *     menu-bar Stop action, which stop capture independently of the tap.
 *
 * Bound: unbounded event sequences over finite state; clock saturates.
 *)
EXTENDS Naturals

VARIABLES
    mode,                  \* "hold" | "toggle"
    recording,             \* coordinator.state == .recording
    held,                  \* backend dedup: physical key currently held
    clock,                 \* discrete time, saturates at 4
    lastToggle,            \* clock of last accepted toggle, or 99 = none
    phase,                 \* "idle" | "down" | "up" (decide/apply device)
    pending,               \* resolver decision: "none"|"start"|"stop"|"ignore"
    badDoubleStart,        \* a start was issued while already recording
    badStopWhileIdle,      \* a stop was issued while not recording
    badToggleBounce,       \* a toggle was accepted inside the debounce window
    badHoldReleaseIgnored, \* hold-mode key-up while recording did not stop
    badToggleKeyUpStop     \* toggle-mode key-up issued a stop

vars == <<mode, recording, held, clock, lastToggle, phase, pending,
          badDoubleStart, badStopWhileIdle, badToggleBounce,
          badHoldReleaseIgnored, badToggleKeyUpStop>>

Init ==
    /\ mode = "hold"
    /\ recording = FALSE
    /\ held = FALSE
    /\ clock = 0
    /\ lastToggle = 99
    /\ phase = "idle"
    /\ pending = "none"
    /\ badDoubleStart = FALSE
    /\ badStopWhileIdle = FALSE
    /\ badToggleBounce = FALSE
    /\ badHoldReleaseIgnored = FALSE
    /\ badToggleKeyUpStop = FALSE

WithinDebounce ==
    /\ mode = "toggle"
    /\ lastToggle # 99
    /\ clock >= lastToggle
    /\ clock - lastToggle < 2

ResolveDown ==
    CASE mode = "hold" -> IF recording THEN "ignore" ELSE "start"
      [] mode = "toggle" -> IF WithinDebounce THEN "ignore"
                              ELSE IF recording THEN "stop" ELSE "start"

ResolveUp ==
    CASE mode = "hold" -> IF recording THEN "stop" ELSE "ignore"
      [] mode = "toggle" -> "ignore"

ApplyResolve(res) ==
    CASE res = "start" -> TRUE
      [] res = "stop" -> FALSE
      [] OTHER -> recording

DecideDown ==
    /\ phase = "idle"
    /\ ~held
    /\ pending' = ResolveDown
    /\ held' = TRUE
    /\ phase' = "down"
    /\ UNCHANGED <<mode, recording, clock, lastToggle,
                   badDoubleStart, badStopWhileIdle, badToggleBounce,
                   badHoldReleaseIgnored, badToggleKeyUpStop>>

ApplyDown ==
    /\ phase = "down"
    /\ badDoubleStart' = (badDoubleStart
                         \/ (pending = "start" /\ recording))
    /\ badStopWhileIdle' = (badStopWhileIdle
                           \/ (pending = "stop" /\ ~recording))
    /\ badToggleBounce' = (badToggleBounce
                          \/ (mode = "toggle" /\ pending # "ignore"
                              /\ WithinDebounce))
    /\ recording' = ApplyResolve(pending)
    /\ lastToggle' = IF mode = "toggle" /\ pending # "ignore"
                     THEN clock ELSE lastToggle
    /\ phase' = "idle"
    /\ UNCHANGED <<mode, held, clock, pending,
                   badHoldReleaseIgnored, badToggleKeyUpStop>>

DecideUp ==
    /\ phase = "idle"
    /\ pending' = ResolveUp
    /\ held' = FALSE
    /\ phase' = "up"
    /\ UNCHANGED <<mode, recording, clock, lastToggle,
                   badDoubleStart, badStopWhileIdle, badToggleBounce,
                   badHoldReleaseIgnored, badToggleKeyUpStop>>

ApplyUp ==
    /\ phase = "up"
    /\ badHoldReleaseIgnored' = (badHoldReleaseIgnored
                                \/ (mode = "hold" /\ recording
                                    /\ pending # "stop"))
    /\ badToggleKeyUpStop' = (badToggleKeyUpStop
                             \/ (mode = "toggle" /\ pending = "stop"))
    /\ badStopWhileIdle' = (badStopWhileIdle
                           \/ (pending = "stop" /\ ~recording))
    /\ recording' = ApplyResolve(pending)
    /\ phase' = "idle"
    /\ UNCHANGED <<mode, held, clock, lastToggle, pending,
                   badDoubleStart, badToggleBounce>>

ExternalStop ==
    /\ phase = "idle"
    /\ recording
    /\ recording' = FALSE
    /\ UNCHANGED <<mode, held, clock, lastToggle, phase, pending,
                   badDoubleStart, badStopWhileIdle, badToggleBounce,
                   badHoldReleaseIgnored, badToggleKeyUpStop>>

Tick ==
    /\ phase = "idle"
    /\ clock < 4
    /\ clock' = clock + 1
    /\ UNCHANGED <<mode, recording, held, lastToggle, phase, pending,
                   badDoubleStart, badStopWhileIdle, badToggleBounce,
                   badHoldReleaseIgnored, badToggleKeyUpStop>>

SetModeHold ==
    /\ phase = "idle"
    /\ mode = "toggle"
    /\ mode' = "hold"
    /\ lastToggle' = 99
    /\ UNCHANGED <<recording, held, clock, phase, pending,
                   badDoubleStart, badStopWhileIdle, badToggleBounce,
                   badHoldReleaseIgnored, badToggleKeyUpStop>>

SetModeToggle ==
    /\ phase = "idle"
    /\ mode = "hold"
    /\ mode' = "toggle"
    /\ lastToggle' = 99
    /\ UNCHANGED <<recording, held, clock, phase, pending,
                   badDoubleStart, badStopWhileIdle, badToggleBounce,
                   badHoldReleaseIgnored, badToggleKeyUpStop>>

Done ==
    UNCHANGED vars

Next ==
    \/ DecideDown
    \/ ApplyDown
    \/ DecideUp
    \/ ApplyUp
    \/ ExternalStop
    \/ Tick
    \/ SetModeHold
    \/ SetModeToggle
    \/ Done

TypeOK ==
    /\ mode \in {"hold", "toggle"}
    /\ recording \in BOOLEAN
    /\ held \in BOOLEAN
    /\ clock \in 0..4
    /\ lastToggle \in {0, 1, 2, 3, 4, 99}
    /\ phase \in {"idle", "down", "up"}
    /\ pending \in {"none", "start", "stop", "ignore"}

(* Invariant 1: a start is never issued while a session is already recording. *)
NoDoubleStart == ~badDoubleStart

(* Invariant 2: a stop is never issued for a session that is not recording. *)
NoStopWhileIdle == ~badStopWhileIdle

(* Invariant 3: two accepted toggles are never closer than the debounce window. *)
ToggleDebounceRespected == ~badToggleBounce

(* Invariant 4: in hold mode, key-up while recording always stops the session. *)
HoldReleaseStops == ~badHoldReleaseIgnored

(* Invariant 5: in toggle mode, key-up (including synthetic key-up from a
 * tap restart or resync) never stops the session. *)
ToggleKeyUpNeverStops == ~badToggleKeyUpStop

=============================================================================
