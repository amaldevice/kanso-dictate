---
name: verify-live-bridge-drain
description: Verify how `PushEventLiveSession.stop()` ends: terminal event, trailing finals, socket close, or timeout. Use whenever editing `stop()`, `waitForDrain(timeout:)`, `isDrainComplete`, or the receive loop in `Sources/KansoCore/Engines/PushEventLiveSession.swift`, or a provider's stop timeout or settle interval.
---

# Verify the live-stream drain

After release, every cloud live provider goes through one wait: for its terminal event, a settle window for trailing finals, a socket close, or the stop timeout.

## Properties checked

Every one holds. Each safeguard is a `CONSTANT`; `mutants/<Safeguard>.<Property>.cfg` turns it off and `scripts/verify-formal-mutants.sh` requires TLC to find that property broken.

1. **`TerminalNeverTimesOut`**: a transcript the provider completed is never reported as a timeout. Broken before: with a 3 s timeout and a 1.5 s settle window (Gemini, ElevenLabs), a terminal event more than 1.5 s after release failed the dictation.
2. **`AbnormalCloseNeverSucceeds`** (#73): a dropped connection is never presented as a complete transcript.
3. **`TrailingFinalsGetFullWindow`** (#76): each trailing final restarts the settle window.
4. **`StopIsBounded`**: `stop()` never waits past the timeout.

## Coverage record

- **Sync commit:** the commit that last changed the model (`git log -1 --format=%h -- .agents/skills/verify-live-bridge-drain/LiveBridgeDrain.tla`); the model was matched to the Swift code in that same commit
- **Covered code:** `Sources/KansoCore/Engines/PushEventLiveSession.swift`: `stop()`, `waitForDrain(timeout:)`, `PushEventBridgeState.isDrainComplete`, the receive loop's close handling.

## Run the check

```sh
bash .agents/skills/verify-live-bridge-drain/run.sh
```

## Bounds and what is left out

- Time in units of 0.5 s, one timeout and settle pair (3 s and 1.5 s), 2 trailing finals.
- A final that arrives after the deadline is lost by design and is not modelled.
- Not modelled: connection setup, pacing, and frame counting. Swift properties in `RegressionPropertyTests.swift` cover those (#55, #72, #74).
