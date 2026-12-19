---
name: verify-audio-chunk-stream
description: Verify chunk-stream continuation ownership and async `onTermination` safety in `AudioRecorder`. Use whenever editing `Sources/KansoCore/Audio/AudioRecorder.swift`, especially `makeChunkStream(chunkSize:)`, `handleChunkConsumerTermination()`, or `flushAndFinishChunkStream()`.
---

# Verify AudioRecorder Chunk Stream

Checks whether a stale `AsyncStream.Continuation.onTermination` callback from a previous dictation session can detach the active chunk stream of a newer session.

## Properties checked

1. **`StaleTerminationNeverKillsActiveStream`** — An older stream's async `onTermination` callback never clears `chunkContinuation` or `chunkBuffer` while a newer stream is installed.
   - *Harm if broken:* Live preview / live insertion for the new dictation silently stops receiving audio chunks even though recording continues.
   - *Status at sync commit:* **Known finding (fails at sync commit `b9ffeda`)** — `makeChunkStream()` calls `previous?.finish()` then installs the new `chunkContinuation`, and `handleChunkConsumerTermination()` clears `chunkContinuation` unconditionally without checking continuation identity or a generation token.

## Coverage record

- **Sync commit:** `b9ffeda`
- **Covered file and functions:**
  - `Sources/KansoCore/Audio/AudioRecorder.swift`:
    - `makeChunkStream(chunkSize:)`
    - `handleChunkConsumerTermination()`
    - `flushAndFinishChunkStream()`

## Check if a change touches covered code

```sh
git diff --name-only b9ffeda..HEAD -- Sources/KansoCore/Audio/AudioRecorder.swift
```

## Run the check

Read every result with the `/statechart` skill, passing:

- spec: `.agents/skills/verify-audio-chunk-stream/AudioChunkStream.tla`
- config: `.agents/skills/verify-audio-chunk-stream/AudioChunkStream.cfg`
- view: `.agents/skills/verify-audio-chunk-stream/AudioChunkStream.view.mjs`
- output directory: a new or empty scratch directory outside the repo

## Bounds and what is left out

- Models at most **2 sequential streams** (`C1`, `C2`), a boolean buffer flag, and async `onTermination` delivery.
- Does not model audio sample values, `AVAudioConverter`, or `startRecording()` / `stopRecording()` error paths.
