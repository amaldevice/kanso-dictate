import Foundation

/// One pushed transcript event from a WebSocket provider, classified by
/// the provider's parser into the bridge's committed/pending model.
public enum PushTranscriptEvent: Sendable, Equatable {
    /// Latest interim result for the current segment: replaces pending.
    case interim(text: String, language: String?)
    /// Provider-final result: appended to committed text, never revised.
    case final(text: String, language: String?)
    /// Non-transcript message (ack, greeting, ...): no text effect.
    case ignored

    public static func interim(_ text: String, language: String? = nil) -> PushTranscriptEvent {
        .interim(text: text, language: language)
    }

    public static func final(_ text: String, language: String? = nil) -> PushTranscriptEvent {
        .final(text: text, language: language)
    }
}

/// Provider wiring for `PushEventLiveSession` (#52 bridge; #53+ plug in
/// per-provider parsers/hooks here).
public struct PushEventLiveSessionConfig: Sendable {
    /// Recorder chunks are subdivided into PCM16 frames of this many
    /// samples before sending (see `PCM16Converter`). Non-positive means
    /// the whole chunk as one frame.
    public var frameSizeSamples: Int
    /// Bounded wait in `stop()` for post-close finals / terminal event.
    public var stopTimeout: TimeInterval
    /// Parses one transport message into a transcript event. Throwing
    /// surfaces as `STTError.decodingError` (unless the error already is
    /// an `STTError`, which is passed through).
    public var parseEvent: @Sendable (WebSocketMessage) throws -> PushTranscriptEvent
    /// Encodes one PCM16 audio frame for the wire.
    public var audioMessages: @Sendable (Data) -> [WebSocketMessage]
    /// Messages sent once the socket opens, before any queued audio
    /// (e.g. a session-start/configuration message).
    public var onOpenMessages: @Sendable () -> [WebSocketMessage]
    /// Provider-agnostic close hook sent by `stop()` before draining
    /// (e.g. Deepgram's CloseStream, AssemblyAI's Terminate).
    public var closeMessages: @Sendable () -> [WebSocketMessage]
    /// True for the provider message that signals no more finals are
    /// coming (e.g. Speechmatics' EndOfTranscript). Optional: a socket
    /// close after the close hook also completes the drain.
    public var isTerminalEvent: @Sendable (WebSocketMessage) -> Bool

    public init(
        frameSizeSamples: Int = 16_000,
        stopTimeout: TimeInterval = 3,
        parseEvent: @escaping @Sendable (WebSocketMessage) throws -> PushTranscriptEvent,
        audioMessages: @escaping @Sendable (Data) -> [WebSocketMessage] = { [.data($0)] },
        onOpenMessages: @escaping @Sendable () -> [WebSocketMessage] = { [] },
        closeMessages: @escaping @Sendable () -> [WebSocketMessage] = { [] },
        isTerminalEvent: @escaping @Sendable (WebSocketMessage) -> Bool = { _ in false }
    ) {
        self.frameSizeSamples = frameSizeSamples
        self.stopTimeout = stopTimeout
        self.parseEvent = parseEvent
        self.audioMessages = audioMessages
        self.onOpenMessages = onOpenMessages
        self.closeMessages = closeMessages
        self.isTerminalEvent = isTerminalEvent
    }
}

