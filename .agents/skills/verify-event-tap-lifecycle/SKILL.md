---
name: verify-event-tap-lifecycle
description: Verify `EventTapManager` lifecycle transitions, stuck-key reset on `stop()`, and unlocked `onLifecycleStateChange` observer ordering. Use whenever editing `Sources/KansoCore/Hotkey/EventTapManager.swift`.
---

# Verify EventTapManager Lifecycle

Checks whether `EventTapManager` resets pressed key state on `stop()` and whether unlocked `onLifecycleStateChange` callbacks can deliver out-of-order lifecycle notifications.

## Properties checked

1. **`KeyReleasedWhenStopped`** — Whenever `lifecycleState == .stopped`, `keyPressState == .released` (no stuck key-down).
   - *Status at sync commit:* **Holds**.
2. **`ObserverMatchesLifecycleWhenQuiescent`** — Once all in-flight `onLifecycleStateChange` callbacks complete, the observer's last seen state equals the manager's actual `lifecycleState`.
   - *Harm if broken:* UI or `HotkeyService` can display a stale `.starting`/`.running` status even though the tap is actually `.stopped`.
   - *Status at sync commit:* **Holds** (`enqueueLifecycleLocked(_:)` and `drainLifecycleQueue()` serialize notifications in FIFO transition order outside `lock`).

3. **`NoMissedRelease`** — A working tap never believes a released key is still held.
   - *Harm if broken:* in hold mode the microphone keeps recording after release.
   - *Status:* **Holds**. Safeguard `ResyncOnReenable`: `processTapDisabled()` re-reads the keyboard. Broken before; `scripts/verify-formal-mutants.sh` turns it off and requires this property to break.

## Coverage record

- **Sync commit:** the commit that last changed the model (`git log -1 --format=%h -- .agents/skills/verify-event-tap-lifecycle/EventTapLifecycle.tla`); the model was matched to the Swift code in that same commit
- **Covered file and functions:**
  - `Sources/KansoCore/Hotkey/EventTapManager.swift`:
    - `startInternal(expectedWaitingGeneration:)`
    - `stop()`
    - `runWorker(session:generation:)`
    - `processFlagsChanged(keyCode:flags:)`
    - `processTapDisabled()`

## Check if a change touches covered code

```sh
git diff --name-only "$(git log -1 --format=%h -- .agents/skills/verify-event-tap-lifecycle/EventTapLifecycle.tla)"..HEAD -- Sources/KansoCore/Hotkey/EventTapManager.swift
```

## Run the check

Read every result with the `/statechart` skill, passing:

- spec: `.agents/skills/verify-event-tap-lifecycle/EventTapLifecycle.tla`
- config: `.agents/skills/verify-event-tap-lifecycle/EventTapLifecycle.cfg`
- view: `.agents/skills/verify-event-tap-lifecycle/EventTapLifecycle.view.mjs`
- output directory: a new or empty scratch directory outside the repo

## Bounds and what is left out

- Models 1 `start()` → `stop()` cycle (with optional worker attach), any number of key presses, and any number of tap outages.
- A key pressed *during* an outage is not picked up; the user presses again.
- Does not model `retryPermissionCheck(expectedGeneration:)`.
