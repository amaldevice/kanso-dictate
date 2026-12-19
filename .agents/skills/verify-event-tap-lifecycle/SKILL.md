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
   - *Status at sync commit:* **Known finding (fails at sync commit `b9ffeda`)** — `start()`, `runWorker()`, and `stop()` invoke `observer?(...)` after `lock.unlock()`, so callbacks can interleave out of order.

## Coverage record

- **Sync commit:** `b9ffeda`
- **Covered file and functions:**
  - `Sources/KansoCore/Hotkey/EventTapManager.swift`:
    - `startInternal(expectedWaitingGeneration:)`
    - `stop()`
    - `runWorker(session:generation:)`
    - `processFlagsChanged(keyCode:flags:)`

## Check if a change touches covered code

```sh
git diff --name-only b9ffeda..HEAD -- Sources/KansoCore/Hotkey/EventTapManager.swift
```

## Run the check

Read every result with the `/statechart` skill, passing:

- spec: `.agents/skills/verify-event-tap-lifecycle/EventTapLifecycle.tla`
- config: `.agents/skills/verify-event-tap-lifecycle/EventTapLifecycle.cfg`
- view: `.agents/skills/verify-event-tap-lifecycle/EventTapLifecycle.view.mjs`
- output directory: a new or empty scratch directory outside the repo

## Bounds and what is left out

- Models 1 `start()` → `stop()` cycle (with optional worker attach) and 1 key press.
- Does not model `retryPermissionCheck(expectedGeneration:)`, `processTapDisabled()`, or `resyncModifierState()`.
