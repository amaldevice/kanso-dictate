import SwiftUI
import KansoCore

/// A floating visual pill HUD displaying real-time dictation state and status.
public struct FloatingHUDView: View {
    @ObservedObject var coordinator: DictationCoordinator

    public init(coordinator: DictationCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                statusIcon
                statusLabel
            }
            if let preview = livePreviewText {
                preview
                    .font(.system(size: 13))
                    .lineLimit(4)
                    .truncationMode(.tail)
                    .frame(maxWidth: 380, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if coordinator.liveInsertionPaused {
                Text("Insertion paused — app or clipboard changed")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.orange)
            }
            if coordinator.liveSessionNearLimit, coordinator.state == .recording {
                Text("Max length approaching — stopping soon")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.orange)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(
            Capsule()
                .fill(Color(nsColor: .windowBackgroundColor).opacity(0.92))
                .background(.ultraThinMaterial, in: Capsule())
                .shadow(color: Color.black.opacity(0.35), radius: 14, y: 6)
        )
        .overlay(
            Capsule()
                .stroke(Color.white.opacity(0.2), lineWidth: 1)
        )
    }

    /// Live streaming preview: committed words in primary styling, the
    /// unconfirmed pending tail dimmed/italic. Visible while recording and
    /// while the final flush settles on release.
    private var livePreviewText: Text? {
        let committed = coordinator.liveCommittedText
        let pending = coordinator.livePendingText
        guard !committed.isEmpty || !pending.isEmpty else { return nil }
        guard coordinator.state == .recording || coordinator.state == .transcribing else { return nil }
        let separator: String = {
            guard !committed.isEmpty, !pending.isEmpty,
                  !(committed.last?.isWhitespace ?? false),
                  !(pending.first?.isWhitespace ?? false)
            else { return "" }
            return " "
        }()
        var text = Text(committed + separator).foregroundColor(.primary)
        if !pending.isEmpty {
            text = text + Text(pending).foregroundColor(.secondary).italic()
        }
        return text
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch coordinator.state {
        case .recording:
            HStack(spacing: 3) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.red)
                    .frame(width: 3, height: 8)
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.red)
                    .frame(width: 3, height: 16)
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.red)
                    .frame(width: 3, height: 12)
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.red)
                    .frame(width: 3, height: 6)
            }
            .frame(width: 22, height: 20)

        case .transcribing:
            ProgressView()
                .controlSize(.small)
                .frame(width: 22, height: 20)

        case .inserting:
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.green)
                .font(.system(size: 16, weight: .bold))
                .frame(width: 22, height: 20)

        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
                .font(.system(size: 16, weight: .bold))
                .frame(width: 22, height: 20)

        case .idle:
            Image(systemName: "mic.fill")
                .foregroundColor(.secondary)
                .frame(width: 22, height: 20)
        }
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch coordinator.state {
        case .recording:
            Text("Listening...")
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundColor(.primary)
        case .transcribing:
            Text("Transcribing...")
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .foregroundColor(.primary)

        case .inserting:
            Text("Pasting text...")
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .foregroundColor(.primary)

        case .error(let msg):
            Text(msg.count > 25 ? "\(msg.prefix(25))..." : msg)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.orange)

        case .idle:
            Text("Ready")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.secondary)
        }
    }
}
