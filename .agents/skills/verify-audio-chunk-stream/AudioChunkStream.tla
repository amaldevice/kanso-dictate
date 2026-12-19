---------------------- MODULE AudioChunkStream ----------------------
(*
 * TLA+ model of AudioRecorder.makeChunkStream() and async onTermination callbacks.
 *
 * Maps to:
 *   - Sources/KansoCore/Audio/AudioRecorder.swift
 *       makeChunkStream(chunkSize:), handleChunkConsumerTermination(),
 *       flushAndFinishChunkStream()
 *
 * Bound: up to 2 sequential chunk streams (C1, C2).
 *)
EXTENDS Naturals, Integers

Streams == {1, 2}

VARIABLES
    activeStream,    \* 0 = nil, 1 = C1, 2 = C2 (AudioRecorder.chunkContinuation)
    nextStream,      \* Next stream ID to create (1 -> 2 -> 3)
    pendingTerm,     \* [s \in Streams |-> TRUE iff async onTermination for s is queued]
    bufferHasData,   \* TRUE if chunkBuffer holds unemitted samples
    killedNewStream  \* TRUE if an older stream's onTermination detached a newer stream

vars == <<activeStream, nextStream, pendingTerm, bufferHasData, killedNewStream>>

Init ==
    /\ activeStream = 0
    /\ nextStream = 1
    /\ pendingTerm = [s \in Streams |-> FALSE]
    /\ bufferHasData = FALSE
    /\ killedNewStream = FALSE

(*
 * AudioRecorder.makeChunkStream(chunkSize:)
 * Takes previous = chunkContinuation, clears chunkContinuation and chunkBuffer,
 * calls previous?.finish() (which queues previous's onTermination asynchronously),
 * then installs the new continuation.
 *)
MakeChunkStream ==
    /\ nextStream \in Streams
    /\ LET s == nextStream
           prev == activeStream
       IN /\ pendingTerm' = [x \in Streams |->
              IF x = prev THEN TRUE ELSE pendingTerm[x]]
          /\ activeStream' = s
          /\ nextStream' = s + 1
          /\ bufferHasData' = FALSE
          /\ UNCHANGED killedNewStream

(* Audio tap appends captured samples into chunkBuffer while continuation is non-nil. *)
TapAppendsChunk ==
    /\ activeStream # 0
    /\ bufferHasData = FALSE
    /\ bufferHasData' = TRUE
    /\ UNCHANGED <<activeStream, nextStream, pendingTerm, killedNewStream>>

(* Stop/flush or consumer cancellation finishes the current stream asynchronously. *)
FinishCurrentStream ==
    /\ activeStream # 0
    /\ pendingTerm[activeStream] = FALSE
    /\ pendingTerm' = [pendingTerm EXCEPT ![activeStream] = TRUE]
    /\ activeStream' = 0
    /\ bufferHasData' = FALSE
    /\ UNCHANGED <<nextStream, killedNewStream>>

(*
 * Async AsyncStream.Continuation.onTermination fires
 * handleChunkConsumerTermination(generation:):
 * clears chunkContinuation and chunkBuffer ONLY if the terminating stream's
 * generation still matches chunkStreamGeneration (i.e. activeStream = s).
 *)
RunOnTermination(s) ==
    /\ s \in Streams
    /\ pendingTerm[s] = TRUE
    /\ pendingTerm' = [pendingTerm EXCEPT ![s] = FALSE]
    /\ IF activeStream = s
       THEN /\ activeStream' = 0
            /\ bufferHasData' = FALSE
            /\ UNCHANGED killedNewStream
       ELSE UNCHANGED <<activeStream, bufferHasData, killedNewStream>>
    /\ UNCHANGED nextStream

Done ==
    /\ nextStream = 3
    /\ activeStream = 0
    /\ \A s \in Streams : pendingTerm[s] = FALSE
    /\ UNCHANGED vars

Next ==
    \/ MakeChunkStream
    \/ TapAppendsChunk
    \/ FinishCurrentStream
    \/ RunOnTermination(1)
    \/ RunOnTermination(2)
    \/ Done

TypeOK ==
    /\ activeStream \in {0, 1, 2}
    /\ nextStream \in {1, 2, 3}
    /\ bufferHasData \in BOOLEAN
    /\ killedNewStream \in BOOLEAN

(* Invariant: an older stream's onTermination callback must never detach a newer stream. *)
StaleTerminationNeverKillsActiveStream ==
    ~killedNewStream

=============================================================================
