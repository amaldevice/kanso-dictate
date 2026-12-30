import AppKit
import AVFoundation
import Foundation
import KansoCore

/// In-memory WebSocket whose peer is the test: records sends, delivers
/// scripted messages, and can open/close at any point.
final class ScriptedTransport: WebSocketTransport, @unchecked Sendable {
    private struct State {
        var opened: Bool
        var closed: Error?
        var sent: [WebSocketMessage] = []
        var inbox: [WebSocketMessage] = []
    }
    private let box: LockedBox<State>
    private let onSend: @Sendable (WebSocketMessage, ScriptedTransport) -> Void

    init(opened: Bool = true, onSend: @escaping @Sendable (WebSocketMessage, ScriptedTransport) -> Void = { _, _ in }) {
        box = LockedBox(State(opened: opened))
        self.onSend = onSend
    }

    var sent: [WebSocketMessage] { box.value.sent }
    var sentAudioFrames: Int { sent.filter { if case .data = $0 { true } else { false } }.count }
    func open() { box.withLock { $0.opened = true } }
    func deliver(_ message: WebSocketMessage) { box.withLock { $0.inbox.append(message) } }
    /// Already-delivered messages are still received before the close.
    func close(_ error: Error) { box.withLock { if $0.closed == nil { $0.closed = error } } }
    func cancel() { close(CancellationError()) }

    func connect() async throws {
        while true {
            let state = box.value
            if let closed = state.closed { throw closed }
            if state.opened { return }
            try? await Task.sleep(nanoseconds: 500_000)
        }
    }

    func send(_ message: WebSocketMessage) async throws {
        try box.withLock { state in
            if let closed = state.closed { throw closed }
            state.sent.append(message)
        }
        onSend(message, self)
    }

    func receive() async throws -> WebSocketMessage {
        while true {
            let next: WebSocketMessage? = try box.withLock { state in
                if !state.inbox.isEmpty { return state.inbox.removeFirst() }
                if let closed = state.closed { throw closed }
                return nil
            }
            if let next { return next }
            try? await Task.sleep(nanoseconds: 500_000)
        }
    }
}

struct ScriptedTransportFactory: WebSocketTransportFactory {
    let transport: ScriptedTransport
    func makeTransport(request: URLRequest) throws -> any WebSocketTransport { transport }
}

/// Wire dialect: "f:<text>" final, "i:<text>" interim, "ack" setup, "done" terminal.
func scriptedBridgeConfig(
    stopTimeout: TimeInterval = 5,
    setupTimeout: TimeInterval = 10,
    settle: TimeInterval = 0,
    requiresSetup: Bool = false,
    pace: Bool = false,
    frameSize: Int = 16_000,
    clock: (@Sendable () -> TimeInterval)? = nil,
    sleeper: (@Sendable (TimeInterval) async -> Void)? = nil
) -> PushEventLiveSessionConfig {
    var config = PushEventLiveSessionConfig(
        frameSizeSamples: frameSize,
        stopTimeout: stopTimeout,
        setupTimeout: setupTimeout,
        parseEvent: { message in
            guard case .string(let text) = message else { return .ignored }
            if text == "ack" { return .setupComplete }
            if text.hasPrefix("f:") { return .final(String(text.dropFirst(2))) }
            if text.hasPrefix("i:") { return .interim(String(text.dropFirst(2))) }
            return .ignored
        },
        closeMessages: { [.string("close")] },
        isTerminalEvent: { $0 == .string("done") },
        requiresSetupComplete: requiresSetup,
        terminalSettleInterval: settle,
        paceAudioToRealTime: pace
    )
    if let clock { config.clock = clock }
    if let sleeper { config.sleeper = sleeper }
    return config
}

/// Recorder whose WAV payload names the session that produced it.
final class SessionTaggedRecorder: ChunkedAudioRecordingService, @unchecked Sendable {
    private struct State {
        var session = 0
        var recording = false
        var continuation: AsyncStream<[Float]>.Continuation?
        var emitted = 0
    }
    private let box = LockedBox(State())
    var isRecording: Bool { box.value.recording }
    var session: Int { box.value.session }
    var emittedChunkCount: Int { box.value.emitted }

    func makeChunkStream(chunkSize: Int) -> AsyncStream<[Float]> {
        AsyncStream { continuation in box.withLock { $0.continuation = continuation } }
    }
    func startRecording() throws { box.withLock { $0.recording = true; $0.session += 1 } }
    func push() {
        let continuation = box.withLock { state -> AsyncStream<[Float]>.Continuation? in
            state.emitted += 1
            return state.continuation
        }
        continuation?.yield([0.1])
    }
    func stopRecording() throws -> AudioRecording {
        let (continuation, session) = box.withLock { state in
            defer { state.recording = false; state.continuation = nil }
            return (state.continuation, state.session)
        }
        continuation?.finish()
        return AudioRecording(wavData: Data("\(session)".utf8), samples: [0], durationSeconds: 1)
    }
}

/// Batch engine that answers "batch<session>" after a short random delay,
/// ignoring cancellation (like a non-cooperative provider).
final class TaggedBatchEngine: SpeechToTextEngine, @unchecked Sendable {
    let identifier: String
    let displayName = "tagged batch"
    let isLocal = true
    init(_ identifier: String) { self.identifier = identifier }

    func transcribe(audioData: Data, language: String?, prompt: String?) async throws -> TranscriptionResult {
        await uncancellableSleep(milliseconds: Int.random(in: 0...6))
        return TranscriptionResult(
            text: "batch" + String(decoding: audioData, as: UTF8.self), durationSeconds: 0, engineIdentifier: identifier
        )
    }
}

