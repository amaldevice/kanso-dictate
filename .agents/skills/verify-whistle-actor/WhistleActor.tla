---------------------- MODULE WhistleActor ----------------------
(*
 * Every native Whistle call is one operation that occupies the runtime from
 * its first instruction until it returns. The actor is reentrant while it
 * awaits one, so any other entry point can run in between.
 *
 * Maps to Sources/KansoCore/Engines/WhistleEngine.swift
 *   WhistleTranscriptionActor: transcribe, makeStreamSession,
 *   processStreamChunk, stopStreamSession, unload, exclusively.
 *
 * Bound: 1 loaded runtime, 2 stream creations, 2 process calls,
 * 1 transcribe, 1 unload, 1 stop through a stale handle.
 *)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Gate,            \* native calls go through exclusively
    StopInsideMake,  \* a superseded creation stops its stream in its own section
    GuardStopID      \* stopStreamSession(id:) checks activeStreamID == id

VARIABLES
    loaded,         \* state == .ready
    token,          \* pendingStreamCreationID (0 = nil)
    activeID,       \* activeStreamID (0 = nil)
    nextID,         \* next stream creation
    running,        \* native operations in flight
    queue,          \* nativeWaiters, first come first served
    nativeUnloaded, \* runtime.unloadModels() has returned
    processes,      \* process calls made so far
    transcribed,    \* the one transcribe call was made
    staleStopUsed,  \* the one stale-handle stop was made
    staleStoppedNew \* that stop ended a newer stream

vars == <<loaded, token, activeID, nextID, running, queue, nativeUnloaded,
          processes, transcribed, staleStopUsed, staleStoppedNew>>

\* kind, stream id, creation resumed when it returns (0 = none), and whether it
\* reaches native code (a queued process whose stream is gone throws instead).
Op(k, id, then) == [kind |-> k, id |-> id, then |-> then, real |-> TRUE]
Begin(op, act) == [op EXCEPT !.real = (~Gate \/ op.kind # "process" \/ act = op.id)]

\* Enter `op` given in-flight set r, queue q and activeStreamID act.
Enter(op, r, q, act) ==
    IF ~Gate \/ r = {}
    THEN running' = r \cup {Begin(op, act)} /\ queue' = q
    ELSE running' = r /\ queue' = Append(q, op)

Init ==
    /\ loaded = TRUE
    /\ token = 0
    /\ activeID = 0
    /\ nextID = 1
    /\ running = {}
    /\ queue = <<>>
    /\ nativeUnloaded = FALSE
    /\ processes = 0
    /\ transcribed = FALSE
    /\ staleStopUsed = FALSE
    /\ staleStoppedNew = FALSE

Transcribe ==
    /\ loaded /\ ~transcribed
    /\ transcribed' = TRUE
    /\ Enter(Op("transcribe", 0, 0), running, queue, activeID)
    /\ UNCHANGED <<loaded, token, activeID, nextID, nativeUnloaded, processes, staleStopUsed, staleStoppedNew>>

MakeStream ==
    /\ loaded /\ nextID <= 2
    /\ token' = nextID
    /\ nextID' = nextID + 1
    /\ activeID' = 0
    /\ IF activeID # 0
       THEN Enter(Op("stop", activeID, nextID), running, queue, 0)
       ELSE Enter(Op("make", nextID, 0), running, queue, 0)
    /\ UNCHANGED <<loaded, nativeUnloaded, processes, transcribed, staleStopUsed, staleStoppedNew>>

ProcessChunk ==
    /\ activeID # 0 /\ processes < 2
    /\ ~\E o \in running : o.kind = "process" /\ o.id = activeID
    /\ ~\E i \in 1..Len(queue) : queue[i].kind = "process" /\ queue[i].id = activeID
    /\ processes' = processes + 1
    /\ Enter(Op("process", activeID, 0), running, queue, activeID)
    /\ UNCHANGED <<loaded, token, activeID, nextID, nativeUnloaded, transcribed, staleStopUsed, staleStoppedNew>>

StopStream ==
    /\ activeID # 0
    /\ activeID' = 0
    /\ Enter(Op("stop", activeID, 0), running, queue, 0)
    /\ UNCHANGED <<loaded, token, nextID, nativeUnloaded, processes, transcribed, staleStopUsed, staleStoppedNew>>

\* A superseded dictation still holds handle 1 while stream 2 is active.
StopStaleHandle ==
    /\ activeID = 2 /\ ~staleStopUsed
    /\ staleStopUsed' = TRUE
    /\ IF GuardStopID
       THEN UNCHANGED <<activeID, running, queue, staleStoppedNew>>
       ELSE /\ activeID' = 0
            /\ staleStoppedNew' = TRUE
            /\ Enter(Op("stop", activeID, 0), running, queue, 0)
    /\ UNCHANGED <<loaded, token, nextID, nativeUnloaded, processes, transcribed>>

\* One operation: stops the active stream, then runtime.unloadModels().
Unload ==
    /\ loaded
    /\ loaded' = FALSE
    /\ token' = 0
    /\ activeID' = 0
    /\ Enter(Op("unload", 0, 0), running, queue, 0)
    /\ UNCHANGED <<nextID, nativeUnloaded, processes, transcribed, staleStopUsed, staleStoppedNew>>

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
       /\ nativeUnloaded' = (nativeUnloaded \/ op.kind = "unload")
       /\ IF op.kind = "stop" /\ op.then # 0 /\ token = op.then
          THEN Enter(Op("make", op.then, 0), r, q, act)
          ELSE IF op.kind = "make" /\ ~made /\ ~StopInsideMake
               THEN Enter(Op("stop", op.id, 0), r, q, act)
               ELSE running' = r /\ queue' = q
       /\ UNCHANGED <<loaded, nextID, processes, transcribed, staleStopUsed, staleStoppedNew>>

NativeReturns == \E op \in running : Return(op)

Done == running = {} /\ UNCHANGED vars

Next ==
    \/ Transcribe
    \/ MakeStream
    \/ ProcessChunk
    \/ StopStream
    \/ StopStaleHandle
    \/ Unload
    \/ NativeReturns
    \/ Done

Native == {o \in running : o.real}

\* The Cactus C API keeps global state: two calls at once corrupt it.
NoConcurrentNativeAccess == Cardinality(Native) <= 1

\* Nothing reaches native code once the models are gone.
NoNativeCallAfterUnload == nativeUnloaded => Native = {}

StaleHandleNeverStopsNew == ~staleStoppedNew

\* The gate never strands a caller.
NoStrandedWaiter == queue # <<>> => running # {}

=============================================================================
