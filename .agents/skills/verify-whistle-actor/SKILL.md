---
name: verify-whistle-actor
description: Verify stream-handle isolation and actor-reentrancy safety between `processStreamChunk(id:chunk:)`, `stopStreamSession(id:)`, and `unload()` in `WhistleTranscriptionActor`. Use whenever editing `Sources/KansoCore/Engines/WhistleEngine.swift`.
---

# Verify WhistleTranscriptionActor

Checks whether Swift actor reentrancy allows `runtime.unloadModels()` to execute concurrently with an in-flight `session.process(chunk:)` call on the native C++ runtime (`libcactus.a`).

## Properties checked

1. **`StaleHandleNeverStopsNew`** — Calling `stopStreamSession(id:)` with an older stream ID never stops a newer active stream.
   - *Status at sync commit:* **Holds** (`activeStreamID == id` guards `stopStreamSession`).
2. **`NoUnloadDuringProcess`** — `runtime.unloadModels()` never runs concurrently with an in-flight `session.process(chunk:)`.
   - *Harm if broken:* Concurrent native C++ access while models are unloading risks a crash or use-after-free.
   - *Status at sync commit:* **Known finding (fails at sync commit `b9ffeda`)** — `processStreamChunk` suspends at `try await session.process(chunk: chunk)`, allowing `unload()` to reenter the actor and call `await runtime.unloadModels()` without waiting for the in-flight call.

## Coverage record

- **Sync commit:** `b9ffeda`
- **Covered file and functions:**
  - `Sources/KansoCore/Engines/WhistleEngine.swift`:
    - `WhistleTranscriptionActor.makeStreamSession(language:keywords:)`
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

- Models 1 ready runtime, up to 2 stream sessions, 1 in-flight `processStreamChunk`, and 1 `unload`.
- Does not model `initialize(config:)` download/coalescing or `transcribe(...)` reentrancy against `unload()`.
