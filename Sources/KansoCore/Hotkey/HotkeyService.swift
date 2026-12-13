import Foundation
import Combine

/// A physical trigger transition as delivered by `EventTapManager`.
public enum TriggerKeyEvent: Sendable, Equatable {
    case keyDown
    case keyUp
}

/// What the coordinator should do for one trigger event.
public enum TriggerAction: Sendable, Equatable {
    case startDictation
    case stopDictation
    case ignore
}

/// Pure decision seam mapping trigger events to coordinator actions.
///
/// - Hold: key-down starts (unless already recording), key-up stops.
/// - Toggle: key-down toggles start/stop by current state; key-up is ignored.
/// This function is the single source of truth for both modes so the behavior
/// is unit-testable without a live event tap. Toggle taps are debounced: a
/// second key-down inside
/// `debounceInterval` of the last accepted toggle is ignored (modifier
/// bounce / resync replays must not double-toggle a session).
public func resolveTriggerAction(
    event: TriggerKeyEvent,
    mode: PTTTriggerMode,
    state: DictationState,
    now: Date,
    lastToggleAt: Date?,
    debounceInterval: TimeInterval = 0.25
) -> TriggerAction {
    switch mode {
    case .hold:
        switch event {
        case .keyDown:
            if case .recording = state { return .ignore }
            return .startDictation
        case .keyUp:
            if case .recording = state { return .stopDictation }
            return .ignore
        }
    case .toggle:
        guard event == .keyDown else { return .ignore }
        if let lastToggleAt, now.timeIntervalSince(lastToggleAt) < debounceInterval {
            return .ignore
        }
        if case .recording = state { return .stopDictation }
        return .startDictation
    }
}

/// Main-actor observable bridge between `EventTapManager` and `DictationCoordinator` / SwiftUI.
@MainActor
public final class HotkeyService: ObservableObject {
    public let manager: EventTapManager
    @Published public private(set) var tapState: EventTapLifecycleState
    @Published public private(set) var isTapRunning: Bool
    @Published public private(set) var trigger: PTTTriggerKey
    @Published public private(set) var triggerMode: PTTTriggerMode
    private var lastToggleAt: Date?
    private weak var coordinator: DictationCoordinator?

    public init(
        manager: EventTapManager = EventTapManager(),
        trigger: PTTTriggerKey = PTTTriggerKey.load(),
        triggerMode: PTTTriggerMode = PTTTriggerMode.load()
    ) {
        self.manager = manager
        self.trigger = trigger
        self.triggerMode = triggerMode
        self.tapState = manager.lifecycleState
        self.isTapRunning = (manager.lifecycleState == .running)
        manager.trigger = trigger
        manager.onLifecycleStateChange = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncState()
            }
        }
    }

    public func attach(coordinator: DictationCoordinator) {
        self.coordinator = coordinator
        manager.onKeyDown = { [weak self, weak coordinator] in
            Task { @MainActor in
                self?.handleTriggerEvent(.keyDown, coordinator: coordinator)
            }
        }
        manager.onKeyUp = { [weak self, weak coordinator] in
            Task { @MainActor in
                self?.handleTriggerEvent(.keyUp, coordinator: coordinator)
            }
        }
    }

    /// Applies a new trigger mode (from Settings) taking effect immediately.
    /// An in-flight toggle session is left untouched: the next tap resolves
    /// against the coordinator's then-current state under the new mode.
    public func setTriggerMode(_ newMode: PTTTriggerMode, defaults: UserDefaults = .standard) {
        triggerMode = newMode
        newMode.save(defaults: defaults)
        lastToggleAt = nil
    }

    /// Note on tap outages in toggle mode: while the event tap is disabled
    /// (permission flicker, Settings restart), key events simply do not
    /// arrive — the recording continues (capture is tap-independent) and the
    /// next tap after recovery resolves against the then-current state.
    /// The coordinator's duration cap and the menu-bar Stop action bound
    /// the window; a synthetic key-up from tap stop/resync is ignored here
    /// so a tap restart alone never stops a toggle session.
    private func handleTriggerEvent(_ event: TriggerKeyEvent, coordinator: DictationCoordinator?) {
        guard let coordinator else { return }
        let now = Date()
        let action = resolveTriggerAction(
            event: event,
            mode: triggerMode,
            state: coordinator.state,
            now: now,
            lastToggleAt: lastToggleAt
        )
        if action != .ignore, triggerMode == .toggle {
            lastToggleAt = now
        }
        switch action {
        case .startDictation:
            coordinator.startDictation()
        case .stopDictation:
            coordinator.stopDictation()
        case .ignore:
            break
        }
    }

    @discardableResult
    public func start() -> Bool {
        manager.trigger = trigger
        manager.resyncModifierState()
        let started = manager.start()
        syncState()
        return started
    }

    /// Stops and recreates the tap (use after granting permissions or ad-hoc re-sign).
    @discardableResult
    public func restart() -> Bool {
        manager.stop()
        syncState()
        return start()
    }

    public func resync() {
        manager.resyncModifierState()
    }

    /// Applies a new trigger (from Settings) and restarts the tap if active so the change takes effect immediately.
    public func setTrigger(_ newTrigger: PTTTriggerKey, defaults: UserDefaults = .standard) {
        trigger = newTrigger
        newTrigger.save(defaults: defaults)
        manager.trigger = newTrigger
        manager.resyncModifierState()
        if manager.lifecycleState == .running || manager.lifecycleState == .starting {
            restart()
        }
    }

    private func syncState() {
        let current = manager.lifecycleState
        if tapState != current {
            tapState = current
        }
        let running = (current == .running)
        if isTapRunning != running {
            isTapRunning = running
        }
    }
}
