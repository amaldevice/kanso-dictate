import SwiftUI
import AppKit
import KansoCore

@MainActor
public final class WindowManager: ObservableObject {
    public var historyWindow: NSWindow?
    public var settingsWindow: NSWindow?
    public weak var coordinator: DictationCoordinator?
    public weak var hotkeyService: HotkeyService?

    public init(coordinator: DictationCoordinator? = nil) {
        self.coordinator = coordinator
    }
    public func openHistory(coordinator: DictationCoordinator) {
        if let window = historyWindow, window.isVisible || window.isMiniaturized {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 450, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: 420, height: 460)
        window.center()
        window.title = "Kanso Dictate - History"
        window.contentView = NSHostingView(rootView: HistoryView(coordinator: coordinator))
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.historyWindow = window
    }

    public func openSettings(coordinator: DictationCoordinator? = nil) {
        let activeCoordinator = coordinator ?? self.coordinator
        if let window = settingsWindow, window.isVisible || window.isMiniaturized {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        // Min size matches SettingsView's minimum frame so the window
        // cannot shrink below what the grouped form needs.
        window.minSize = NSSize(width: 520, height: 480)
        window.title = "Kanso Dictate - Settings"
        window.contentView = NSHostingView(rootView: SettingsView(coordinator: activeCoordinator, secrets: activeCoordinator?.secrets ?? KeychainSecretStore(), onHotkeyChanged: { [weak self] trigger in
            self?.hotkeyService?.setTrigger(trigger)
        }, onTriggerModeChanged: { [weak self] mode in
            self?.hotkeyService?.setTriggerMode(mode)
        }))
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.settingsWindow = window
    }
}

@MainActor
public final class HotkeyStatus: ObservableObject {
    @Published public var isAccessibilityGranted = EventTapManager.isAccessibilityTrusted(prompt: false)
    @Published public var isInputMonitoringGranted = EventTapManager.isInputMonitoringAllowed()
    public var isActive: Bool { isAccessibilityGranted && isInputMonitoringGranted }
    public init() {}
    public func refresh() {
        isAccessibilityGranted = EventTapManager.isAccessibilityTrusted(prompt: false)
        isInputMonitoringGranted = EventTapManager.isInputMonitoringAllowed()
    }
}


public struct KansoDictateApp: App {
    @StateObject private var coordinator: DictationCoordinator
    @StateObject private var windowManager = WindowManager()
    @StateObject private var hudController: FloatingHUDController
    @StateObject private var hotkeyStatus = HotkeyStatus()
    @StateObject private var hotkeyService = HotkeyService()
    // Held as @State, not observed: only the label view redraws per frame.
    @State private var menuBarIcon: MenuBarIconAnimator

