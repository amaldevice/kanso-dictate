import Foundation

/// One pushed transcript event from a WebSocket provider, classified by
/// the provider's parser into the bridge's committed/pending model.
public enum PushTranscriptEvent: Sendable, Equatable {
    /// Latest interim result for the current segment: replaces pending.
    case interim(text: String, language: String?)
    /// Provider-final result: appended to committed text, never revised.
    case final(text: String, language: String?)
    /// The provider acknowledged session setup (e.g. Gemini
    /// `setupComplete`, OpenAI `session.updated`): no text effect, but
    /// when the config requires it, buffered audio may now be sent.
    case setupComplete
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
    /// Bounded wait for connection plus setup acknowledgement when
    /// `requiresSetupComplete` is true; measured from session start
    /// via the injected clock as a single combined deadline. Expiry
    /// latches a network error.
    public var setupTimeout: TimeInterval
    /// Parses one transport message into a transcript event. Throwing
    /// surfaces as `STTError.decodingError` (unless the error already is
    /// an `STTError`, which is passed through).
    public var parseEvent: @Sendable (WebSocketMessage) throws -> PushTranscriptEvent
    /// Encodes one PCM16 audio frame for the wire.
    public var audioMessages: @Sendable (Data) -> [WebSocketMessage]
    /// Invoked after each audio frame is successfully sent (just
    /// before it is marked sent): providers count transmitted frames here (e.g.
    /// Speechmatics' `EndOfStream.last_seq_no`) so failed sends never
    /// inflate the count (#74).
    public var didSendFrame: @Sendable () -> Void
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
    /// When true, buffered audio is held until the parser emits
    /// `.setupComplete` (providers with a setup acknowledgement such
    /// as Gemini/OpenAI); false keeps the wire-order fallback (audio
    /// flushes once the on-open messages are sent).
    public var requiresSetupComplete: Bool
    /// True only for providers whose contract completes the stop
    /// drain by the server terminating the socket after the close
    /// hook (no terminal event exists: Deepgram/AssemblyAI/Rev.ai).
    /// For those, a generic receive failure while stopping is the
    /// legitimate drain-complete signal; a clean socket close
    /// (`CancellationError` from the transport) completes the drain
    /// for every provider. An abnormal close
    /// (`WebSocketAbnormalCloseError`) always force-latches and
    /// `stop()` throws (#73/#76). Default false.
    public var socketCloseCompletesDrain: Bool
    /// After the first terminal event, drain stays open this long
    /// (per the injected clock) so a trailing final in a separate
    /// message still lands before `stop()` completes (#76); a final
    /// arriving during the window re-anchors it (activity-based).
    /// Zero completes at the terminal event. Receive-end always
    /// completes immediately (nothing more can arrive).
    public var terminalSettleInterval: TimeInterval
    /// When true, sends are paced so cumulative audio sent never runs
    /// more than ~1 s ahead of wall-clock since the socket opened
    /// (AssemblyAI's real-time streaming contract, #55).
    public var paceAudioToRealTime: Bool
    /// Clock seam for pacing/deadlines (injectable so pacing tests
    /// stay fast and deterministic); defaults to the monotonic
    /// `ProcessInfo.processInfo.systemUptime` (durations only, so a
    /// wall-clock adjustment cannot stretch or skip a deadline).
    public var clock: @Sendable () -> TimeInterval
    /// Sleep seam for pacing delays; defaults to `Task.sleep`.
    public var sleeper: @Sendable (TimeInterval) async -> Void

