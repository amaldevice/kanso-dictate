---
name: verify-engine-switch-live
description: Verify live-to-batch transition safety when `DictationCoordinator.setEngine(_:)` switches providers mid-live-insertion. Use whenever editing `setEngine(_:)`, `stopDictation(forceCommit:)`, or `resetLivePreview()` in `Sources/KansoCore/Coordinator/DictationCoordinator.swift`.
---

# Verify DictationCoordinator Live-to-Batch Engine Switch

Checks whether switching to a different STT provider while live insertion is active can cause the same recording to be pasted twice (once via live deltas, then again as a full batch transcript).

## Properties checked

Every one holds. Each safeguard is a `CONSTANT`; `mutants/<Safeguard>.<Property>.cfg` turns it off and `scripts/verify-formal-mutants.sh` requires TLC to find that property broken.

1. **`NoStaleGenerationDelivery`**: a superseded dictation never delivers. Safeguard: generation checks in the finish tasks.
2. **`NoDuplicatePasteAfterEngineSwitch`**: one recording never pastes the same words twice. Safeguard: `setEngine(_:)` defers once live text was pasted.
3. **`NeverStrandedTranscribing`**: while transcribing, some task still owns leaving that state. Safeguard: `setEngine(_:)` defers once recording has stopped. Broken before: start, stop, switch provider left the app at "Transcribing" and lost the dictation.
4. **`ChosenEngineActiveWhenIdle`**: a deferred switch is applied on every ending.

## Coverage record

- **Sync commit:** the commit that last changed the model (`git log -1 --format=%h -- .agents/skills/verify-engine-switch-live/EngineSwitchLive.tla`); the model was matched to the Swift code in that same commit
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
git diff --name-only "$(git log -1 --format=%h -- .agents/skills/verify-engine-switch-live/EngineSwitchLive.tla)"..HEAD -- Sources/KansoCore/Coordinator/DictationCoordinator.swift
```

## Run the check

Read every result with the `/statechart` skill, passing:

- spec: `.agents/skills/verify-engine-switch-live/EngineSwitchLive.tla`
- config: `.agents/skills/verify-engine-switch-live/EngineSwitchLive.cfg`
- view: `.agents/skills/verify-engine-switch-live/EngineSwitchLive.view.mjs`
- output directory: a new or empty scratch directory outside the repo

## Bounds and what is left out

- Up to 3 dictations (each superseding the last at any point), 2 provider switches, 1 inserted delta per dictation.
- Safety only: it does not prove that a provider eventually answers.
- Does not model clipboard snapshot/restore (covered by `verify-live-insertion-clipboard`).
