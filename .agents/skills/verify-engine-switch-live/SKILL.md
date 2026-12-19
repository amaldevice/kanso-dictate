---
name: verify-engine-switch-live
description: Verify live-to-batch transition safety when `DictationCoordinator.setEngine(_:)` switches providers mid-live-insertion. Use whenever editing `setEngine(_:)`, `stopDictation(forceCommit:)`, or `resetLivePreview()` in `Sources/KansoCore/Coordinator/DictationCoordinator.swift`.
---

# Verify DictationCoordinator Live-to-Batch Engine Switch

Checks whether switching to a different STT provider while live insertion is active can cause the same recording to be pasted twice (once via live deltas, then again as a full batch transcript).

## Properties checked

1. **`NoStaleGenerationDelivery`** — A cancelled live/batch task never delivers after `pipelineGeneration` increments.
   - *Status at sync commit:* **Holds** (generation-guarded).
2. **`NoDuplicatePasteAfterEngineSwitch`** — A single recording never pastes the same dictated words twice across a live → batch fallback.
   - *Harm if broken:* User gets duplicated text pasted into their target document.
   - *Status at sync commit:* **Known finding (fails at sync commit `b9ffeda`)** — `setEngine(_:)` cancels `liveLoopTask` and clears `liveInsertedText`, then `stopDictation()` sees `liveLoopTask == nil` and runs batch transcription on the full WAV recording.

## Coverage record

- **Sync commit:** `b9ffeda`
- **Covered file and functions:**
  - `Sources/KansoCore/Coordinator/DictationCoordinator.swift`:
    - `setEngine(_:)`
    - `startDictation()`
    - `resetLivePreview()`
    - `stopDictation(forceCommit:)`
    - `finishLiveDictation(recording:generation:)`
    - `deliverTranscript(_:engineIdentifier:durationSeconds:generation:)`

## Check if a change touches covered code

```sh
git diff --name-only b9ffeda..HEAD -- Sources/KansoCore/Coordinator/DictationCoordinator.swift
```

## Run the check

Read every result with the `/statechart` skill, passing:

- spec: `.agents/skills/verify-engine-switch-live/EngineSwitchLive.tla`
- config: `.agents/skills/verify-engine-switch-live/EngineSwitchLive.cfg`
- view: `.agents/skills/verify-engine-switch-live/EngineSwitchLive.view.mjs`
- output directory: a new or empty scratch directory outside the repo

## Bounds and what is left out

- Models 1 recording session with live insertion enabled, 1 committed delta, and at most 1 provider switch.
- Does not model clipboard snapshot/restore (covered by `verify-live-insertion-clipboard`).
