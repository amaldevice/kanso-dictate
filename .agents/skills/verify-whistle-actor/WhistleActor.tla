---------------------- MODULE WhistleActor ----------------------
(*
 * TLA+ model of WhistleTranscriptionActor stream lifecycle and unload reentrancy.
 *
 * Maps to:
 *   - Sources/KansoCore/Engines/WhistleEngine.swift
 *       initialize(config:), beginLoad(config:replacing:),
 *       ensureRuntime(for:), transcribe(audioSamples:language:keywords:config:),
 *       makeStreamSession(language:keywords:config:),
 *       processStreamChunk(id:chunk:),
 *       stopStreamSession(id:),
 *       unload(),
 *       beginProcessCall(), endProcessCall(), waitForActiveProcesses()
 *
 * Bound: 2 variants (1, 2), up to 2 stream sessions (IDs 1, 2),
 * 1 in-flight native call (transcribe / processStreamChunk / stopStreamSession),
 * and 1 unload or variant reload in flight.
 *)
EXTENDS Naturals, Integers

VARIABLES
    runtimeLoaded,   \* TRUE while state == .ready(variant, runtime)
    loadedVariant,   \* 0 = none, 1 or 2 when ready
    loadingVariant,  \* 0 = none, 1 or 2 while initializing/reloading
    activeID,        \* activeStreamID (0 = nil, 1, 2)
    nextID,          \* Next stream ID (1 -> 2 -> 3)
    inProcess,       \* 0 = none, 1 = transcribe, 2 = stream chunk/stop
    drainWaiting,    \* TRUE while reload/unload awaits waitForActiveProcesses()
    inUnload,        \* TRUE while unload() or reload is inside unloadModels() / loader()
    staleStoppedNew, \* TRUE if stopStreamSession(oldID) ever cleared a newer activeID
    unloadRace       \* TRUE if unloadModels()/loader() overlapped with an in-flight native call

vars == <<runtimeLoaded, loadedVariant, loadingVariant, activeID, nextID, inProcess, drainWaiting, inUnload, staleStoppedNew, unloadRace>>

Init ==
    /\ runtimeLoaded = TRUE
    /\ loadedVariant = 1
    /\ loadingVariant = 0
    /\ activeID = 0
    /\ nextID = 1
    /\ inProcess = 0
    /\ drainWaiting = FALSE
    /\ inUnload = FALSE
    /\ staleStoppedNew = FALSE
    /\ unloadRace = FALSE

(* makeStreamSession succeeds (after passing ensureRuntime and pendingStreamCreationID check). *)
StartStream ==
    /\ runtimeLoaded = TRUE
    /\ loadingVariant = 0
    /\ ~drainWaiting
    /\ ~inUnload
    /\ nextID \in {1, 2}
    /\ activeID' = nextID
    /\ nextID' = nextID + 1
    /\ UNCHANGED <<runtimeLoaded, loadedVariant, loadingVariant, inProcess, drainWaiting, inUnload, staleStoppedNew, unloadRace>>

(* transcribe() passes ensureRuntime(for:), calls beginProcessCall(), and awaits runtime.transcribe(). *)
BeginTranscribe ==
    /\ runtimeLoaded = TRUE
    /\ loadingVariant = 0
    /\ inProcess = 0
    /\ inProcess' = 1
    /\ unloadRace' = (unloadRace \/ inUnload)
    /\ UNCHANGED <<runtimeLoaded, loadedVariant, loadingVariant, activeID, nextID, drainWaiting, inUnload, staleStoppedNew>>

(* processStreamChunk(id:chunk:) passes activeStreamID == id, calls beginProcessCall(), and awaits process(). *)
BeginProcessChunk ==
    /\ activeID # 0
    /\ inProcess = 0
    /\ inProcess' = 2
    /\ unloadRace' = (unloadRace \/ inUnload)
    /\ UNCHANGED <<runtimeLoaded, loadedVariant, loadingVariant, activeID, nextID, drainWaiting, inUnload, staleStoppedNew>>

(* Native transcribe/process/stop finishes and calls endProcessCall(), resuming drainWaiters. *)
FinishProcessCall ==
    /\ inProcess # 0
    /\ inProcess' = 0
    /\ IF drainWaiting
       THEN /\ drainWaiting' = FALSE
            /\ inUnload' = TRUE
       ELSE UNCHANGED <<drainWaiting, inUnload>>
    /\ UNCHANGED <<runtimeLoaded, loadedVariant, loadingVariant, activeID, nextID, staleStoppedNew, unloadRace>>

