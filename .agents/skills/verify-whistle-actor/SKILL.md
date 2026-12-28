---
name: verify-whistle-actor
description: Verify stream-handle isolation and actor-reentrancy safety between `processStreamChunk(id:chunk:)`, `stopStreamSession(id:)`, and `unload()` in `WhistleTranscriptionActor`. Use whenever editing `Sources/KansoCore/Engines/WhistleEngine.swift`.
---

# Verify WhistleTranscriptionActor

Checks whether Swift actor reentrancy allows `runtime.unloadModels()` to execute concurrently with an in-flight `session.process(chunk:)` call on the native C++ runtime (`libcactus.a`).

## Properties checked

Every one holds. Each safeguard is a `CONSTANT`; `mutants/<Safeguard>.<Property>.cfg` turns it off and `scripts/verify-formal-mutants.sh` requires TLC to find that property broken.

1. **`NoConcurrentNativeAccess`**: at most one call is inside the native library, which keeps global state. Safeguards: `exclusively`, and `beginLoad` swapping the runtime inside it. Broken before: actor reentrancy let `transcribe` overlap `process(chunk:)`, stream creation, and stop.
2. **`NoNativeCallAfterUnload`**: no call runs on a runtime after its `unloadModels()`, including across a variant switch. Safeguard: a superseded `makeStreamSession` stops its stream inside its own exclusive section.
3. **`ReadyRuntimeIsLoaded`**: the runtime in `.ready` was never unloaded.
4. **`StaleHandleNeverStopsNew`**: an old stream handle never stops a newer stream.
5. **`NoStrandedWaiter`**: queued callers always have a running call that will release them.

## Coverage record

- **Sync commit:** the commit that last changed the model (`git log -1 --format=%h -- .agents/skills/verify-whistle-actor/WhistleActor.tla`); the model was matched to the Swift code in that same commit
- **Covered file and functions:**
  - `Sources/KansoCore/Engines/WhistleEngine.swift`:
    - `WhistleTranscriptionActor.initialize(config:)`
    - `WhistleTranscriptionActor.beginLoad(config:replacing:)`
    - `WhistleTranscriptionActor.ensureRuntime(for:)`
    - `WhistleTranscriptionActor.transcribe(audioSamples:language:keywords:config:)`
    - `WhistleTranscriptionActor.makeStreamSession(language:keywords:config:)`
    - `WhistleTranscriptionActor.processStreamChunk(id:chunk:)`
    - `WhistleTranscriptionActor.stopStreamSession(id:)`
    - `WhistleTranscriptionActor.unload()`

## Check if a change touches covered code

```sh
git diff --name-only "$(git log -1 --format=%h -- .agents/skills/verify-whistle-actor/WhistleActor.tla)"..HEAD -- Sources/KansoCore/Engines/WhistleEngine.swift
```

## Run the check

Read every result with the `/statechart` skill, passing:

- spec: `.agents/skills/verify-whistle-actor/WhistleActor.tla`
- config: `.agents/skills/verify-whistle-actor/WhistleActor.cfg`
- view: `.agents/skills/verify-whistle-actor/WhistleActor.view.mjs`
- output directory: a new or empty scratch directory outside the repo

## Bounds and what is left out

- 2 runtimes (one load or variant switch, also cancelled by `unload`), 2 stream creations, 2 process calls, 1 `transcribe`, 1 `unload`, 1 stop through a stale handle.
- With the `Gate` mutant, `unload` also overlaps `process`; the old code drained process calls first, so only the other overlaps in that mutant were real.
- Does not model `initialize(config:)` coalescing, a failing load, or a second variant switch.
