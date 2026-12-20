---------------------- MODULE WhistleActor ----------------------
(*
 * TLA+ model of WhistleTranscriptionActor stream lifecycle and unload reentrancy.
 *
 * Maps to:
 *   - Sources/KansoCore/Engines/WhistleEngine.swift
 *       makeStreamSession(language:keywords:),
 *       processStreamChunk(id:chunk:),
 *       stopStreamSession(id:),
 *       unload(),
 *       beginProcessCall(), endProcessCall(), waitForActiveProcesses()
 *
 * Bound: 1 ready runtime, up to 2 stream sessions (IDs 1, 2),
 * 1 in-flight processStreamChunk call, and 1 unload call.
 *)
EXTENDS Naturals, Integers

VARIABLES
    runtimeLoaded,   \* TRUE while state == .ready(runtime)
    activeID,        \* activeStreamID (0 = nil, 1, 2)
    nextID,          \* Next stream ID (1 -> 2 -> 3)
    inProcess,       \* 0 = none, else stream ID currently inside await session.process(chunk:)
    drainWaiting,    \* TRUE while unload() awaits waitForActiveProcesses()
    inUnload,        \* TRUE while unload() is inside await runtime.unloadModels()
    staleStoppedNew, \* TRUE if stopStreamSession(oldID) ever cleared a newer activeID
    unloadRace       \* TRUE if unloadModels() overlapped with an in-flight session.process(chunk:)

vars == <<runtimeLoaded, activeID, nextID, inProcess, drainWaiting, inUnload, staleStoppedNew, unloadRace>>

Init ==
    /\ runtimeLoaded = TRUE
    /\ activeID = 0
    /\ nextID = 1
    /\ inProcess = 0
    /\ drainWaiting = FALSE
    /\ inUnload = FALSE
    /\ staleStoppedNew = FALSE
    /\ unloadRace = FALSE

(* makeStreamSession succeeds (after passing pendingStreamCreationID check). *)
StartStream ==
    /\ runtimeLoaded = TRUE
    /\ ~drainWaiting
    /\ ~inUnload
    /\ nextID \in {1, 2}
    /\ activeID' = nextID
    /\ nextID' = nextID + 1
    /\ UNCHANGED <<runtimeLoaded, inProcess, drainWaiting, inUnload, staleStoppedNew, unloadRace>>

(* processStreamChunk(id:chunk:) passes activeStreamID == id, calls beginProcessCall(), and awaits process(). *)
BeginProcessChunk ==
    /\ activeID # 0
    /\ inProcess = 0
    /\ inProcess' = activeID
    /\ unloadRace' = (unloadRace \/ inUnload)
    /\ UNCHANGED <<runtimeLoaded, activeID, nextID, drainWaiting, inUnload, staleStoppedNew>>

(* Native session.process(chunk:) finishes and calls endProcessCall(), resuming drainWaiters. *)
FinishProcessChunk ==
    /\ inProcess # 0
    /\ inProcess' = 0
    /\ IF drainWaiting
       THEN /\ drainWaiting' = FALSE
            /\ inUnload' = TRUE
       ELSE UNCHANGED <<drainWaiting, inUnload>>
    /\ UNCHANGED <<runtimeLoaded, activeID, nextID, staleStoppedNew, unloadRace>>

(* stopStreamSession(id:) checks activeStreamID == id before clearing activeStreamSession. *)
StopStream(id) ==
    /\ id \in {1, 2}
    /\ activeID # 0
    /\ IF activeID = id
       THEN /\ activeID' = 0
            /\ staleStoppedNew' = staleStoppedNew
       ELSE /\ activeID' = activeID
            /\ staleStoppedNew' = staleStoppedNew
    /\ UNCHANGED <<runtimeLoaded, nextID, inProcess, drainWaiting, inUnload, unloadRace>>

(*
 * unload() sets state = .uninitialized, clears activeStreamSession, and calls
 * waitForActiveProcesses() before stopping the stream or calling runtime.unloadModels().
 *)
BeginUnload ==
    /\ runtimeLoaded = TRUE
    /\ ~drainWaiting
    /\ ~inUnload
    /\ runtimeLoaded' = FALSE
    /\ activeID' = 0
    /\ IF inProcess # 0
       THEN /\ drainWaiting' = TRUE
            /\ inUnload' = FALSE
       ELSE /\ drainWaiting' = FALSE
            /\ inUnload' = TRUE
    /\ UNCHANGED <<nextID, inProcess, staleStoppedNew, unloadRace>>

FinishUnload ==
    /\ inUnload = TRUE
    /\ inUnload' = FALSE
    /\ UNCHANGED <<runtimeLoaded, activeID, nextID, inProcess, drainWaiting, staleStoppedNew, unloadRace>>

Done ==
    /\ inProcess = 0
    /\ ~drainWaiting
    /\ ~inUnload
    /\ activeID = 0
    /\ (runtimeLoaded = FALSE \/ nextID = 3)
    /\ UNCHANGED vars

Next ==
    \/ StartStream
    \/ BeginProcessChunk
    \/ FinishProcessChunk
    \/ StopStream(1)
    \/ StopStream(2)
    \/ BeginUnload
    \/ FinishUnload
    \/ Done

TypeOK ==
    /\ runtimeLoaded \in BOOLEAN
    /\ activeID \in {0, 1, 2}
    /\ inProcess \in {0, 1, 2}
    /\ drainWaiting \in BOOLEAN
    /\ inUnload \in BOOLEAN

(* Invariant 1: A stale stream handle never stops a newer active stream. *)
StaleHandleNeverStopsNew ==
    ~staleStoppedNew

(* Invariant 2: runtime.unloadModels() never runs concurrently with session.process(chunk:). *)
NoUnloadDuringProcess ==
    ~unloadRace

=============================================================================
