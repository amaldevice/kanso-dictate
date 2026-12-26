import AppKit
import Combine
import KansoCore
import SwiftUI

/// Drives the menu bar icon: a still gate when idle, a sun that follows the
/// microphone while recording, and a rising and setting sun while transcribing.
/// With Reduce Motion on, the busy states use still symbols instead.
@MainActor
final class MenuBarIconAnimator: ObservableObject {
    @Published private(set) var image = MenuBarGlyph.image()

    private static let frameInterval = Duration.milliseconds(66)
    private let levelSource: (any AudioLevelProviding)?
    private var stateSubscription: AnyCancellable?
    private var animation: Task<Void, Never>?

    init(coordinator: DictationCoordinator) {
        levelSource = coordinator.recorder as? any AudioLevelProviding
        stateSubscription = coordinator.$state
            .removeDuplicates()
            .sink { [weak self] state in self?.show(state) }
    }

    private func show(_ state: DictationState) {
        animation?.cancel()
        animation = nil
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        switch state {
        case .idle:
            image = MenuBarGlyph.image()
        case .recording where reduceMotion:
            image = Self.symbol("record.circle.fill")
        case .recording:
            var level: CGFloat = 0
            animate { [levelSource] _ in
                let target = CGFloat(levelSource?.inputLevel ?? 0)
                // Rise quickly with the voice, settle slowly.
                level += (target - level) * (target > level ? 0.6 : 0.25)
                return MenuBarGlyph.image(sunScale: 0.55 + 0.65 * level)
            }
        case .transcribing where reduceMotion:
            image = Self.symbol("hourglass")
        case .transcribing:
            animate { seconds in
                MenuBarGlyph.image(sunScale: 0.8, sunOffset: 5 - 40 * cos(seconds * .pi / 0.7))
            }
        case .inserting:
            image = Self.symbol("checkmark.circle.fill")
        case .error:
            image = Self.symbol("exclamationmark.circle.fill")
        }
    }

    /// Redraws about 15 times a second until the next state change.
    private func animate(_ frame: @escaping @MainActor (_ seconds: Double) -> NSImage) {
        animation = Task { [weak self] in
            let start = ContinuousClock.now
            while !Task.isCancelled {
                let elapsed = (ContinuousClock.now - start) / .seconds(1)
                self?.image = frame(elapsed)
                try? await Task.sleep(for: Self.frameInterval)
            }
        }
    }

    private static func symbol(_ name: String) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? MenuBarGlyph.image()
    }
}

struct MenuBarLabel: View {
    @ObservedObject var icon: MenuBarIconAnimator
    let title: String

    var body: some View {
        Image(nsImage: icon.image)
            .accessibilityLabel(title)
    }
}