/// Mutable bridge state. Synchronous actor methods only (no suspended
/// continuations): callers poll cheap snapshots, which keeps every
/// transition atomic and free of actor-reentrancy hazards.
private actor PushEventBridgeState {
    let sessionID: UUID

    private(set) var socketOpen = false
    private var audioReady = false
    private(set) var failure: STTError?
    private var stopping = false
    private var stopped = false
    private var stopClaimed = false
    private var stopFinished = false
    private var terminalSeen = false
    private var receiveEnded = false
    private var transportCancelClaimed = false

    private var committedQueue: [String] = []
    private var latestPending = ""
    private var latestLanguage: String?

    private var pendingFrames: [(seq: Int, data: Data)] = []
    private var nextSeq = 0
    private var sentThrough = -1
    private var flushClaimed = false

    init(sessionID: UUID) {
        self.sessionID = sessionID
    }

    private var stoppedError: STTError {
        .networkError("Live session already stopped")
    }

    /// The error a new operation must fail with, if any.
    var terminalError: STTError? {
        if let failure { return failure }
        if stopping || stopped { return stoppedError }
        return nil
    }

    var isStopFinished: Bool { stopFinished }

    var isDrainComplete: Bool { terminalSeen || receiveEnded }

    // MARK: Outbound audio

    /// Queues frames in order; returns the sequence number of the last
    /// frame so the caller can wait until it has been sent.
    func enqueue(frames: [Data]) throws -> Int {
        if let terminalError { throw terminalError }
        var lastSeq = sentThrough
        for frame in frames {
            pendingFrames.append((seq: nextSeq, data: frame))
            lastSeq = nextSeq
            nextSeq += 1
        }
        return lastSeq
    }

    func isSentThrough(_ seq: Int) -> Bool {
        sentThrough >= seq
    }

    func claimFlush() -> Bool {
        guard !flushClaimed, socketOpen, audioReady, failure == nil,
              !stopping, !stopped, !pendingFrames.isEmpty else { return false }
        flushClaimed = true
        return true
    }

    func nextFrame() -> (seq: Int, data: Data)? {
        guard socketOpen, audioReady, failure == nil, !stopping, !stopped,
              !pendingFrames.isEmpty else { return nil }
        return pendingFrames.removeFirst()
    }

    func markSent(_ seq: Int) {
        sentThrough = max(sentThrough, seq)
    }

    func endFlush() {
        flushClaimed = false
    }

    // MARK: Connection lifecycle

    func markOpen() {
        socketOpen = true
    }

    func markAudioReady() {
        audioReady = true
    }

    // MARK: Inbound events

    /// Applies one parsed event. Events arriving after the session has
    /// finished are dropped (superseded-session guard); events arriving
    /// while `stop()` is draining are still accepted.
    func apply(_ event: PushTranscriptEvent) {
        guard !stopped else { return }
        switch event {
        case .ignored:
            break
        case .interim(let text, let language):
            latestPending = text
            if let language { latestLanguage = language }
        case .final(let text, let language):
            if !text.isEmpty {
                committedQueue.append(text)
            }
            // The segment's interim is superseded by its final.
            latestPending = ""
            if let language { latestLanguage = language }
        }
    }

    func markTerminal() {
        terminalSeen = true
    }

    func markReceiveEnded() {
        receiveEnded = true
    }

    // MARK: Failure latching

    /// Latches a failure unconditionally (parse errors, close-hook send
    /// failures, stop timeout): meaningful even while stopping.
    func latchFailure(_ error: STTError) {
        guard !stopped, failure == nil else { return }
        failure = error
    }

    /// Latches a transport failure unless the session is already
    /// stopping/stopped, where a receive/connect error is the expected
    /// consequence of our own close/cancel rather than a dictation failure.
    func latchFailureUnlessStopping(_ error: STTError) {
        guard !stopped, !stopping, failure == nil else { return }
        failure = error
    }

    // MARK: Steps

    private func drainedStepLocked() -> LiveStreamStep {
        var delta = ""
        for text in committedQueue {
            delta = DictationCoordinator.joinedTranscript(delta, text)
        }
        committedQueue = []
        return LiveStreamStep(committedDelta: delta, pendingText: latestPending, language: latestLanguage)
    }

    /// Drains buffered finals into one committed delta plus the latest
    /// pending snapshot. Throws the latched failure / stopped error if
    /// the session is no longer healthy.
    func drainStepThrowing() throws -> LiveStreamStep {
        if let terminalError { throw terminalError }
        return drainedStepLocked()
    }

    /// Non-draining snapshot (diagnostics/tests).
    func peekStep() -> LiveStreamStep {
        var delta = ""
        for text in committedQueue {
            delta = DictationCoordinator.joinedTranscript(delta, text)
        }
        return LiveStreamStep(committedDelta: delta, pendingText: latestPending, language: latestLanguage)
    }

    // MARK: Stop lifecycle

    func claimStop() -> Bool {
        if stopClaimed { return false }
        stopClaimed = true
        return true
    }

    func beginStop() {
        stopping = true
    }

    /// Final step for a successful stop: drains buffered finals once and
    /// seals the session so no further events can be applied.
    func finishDrainForStop() -> LiveStreamStep {
        stopped = true
        return drainedStepLocked()
    }

    func finishStop() {
        stopped = true
        stopFinished = true
    }

    func claimTransportCancel() -> Bool {
        if transportCancelClaimed { return false }
        transportCancelClaimed = true
        return true
    }
}