(* stopStreamSession(id:) checks activeStreamID == id before clearing activeStreamSession. *)
StopStream(id) ==
    /\ id \in {1, 2}
    /\ activeID # 0
    /\ IF activeID = id
       THEN /\ activeID' = 0
            /\ staleStoppedNew' = staleStoppedNew
       ELSE /\ activeID' = activeID
            /\ staleStoppedNew' = staleStoppedNew
    /\ UNCHANGED <<runtimeLoaded, loadedVariant, loadingVariant, nextID, inProcess, drainWaiting, inUnload, unloadRace>>

(*
 * beginLoad(config:replacing:) transitions state to .initializing synchronously,
 * clears activeStreamSession, and waits for active native calls before unloading
 * the previous runtime and invoking loader(config).
 *)
BeginVariantReload(v) ==
    /\ v \in {1, 2}
    /\ runtimeLoaded = TRUE
    /\ loadedVariant # v
    /\ loadingVariant = 0
    /\ ~drainWaiting
    /\ ~inUnload
    /\ runtimeLoaded' = FALSE
    /\ loadedVariant' = 0
    /\ loadingVariant' = v
    /\ activeID' = 0
    /\ IF inProcess # 0
       THEN /\ drainWaiting' = TRUE
            /\ inUnload' = FALSE
       ELSE /\ drainWaiting' = FALSE
            /\ inUnload' = TRUE
    /\ UNCHANGED <<nextID, inProcess, staleStoppedNew, unloadRace>>

FinishVariantReload ==
    /\ inUnload = TRUE
    /\ loadingVariant # 0
    /\ inUnload' = FALSE
    /\ runtimeLoaded' = TRUE
    /\ loadedVariant' = loadingVariant
    /\ loadingVariant' = 0
    /\ UNCHANGED <<activeID, nextID, inProcess, drainWaiting, staleStoppedNew, unloadRace>>

(*
 * unload() sets state = .uninitialized, clears activeStreamSession, and calls
 * waitForActiveProcesses() before stopping the stream or calling runtime.unloadModels().
 *)
BeginUnload ==
    /\ runtimeLoaded = TRUE
    /\ loadingVariant = 0
    /\ ~drainWaiting
    /\ ~inUnload
    /\ runtimeLoaded' = FALSE
    /\ loadedVariant' = 0
    /\ activeID' = 0
    /\ IF inProcess # 0
       THEN /\ drainWaiting' = TRUE
            /\ inUnload' = FALSE
       ELSE /\ drainWaiting' = FALSE
            /\ inUnload' = TRUE
    /\ UNCHANGED <<loadingVariant, nextID, inProcess, staleStoppedNew, unloadRace>>

FinishUnload ==
    /\ inUnload = TRUE
    /\ loadingVariant = 0
    /\ inUnload' = FALSE
    /\ UNCHANGED <<runtimeLoaded, loadedVariant, loadingVariant, activeID, nextID, inProcess, drainWaiting, staleStoppedNew, unloadRace>>

Done ==
    /\ inProcess = 0
    /\ ~drainWaiting
    /\ ~inUnload
    /\ loadingVariant = 0
    /\ activeID = 0
    /\ (runtimeLoaded = FALSE \/ nextID = 3)
    /\ UNCHANGED vars

Next ==
    \/ StartStream
    \/ BeginTranscribe
    \/ BeginProcessChunk
    \/ FinishProcessCall
    \/ StopStream(1)
    \/ StopStream(2)
    \/ BeginVariantReload(1)
    \/ BeginVariantReload(2)
    \/ FinishVariantReload
    \/ BeginUnload
    \/ FinishUnload
    \/ Done

TypeOK ==
    /\ runtimeLoaded \in BOOLEAN
    /\ loadedVariant \in {0, 1, 2}
    /\ loadingVariant \in {0, 1, 2}
    /\ activeID \in {0, 1, 2}
    /\ inProcess \in {0, 1, 2}
    /\ drainWaiting \in BOOLEAN
    /\ inUnload \in BOOLEAN

(* Invariant 1: A stale stream handle never stops a newer active stream. *)
StaleHandleNeverStopsNew ==
    ~staleStoppedNew

(* Invariant 2: unloadModels()/loader() never run concurrently with transcribe/process/stop. *)
NoUnloadDuringProcess ==
    ~unloadRace

=============================================================================
