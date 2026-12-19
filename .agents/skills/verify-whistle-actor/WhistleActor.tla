---------------------- MODULE WhistleActor ----------------------
(*
 * TLA+ model of WhistleTranscriptionActor stream lifecycle and unload reentrancy.
 *
 * Maps to:
 *   - Sources/KansoCore/Engines/WhistleEngine.swift
 *       makeStreamSession(language:keywords:),
 *       processStreamChunk(id:chunk:),
 *       stopStreamSession(id:),
 *       unload()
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
    inUnload,        \* TRUE while unload() is inside await runtime.unloadModels()
    staleStoppedNew, \* TRUE if stopStreamSession(oldID) ever cleared a newer activeID
    unloadRace       \* TRUE if unloadModels() overlapped with an in-flight session.process(chunk:)

vars == <<runtimeLoaded, activeID, nextID, inProcess, inUnload, staleStoppedNew, unloadRace>>

Init ==
    /\ runtimeLoaded = TRUE
    /\ activeID = 0
    /\ nextID = 1
    /\ inProcess = 0
    /\ inUnload = FALSE
    /\ staleStoppedNew = FALSE
    /\ unloadRace = FALSE

(* makeStreamSession succeeds (after passing pendingStreamCreationID check). *)
StartStream ==
    /\ runtimeLoaded = TRUE
    /\ inUnload = FALSE
    /\ nextID \in {1, 2}
    /\ activeID' = nextID
    /\ nextID' = nextID + 1
    /\ UNCHANGED <<runtimeLoaded, inProcess, inUnload, staleStoppedNew, unloadRace>>

(* processStreamChunk(id:chunk:) passes guard activeStreamID == id and awaits native process(). *)
BeginProcessChunk ==
    /\ activeID # 0
    /\ inProcess = 0
    /\ inProcess' = activeID
    /\ unloadRace' = (unloadRace \/ inUnload)
    /\ UNCHANGED <<runtimeLoaded, activeID, nextID, inUnload, staleStoppedNew>>

(* Native session.process(chunk:) finishes and returns to actor. *)
FinishProcessChunk ==
    /\ inProcess # 0
    /\ inProcess' = 0
    /\ UNCHANGED <<runtimeLoaded, activeID, nextID, inUnload, staleStoppedNew, unloadRace>>

(* stopStreamSession(id:) checks activeStreamID == id before clearing activeStreamSession. *)
StopStream(id) ==
    /\ id \in {1, 2}
    /\ activeID # 0
    /\ IF activeID = id
       THEN /\ activeID' = 0
            /\ staleStoppedNew' = staleStoppedNew
       ELSE /\ activeID' = activeID
            /\ staleStoppedNew' = staleStoppedNew
    /\ UNCHANGED <<runtimeLoaded, nextID, inProcess, inUnload, unloadRace>>

(*
 * unload() sets state = .uninitialized, clears activeStreamSession, and awaits
 * runtime.unloadModels() WITHOUT waiting for an in-flight processStreamChunk()
 * (Swift actor reentrancy at await).
 *)
BeginUnload ==
    /\ runtimeLoaded = TRUE
    /\ inUnload = FALSE
    /\ runtimeLoaded' = FALSE
    /\ activeID' = 0
    /\ inUnload' = TRUE
    /\ unloadRace' = (unloadRace \/ (inProcess # 0))
    /\ UNCHANGED <<nextID, inProcess, staleStoppedNew>>

FinishUnload ==
    /\ inUnload = TRUE
    /\ inUnload' = FALSE
    /\ UNCHANGED <<runtimeLoaded, activeID, nextID, inProcess, staleStoppedNew, unloadRace>>

Done ==
    /\ inProcess = 0
    /\ inUnload = FALSE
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
    /\ inUnload \in BOOLEAN

(* Invariant 1: A stale stream handle never stops a newer active stream. *)
StaleHandleNeverStopsNew ==
    ~staleStoppedNew

(* Invariant 2: runtime.unloadModels() never runs concurrently with session.process(chunk:). *)
NoUnloadDuringProcess ==
    ~unloadRace

=============================================================================
