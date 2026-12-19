---
name: verify-live-insertion-clipboard
description: Verify clipboard ownership, focus-loss guarding, and overlapping-session restore safety for Kanso Dictate's live insertion flow (`DictationCoordinator` and `LiveTextInjectorSession`). Use whenever editing `Sources/KansoCore/Coordinator/DictationCoordinator.swift` or `Sources/KansoCore/Injection/TextInjector.swift`, or reviewing changes to live dictation, clipboard snapshot/restore, focus loss, or session teardown.
---

# Verify Live Insertion Clipboard Ownership

This skill runs a TLA+ model check against the clipboard ownership protocol shared by `DictationCoordinator` and `LiveTextInjectorSession` in Kanso Dictate.

## Properties checked

1. **`NeverOverwriteMidSessionCopy`** — Once the user copies new text during an active live-insertion session, neither `append(_:)` nor any delayed `restoreSnapshot(_:to:expectedChangeCount:)` overwrites that copy.
   - *Harm if broken:* User loses data they copied to the clipboard mid-dictation.
   - *Status at sync commit:* **Holds**.
2. **`NeverPasteWrongApp`** — `append(_:)` never stages and pastes text when `frontmostPIDProvider()` no longer matches the session's `targetPID`.
   - *Harm if broken:* Dictated text gets typed into the wrong application.
   - *Status at sync commit:* **Holds**.
3. **`NoTransientDeltaSnapshot`** — A new live-insertion session never snapshots a previous session's transient dictated delta as the user's original clipboard.
   - *Harm if broken:* The next session treats a temporary dictation fragment as the user's real clipboard.
   - *Status at sync commit:* **Known finding (fails at sync commit `b9ffeda`)** — 3-step path: S1 starts, S1 appends `delta1`, S2 starts immediately after `resetLivePreview()` calls fire-and-forget `finish()` (which sleeps `restoreDelayMs = 200` ms instead of restoring synchronously).
4. **`OriginalRestoredWhenIdle`** — When all sessions and pending restore tasks finish and the user did not copy anything mid-session, the clipboard holds the original content, never a leftover transient delta.
   - *Harm if broken:* The user's original clipboard is permanently lost and replaced with `delta1`.
   - *Status at sync commit:* **Known finding (fails at sync commit `b9ffeda`)** — 7-step path, reproduced against unmodified `Sources/KansoCore/Injection/TextInjector.swift`.

## Coverage record

- **Sync commit:** `b9ffeda` (last confirmed commit where this model matches the Swift code)
- **Covered files and functions:**
  - `Sources/KansoCore/Coordinator/DictationCoordinator.swift`:
    - `startDictation()`
    - `resetLivePreview()`
    - `startLiveLoop(engine:stream:generation:)`
    - `applyInsertionResult(_:insertedText:)`
    - `finishLiveInsertion(recording:generation:insertion:)`
  - `Sources/KansoCore/Injection/TextInjector.swift`:
    - `TextInjector.captureSnapshot(from:)`
    - `TextInjector.restoreSnapshot(_:to:expectedChangeCount:)`
    - `TextInjector.stageTransientText(_:)`
    - `TextInjector.beginLiveSession()`
    - `LiveTextInjectorSession.append(_:)`
    - `LiveTextInjectorSession.claimFinish()`
    - `LiveTextInjectorSession.finish()`
    - `LiveTextInjectorSession.finishAndWait()`

Only move the **Sync commit** forward after confirming that every action and guard in `LiveInsertionClipboard.tla` still matches those Swift functions at the new commit.

## Check if a change touches covered code

Run:

```sh
git diff --name-only b9ffeda..HEAD -- \
  Sources/KansoCore/Coordinator/DictationCoordinator.swift \
  Sources/KansoCore/Injection/TextInjector.swift
```

Also inspect working-tree changes with `git diff -- Sources/KansoCore/Coordinator/DictationCoordinator.swift Sources/KansoCore/Injection/TextInjector.swift`. If neither shows changes to the functions listed above, this check does not need to be re-verified against new code.

## Run the check

Run the TLA+ model in `.agents/skills/verify-live-insertion-clipboard/` with the `/statechart` skill, passing:

- spec: `.agents/skills/verify-live-insertion-clipboard/LiveInsertionClipboard.tla`
- config: `.agents/skills/verify-live-insertion-clipboard/LiveInsertionClipboard.cfg`
- view: `.agents/skills/verify-live-insertion-clipboard/LiveInsertionClipboard.view.mjs`
- output directory: a new or empty scratch directory outside the repo (never inside the repo checkout)

Read every result using `/statechart`'s report and chart.

## Bounds and what is left out

- At most **2 sequential sessions** (`S1`, `S2`), **1 committed delta per session**, **at most 1 external mid-session user copy**, and **2 applications** (`appA`, `appB`).
- Does **not** model:
  - `setEngine(_:)` mid-live-insertion (which cancels `liveLoopTask` and falls back to batch transcription of the full recording, potentially duplicating already-inserted deltas).
  - `TextInjector.inject(text:targetApp:)` one-shot batch injection overlapping with a live session's delayed restore (same underlying `restoreDelayMs` race applies).
  - `CGEvent` keystroke synthesis (`postPasteKeystroke()`) or macOS Accessibility permission checks.
  - Non-string pasteboard representations (modeled abstractly as a single content token).
  - History persistence (`HistoryStore`) or `isIncomplete` flag accuracy.

## Telling a real bug from a modeling error

When `/statechart` reports a broken invariant:

1. Walk the shortest bug path step-by-step against the Swift lines listed in the coverage record.
2. Replay the exact sequence against the real `TextInjector` / `LiveTextInjectorSession` code using an isolated `NSPasteboard.withUniqueName()` pasteboard (do **not** invoke `postPasteKeystroke()` in automated repros so synthetic `Cmd+V` does not hit the user's active app).
3. If the real code reproduces the outcome, it is a **real bug** — report it with the counterexample in Swift terms and do not weaken the invariant.
4. If the real code prevents the step (for example, a guard exists in Swift that the model omitted), it is a **modeling error** — tighten the action in `LiveInsertionClipboard.tla` to match the real Swift code and re-run `/statechart`.

## Updating the verification for an intended change

1. Update the actions and comments in `LiveInsertionClipboard.tla` so each indivisible step matches one indivisible step in Swift.
2. Update `LiveInsertionClipboard.view.mjs` only for plain-English state/arrow labels (never weaken invariants to silence a real break).
3. Re-run `/statechart` and confirm that every invariant is checked (none skipped under "Rules not checked").
4. Update the status notes in **Properties checked** above.
5. Update **Sync commit** to the current `git rev-parse --short HEAD` once the model matches the code.
