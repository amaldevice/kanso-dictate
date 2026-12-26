---------------------- MODULE WhistleActor ----------------------
(*
 * Every native Whistle call is one operation that occupies the runtime from
 * its first instruction until it returns. The actor is reentrant while it
 * awaits one, so any other entry point can run in between.
 *
 * Maps to Sources/KansoCore/Engines/WhistleEngine.swift
 *   WhistleTranscriptionActor: transcribe, makeStreamSession,
 *   processStreamChunk, stopStreamSession, unload, exclusively,
 *   initialize and beginLoad (first load and variant switch).
 *
 * Bound: 2 runtimes (one load or variant switch), 2 stream creations,
 * 2 process calls, 1 transcribe, 1 unload, 1 stop through a stale handle.
 *)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Gate,            \* native calls go through exclusively
    LoadInGate,      \* beginLoad swaps the runtime inside exclusively
    StopInsideMake,  \* a superseded creation stops its stream in its own section
    GuardStopID      \* stopStreamSession(id:) checks activeStreamID == id

VARIABLES
    loaded,         \* state == .ready
    loading,        \* state == .initializing
    loadTask,       \* beginLoad's task: "none", "created" or "entered"
    replaced,       \* runtime that task must unload (0 = none)
    runtime,        \* newest runtime (1, then 2 after a load)
    token,          \* pendingStreamCreationID (0 = nil)
    activeID,       \* activeStreamID (0 = nil)
    nextID,         \* next stream creation
    running,        \* native operations in flight
    queue,          \* nativeWaiters, first come first served
    unloaded,       \* runtimes whose unloadModels() has returned
    unloadUsed,     \* the one unload() was made
    processes,      \* process calls made so far
    transcribed,    \* the one transcribe call was made
    staleStopUsed,  \* the one stale-handle stop was made
    staleStoppedNew \* that stop ended a newer stream

vars == <<loaded, loading, loadTask, replaced, runtime, token, activeID,
          nextID, running, queue, unloaded, unloadUsed,
          processes, transcribed, staleStopUsed, staleStoppedNew>>

loadVars == <<loaded, loading, loadTask, replaced, runtime>>

\* kind, stream id, creation resumed when it returns (0 = none), the runtime it
\* was given on entry, and whether it reaches native code (a queued process
\* whose stream is gone throws instead).
OpOn(k, id, then, rt) ==
    [kind |-> k, id |-> id, then |-> then, rt |-> rt, real |-> TRUE]