    public init() {
        // Moves provider keys from UserDefaults into the Keychain before any
        // engine is built. A key that cannot move stays in UserDefaults and in use.
        let migrationFailures = SecretMigration.run(defaults: .standard, secrets: KeychainSecretStore())
        for (account, error) in migrationFailures.sorted(by: { $0.key < $1.key }) {
            NSLog("KansoDictate: could not move %@ to the Keychain: %@", account, String(describing: error))
        }
        let coordinatorInstance = DictationCoordinator(secrets: CachedSecretStore(KeychainSecretStore()))
        let windowManagerInstance = WindowManager(coordinator: coordinatorInstance)
        let hudInstance = FloatingHUDController(coordinator: coordinatorInstance)
        _coordinator = StateObject(wrappedValue: coordinatorInstance)
        _windowManager = StateObject(wrappedValue: windowManagerInstance)
        _hudController = StateObject(wrappedValue: hudInstance)
        _menuBarIcon = State(initialValue: MenuBarIconAnimator(coordinator: coordinatorInstance))
        coordinatorInstance.onErrorNotification = { message in
            NSLog("KansoDictate Error: %@", message)
        }

        // First-run: request mic + Accessibility together so Option hotkey works immediately after grant.
        PermissionOnboarding.requestIfNeeded()

        // Set up Push-To-Talk on the configured Option key (`PTTTriggerKey`).
        // HotkeyService is a StateObject so the tap survives App value recreations.
        let hotkeyServiceInstance = HotkeyService()
        hotkeyServiceInstance.attach(coordinator: coordinatorInstance)
        _hotkeyService = StateObject(wrappedValue: hotkeyServiceInstance)
        windowManagerInstance.hotkeyService = hotkeyServiceInstance
        hotkeyServiceInstance.start()

        // Re-check permissions + tap whenever the app becomes active again
        // (macOS sends no notification when the user flips a TCC toggle).
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak hotkeyServiceInstance] _ in
            Task { @MainActor in
                hotkeyServiceInstance?.resync()
                if hotkeyServiceInstance?.tapState == .stopped || hotkeyServiceInstance?.tapState == .waitingForPermission {
                    _ = hotkeyServiceInstance?.start()
                }
            }
        }
    }
    private var menuBarTitle: String {
        switch coordinator.state {
        case .idle:
            return "Kanso Dictate"
        case .recording:
            return "Kanso Dictate (Recording)"
        case .transcribing:
            return "Kanso Dictate (Transcribing)"
        case .inserting:
            return "Kanso Dictate (Inserting)"
        case .error(let msg):
            return "Kanso Dictate - Error: \(msg)"
        }
    }

    private var statusMessage: String {
        switch coordinator.state {
        case .idle:
            return "Ready: \(hotkeyService.trigger.shortHint)"
        case .recording:
            return "Recording audio..."
        case .transcribing:
            return "Transcribing..."
        case .inserting:
            return "Pasting text..."
        case .error(let msg):
            return "Error: \(msg)"
        }
    }

    public var body: some Scene {
        MenuBarExtra {
            Text(statusMessage)
                .font(.headline)
                .help(statusMessage)
                .onAppear { hotkeyStatus.refresh() }

            Text("Engine: \(coordinator.activeEngine.displayName)")
                .font(.caption)
                .foregroundColor(.secondary)
            if !hotkeyStatus.isActive {
                Text(hotkeyStatus.isInputMonitoringGranted
                     ? "⚠️ \(hotkeyService.trigger.displayName) hotkey OFF — grant Accessibility in Settings"
                     : "⚠️ \(hotkeyService.trigger.displayName) hotkey OFF — grant Input Monitoring in Settings")
                    .font(.caption)
                    .foregroundColor(.orange)
            } else if !hotkeyService.isTapRunning {
                Text("⚠️ \(hotkeyService.trigger.displayName) hotkey tap not running — use Restart Hotkey below")
                    .font(.caption)
                    .foregroundColor(.orange)
            }

            Divider()
            if coordinator.state == .recording {
                Button("Stop Dictation & Transcribe") {
                    coordinator.stopDictation(forceCommit: true)
                }
            } else {
                Button("Start Dictation (or \(hotkeyService.trigger.shortHint))") {
                    hotkeyService.resync()
                    coordinator.startDictation()
                }
            }

            Button("Restart Hotkey Tap") {
                hotkeyStatus.refresh()
                hotkeyService.restart()
            }


            Button("History...") {
                windowManager.openHistory(coordinator: coordinator)
            }
            .keyboardShortcut("h")

            Button("Settings...") {
                windowManager.openSettings(coordinator: coordinator)
            }
            .keyboardShortcut(",")

            Divider()

            Button("Quit Kanso Dictate") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        } label: {
            MenuBarLabel(icon: menuBarIcon, title: menuBarTitle)
        }
        .onChange(of: coordinator.state) { _ in
            if coordinator.state == .idle {
                hotkeyService.resync()
                hotkeyStatus.refresh()
            }
        }
        .onChange(of: hotkeyService.isTapRunning) { _, _ in
            hotkeyStatus.refresh()
        }
    }
}
