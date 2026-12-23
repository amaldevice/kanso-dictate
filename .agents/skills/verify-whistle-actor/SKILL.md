---
name: verify-whistle-actor
description: Verify stream-handle isolation and actor-reentrancy safety between `processStreamChunk(id:chunk:)`, `stopStreamSession(id:)`, and `unload()` in `WhistleTranscriptionActor`. Use whenever editing `Sources/KansoCore/Engines/WhistleEngine.swift`.
---

# Verify WhistleTranscriptionActor

Checks whether Swift actor reentrancy allows `runtime.unloadModels()` to execute concurrently with an in-flight `session.process(chunk:)` call on the native C++ runtime (`libcactus.a`).

## Properties checked

1. **`StaleHandleNeverStopsNew`** — Calling `stopStreamSession(id:)` with an older stream ID never stops a newer active stream.
   - *Status at sync commit:* **Holds** (`activeStreamID == id` guards `stopStreamSession`).
2. **`NoUnloadDuringProcess`** — `runtime.unloadModels()` and `loader(config)` never run concurrently with an in-flight `transcribe(...)`, `session.process(chunk:)`, or `session.stop()` call.
   - *Harm if broken:* Concurrent native C++ access while models are unloading or reloading risks a crash or use-after-free.
   - *Status at sync commit:* **Holds** (`beginLoad` and `unload()` transition state synchronously, detach active stream handles, and call `waitForActiveProcesses()` before stopping the stream, unloading models, or loading the next variant; verified with TLC: 55 states, 157 steps).

## Coverage record

- **Sync commit:** `645c545`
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
git diff --name-only b9ffeda..HEAD -- Sources/KansoCore/Engines/WhistleEngine.swift
```

## Run the check

Read every result with the `/statechart` skill, passing:

- spec: `.agents/skills/verify-whistle-actor/WhistleActor.tla`
- config: `.agents/skills/verify-whistle-actor/WhistleActor.cfg`
- view: `.agents/skills/verify-whistle-actor/WhistleActor.view.mjs`
- output directory: a new or empty scratch directory outside the repo

## Bounds and what is left out

- Models 2 variants (1, 2), 1 ready runtime, up to 2 stream sessions (IDs 1, 2), 1 in-flight native call (`transcribe` / `processStreamChunk` / `stopStreamSession`), and 1 `unload` or variant reload in flight.
- Does not model `initialize(config:)` download/coalescing or `unload()` interrupting an in-flight `.initializing` load (covered by `testWhistleUnloadDuringInFlightLoadWaitsBeforeNextLoad()`).