/// Live engine: chunk n of its k-th stream commits "live<k>x<n>".
final class TaggedLiveEngine: LiveStreamingEngine, @unchecked Sendable {
    let identifier: String
    let displayName = "tagged live"
    let isLocal = true
    private let batch: TaggedBatchEngine
    /// Shared, so words stay unique when a switch creates another engine.
    private static let streams = LockedBox(0)
    var scriptedDeltas: [String]?
    var stopDelayMs = 0...6

    init(_ identifier: String) {
        self.identifier = identifier
        batch = TaggedBatchEngine(identifier)
    }

    func transcribe(audioData: Data, language: String?, prompt: String?) async throws -> TranscriptionResult {
        try await batch.transcribe(audioData: audioData, language: language, prompt: prompt)
    }

    func makeLiveStreamSession(language: String?) async throws -> any LiveStreamSession {
        let index = Self.streams.withLock { $0 += 1; return $0 }
        return Session(prefix: "live\(identifier)\(index)x", scripted: scriptedDeltas, stopDelayMs: stopDelayMs)
    }

    private final class Session: LiveStreamSession, @unchecked Sendable {
        let prefix: String
        let scripted: [String]?
        let stopDelayMs: ClosedRange<Int>
        let count = LockedBox(0)
        init(prefix: String, scripted: [String]?, stopDelayMs: ClosedRange<Int>) {
            self.prefix = prefix
            self.scripted = scripted
            self.stopDelayMs = stopDelayMs
        }
        func process(chunk: [Float]) async throws -> LiveStreamStep {
            let n = count.withLock { value in defer { value += 1 }; return value }
            let delta = scripted.map { n < $0.count ? $0[n] : "" } ?? "\(prefix)\(n)"
            return LiveStreamStep(committedDelta: delta, pendingText: "")
        }
        func stop() async throws -> LiveStreamStep {
            await uncancellableSleep(milliseconds: Int.random(in: stopDelayMs))
            return .empty
        }
    }
}

func uncancellableSleep(milliseconds: Int) async {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(milliseconds)) { continuation.resume() }
    }
}

/// A coordinator wired to a private clipboard, recording what it pastes.
@MainActor
final class CoordinatorHarness {
    let recorder = SessionTaggedRecorder()
    let pasteboard = isolatedPasteboard()
    let pasted = LockedBox<[String]>([])
    let history: HistoryStore
    let coordinator: DictationCoordinator
    private let historyURL: URL

    init(engine: any SpeechToTextEngine, liveInsertion: Bool, restoreDelayMs: UInt64 = 5) {
        historyURL = FileManager.default.temporaryDirectory.appendingPathComponent("prop-\(UUID().uuidString).json")
        history = HistoryStore(fileURL: historyURL)
        pasteboard.clearContents()
        pasteboard.setString("ORIGINAL", forType: .string)
        let name = pasteboard.name
        let pasted = self.pasted
        let injector = TextInjector(
            restoreDelayMs: restoreDelayMs,
            pasteboard: pasteboard,
            frontmostPIDProvider: { 1 },
            pasteKeystroke: {
                let text = NSPasteboard(name: name).string(forType: .string) ?? ""
                pasted.withLock { $0.append(text) }
            }
        )
        coordinator = DictationCoordinator(
            recorder: recorder, injector: injector, historyStore: history, activeEngine: engine
        )
        coordinator.liveInsertionEnabled = liveInsertion
        coordinator.feedbackSoundsEnabled = false
    }

    var clipboard: String? { pasteboard.string(forType: .string) }
    var isSettled: Bool {
        switch coordinator.state {
        case .idle, .error: true
        default: false
        }
    }
    func dispose() {
        try? FileManager.default.removeItem(at: historyURL)
    }
}

/// Audio capture whose buffers are pushed by the test.
final class PushedCaptureEngine: AudioCaptureEngine, @unchecked Sendable {
    private let handler = LockedBox<((AVAudioPCMBuffer) -> Void)?>(nil)
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    func inputFormat() -> AVAudioFormat { format }
    func installTap(bufferSize: AVAudioFrameCount, format: AVAudioFormat, handler: @escaping (AVAudioPCMBuffer) -> Void) {
        self.handler.withLock { $0 = handler }
    }
    /// Keeps the handler: AVAudioEngine may still be inside a callback.
    func removeTap() {}
    func prepare() {}
    func start() throws {}
    func stop() {}
    private let changed = LockedBox<(@Sendable () -> Void)?>(nil)
    func observeConfigurationChanges(_ handler: @escaping @Sendable () -> Void) {
        changed.withLock { $0 = handler }
    }
    /// What AVAudioEngine does when the input device changes under it.
    func changeConfiguration() { changed.value?() }
    func push(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (i, v) in samples.enumerated() { buffer.floatChannelData![0][i] = v }
        handler.value?(buffer)
    }
}

final class InertTapSession: EventTapSession, @unchecked Sendable {
    let reenableCount = LockedBox(0)
    func attachToCurrentRunLoop() -> @Sendable () -> Void { {} }
    func run() {}
    func reenable() { reenableCount.withLock { $0 += 1 } }
    func disable() {}
}

func inertTapEnvironment(flags: LockedBox<UInt64> = LockedBox(0)) -> EventTapEnvironment {
    EventTapEnvironment(
        isInputMonitoringAllowed: { true },
        isAccessibilityTrusted: { true },
        currentModifierFlags: { flags.value },
        createTap: { _, _ in InertTapSession() },
        scheduleWorker: { $0() },
        scheduleRetry: { _ in {} }
    )
}