/// `LiveStreamSession` bridge for push-based WebSocket providers (#52).
///
/// A receive loop classifies pushed events into (buffered finals, latest
/// interim) while `process(chunk:)` converts recorder chunks to PCM16
/// frames, sends them (buffering in order until the transport opens —
/// `process` does not return until its audio is sent, so the
/// coordinator's chunk-lag accounting stays honest), then drains
/// deterministically: multiple finals concatenate in arrival order into
/// one committed delta (joined with `DictationCoordinator.joinedTranscript`
/// semantics), the latest interim is the pending text, and a chunk with
/// no events returns an empty delta with the last pending snapshot.
///
/// `stop()` is idempotent: the close hook is sent once, buffered finals
/// drain up to `config.stopTimeout`, the flush step is returned exactly
/// once (repeat stops return `.empty`), and the receive loop is
/// cancelled. A drain timeout surfaces as `STTError.networkError`.
/// Transport/parse failures latch and surface from `process`/`stop` as
/// the same `STTError`s the coordinator already handles. After stop,
/// late events are dropped and new chunks are refused, so a superseded
/// session cannot deliver steps into a newer dictation (the coordinator's
/// generation guard is the outer layer).
public final class PushEventLiveSession: LiveStreamSession, @unchecked Sendable {
    public let sessionID: UUID

    private let transport: any WebSocketTransport
    private let config: PushEventLiveSessionConfig
    private let state: PushEventBridgeState
    private var connectTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?

    /// Creates the session and immediately starts connecting and
    /// receiving. Connection failure is latched and surfaced via
    /// `process`/`stop`/`waitUntilOpen`.
    public init(transport: any WebSocketTransport, config: PushEventLiveSessionConfig) {
        self.transport = transport
        self.config = config
        let sessionID = UUID()
        self.sessionID = sessionID
        self.state = PushEventBridgeState(sessionID: sessionID)
        self.connectTask = Task { [weak self] in
            guard let self else { return }
            await self.runConnect()
        }
        self.receiveTask = Task { [weak self] in
            guard let self else { return }
            await self.runReceiveLoop()
        }
    }

