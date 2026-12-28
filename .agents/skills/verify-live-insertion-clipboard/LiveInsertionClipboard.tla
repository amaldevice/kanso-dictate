---------------------- MODULE LiveInsertionClipboard ----------------------
(*
 * TLA+ model of live-insertion clipboard ownership across overlapping
 * DictationCoordinator cycles and LiveTextInjectorSession instances.
 *
 * Maps to:
 *   - Sources/KansoCore/Coordinator/DictationCoordinator.swift
 *       startDictation(), resetLivePreview(), startLiveLoop(),
 *       finishLiveInsertion(), applyInsertionResult()
 *   - Sources/KansoCore/Injection/TextInjector.swift
 *       beginLiveSession(), LiveTextInjectorSession.append(),
 *       claimFinish(), finish(), finishAndWait(), restoreSnapshot()
 *
 *       inject(text:), takeUserClipboard()
 *
 * Bound: 1 one-shot paste, up to 2 sequential sessions (S1, S2), 1 committed delta per session,
 * at most 1 external mid-session user copy, and 2 apps (appA, appB).
 *)
EXTENDS Naturals, Integers

CONSTANT InheritOneShot \* beginLiveSession() takes over a pending inject() restore

Sessions == {1, 2}
Apps == {"appA", "appB"}
Contents == {"original", "userCopy", "delta1", "delta2", "dictated"}

DeltaOf(s) == IF s = 1 THEN "delta1" ELSE "delta2"

VARIABLES
    pbContent,        \* Current NSPasteboard string content
    pbChange,         \* Current NSPasteboard.changeCount (monotonic)
    frontmost,        \* Frontmost app PID ("appA" or "appB")
    userCopied,       \* TRUE after user copies "userCopy" mid-session
    copySession,      \* Session ID during which user copied (0 = none)
    nextSess,         \* Next session ID to begin (1 -> 2 -> 3)
    currentSess,      \* Coordinator's liveInsertionSession (0 = nil, 1, 2)
    sessState,        \* [s \in Sessions |-> "unused" | "active" | "paused" | "finished"]
    sessSnap,         \* [s \in Sessions |-> PasteboardSnapshot captured in beginLiveSession]
    sessInitChange,   \* [s \in Sessions |-> initialChangeCount]
    sessStagedChange, \* [s \in Sessions |-> lastStagedChangeCount (-1 = nil)]
    sessTarget,       \* [s \in Sessions |-> targetPID captured in beginLiveSession]
    pendingRestore,   \* [s \in Sessions |-> TRUE iff delayed restore Task is in flight]
    appended,         \* [s \in Sessions |-> TRUE after its one delta was attempted]
    oneShot,          \* inject(text:): "unused" | "pending" (restore delay running) | "done"
    oneSnap,          \* user clipboard captured by inject()
    oneChange,        \* changeCount of the text inject() staged
    pastedWrongApp,   \* TRUE if append() ever staged while frontmost # targetPID
    clobberedUserCopy \* TRUE if append() or restoreSnapshot() ever overwrote a mid-session user copy

vars == <<pbContent, pbChange, frontmost, userCopied, copySession, nextSess,
          currentSess, sessState, sessSnap, sessInitChange, sessStagedChange,
          sessTarget, pendingRestore, appended, oneShot, oneSnap, oneChange,
          pastedWrongApp, clobberedUserCopy>>

oneVars == <<oneShot, oneSnap, oneChange>>

Init ==
    /\ pbContent = "original"
    /\ pbChange = 0
    /\ frontmost = "appA"
    /\ userCopied = FALSE
    /\ copySession = 0
    /\ nextSess = 1
    /\ currentSess = 0
    /\ sessState = [s \in Sessions |-> "unused"]
    /\ sessSnap = [s \in Sessions |-> "original"]
    /\ sessInitChange = [s \in Sessions |-> 0]
    /\ sessStagedChange = [s \in Sessions |-> -1]
    /\ sessTarget = [s \in Sessions |-> "appA"]
    /\ pendingRestore = [s \in Sessions |-> FALSE]
    /\ appended = [s \in Sessions |-> FALSE]
    /\ oneShot = "unused"
    /\ oneSnap = "original"
    /\ oneChange = -1
    /\ pastedWrongApp = FALSE
    /\ clobberedUserCopy = FALSE