    public init(
        frameSizeSamples: Int = 16_000,
        stopTimeout: TimeInterval = 3,
        setupTimeout: TimeInterval = 10,
        parseEvent: @escaping @Sendable (WebSocketMessage) throws -> PushTranscriptEvent,
        audioMessages: @escaping @Sendable (Data) -> [WebSocketMessage] = { [.data($0)] },
        didSendFrame: @escaping @Sendable () -> Void = {},
        onOpenMessages: @escaping @Sendable () -> [WebSocketMessage] = { [] },
        closeMessages: @escaping @Sendable () -> [WebSocketMessage] = { [] },
        isTerminalEvent: @escaping @Sendable (WebSocketMessage) -> Bool = { _ in false },
        requiresSetupComplete: Bool = false,
        socketCloseCompletesDrain: Bool = false,
        terminalSettleInterval: TimeInterval = 0,
        paceAudioToRealTime: Bool = false,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleeper: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            let nanoseconds = UInt64(max(0, seconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
        }
    ) {
        self.frameSizeSamples = frameSizeSamples
        self.stopTimeout = stopTimeout
        self.setupTimeout = setupTimeout
        self.parseEvent = parseEvent
        self.audioMessages = audioMessages
        self.didSendFrame = didSendFrame
        self.onOpenMessages = onOpenMessages
        self.closeMessages = closeMessages
        self.isTerminalEvent = isTerminalEvent
        self.requiresSetupComplete = requiresSetupComplete
        self.socketCloseCompletesDrain = socketCloseCompletesDrain
        self.terminalSettleInterval = terminalSettleInterval
        self.paceAudioToRealTime = paceAudioToRealTime
        self.clock = clock
        self.sleeper = sleeper
    }
}

/// Mutable bridge state. Synchronous actor methods only (no suspended
/// continuations): callers poll cheap snapshots, which keeps every
/// transition atomic and free of actor-reentrancy hazards.
private actor PushEventBridgeState {
    let sessionID: UUID
    private let requiresSetupComplete: Bool
    private let socketCloseCompletesDrain: Bool
    private let terminalSettleInterval: TimeInterval
    private let paceAudioToRealTime: Bool
    private let clock: @Sendable () -> TimeInterval
    /// Injected-clock time at session creation: the setup deadline's
    /// origin while the socket has not opened yet (#72).
    private let startedAt: TimeInterval

    private(set) var socketOpen = false
    private var onOpenSent = false
    private var setupCompleteSeen = false
    /// Audio may flow once the socket is open and the on-open
    /// messages are sent — plus, for setup-gated providers, once the
    /// setup acknowledgement has been parsed.
    private var audioReady: Bool {
        socketOpen && onOpenSent && (!requiresSetupComplete || setupCompleteSeen)
    }
    private(set) var failure: STTError?
    private var stopping = false
    private var stopped = false
    private var stopClaimed = false
    private var stopFinished = false
    private(set) var terminalSeen = false
    private var settleAnchorAt: TimeInterval?
    private var receiveEnded = false
    private var transportCancelClaimed = false

    private var committedQueue: [String] = []
    private var latestPending = ""
    private var latestLanguage: String?

    private var pendingFrames: [(seq: Int, data: Data)] = []
    private var nextSeq = 0
    private var sentThrough = -1
    private var flushClaimed = false
    /// Pacing bookkeeping: wall-clock (per the injected clock) when
    /// the socket opened, and cumulative PCM16 audio seconds sent.
    private var socketOpenedAt: TimeInterval?
    private var audioSecondsSent: TimeInterval = 0

    init(
        sessionID: UUID,
        requiresSetupComplete: Bool = false,
        socketCloseCompletesDrain: Bool = false,
        terminalSettleInterval: TimeInterval = 0,
        paceAudioToRealTime: Bool = false,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.sessionID = sessionID
        self.requiresSetupComplete = requiresSetupComplete
        self.socketCloseCompletesDrain = socketCloseCompletesDrain
        self.terminalSettleInterval = terminalSettleInterval
        self.paceAudioToRealTime = paceAudioToRealTime
        self.clock = clock
        self.startedAt = clock()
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

    var isDrainComplete: Bool {
        if receiveEnded { return true }
        guard terminalSeen, let settleAnchorAt else { return false }
        return clock() >= settleAnchorAt + terminalSettleInterval
    }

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

    /// True when the connection never completed within `timeout`, measured
    /// from session start (`startedAt`) as one combined monotonic deadline.
    /// Setup-gated providers also need the setup acknowledgement (#72);
    /// for the others only the socket open is bounded.
    func connectTimeoutExpired(_ timeout: TimeInterval) -> Bool {
        guard failure == nil, clock() - startedAt > timeout else { return false }
        return requiresSetupComplete ? !setupCompleteSeen : !socketOpen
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

    func markSent(_ seq: Int, frameDurationSeconds: TimeInterval = 0) {
        sentThrough = max(sentThrough, seq)
        audioSecondsSent += frameDurationSeconds
    }

    /// Seconds the next frame must wait so cumulative audio sent
    /// stays within ~1 s of wall-clock since the socket opened.
    /// Zero when pacing is off or the frame fits the allowance.
    func paceDelay(frameDurationSeconds: TimeInterval) -> TimeInterval {
        guard paceAudioToRealTime, let socketOpenedAt else { return 0 }
        let elapsed = clock() - socketOpenedAt
        let targetSent = audioSecondsSent + frameDurationSeconds - 1.0
        return max(0, targetSent - elapsed)
    }

    /// True once sending must stop (stopping/stopped/failed) — the
    /// flush loop rechecks this after a pacing sleep so an audio
    /// frame can never land after the close hook.
    var sendAborted: Bool {
        stopping || stopped || failure != nil
    }

    func endFlush() {
        flushClaimed = false
    }

    // MARK: Connection lifecycle

    func markOpen() {
        if !socketOpen {
            socketOpenedAt = clock()
        }
        socketOpen = true
    }

    func markOnOpenSent() {
        onOpenSent = true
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
        case .setupComplete:
            // Latched even if the on-open sends have not finished
            // yet; `audioReady` also requires those, so ordering
            // races cannot release audio early. A late ack after a
            // latched failure (e.g. setup timeout) must not resurrect.
            if failure == nil {
                setupCompleteSeen = true
            }
        case .interim(let text, let language):
            latestPending = text
            if let language { latestLanguage = language }
        case .final(let text, let language):
            if terminalSeen {
                // Activity-based settle (#76): a final arriving after
                // the terminal event re-anchors the settle window at
                // this final, so trailing finals in separate messages
                // extend the drain instead of being cut off by a
                // window anchored only at the terminal. The overall
                // stop timeout still bounds the wait.
                settleAnchorAt = clock()
            }
            if !text.isEmpty {
                committedQueue.append(text)
            }
            // The segment's interim is superseded by its final.
            latestPending = ""
            if let language { latestLanguage = language }
        }
    }

    func markTerminal() {
        if settleAnchorAt == nil {
            settleAnchorAt = clock()
        }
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

    /// Latches a transport failure unless it is the expected noise of
    /// our own doing: we already cancelled the transport locally, or
    /// the terminal event already arrived (a close after terminal is
    /// legitimate). Merely stopping does NOT suppress (#73): a remote
    /// disconnect during the stop drain must latch so `stop()` throws
    /// instead of returning the buffered prefix as complete — except
    /// for providers whose documented contract completes drain by
    /// server socket-close (`socketCloseCompletesDrain`, no terminal
    /// event exists), where that close remains the drain signal.
    func latchTransportFailure(_ error: STTError) {
        guard !stopped, failure == nil else { return }
        guard !transportCancelClaimed, !terminalSeen else { return }
        guard !(stopping && socketCloseCompletesDrain) else { return }
        failure = error
    }

    /// Latches an abnormal socket close unconditionally — even while
    /// stopping or after the terminal event (e.g. during the settle
    /// window, where trailing finals may still be in flight and the
    /// drop may have lost them) — unless our own transport cancel
    /// already claimed the close, in which case the error is the
    /// expected noise of that cancel.
    func latchAbnormalClose(_ error: STTError) {
        guard !stopped, failure == nil, !transportCancelClaimed else { return }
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
        self.state = PushEventBridgeState(
            sessionID: sessionID,
            requiresSetupComplete: config.requiresSetupComplete,
            socketCloseCompletesDrain: config.socketCloseCompletesDrain,
            terminalSettleInterval: config.terminalSettleInterval,
            paceAudioToRealTime: config.paceAudioToRealTime,
            clock: config.clock
        )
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
            if let error = await connectTimeoutErrorIfExpired() { throw error }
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
        // A failure latched during the never-opened stop window (before
        // our cancel claim) must surface, not be flushed as success.
        // Expected cancel noise after the claim is suppressed by
        // `latchTransportFailure`, so this is nil on the clean paths.
        if let failure = await state.failure {
            throw failure
        }
        return await state.finishDrainForStop()
    }

    private func waitForDrain(timeout: TimeInterval) async -> Bool {
        // Monotonic, so a wall-clock change cannot stretch or skip it.
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
        while true {
            if await state.isDrainComplete { return true }
            if Task.isCancelled { return false }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                // The deadline bounds the settle window; it must not turn a
                // transcript the provider already completed into a timeout.
                return await state.terminalSeen
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Latches and returns the connect-timeout error when the deadline
    /// has expired (cancelling the transport so a hung connect unblocks);
    /// nil otherwise. Shared by `waitUntilOpen` and `waitUntilSent` (#72).
    /// A late open after this point is ignored: the failure is latched.
    private func connectTimeoutErrorIfExpired() async -> STTError? {
        guard await state.connectTimeoutExpired(config.setupTimeout) else { return nil }
        let error = STTError.networkError(
            config.requiresSetupComplete ? "Live setup acknowledgement timed out" : "Live connection timed out"
        )
        await state.latchFailure(error)
        await cancelTransportIfNeeded()
        return error
    }

    private func waitUntilSent(_ seq: Int) async throws {
        while true {
            if await state.isSentThrough(seq) { return }
            if let error = await connectTimeoutErrorIfExpired() { throw error }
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
                await state.latchTransportFailure(Self.mapTransportError(error))
                return
            }
            await state.markOnOpenSent()
            // For setup-gated providers this flush is a no-op until
            // the receive loop parses `.setupComplete` (which then
            // triggers its own flush); others flush buffered audio
            // now, preserving the wire-order fallback.
            await flushLoop()
        } catch {
            if Task.isCancelled {
                await state.markReceiveEnded()
                return
            }
            await state.latchTransportFailure(Self.mapTransportError(error))
        }
    }

    private func flushLoop() async {
        while await state.claimFlush() {
            var sendFailed = false
            var aborted = false
            while let frame = await state.nextFrame() {
                // PCM16 at 16 kHz: 2 bytes per sample.
                let frameDuration = TimeInterval(frame.data.count / 2) / 16_000
                if config.paceAudioToRealTime {
                    var delay = await state.paceDelay(frameDurationSeconds: frameDuration)
                    while delay > 0 {
                        if Task.isCancelled {
                            aborted = true
                            break
                        }
                        if await state.sendAborted {
                            aborted = true
                            break
                        }
                        await config.sleeper(delay)
                        if Task.isCancelled {
                            aborted = true
                            break
                        }
                        if await state.sendAborted {
                            aborted = true
                            break
                        }
                        delay = await state.paceDelay(frameDurationSeconds: frameDuration)
                    }
                    if aborted { break }
                }
                do {
                    for message in config.audioMessages(frame.data) {
                        try await transport.send(message)
                    }
                    // Before `markSent`, which releases a waiting `process`:
                    // a stop right after it must see this frame counted.
                    config.didSendFrame()
                    await state.markSent(frame.seq, frameDurationSeconds: frameDuration)
                } catch {
                    await state.latchTransportFailure(Self.mapTransportError(error))
                    sendFailed = true
                    break
                }
            }
            await state.endFlush()
            if sendFailed || aborted { return }
        }
    }

    private func runReceiveLoop() async {
        while !Task.isCancelled {
            let message: WebSocketMessage
            do {
                message = try await transport.receive()
            } catch {
                if Task.isCancelled { break }
                if error is CancellationError {
                    // Clean socket close (normal/going-away): legitimate
                    // drain end after a terminal event, for
                    // `socketCloseCompletesDrain` providers while
                    // stopping, or after our own cancel. Otherwise (a
                    // clean close before a terminal event on a
                    // terminal-event provider, or mid-session) latch so
                    // `stop()` does not silently return a truncated
                    // transcript (#73).
                    await state.latchTransportFailure(
                        .networkError("WebSocket closed before session completed")
                    )
                    break
                }
                if error is WebSocketAbnormalCloseError {
                    await state.latchAbnormalClose(Self.mapTransportError(error))
                    break
                }
                await state.latchTransportFailure(Self.mapTransportError(error))
                break
            }
            do {
                let event = try config.parseEvent(message)
                await state.apply(event)
                if event == .setupComplete {
                    // Setup-gated providers: release buffered audio
                    // now that the acknowledgement has been parsed
                    // (a `process` already waiting in
                    // `waitUntilSent` does not flush itself).
                    await flushLoop()
                }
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
        if let abnormal = error as? WebSocketAbnormalCloseError {
            return .networkError("WebSocket closed abnormally (code \(abnormal.closeCode))")
        }
        if error is CancellationError {
            return .networkError("Live session cancelled")
        }
        // `localizedDescription`, so a URL (and any key in it) never leaks.
        return .networkError(error.localizedDescription)
    }

    private static func mapParseError(_ error: Error) -> STTError {
        if let sttError = error as? STTError { return sttError }
        if error is CancellationError {
            return .networkError("Live session cancelled")
        }
        return .decodingError(String(describing: error))
    }
}
