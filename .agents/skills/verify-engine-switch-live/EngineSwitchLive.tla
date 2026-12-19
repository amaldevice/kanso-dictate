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
    engineSwitched,   \* TRUE after setEngine(differentEngine)
    staleDelivery,    \* TRUE if a cancelled live/batch task delivered after generation bumped
    duplicatePaste    \* TRUE if batch path pasted full transcript after live delta was already inserted

vars == <<coordState, liveActive, alreadyInserted, engineSwitched, staleDelivery, duplicatePaste>>

Init ==
    /\ coordState = "idle"
    /\ liveActive = FALSE
    /\ alreadyInserted = FALSE
    /\ engineSwitched = FALSE
    /\ staleDelivery = FALSE
    /\ duplicatePaste = FALSE

StartLiveRecording ==
    /\ coordState = "idle"
    /\ coordState' = "recording"
    /\ liveActive' = TRUE
    /\ UNCHANGED <<alreadyInserted, engineSwitched, staleDelivery, duplicatePaste>>

LiveInsertsDelta ==
    /\ coordState = "recording"
    /\ liveActive = TRUE
    /\ alreadyInserted = FALSE
    /\ alreadyInserted' = TRUE
    /\ UNCHANGED <<coordState, liveActive, engineSwitched, staleDelivery, duplicatePaste>>

(*
 * DictationCoordinator.setEngine(newEngine) when identifierChanged:
 * bumps pipelineGeneration, cancels liveLoopTask, calls resetLivePreview()
 * (which drops liveInsertedText), and leaves coordState == .recording.
 *)
SwitchEngineDifferent ==
    /\ coordState = "recording"
    /\ liveActive = TRUE
    /\ engineSwitched = FALSE
    /\ liveActive' = FALSE
    /\ engineSwitched' = TRUE
    /\ UNCHANGED <<coordState, alreadyInserted, staleDelivery, duplicatePaste>>

StopDictation ==
    /\ coordState = "recording"
    /\ coordState' = "transcribing"
    /\ UNCHANGED <<liveActive, alreadyInserted, engineSwitched, staleDelivery, duplicatePaste>>

(* Finish via live insertion path (only when liveLoopTask is still non-nil). *)
FinishLive ==
    /\ coordState = "transcribing"
    /\ liveActive = TRUE
    /\ coordState' = "done"
    /\ liveActive' = FALSE
    /\ UNCHANGED <<alreadyInserted, engineSwitched, staleDelivery, duplicatePaste>>

(*
 * Finish via batch path (taken when liveLoopTask == nil after setEngine).
 * Transcribes the FULL recording WAV and delivers it via deliverTranscript(),
 * even if live insertion already pasted part of the same recording.
 *)
FinishBatchFullRecording ==
    /\ coordState = "transcribing"
    /\ liveActive = FALSE
    /\ coordState' = "done"
    /\ duplicatePaste' = (duplicatePaste \/ alreadyInserted)
    /\ UNCHANGED <<liveActive, alreadyInserted, engineSwitched, staleDelivery>>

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