(*
 * DictationCoordinator.startDictation() -> resetLivePreview() -> beginLiveSession()
 * If a previous session is still referenced (either still active/paused or
 * awaiting finishAndWait()'s grace delay), resetLivePreview() calls
 * liveInsertionSession?.finishImmediately(), which uses claimRestore() to
 * restore synchronously (changeCount-guarded) before the new session snapshots.
 *)
StartSession ==
    /\ nextSess \in Sessions
    /\ LET s == nextSess
           prev == currentSess
           prevNeedsRestore == (prev \in Sessions /\ sessState[prev] \in {"active", "paused"} /\ sessStagedChange[prev] # -1)
           dormant == {x \in Sessions : pendingRestore[x] = TRUE /\ sessStagedChange[x] # -1}
           toCheck == IF prevNeedsRestore THEN prev ELSE IF dormant # {} THEN CHOOSE x \in dormant : TRUE ELSE 0
           prevRestores == toCheck \in Sessions /\ pbChange = sessStagedChange[toCheck]
           newContent == IF prevRestores THEN sessSnap[toCheck] ELSE pbContent
           newChange  == IF prevRestores THEN pbChange + 1 ELSE pbChange
           inherits   == InheritOneShot /\ oneShot = "pending" /\ newChange = oneChange
       IN /\ pbContent' = newContent
          /\ pbChange' = newChange
          /\ sessState' = [x \in Sessions |->
              IF x = s THEN "active"
              ELSE IF x = prev /\ sessState[x] \in {"active", "paused"} THEN "finished"
              ELSE sessState[x]]
          /\ pendingRestore' = [x \in Sessions |->
              IF x = prev \/ x = toCheck THEN FALSE ELSE pendingRestore[x]]
          /\ sessSnap' = [sessSnap EXCEPT ![s] = IF inherits THEN oneSnap ELSE newContent]
          /\ sessInitChange' = [sessInitChange EXCEPT ![s] = newChange]
          /\ sessStagedChange' = [sessStagedChange EXCEPT ![s] = IF inherits THEN oneChange ELSE -1]
          /\ oneShot' = IF inherits THEN "done" ELSE oneShot
          /\ sessTarget' = [sessTarget EXCEPT ![s] = frontmost]
          /\ currentSess' = s
          /\ nextSess' = s + 1
          /\ clobberedUserCopy' = (clobberedUserCopy \/ (prevRestores /\ pbContent = "userCopy"))
    /\ UNCHANGED <<frontmost, userCopied, copySession, pastedWrongApp, appended, oneSnap, oneChange>>

(*
 * LiveTextInjectorSession.append(delta)
 * Checks !finished, frontmost == targetPID, and changeCount == expectedChangeCount.
 * If valid, stages transient delta (bumping changeCount) and pastes Cmd+V.
 * Otherwise coordinator pauses insertion (.focusLost or .clipboardChanged).
 *)
AppendDelta(s) ==
    /\ s \in Sessions
    /\ s = currentSess
    /\ sessState[s] = "active"
    /\ ~appended[s]
    /\ appended' = [appended EXCEPT ![s] = TRUE]
    /\ LET expected == IF sessStagedChange[s] # -1 THEN sessStagedChange[s] ELSE sessInitChange[s]
       IN IF frontmost # sessTarget[s] \/ pbChange # expected
          THEN /\ sessState' = [sessState EXCEPT ![s] = "paused"]
               /\ UNCHANGED <<pbContent, pbChange, sessStagedChange,
                              pastedWrongApp, clobberedUserCopy>>
          ELSE /\ pbContent' = DeltaOf(s)
               /\ pbChange' = pbChange + 1
               /\ sessStagedChange' = [sessStagedChange EXCEPT ![s] = pbChange + 1]
               /\ pastedWrongApp' = (pastedWrongApp \/ (frontmost # sessTarget[s]))
               /\ clobberedUserCopy' = (clobberedUserCopy \/ (copySession = s))
               /\ UNCHANGED sessState
    /\ UNCHANGED <<frontmost, userCopied, copySession, nextSess, currentSess,
                   sessSnap, sessInitChange, sessTarget, pendingRestore, oneVars>>

(*
 * LiveTextInjectorSession.finish() / claimFinish() called by coordinator
 * (on stopDictation release, micro-tap, or resetLivePreview).
 * Schedules delayed restore Task only if something was staged.
 *)
FinishSession(s) ==
    /\ s \in Sessions
    /\ s = currentSess
    /\ sessState[s] \in {"active", "paused"}
    /\ sessState' = [sessState EXCEPT ![s] = "finished"]
    /\ pendingRestore' = [pendingRestore EXCEPT ![s] = (sessStagedChange[s] # -1)]
    /\ currentSess' = 0
    /\ UNCHANGED <<pbContent, pbChange, frontmost, userCopied, copySession,
                   nextSess, sessSnap, sessInitChange, sessStagedChange,
                   sessTarget, pastedWrongApp, clobberedUserCopy, appended, oneVars>>

(*
 * The delayed Task spawned by finish() / finishAndWait() executes:
 *   TextInjector.restoreSnapshot(snapshot, to: pasteboard, expectedChangeCount: stagedChangeCount)
 *)
RunScheduledRestore(s) ==
    /\ s \in Sessions
    /\ pendingRestore[s] = TRUE
    /\ pendingRestore' = [pendingRestore EXCEPT ![s] = FALSE]
    /\ IF pbChange = sessStagedChange[s]
       THEN /\ pbContent' = sessSnap[s]
            /\ pbChange' = pbChange + 1
            /\ clobberedUserCopy' = (clobberedUserCopy \/ (pbContent = "userCopy"))
       ELSE UNCHANGED <<pbContent, pbChange, clobberedUserCopy>>
    /\ UNCHANGED <<frontmost, userCopied, copySession, nextSess, currentSess,
                   sessState, sessSnap, sessInitChange, sessStagedChange,
                   sessTarget, pastedWrongApp, appended, oneVars>>

(* A batch dictation pastes with inject(text:); its restore runs after a delay. *)
OneShotInject ==
    /\ oneShot = "unused"
    /\ currentSess = 0
    /\ \A s \in Sessions : ~pendingRestore[s]
    /\ oneShot' = "pending"
    /\ oneSnap' = pbContent
    /\ oneChange' = pbChange + 1
    /\ pbContent' = "dictated"
    /\ pbChange' = pbChange + 1
    /\ UNCHANGED <<frontmost, userCopied, copySession, nextSess, currentSess, sessState,
                   sessSnap, sessInitChange, sessStagedChange, sessTarget, pendingRestore,
                   appended, pastedWrongApp, clobberedUserCopy>>

OneShotRestore ==
    /\ oneShot = "pending"
    /\ oneShot' = "done"
    /\ IF pbChange = oneChange
       THEN pbContent' = oneSnap /\ pbChange' = pbChange + 1
       ELSE UNCHANGED <<pbContent, pbChange>>
    /\ UNCHANGED <<frontmost, userCopied, copySession, nextSess, currentSess, sessState,
                   sessSnap, sessInitChange, sessStagedChange, sessTarget, pendingRestore,
                   appended, oneSnap, oneChange, pastedWrongApp, clobberedUserCopy>>

(* External event: user copies something new onto the pasteboard mid-session. *)
UserCopies ==
    /\ userCopied = FALSE
    /\ currentSess # 0
    /\ pbContent' = "userCopy"
    /\ pbChange' = pbChange + 1
    /\ userCopied' = TRUE
    /\ copySession' = currentSess
    /\ UNCHANGED <<frontmost, nextSess, currentSess, sessState, sessSnap,
                   sessInitChange, sessStagedChange, sessTarget, pendingRestore,
                   pastedWrongApp, clobberedUserCopy, appended, oneVars>>

(* External event: user switches frontmost application. *)
SwitchApp ==
    /\ frontmost = "appA"
    /\ frontmost' = "appB"
    /\ UNCHANGED <<pbContent, pbChange, userCopied, copySession, nextSess,
                   currentSess, sessState, sessSnap, sessInitChange,
                   sessStagedChange, sessTarget, pendingRestore,
                   pastedWrongApp, clobberedUserCopy, appended, oneVars>>

(* Clean terminal state so TLC does not report deadlock when all work is done. *)
Done ==
    /\ currentSess = 0
    /\ oneShot # "pending"
    /\ \A s \in Sessions : pendingRestore[s] = FALSE
    /\ \A s \in Sessions : sessState[s] \in {"unused", "finished"}
    /\ UNCHANGED vars

Next ==
    \/ StartSession
    \/ AppendDelta(1)
    \/ AppendDelta(2)
    \/ FinishSession(1)
    \/ FinishSession(2)
    \/ RunScheduledRestore(1)
    \/ RunScheduledRestore(2)
    \/ OneShotInject
    \/ OneShotRestore
    \/ UserCopies
    \/ SwitchApp
    \/ Done

TypeOK ==
    /\ pbContent \in Contents
    /\ frontmost \in Apps
    /\ userCopied \in BOOLEAN
    /\ currentSess \in {0, 1, 2}

(* Invariant 1: Neither append() nor restoreSnapshot() ever overwrites a mid-session user copy. *)
NeverOverwriteMidSessionCopy ==
    ~clobberedUserCopy

(* Invariant 2: Never paste into a different app than targetPID. *)
NeverPasteWrongApp ==
    ~pastedWrongApp

(* Invariant 3: A session must never snapshot a previous session's transient delta. *)
NoTransientDeltaSnapshot ==
    \A s \in Sessions :
        sessState[s] # "unused" => sessSnap[s] \notin {"delta1", "delta2", "dictated"}

(* Invariant 4: Once all sessions and pending restores finish (and user didn't copy),
 * the clipboard must hold the original content, never a leftover transient delta. *)
OriginalRestoredWhenIdle ==
    (currentSess = 0 /\ oneShot # "pending" /\ \A s \in Sessions : ~pendingRestore[s] /\ ~userCopied)
        => pbContent = "original"

=============================================================================
