---------------------- MODULE EngineSwitchLive ----------------------
(*
 * DictationCoordinator pipeline generations: starting, stopping, superseding
 * and switching the engine at any moment, including while the previous
 * dictation is still finishing.
 *
 * Maps to Sources/KansoCore/Coordinator/DictationCoordinator.swift
 *   startDictation, stopDictation, setEngine, applyPendingEngine (via
 *   resetLivePreview), startLiveLoop, finishLiveDictation,
 *   finishLiveInsertion, invalidatePipeline.
 *
 * Bound: 3 dictations, 2 engine switches, 1 inserted delta per dictation.
 *)
EXTENDS Naturals

CONSTANTS
    DeferWhileFinishing, \* setEngine defers once recording has stopped
    DeferAfterInsert,    \* setEngine defers once live text was pasted
    GenerationGuard,     \* finish tasks check pipelineGeneration before delivering
    ApplyPendingAtEnd    \* every ending applies the deferred engine

MaxSessions == 3
MaxSwitches == 2

VARIABLES
    state,         \* "idle" | "recording" | "transcribing"
    gen,           \* pipelineGeneration
    session,       \* current dictation number
    insertion,     \* this dictation inserts live text
    loop,          \* liveLoopTask # nil
    inserted,      \* liveInsertedText is not empty
    engine,        \* activeEngine
    pending,       \* pendingEngine (0 = nil)
    switches,
    tasks,         \* finish tasks not yet completed: [gen, session, live]
    staleDelivery, \* a superseded dictation delivered
    duplicatePaste \* a batch transcript was pasted over inserted live text

vars == <<state, gen, session, insertion, loop, inserted, engine, pending,
          switches, tasks, staleDelivery, duplicatePaste>>

Init ==
    /\ state = "idle"
    /\ gen = 0
    /\ session = 0
    /\ insertion = FALSE
    /\ loop = FALSE
    /\ inserted = FALSE
    /\ engine = 0
    /\ pending = 0
    /\ switches = 0
    /\ tasks = {}
    /\ staleDelivery = FALSE
    /\ duplicatePaste = FALSE

ApplyPending ==
    /\ engine' = IF pending # 0 THEN pending ELSE engine
    /\ pending' = 0

StartDictation ==
    /\ state # "recording"
    /\ session < MaxSessions
    /\ state' = "recording"
    /\ gen' = gen + 1
    /\ session' = session + 1
    /\ insertion' \in BOOLEAN
    /\ loop' \in BOOLEAN          \* batch-only engines have no live loop
    /\ inserted' = FALSE
    /\ ApplyPending
    /\ UNCHANGED <<switches, tasks, staleDelivery, duplicatePaste>>

LiveInsertsDelta ==
    /\ state = "recording" /\ loop /\ insertion /\ ~inserted
    /\ inserted' = TRUE
    /\ UNCHANGED <<state, gen, session, insertion, loop, engine, pending, switches, tasks, staleDelivery, duplicatePaste>>

\* setEngine with a different provider.
SwitchEngine ==
    /\ switches < MaxSwitches
    /\ switches' = switches + 1
    /\ IF loop /\ (\/ (DeferWhileFinishing /\ state # "recording")
                   \/ (DeferAfterInsert /\ insertion /\ inserted))
       THEN /\ pending' = switches + 1
            /\ UNCHANGED <<engine, gen, loop>>
       ELSE /\ engine' = switches + 1
            /\ pending' = 0
            /\ gen' = IF loop THEN gen + 1 ELSE gen
            /\ loop' = FALSE
    /\ UNCHANGED <<state, session, insertion, inserted, tasks, staleDelivery, duplicatePaste>>

StopDictation ==
    /\ state = "recording"
    /\ state' = "transcribing"
    /\ gen' = IF loop THEN gen ELSE gen + 1
    /\ tasks' = tasks \cup {[gen |-> gen', session |-> session, live |-> loop /\ insertion]}
    /\ UNCHANGED <<session, insertion, loop, inserted, engine, pending, switches, staleDelivery, duplicatePaste>>

\* Under 0.3 s, or the recorder failed to stop.
AbortRecording ==
    /\ state = "recording"
    /\ state' = "idle"
    /\ gen' = gen + 1
    /\ loop' = FALSE
    /\ inserted' = FALSE
    /\ IF ApplyPendingAtEnd THEN ApplyPending ELSE UNCHANGED <<engine, pending>>
    /\ UNCHANGED <<session, insertion, switches, tasks, staleDelivery, duplicatePaste>>

\* A finish task resumes, successfully or not. Providers may ignore
\* cancellation, so a superseded task still gets here.
FinishTask(t) ==
    /\ t \in tasks
    /\ tasks' = tasks \ {t}
    /\ IF GenerationGuard /\ t.gen # gen
       THEN UNCHANGED <<state, loop, inserted, engine, pending, staleDelivery, duplicatePaste>>
       ELSE /\ state' = "idle"
            /\ loop' = FALSE
            /\ inserted' = FALSE
            /\ staleDelivery' = (staleDelivery \/ t.session # session)
            /\ duplicatePaste' = (duplicatePaste \/ (~t.live /\ t.session = session /\ inserted))
            /\ IF ApplyPendingAtEnd THEN ApplyPending ELSE UNCHANGED <<engine, pending>>
    /\ UNCHANGED <<gen, session, insertion, switches>>

Finish == \E t \in tasks : FinishTask(t)

Done == state = "idle" /\ UNCHANGED vars

Next ==
    \/ StartDictation
    \/ LiveInsertsDelta
    \/ SwitchEngine
    \/ StopDictation
    \/ AbortRecording
    \/ Finish
    \/ Done

\* A superseded dictation never delivers.
NoStaleGenerationDelivery == ~staleDelivery

\* One recording never pastes the same words twice.
NoDuplicatePasteAfterEngineSwitch == ~duplicatePaste

\* While transcribing, some task still owns the job of leaving that state.
NeverStrandedTranscribing ==
    state = "transcribing" => \E t \in tasks : t.gen = gen

\* The engine the user chose is active once nothing is running.
ChosenEngineActiveWhenIdle == state = "idle" => pending = 0

=============================================================================