    /// Suspends until the transport reports open; throws the latched
    /// stream error if connecting fails or the session is stopped first.
    public func waitUntilOpen() async throws {
        while true {
            if await state.socketOpen { return }
            if let error = await state.terminalError { throw error }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// Non-draining snapshot of buffered committed text and latest
    /// pending interim (diagnostics/tests; the coordinator consumes
    /// steps via `process`/`stop`).
    public func peekStep() async -> LiveStreamStep {
        await state.peekStep()
    }

    public func process(chunk: [Float]) async throws -> LiveStreamStep {
        guard !chunk.isEmpty else {
            return try await state.drainStepThrowing()
        }
        let frames = PCM16Converter.pcm16Frames(from: chunk, frameSizeSamples: config.frameSizeSamples)
        let lastSeq = try await state.enqueue(frames: frames)
        // Send now if the transport is ready; if it is still connecting,
        // the connect task flushes the queue when it opens. Either way
        // we do not return until this chunk's audio has been sent, so
        // queued-but-unprocessed audio still counts as coordinator lag.
        await flushLoop()
        try await waitUntilSent(lastSeq)
        return try await state.drainStepThrowing()
    }

    public func stop() async throws -> LiveStreamStep {
        guard await state.claimStop() else {
            // Repeat stop: wait for the owning stop to finish, then
            // return empty — the flush is delivered exactly once by the
            // first caller.
            while true {
                if await state.isStopFinished { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            return .empty
        }
        do {
            let step = try await performStop()
            await state.finishStop()
            return step
        } catch {
            await state.finishStop()
            throw error
        }
    }

    // MARK: - Internals

    private func performStop() async throws -> LiveStreamStep {
        if let failure = await state.failure {
            await cancelTransportIfNeeded()
            receiveTask?.cancel()
            connectTask?.cancel()
            throw failure
        }
        await state.beginStop()

        if await state.socketOpen {
            do {
                for message in config.closeMessages() {
                    try await transport.send(message)
                }
            } catch {
                let mapped = Self.mapTransportError(error)
                await state.latchFailure(mapped)
                await cancelTransportIfNeeded()
                receiveTask?.cancel()
                connectTask?.cancel()
                throw mapped
            }
            let drained = await waitForDrain(timeout: config.stopTimeout)
            if let failure = await state.failure {
                await cancelTransportIfNeeded()
                receiveTask?.cancel()
                connectTask?.cancel()
                throw failure
            }
            if Task.isCancelled {
                await cancelTransportIfNeeded()
                receiveTask?.cancel()
                connectTask?.cancel()
                throw CancellationError()
            }
            guard drained else {
                let timeoutError = STTError.networkError(
                    "Live session timed out waiting for final results after close"
                )
                await state.latchFailure(timeoutError)
                await cancelTransportIfNeeded()
                receiveTask?.cancel()
                connectTask?.cancel()
                throw timeoutError
            }
        }

        // Never opened (close-before-open) or drained: cancel everything
        // exactly once. Queued-but-unsent audio is abandoned here; any
        // process() still waiting on it fails via the stopping state.
        await cancelTransportIfNeeded()
        receiveTask?.cancel()
        connectTask?.cancel()
        return await state.finishDrainForStop()
    }

    private func waitForDrain(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(max(0, timeout))
        while true {
            if await state.isDrainComplete { return true }
            if Task.isCancelled { return false }
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func waitUntilSent(_ seq: Int) async throws {
        while true {
            if await state.isSentThrough(seq) { return }
            if let error = await state.terminalError { throw error }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func cancelTransportIfNeeded() async {
        if await state.claimTransportCancel() {
            transport.cancel()
        }
    }

    private func runConnect() async {
        do {
            try await transport.connect()
            await state.markOpen()
            do {
                for message in config.onOpenMessages() {
                    try await transport.send(message)
                }
            } catch {
                await state.latchFailureUnlessStopping(Self.mapTransportError(error))
                return
            }
            await state.markAudioReady()
            await flushLoop()
        } catch {
            if Task.isCancelled {
                await state.markReceiveEnded()
                return
            }
            await state.latchFailureUnlessStopping(Self.mapTransportError(error))
        }
    }

    private func flushLoop() async {
        while await state.claimFlush() {
            var sendFailed = false
            while let frame = await state.nextFrame() {
                do {
                    for message in config.audioMessages(frame.data) {
                        try await transport.send(message)
                    }
                    await state.markSent(frame.seq)
                } catch {
                    await state.latchFailureUnlessStopping(Self.mapTransportError(error))
                    sendFailed = true
                    break
                }
            }
            await state.endFlush()
            if sendFailed { return }
        }
    }

    private func runReceiveLoop() async {
        while !Task.isCancelled {
            let message: WebSocketMessage
            do {
                message = try await transport.receive()
            } catch {
                if Task.isCancelled { break }
                await state.latchFailureUnlessStopping(Self.mapTransportError(error))
                break
            }
            do {
                let event = try config.parseEvent(message)
                await state.apply(event)
            } catch {
                await state.latchFailure(Self.mapParseError(error))
                break
            }
            if config.isTerminalEvent(message) {
                await state.markTerminal()
            }
        }
        await state.markReceiveEnded()
    }

    private static func mapTransportError(_ error: Error) -> STTError {
        if let sttError = error as? STTError { return sttError }
        if error is CancellationError {
            return .networkError("Live session cancelled")
        }
        return .networkError(String(describing: error))
    }

    private static func mapParseError(_ error: Error) -> STTError {
        if let sttError = error as? STTError { return sttError }
        if error is CancellationError {
            return .networkError("Live session cancelled")
        }
        return .decodingError(String(describing: error))
    }
}
