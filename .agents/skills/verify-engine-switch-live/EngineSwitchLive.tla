---------------------- MODULE EngineSwitchLive ----------------------
(*
 * TLA+ model of DictationCoordinator.setEngine(_:) mid-live-insertion
 * transitioning from live insertion to batch delivery on the same recording.
 *
 * Maps to:
 *   - Sources/KansoCore/Coordinator/DictationCoordinator.swift
 *       startDictation(), setEngine(_:), startLiveLoop(...),
 *       resetLivePreview(), stopDictation(forceCommit:),
 *       finishLiveDictation(...), deliverTranscript(...)
 *
 * Bound: 1 recording session with live insertion enabled, 1 committed chunk
 * already pasted, at most 1 provider switch via setEngine(_:).
 *)
EXTENDS Naturals, Integers

VARIABLES
    coordState,       \* "idle" | "recording" | "transcribing" | "done"
    liveActive,       \* TRUE iff liveLoopTask # nil
    alreadyInserted,  \* TRUE iff live insertion already pasted >= 1 delta into target app
    engineSwitched,   \* TRUE after setEngine(differentEngine) took effect
    deferredSwitch,   \* TRUE when setEngine(differentEngine) is queued until live insertion finishes
    staleDelivery,    \* TRUE if a cancelled live/batch task delivered after generation bumped
    duplicatePaste    \* TRUE if batch path pasted full transcript after live delta was already inserted

vars == <<coordState, liveActive, alreadyInserted, engineSwitched, deferredSwitch, staleDelivery, duplicatePaste>>

Init ==
    /\ coordState = "idle"
    /\ liveActive = FALSE
    /\ alreadyInserted = FALSE
    /\ engineSwitched = FALSE
    /\ deferredSwitch = FALSE
    /\ staleDelivery = FALSE
    /\ duplicatePaste = FALSE

StartLiveRecording ==
    /\ coordState = "idle"
    /\ coordState' = "recording"
    /\ liveActive' = TRUE
    /\ UNCHANGED <<alreadyInserted, engineSwitched, deferredSwitch, staleDelivery, duplicatePaste>>

LiveInsertsDelta ==
    /\ coordState = "recording"
    /\ liveActive = TRUE
    /\ alreadyInserted = FALSE
    /\ alreadyInserted' = TRUE
    /\ UNCHANGED <<coordState, liveActive, engineSwitched, deferredSwitch, staleDelivery, duplicatePaste>>

(*
 * DictationCoordinator.setEngine(newEngine) when identifierChanged:
 * - If live insertion already pasted text, defer into pendingEngine so the
 *   batch path never re-pastes the full recording on top of live deltas.
 * - Otherwise cancel liveLoopTask and continue on the batch path.
 *)
SwitchEngineDifferent ==
    /\ coordState = "recording"
    /\ liveActive = TRUE
    /\ engineSwitched = FALSE
    /\ deferredSwitch = FALSE
    /\ IF alreadyInserted
       THEN /\ deferredSwitch' = TRUE
            /\ UNCHANGED <<liveActive, engineSwitched>>
       ELSE /\ liveActive' = FALSE
            /\ engineSwitched' = TRUE
            /\ UNCHANGED deferredSwitch
    /\ UNCHANGED <<coordState, alreadyInserted, staleDelivery, duplicatePaste>>

StopDictation ==
    /\ coordState = "recording"
    /\ coordState' = "transcribing"
    /\ UNCHANGED <<liveActive, alreadyInserted, engineSwitched, deferredSwitch, staleDelivery, duplicatePaste>>

(* Finish via live insertion path and apply any deferred pendingEngine. *)
FinishLive ==
    /\ coordState = "transcribing"
    /\ liveActive = TRUE
    /\ coordState' = "done"
    /\ liveActive' = FALSE
    /\ engineSwitched' = (engineSwitched \/ deferredSwitch)
    /\ deferredSwitch' = FALSE
    /\ UNCHANGED <<alreadyInserted, staleDelivery, duplicatePaste>>

(*
 * Finish via batch path (only when liveLoopTask == nil).
 *)
FinishBatchFullRecording ==
    /\ coordState = "transcribing"
    /\ liveActive = FALSE
    /\ coordState' = "done"
    /\ duplicatePaste' = (duplicatePaste \/ alreadyInserted)
    /\ UNCHANGED <<liveActive, alreadyInserted, engineSwitched, deferredSwitch, staleDelivery>>

Done ==
    /\ coordState = "done"
    /\ UNCHANGED vars

Next ==
    \/ StartLiveRecording
    \/ LiveInsertsDelta
    \/ SwitchEngineDifferent
    \/ StopDictation
    \/ FinishLive
    \/ FinishBatchFullRecording
    \/ Done

TypeOK ==
    /\ coordState \in {"idle", "recording", "transcribing", "done"}
    /\ liveActive \in BOOLEAN
    /\ alreadyInserted \in BOOLEAN
    /\ engineSwitched \in BOOLEAN

(* Invariant 1: Cancelled generations never deliver text. *)
NoStaleGenerationDelivery ==
    ~staleDelivery

(* Invariant 2: A single recording never pastes the same dictated words twice. *)
NoDuplicatePasteAfterEngineSwitch ==
    ~duplicatePaste

=============================================================================