Op(k, id, then) == OpOn(k, id, then, runtime)
Begin(op, act) == [op EXCEPT !.real = (~Gate \/ op.kind # "process" \/ act = op.id)]

\* Enter `op` given in-flight set r, queue q and activeStreamID act.
Enter(op, r, q, act) ==
    IF ~Gate \/ r = {}
    THEN running' = r \cup {Begin(op, act)} /\ queue' = q
    ELSE running' = r /\ queue' = Append(q, op)

Init ==
    /\ loaded = TRUE
    /\ loading = FALSE
    /\ loadTask = "none"
    /\ replaced = 0
    /\ runtime = 1
    /\ token = 0
    /\ activeID = 0
    /\ nextID = 1
    /\ running = {}
    /\ queue = <<>>
    /\ unloaded = {}
    /\ unloadUsed = FALSE
    /\ processes = 0
    /\ transcribed = FALSE
    /\ staleStopUsed = FALSE
    /\ staleStoppedNew = FALSE

Transcribe ==
    /\ loaded /\ ~transcribed
    /\ transcribed' = TRUE
    /\ Enter(Op("transcribe", 0, 0), running, queue, activeID)
    /\ UNCHANGED <<loadVars, token, activeID, nextID, unloaded, unloadUsed, processes, staleStopUsed, staleStoppedNew>>

MakeStream ==
    /\ loaded /\ nextID <= 2
    /\ token' = nextID
    /\ nextID' = nextID + 1
    /\ activeID' = 0
    /\ IF activeID # 0
       THEN Enter(Op("stop", activeID, nextID), running, queue, 0)
       ELSE Enter(Op("make", nextID, 0), running, queue, 0)
    /\ UNCHANGED <<loadVars, unloaded, unloadUsed, processes, transcribed, staleStopUsed, staleStoppedNew>>

ProcessChunk ==
    /\ activeID # 0 /\ processes < 2
    /\ ~\E o \in running : o.kind = "process" /\ o.id = activeID
    /\ ~\E i \in 1..Len(queue) : queue[i].kind = "process" /\ queue[i].id = activeID
    /\ processes' = processes + 1
    /\ Enter(Op("process", activeID, 0), running, queue, activeID)
    /\ UNCHANGED <<loadVars, token, activeID, nextID, unloaded, unloadUsed, transcribed, staleStopUsed, staleStoppedNew>>

StopStream ==
    /\ activeID # 0
    /\ activeID' = 0
    /\ Enter(Op("stop", activeID, 0), running, queue, 0)
    /\ UNCHANGED <<loadVars, token, nextID, unloaded, unloadUsed, processes, transcribed, staleStopUsed, staleStoppedNew>>

\* A superseded dictation still holds handle 1 while stream 2 is active.
StopStaleHandle ==
    /\ activeID = 2 /\ ~staleStopUsed
    /\ staleStopUsed' = TRUE
    /\ IF GuardStopID
       THEN UNCHANGED <<activeID, running, queue, staleStoppedNew>>
       ELSE /\ activeID' = 0
            /\ staleStoppedNew' = TRUE
            /\ Enter(Op("stop", activeID, 0), running, queue, 0)
    /\ UNCHANGED <<loadVars, token, nextID, unloaded, unloadUsed, processes, transcribed>>

\* One operation: stops the active stream, then runtime.unloadModels().
Unload ==
    /\ loaded /\ ~unloadUsed
    /\ unloadUsed' = TRUE
    /\ loaded' = FALSE
    /\ token' = 0
    /\ activeID' = 0
    /\ Enter(Op("unload", 0, 0), running, queue, 0)
    /\ UNCHANGED <<loading, loadTask, replaced, runtime, nextID, unloaded, processes, transcribed, staleStopUsed, staleStoppedNew>>

\* unload() while loading only marks the load as cancelled and waits for it.
UnloadWhileLoading ==
    /\ loading /\ ~unloadUsed
    /\ unloadUsed' = TRUE
    /\ loading' = FALSE
    /\ token' = 0
    /\ UNCHANGED <<loaded, loadTask, replaced, runtime, activeID, nextID, running, queue, unloaded, processes, transcribed, staleStopUsed, staleStoppedNew>>

\* A variant switch, or a load after unload(). State changes at once; the task
\* that swaps the runtime starts later.
BeginLoad ==
    /\ loadTask = "none"
    /\ loaded' = FALSE
    /\ loading' = TRUE
    /\ loadTask' = "created"
    /\ replaced' = IF loaded THEN runtime ELSE 0
    /\ token' = 0
    /\ activeID' = 0
    /\ UNCHANGED <<runtime, nextID, running, queue, unloaded, unloadUsed, processes, transcribed, staleStopUsed, staleStoppedNew>>

\* One operation: stops the old stream, unloads the old runtime, loads the new.
LoadTaskStarts ==
    /\ loadTask = "created"
    /\ loadTask' = "entered"
    /\ LET op == OpOn("load", 0, 0, runtime + 1)
       IN IF LoadInGate
          THEN Enter(op, running, queue, activeID)
          ELSE running' = running \cup {op} /\ queue' = queue
    /\ UNCHANGED <<loaded, loading, replaced, runtime, token, activeID, nextID, unloaded, unloadUsed, processes, transcribed, staleStopUsed, staleStoppedNew>>

\* A native call returns: the next waiter is handed the runtime, then the
\* caller continues (and may enter its follow-up call behind the queue).
Return(op) ==
    LET made == op.kind = "make" /\ token = op.id
        act  == IF made THEN op.id ELSE activeID
        left == running \ {op}
        hand == Gate /\ queue # <<>>
        r    == IF hand THEN left \cup {Begin(Head(queue), act)} ELSE left
        q    == IF hand THEN Tail(queue) ELSE queue
    IN /\ op \in running
       /\ activeID' = act
       /\ token' = IF made THEN 0 ELSE token
       /\ unloaded' = unloaded \cup
              (CASE op.kind = "unload" -> {op.rt}
                 [] op.kind = "load" ->
                      ({replaced} \ {0}) \cup (IF loading THEN {} ELSE {op.rt})
                 [] OTHER -> {})
       /\ IF op.kind = "load" /\ loading
          THEN loaded' = TRUE /\ loading' = FALSE /\ runtime' = op.rt
          ELSE UNCHANGED <<loaded, loading, runtime>>
       /\ IF op.kind = "stop" /\ op.then # 0 /\ token = op.then
          THEN Enter(OpOn("make", op.then, 0, op.rt), r, q, act)
          ELSE IF op.kind = "make" /\ ~made /\ ~StopInsideMake
               THEN Enter(OpOn("stop", op.id, 0, op.rt), r, q, act)
               ELSE running' = r /\ queue' = q
       /\ UNCHANGED <<loadTask, replaced, nextID, unloadUsed, processes, transcribed, staleStopUsed, staleStoppedNew>>

NativeReturns == \E op \in running : Return(op)

Done == running = {} /\ loadTask # "created" /\ UNCHANGED vars

Next ==
    \/ Transcribe
    \/ MakeStream
    \/ ProcessChunk
    \/ StopStream
    \/ StopStaleHandle
    \/ Unload
    \/ UnloadWhileLoading
    \/ BeginLoad
    \/ LoadTaskStarts
    \/ NativeReturns
    \/ Done

Native == {o \in running : o.real}

\* The Cactus C API keeps global state: two calls at once corrupt it.
NoConcurrentNativeAccess == Cardinality(Native) <= 1

\* No call runs on a runtime whose models are gone.
NoNativeCallAfterUnload == \A o \in Native : o.rt \notin unloaded

\* The runtime handed to callers is never one that was unloaded.
ReadyRuntimeIsLoaded == loaded => runtime \notin unloaded

StaleHandleNeverStopsNew == ~staleStoppedNew

\* The gate never strands a caller.
NoStrandedWaiter == queue # <<>> => running # {}

=============================================================================
