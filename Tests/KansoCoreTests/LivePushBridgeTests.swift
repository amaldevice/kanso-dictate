import Foundation
import KansoCore

// #52: WebSocket transport seam + push-event bridge tests. All tests run
// against FakeWebSocketTransport; no network or real API keys.

func runLivePushBridgeTests() async throws {
    testPCM16Conversion()
    testPCM16FrameSubdivision()
    print("✔ PCM16 conversion and frame subdivision verified")
    try await testPushBridgeInterimOnly()
    try await testPushBridgeSeveralFinalsBetweenChunks()
    print("✔ Push bridge interim/final draining verified")
    try await testPushBridgeFinalAfterLastChunk()
    print("✔ Push bridge stop flush exactly-once verified")
    try await testPushBridgePreOpenBuffering()
    print("✔ Push bridge pre-open buffering verified")
    try await testPushBridgeRealTimePacing()
    print("✔ Push bridge real-time pacing (fake clock) verified")
    try await testPushBridgeCloseBeforeOpen()
    print("✔ Push bridge close-before-open verified")
    try await testPushBridgeSendFailure()
    try await testPushBridgeDidSendFrameHook()
    try await testPushBridgeReceiveFailure()
    try await testPushBridgeMalformedEvent()
    print("✔ Push bridge transport/parse failure surfacing verified")
    try await testPushBridgeStopTimeout()
    try await testPushBridgeStopDrainsFinalsAfterClose()
    print("✔ Push bridge stop drain/timeout verified")
    try await testPushBridgeSupersededSessionGuard()
    print("✔ Push bridge superseded-session guard verified")
    try await testPushBridgeSetupTimeout()
    try await testPushBridgeSetupTimeoutBeforeOpen()
    try await testPushBridgeSetupTimeoutCombinedDeadline()
    try await testPushBridgeSetupCompleteBeforeDeadline()
    print("✔ Push bridge setup-ack deadline (#72) verified")
    try await testPushBridgeConnectTimeoutWithoutSetupGate()
    try await testPushBridgeOpenedWithoutSetupGateIgnoresDeadline()
    print("✔ Push bridge connect deadline without setup gate verified")
    try await testPushBridgeReceiveFailureDuringStopDrain()
    try await testPushBridgeTerminalThenReceiveFailureDuringStop()
    try await testPushBridgeCleanCloseBeforeTerminalFailsStop()
    try await testPushBridgeAbnormalCloseAfterTerminalDuringSettle()
    try await testPushBridgeCleanCloseCompletesSocketCloseDrain()
    print("✔ Push bridge abnormal disconnect during stop drain (#73) verified")
    try await testPushBridgeTerminalSettleWindow()
    try await testPushBridgeFinalExtendsSettleWindow()
    try await testPushBridgeZeroSettleCompletesAtTerminal()
    print("✔ Push bridge terminal settle window (#76) verified")
}

// MARK: - Fixtures

private enum FixtureError: Error {
    case boom
}

/// Tiny fixture wire format: "interim:<text>", "final:<text>", "done"
/// (terminal), "malformed" (parser throws), anything else ignored.
private let fixtureParser: @Sendable (WebSocketMessage) throws -> PushTranscriptEvent = { message in
    guard case .string(let text) = message else { return .ignored }
    if text.hasPrefix("final:") {
        return PushTranscriptEvent.final(String(text.dropFirst(6)))
    }
    if text.hasPrefix("interim:") {
        return PushTranscriptEvent.interim(String(text.dropFirst(8)))
    }
    if text == "setup" {
        return .setupComplete
    }
    if text == "malformed" {
        throw STTError.decodingError("bad fixture event")
    }
    return .ignored
}

private func makeFixtureConfig(
    stopTimeout: TimeInterval = 1,
    frameSizeSamples: Int = 16_000,
    closeMessages: [WebSocketMessage] = []
) -> PushEventLiveSessionConfig {
    PushEventLiveSessionConfig(
        frameSizeSamples: frameSizeSamples,
        stopTimeout: stopTimeout,
        parseEvent: fixtureParser,
        audioMessages: { [.data($0)] },
        onOpenMessages: { [] },
        closeMessages: { closeMessages },
        isTerminalEvent: { message in
            if case .string("done") = message { return true }
            return false
        }
    )
}

private func makeFixtureSession(
    opened: Bool = true,
    config: PushEventLiveSessionConfig? = nil
) -> (session: PushEventLiveSession, transport: FakeWebSocketTransport) {
    let transport = FakeWebSocketTransport(opened: opened)
    let session = PushEventLiveSession(transport: transport, config: config ?? makeFixtureConfig())
    return (session, transport)
}

/// Controllable fake transport: `connect()` suspends until `open()` (or a
/// failure/cancel), `send` before open throws, `receive()` suspends until
/// `deliver(_:)` or an injected failure.
private final class FakeWebSocketTransport: WebSocketTransport, @unchecked Sendable {
    private struct State {
        var opened = false
        var cancelled = false
        var cancelCount = 0
        var sent: [WebSocketMessage] = []
        var buffered: [WebSocketMessage] = []
        var receiveWaiters: [CheckedContinuation<WebSocketMessage, Error>] = []
        var connectWaiters: [CheckedContinuation<Void, Error>] = []
        var sendError: Error?
        var receiveError: Error?
        var connectError: Error?
    }

    private let box: LockedBox<State>

    init(opened: Bool = false) {
        box = LockedBox(State(opened: opened))
    }

    var sentMessages: [WebSocketMessage] { box.value.sent }
    var cancelCount: Int { box.value.cancelCount }

    func connect() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var immediateError: Error?
            var resumeNow = false
            box.withLock { state in
                if state.cancelled {
                    immediateError = CancellationError()
                } else if let connectError = state.connectError {
                    immediateError = connectError
                } else if state.opened {
                    resumeNow = true
                } else {
                    state.connectWaiters.append(continuation)
                }
            }
            if resumeNow {
                continuation.resume()
            } else if let immediateError {
                continuation.resume(throwing: immediateError)
            }
        }
    }

    func send(_ message: WebSocketMessage) async throws {
        var failure: Error?
        box.withLock { state in
            if let sendError = state.sendError {
                failure = sendError
            } else if state.cancelled {
                failure = STTError.networkError("transport cancelled")
            } else if !state.opened {
                failure = STTError.networkError("send before open")
            } else {
                state.sent.append(message)
            }
        }
        if let failure { throw failure }
    }

    func receive() async throws -> WebSocketMessage {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<WebSocketMessage, Error>) in
            var immediate: WebSocketMessage?
            var failure: Error?
            box.withLock { state in
                if let receiveError = state.receiveError {
                    failure = receiveError
                } else if state.cancelled {
                    failure = STTError.networkError("transport cancelled")
                } else if !state.buffered.isEmpty {
                    immediate = state.buffered.removeFirst()
                } else {
                    state.receiveWaiters.append(continuation)
                }
            }
            if let immediate {
                continuation.resume(returning: immediate)
            } else if let failure {
                continuation.resume(throwing: failure)
            }
        }
    }

    func cancel() {
        var connectWaiters: [CheckedContinuation<Void, Error>] = []
        var receiveWaiters: [CheckedContinuation<WebSocketMessage, Error>] = []
        box.withLock { state in
            state.cancelCount += 1
            state.cancelled = true
            connectWaiters = state.connectWaiters
            state.connectWaiters = []
            receiveWaiters = state.receiveWaiters
            state.receiveWaiters = []
        }
        let error = STTError.networkError("transport cancelled")
        connectWaiters.forEach { $0.resume(throwing: error) }
        receiveWaiters.forEach { $0.resume(throwing: error) }
    }

    func open() {
        var waiters: [CheckedContinuation<Void, Error>] = []
        box.withLock { state in
            state.opened = true
            waiters = state.connectWaiters
            state.connectWaiters = []
        }
        waiters.forEach { $0.resume() }
    }

    func deliver(_ message: WebSocketMessage) {
        var waiter: CheckedContinuation<WebSocketMessage, Error>?
        box.withLock { state in
            if state.cancelled || state.receiveError != nil { return }
            if !state.receiveWaiters.isEmpty {
                waiter = state.receiveWaiters.removeFirst()
            } else {
                state.buffered.append(message)
            }
        }
        waiter?.resume(returning: message)
    }

    func failConnect(with error: Error) {
        var waiters: [CheckedContinuation<Void, Error>] = []
        box.withLock { state in
            state.connectError = error
            waiters = state.connectWaiters
            state.connectWaiters = []
        }
        waiters.forEach { $0.resume(throwing: error) }
    }

    func failReceive(with error: Error) {
        var waiters: [CheckedContinuation<WebSocketMessage, Error>] = []
        box.withLock { state in
            state.receiveError = error
            waiters = state.receiveWaiters
            state.receiveWaiters = []
        }
        waiters.forEach { $0.resume(throwing: error) }
    }

    func failSends(with error: Error) {
        box.withLock { $0.sendError = error }
    }
}

private func pushPollPeek(
    _ session: PushEventLiveSession,
    until predicate: (LiveStreamStep) -> Bool
) async -> LiveStreamStep {
    var last = LiveStreamStep.empty
    for _ in 0..<100 {
        last = await session.peekStep()
        if predicate(last) { return last }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return last
}

private func pushPollUntil(
    _ condition: () -> Bool
) async -> Bool {
    for _ in 0..<100 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

private func assertNetworkError(_ error: Error?, _ message: String) {
    if let sttError = error as? STTError, case .networkError = sttError {
        return
    }
    assertionFailure("\(message) (got \(String(describing: error)))")
}

// MARK: - PCM16 conversion

private func testPCM16Conversion() {
    // Silence stays silence.
    assert(PCM16Converter.pcm16Data(from: [0, 0, 0]) == Data([0, 0, 0, 0, 0, 0]), "Silence must stay silence")
    // Full-scale positive: 1.0 -> 32767 (0x7FFF little-endian).
    assert(PCM16Converter.pcm16Data(from: [1.0]) == Data([0xFF, 0x7F]), "Full-scale positive must be 32767 LE")
    // Full-scale negative: -1.0 -> -32767 (0x8001 little-endian), per WAVWriter idiom.
    assert(PCM16Converter.pcm16Data(from: [-1.0]) == Data([0x01, 0x80]), "Full-scale negative must be -32767 LE")
    // Half scale: 0.5 * 32767 = 16383.5 -> 16383 (0x3FFF little-endian).
    assert(PCM16Converter.pcm16Data(from: [0.5]) == Data([0xFF, 0x3F]), "Half scale mismatch")
    // Out-of-range values clip instead of wrapping/trapping.
    assert(PCM16Converter.pcm16Data(from: [2.0]) == Data([0xFF, 0x7F]), "Over-range must clip to 32767")
    assert(PCM16Converter.pcm16Data(from: [-2.0]) == Data([0x01, 0x80]), "Under-range must clip to -32767")
    // NaN converts to silence rather than trapping.
    assert(PCM16Converter.pcm16Data(from: [Float.nan]) == Data([0, 0]), "NaN must convert to silence")
    // Empty input is empty output.
    assert(PCM16Converter.pcm16Data(from: []).isEmpty, "Empty samples must give empty data")
}

private func testPCM16FrameSubdivision() {
    let samples: [Float] = [0.1, 0.2, 0.3, 0.4, 0.5]
    let frames = PCM16Converter.subdividedFrames(from: samples, frameSizeSamples: 2)
    assert(frames.map(\.count) == [2, 2, 1], "Subdivision sizes mismatch: \(frames.map(\.count))")
    assert(frames[0] == [0.1, 0.2] && frames[2] == [0.5], "Subdivision content mismatch")
    // Non-positive frame size means "whole chunk as one frame".
    assert(PCM16Converter.subdividedFrames(from: samples, frameSizeSamples: 0) == [samples], "Zero frame size must yield one frame")
    assert(PCM16Converter.subdividedFrames(from: samples, frameSizeSamples: -3) == [samples], "Negative frame size must yield one frame")
    // Empty input yields no frames.
    assert(PCM16Converter.subdividedFrames(from: [], frameSizeSamples: 2).isEmpty, "Empty input must yield no frames")
    // The Data convenience composes subdivision + conversion.
    let dataFrames = PCM16Converter.pcm16Frames(from: samples, frameSizeSamples: 2)
    assert(dataFrames.map(\.count) == [4, 4, 2], "PCM16 frame byte counts mismatch: \(dataFrames.map(\.count))")
    assert(
        dataFrames[0] == PCM16Converter.pcm16Data(from: [0.1, 0.2]),
        "PCM16 frames must equal per-frame conversion"
    )
}

// MARK: - Bridge draining

private func testPushBridgeInterimOnly() async throws {
    let (session, transport) = makeFixtureSession()
    transport.deliver(.string("interim:hel"))
    var peeked = await pushPollPeek(session) { $0.pendingText == "hel" }
    assert(peeked.pendingText == "hel", "Interim must become pending, got [\(peeked.pendingText)]")
    assert(peeked.committedDelta.isEmpty, "Interim must never commit, got [\(peeked.committedDelta)]")

    transport.deliver(.string("interim:hello"))
    peeked = await pushPollPeek(session) { $0.pendingText == "hello" }
    assert(peeked.pendingText == "hello", "Newer interim must replace pending, got [\(peeked.pendingText)]")

    // No new events: a chunk returns an empty delta with the last pending snapshot.
    let step = try await session.process(chunk: [0.1, 0.2])
    assert(step.committedDelta.isEmpty, "No-event chunk must have empty delta, got [\(step.committedDelta)]")
    assert(step.pendingText == "hello", "No-event chunk must repeat last pending, got [\(step.pendingText)]")
}

private func testPushBridgeSeveralFinalsBetweenChunks() async throws {
    let (session, transport) = makeFixtureSession()
    transport.deliver(.string("interim:one-ish"))
    transport.deliver(.string("final:one"))
    transport.deliver(.string("final:two"))
    transport.deliver(.string("final:three"))
    let peeked = await pushPollPeek(session) { $0.committedDelta == "one two three" }
    assert(peeked.committedDelta == "one two three", "Finals must concatenate in arrival order, got [\(peeked.committedDelta)]")
    assert(peeked.pendingText.isEmpty, "Final must clear the segment interim, got [\(peeked.pendingText)]")

    let step = try await session.process(chunk: [0.1])
    assert(step.committedDelta == "one two three", "Drained delta mismatch: [\(step.committedDelta)]")
    assert(step.pendingText.isEmpty, "Pending must stay cleared after final, got [\(step.pendingText)]")

    // Draining is destructive: the next chunk does not repeat the finals.
    let next = try await session.process(chunk: [0.1])
    assert(next.committedDelta.isEmpty, "Finals must drain exactly once, got [\(next.committedDelta)]")
}

private func testPushBridgeFinalAfterLastChunk() async throws {
    let (session, transport) = makeFixtureSession(
        config: makeFixtureConfig(closeMessages: [.string("close")])
    )
    let step = try await session.process(chunk: [0.1, 0.2, 0.3])
    assert(step == LiveStreamStep.empty, "First chunk must be empty, got \(step)")

    transport.deliver(.string("final:tail words"))
    transport.deliver(.string("done"))
    let peeked = await pushPollPeek(session) { $0.committedDelta == "tail words" }
    assert(peeked.committedDelta == "tail words", "Late final must be buffered, got [\(peeked.committedDelta)]")

    let flushed = try await session.stop()
    assert(flushed.committedDelta == "tail words", "Stop must flush buffered finals, got [\(flushed.committedDelta)]")
    let closeCount = transport.sentMessages.filter { $0 == .string("close") }.count
    assert(closeCount == 1, "Close hook must be sent exactly once, got \(closeCount)")
    assert(transport.cancelCount == 1, "Stop must cancel transport exactly once, got \(transport.cancelCount)")

    // Second stop is idempotent and must not redeliver the flush.
    let again = try await session.stop()
    assert(again == LiveStreamStep.empty, "Second stop must return empty, got \(again)")
    assert(transport.cancelCount == 1, "Second stop must not re-cancel, got \(transport.cancelCount)")
}

private func testPushBridgeStopDrainsFinalsAfterClose() async throws {
    let (session, transport) = makeFixtureSession(
        config: makeFixtureConfig(closeMessages: [.string("close")])
    )
    _ = try await session.process(chunk: [0.1])

    let stopTask = Task { try await session.stop() }
    let sawClose = await pushPollUntil {
        transport.sentMessages.contains(.string("close"))
    }
    assert(sawClose, "Stop must send the close hook")

    transport.deliver(.string("final:late final"))
    transport.deliver(.string("done"))
    let flushed = try await stopTask.value
    assert(flushed.committedDelta == "late final", "Stop must drain finals arriving after close, got [\(flushed.committedDelta)]")
}

// MARK: - Pre-open buffering / close-before-open

private func testPushBridgePreOpenBuffering() async throws {
    let config = makeFixtureConfig(frameSizeSamples: 2)
    let (session, transport) = makeFixtureSession(opened: false, config: config)

    let chunk1: [Float] = [0.5, -0.5, 0.25]
    let chunk2: [Float] = [0.1, 0.2]
    let finished1 = LockedBox(false)
    let finished2 = LockedBox(false)
    let task1 = Task { () -> Result<LiveStreamStep, Error> in
        let result: Result<LiveStreamStep, Error>
        do { result = .success(try await session.process(chunk: chunk1)) }
        catch { result = .failure(error) }
        finished1.withLock { $0 = true }
        return result
    }
    // Give task1 a moment to enqueue before task2 starts, so chunk order is pinned.
    try? await Task.sleep(nanoseconds: 100_000_000)
    let task2 = Task { () -> Result<LiveStreamStep, Error> in
        let result: Result<LiveStreamStep, Error>
        do { result = .success(try await session.process(chunk: chunk2)) }
        catch { result = .failure(error) }
        finished2.withLock { $0 = true }
        return result
    }
    try? await Task.sleep(nanoseconds: 100_000_000)
    // process() must not return before the audio is sent: this is what keeps
    // the coordinator's chunk-lag accounting honest for queued audio.
    assert(!finished1.value && !finished2.value, "Pre-open process() must block until audio is sent")
    assert(transport.sentMessages.isEmpty, "No audio may be sent before open, got \(transport.sentMessages)")

    let openWaiter = Task { try await session.waitUntilOpen() }
    transport.open()
    try await openWaiter.value

    let result1 = await task1.value
    let result2 = await task2.value
    guard case .success = result1, case .success = result2 else {
        assertionFailure("Pre-open chunks must succeed after open: \(result1), \(result2)")
        return
    }
    let expectedFrames =
        PCM16Converter.pcm16Frames(from: chunk1, frameSizeSamples: 2)
        + PCM16Converter.pcm16Frames(from: chunk2, frameSizeSamples: 2)
    let expectedMessages = expectedFrames.map(WebSocketMessage.data)
    assert(transport.sentMessages == expectedMessages, "Buffered frames must be sent in order after open, got \(transport.sentMessages)")
}

private func testPushBridgeRealTimePacing() async throws {
    // Fake clock/sleeper: the sleeper advances the fake clock by
    // exactly the requested delay, so pacing is deterministic and
    // instant. Three 1 s frames at socket-open must not burst: the
    // first fits the ~1 s allowance, the other two each wait 1 s.
    let fakeNow = LockedBox<Double>(100)
    let delays = LockedBox<[TimeInterval]>([])
    let config = PushEventLiveSessionConfig(
        frameSizeSamples: 16_000,
        parseEvent: fixtureParser,
        audioMessages: { [.data($0)] },
        paceAudioToRealTime: true,
        clock: { fakeNow.value },
        sleeper: { seconds in
            delays.withLock { $0.append(seconds) }
            fakeNow.withLock { $0 += seconds }
        }
    )
    let transport = FakeWebSocketTransport(opened: true)
    let session = PushEventLiveSession(transport: transport, config: config)
    try await session.waitUntilOpen()

    // 3 s of audio all at once (a pre-open burst, in miniature).
    _ = try await session.process(chunk: [Float](repeating: 0.1, count: 48_000))

    assert(transport.sentMessages.count == 3, "All three frames must eventually be sent, got \(transport.sentMessages.count)")
    for message in transport.sentMessages {
        guard case .data(let data) = message else {
            assertionFailure("Paced frames must be raw PCM16 data, got \(message)")
            continue
        }
        assert(data.count == 32_000, "Each 1 s frame must be 32000 PCM16 bytes, got \(data.count)")
    }
    let recorded = delays.value
    assert(recorded.count == 2, "Frames 2 and 3 must each wait for real time, delays=\(recorded)")
    assert(recorded.allSatisfy { abs($0 - 1.0) < 0.001 }, "Each pacing wait must be ~1 s, delays=\(recorded)")
    assert(abs(fakeNow.value - 102.0) < 0.001, "Fake clock must advance by the total wait, got \(fakeNow.value)")
}

private func testPushBridgeCloseBeforeOpen() async throws {
    let (session, transport) = makeFixtureSession(opened: false)

    let finished = LockedBox(false)
    let processTask = Task { () -> Result<LiveStreamStep, Error> in
        let result: Result<LiveStreamStep, Error>
        do { result = .success(try await session.process(chunk: [0.1, 0.2])) }
        catch { result = .failure(error) }
        finished.withLock { $0 = true }
        return result
    }
    try? await Task.sleep(nanoseconds: 100_000_000)
    assert(!finished.value, "Process must block while the transport is not open")

    let stopped = try await session.stop()
    assert(stopped.committedDelta.isEmpty, "Close-before-open stop must flush nothing, got [\(stopped.committedDelta)]")
    assert(transport.cancelCount == 1, "Close-before-open stop must cancel transport once, got \(transport.cancelCount)")

    let processResult = await processTask.value
    switch processResult {
    case .success(let step):
        assertionFailure("Pending process must fail after close-before-open, got \(step)")
    case .failure(let error):
        assertNetworkError(error, "Pending process must surface a stream error")
    }

    // Idempotent: a second stop returns empty and does not re-cancel.
    let again = try await session.stop()
    assert(again == LiveStreamStep.empty, "Second stop must return empty, got \(again)")
    assert(transport.cancelCount == 1, "Second stop must not re-cancel, got \(transport.cancelCount)")
}

// MARK: - Failures

private func testPushBridgeSendFailure() async throws {
    let (session, transport) = makeFixtureSession()
    try await session.waitUntilOpen()
    transport.failSends(with: FixtureError.boom)

    var thrown: Error?
    do { _ = try await session.process(chunk: [0.1, 0.2]) }
    catch { thrown = error }
    assertNetworkError(thrown, "Send failure must surface as STTError.networkError")
}

private func testPushBridgeDidSendFrameHook() async throws {
    // #74: didSendFrame fires only after a frame is successfully
    // sent (providers count transmitted frames there, e.g.
    // Speechmatics' EndOfStream last_seq_no); a failed send must not
    // count.
    let sentCount = LockedBox(0)
    let config = PushEventLiveSessionConfig(
        frameSizeSamples: 16_000,
        stopTimeout: 1,
        parseEvent: fixtureParser,
        audioMessages: { [.data($0)] },
        didSendFrame: { sentCount.withLock { $0 += 1 } }
    )
    let transport = FakeWebSocketTransport(opened: true)
    let session = PushEventLiveSession(transport: transport, config: config)
    try await session.waitUntilOpen()

    _ = try await session.process(chunk: [0.1])
    assert(sentCount.value == 1, "Successfully sent frame must invoke didSendFrame once, got \(sentCount.value)")

    transport.failSends(with: FixtureError.boom)
    var thrown: Error?
    do { _ = try await session.process(chunk: [0.1]) }
    catch { thrown = error }
    assertNetworkError(thrown, "Send failure must surface as STTError.networkError")
    assert(sentCount.value == 1, "Failed send must not invoke didSendFrame, got \(sentCount.value)")
}

private func testPushBridgeReceiveFailure() async throws {
    let (session, transport) = makeFixtureSession()
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])

    transport.failReceive(with: FixtureError.boom)
    // The receive loop latches the failure asynchronously; poll process()
    // until it surfaces. Each attempt also proves the failure is sticky.
    var surfaced: Error?
    for _ in 0..<100 {
        do { _ = try await session.process(chunk: [0.1]) }
        catch { surfaced = error; break }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    assertNetworkError(surfaced, "Receive failure must surface as STTError.networkError")

    // Stop on a failed session rethrows the latched failure rather than
    // silently succeeding.
    var stopThrown: Error?
    do { _ = try await session.stop() }
    catch { stopThrown = error }
    assertNetworkError(stopThrown, "Stop after receive failure must throw the failure")

    // But stop stays idempotent afterwards.
    let again = try await session.stop()
    assert(again == LiveStreamStep.empty, "Stop after failed stop must return empty, got \(again)")
}

private func testPushBridgeMalformedEvent() async throws {
    let (session, transport) = makeFixtureSession()
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])

    transport.deliver(.string("malformed"))
    var surfaced: Error?
    for _ in 0..<100 {
        do { _ = try await session.process(chunk: [0.1]) }
        catch { surfaced = error; break }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    if let sttError = surfaced as? STTError, case .decodingError = sttError {
        // expected
    } else {
        assertionFailure("Malformed event must surface as STTError.decodingError, got \(String(describing: surfaced))")
    }
}

// MARK: - Stop timeout

private func testPushBridgeStopTimeout() async throws {
    let (session, transport) = makeFixtureSession(
        config: makeFixtureConfig(stopTimeout: 0.2, closeMessages: [.string("close")])
    )
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])

    let started = Date()
    var thrown: Error?
    do { _ = try await session.stop() }
    catch { thrown = error }
    let elapsed = Date().timeIntervalSince(started)
    assertNetworkError(thrown, "Stop timeout must surface as a stream error, not hang")
    assert(elapsed < 5, "Stop timeout must be bounded, took \(elapsed)s")
    assert(transport.cancelCount == 1, "Timed-out stop must cancel transport once, got \(transport.cancelCount)")
    let closeCount = transport.sentMessages.filter { $0 == .string("close") }.count
    assert(closeCount == 1, "Close hook must be sent exactly once before timeout, got \(closeCount)")

    let again = try await session.stop()
    assert(again == LiveStreamStep.empty, "Stop after timeout must return empty, got \(again)")
}

// MARK: - Superseded session guard

private func testPushBridgeSupersededSessionGuard() async throws {
    let (sessionA, transportA) = makeFixtureSession()
    let (sessionB, transportB) = makeFixtureSession()
    assert(sessionA.sessionID != sessionB.sessionID, "Sessions must have distinct identities")

    // Session A ends; late activity on A must not deliver steps, and must
    // not leak into the newer session B.
    _ = try await sessionA.process(chunk: [0.1])
    transportA.deliver(.string("final:from a"))
    _ = await pushPollPeek(sessionA) { $0.committedDelta == "from a" }
    transportA.deliver(.string("done"))
    let flushedA = try await sessionA.stop()
    assert(flushedA.committedDelta == "from a", "Session A must flush its own final, got [\(flushedA.committedDelta)]")

    transportA.deliver(.string("final:stale"))
    transportB.deliver(.string("final:from b"))
    let peekedB = await pushPollPeek(sessionB) { $0.committedDelta == "from b" }
    assert(peekedB.committedDelta == "from b", "Session B must not see session A text, got [\(peekedB.committedDelta)]")

    var thrown: Error?
    do { _ = try await sessionA.process(chunk: [0.1]) }
    catch { thrown = error }
    assertNetworkError(thrown, "Stopped session must refuse new chunks")

    let againA = try await sessionA.stop()
    assert(againA == LiveStreamStep.empty, "Stopped session stop must stay empty, got \(againA)")

    let stepB = try await sessionB.process(chunk: [0.1])
    assert(stepB.committedDelta == "from b", "Session B must deliver its own final, got [\(stepB.committedDelta)]")
}

// MARK: - Setup-ack deadline (#72)

private func makeSetupGatedFixture(now: LockedBox<Double>) -> PushEventLiveSessionConfig {
    PushEventLiveSessionConfig(
        frameSizeSamples: 16_000,
        stopTimeout: 1,
        parseEvent: fixtureParser,
        audioMessages: { [.data($0)] },
        isTerminalEvent: { message in
            if case .string("done") = message { return true }
            return false
        },
        requiresSetupComplete: true,
        clock: { now.value }
    )
}

private func testPushBridgeSetupTimeout() async throws {
    let now = LockedBox<Double>(100)
    let config = makeSetupGatedFixture(now: now)
    let transport = FakeWebSocketTransport(opened: true)
    let session = PushEventLiveSession(transport: transport, config: config)
    try await session.waitUntilOpen()

    // No setupComplete ever arrives; process() must not block forever.
    let finished = LockedBox(false)
    let processTask = Task { () -> Result<LiveStreamStep, Error> in
        let result: Result<LiveStreamStep, Error>
        do { result = .success(try await session.process(chunk: [0.1, 0.2])) }
        catch { result = .failure(error) }
        finished.withLock { $0 = true }
        return result
    }
    try? await Task.sleep(nanoseconds: 100_000_000)
    assert(!finished.value, "Process must block while setup ack is pending (before deadline)")
    // Default setupTimeout is 10s; socket opened at t=100.
    now.withLock { $0 = 111 }
    let completed = await pushPollFinished(finished)
    assert(completed, "Process must fail after setup-ack deadline instead of hanging forever")
    let result = await processTask.value
    switch result {
    case .success(let step):
        assertionFailure("Setup timeout must throw, got success \(step)")
    case .failure(let error):
        assertNetworkError(error, "Setup timeout must surface as STTError.networkError")
        if let sttError = error as? STTError, case .networkError(let msg) = sttError {
            assert(msg.contains("setup"), "Setup timeout error must mention setup, got [\(msg)]")
        }
    }
    assert(transport.cancelCount >= 1, "Setup timeout must cancel transport, got \(transport.cancelCount)")

    // Late setupComplete must not resurrect the latched failure.
    transport.deliver(.string("setup"))
    var thrown: Error?
    do { _ = try await session.process(chunk: [0.1]) }
    catch { thrown = error }
    assertNetworkError(thrown, "Late setupComplete must not resurrect a timed-out session")
}

private func testPushBridgeSetupTimeoutBeforeOpen() async throws {
    // #72: the deadline also covers the connection phase: a socket that
    // never opens must fail waitUntilOpen (measured from session start)
    // instead of suspending forever.
    let now = LockedBox<Double>(100)
    let config = makeSetupGatedFixture(now: now)
    let transport = FakeWebSocketTransport(opened: false)
    let session = PushEventLiveSession(transport: transport, config: config)

    let finished = LockedBox(false)
    let openTask = Task { () -> Result<Void, Error> in
        let result: Result<Void, Error>
        do { try await session.waitUntilOpen(); result = .success(()) }
        catch { result = .failure(error) }
        finished.withLock { $0 = true }
        return result
    }
    try? await Task.sleep(nanoseconds: 100_000_000)
    assert(!finished.value, "waitUntilOpen must block while connecting (before deadline)")
    // Default setupTimeout is 10s; session started at t=100.
    now.withLock { $0 = 111 }
    let completed = await pushPollFinished(finished)
    assert(completed, "waitUntilOpen must fail after setup deadline instead of hanging forever")
    let result = await openTask.value
    switch result {
    case .success:
        assertionFailure("Setup timeout before open must throw, got success")
    case .failure(let error):
        assertNetworkError(error, "Pre-open setup timeout must surface as STTError.networkError")
        if let sttError = error as? STTError, case .networkError(let msg) = sttError {
            assert(msg.contains("setup"), "Pre-open setup timeout error must mention setup, got [\(msg)]")
        }
    }
    assert(transport.cancelCount >= 1, "Pre-open setup timeout must cancel transport, got \(transport.cancelCount)")
}

private func testPushBridgeSetupTimeoutCombinedDeadline() async throws {
    // #72: connection + setup-ack share one combined deadline from
    // session start (opening at t=106 does not grant another 10s).
    let now = LockedBox<Double>(100)
    let config = makeSetupGatedFixture(now: now)
    let transport = FakeWebSocketTransport(opened: false)
    let session = PushEventLiveSession(transport: transport, config: config)

    now.withLock { $0 = 106 }
    transport.open()
    try await session.waitUntilOpen()

    let finished = LockedBox(false)
    let processTask = Task { () -> Result<LiveStreamStep, Error> in
        let result: Result<LiveStreamStep, Error>
        do { result = .success(try await session.process(chunk: [0.1, 0.2])) }
        catch { result = .failure(error) }
        finished.withLock { $0 = true }
        return result
    }
    try? await Task.sleep(nanoseconds: 50_000_000)
    assert(!finished.value, "Process must still wait at t=106 (before combined 10s deadline)")

    now.withLock { $0 = 111 } // 11s since start, only 5s since open
    let completed = await pushPollFinished(finished)
    assert(completed, "Combined setup deadline must expire at t=110, not reset at open")
    let result = await processTask.value
    switch result {
    case .success(let step):
        assertionFailure("Combined setup timeout must throw, got success \(step)")
    case .failure(let error):
        assertNetworkError(error, "Combined setup timeout must surface as STTError.networkError")
    }
}

private func testPushBridgeConnectTimeoutWithoutSetupGate() async throws {
    // Providers without a setup acknowledgement still bound the socket open
    // by setupTimeout; a late open after the timeout must change nothing.
    let now = LockedBox<Double>(100)
    let config = PushEventLiveSessionConfig(
        parseEvent: fixtureParser,
        isTerminalEvent: { _ in false },
        clock: { now.value }
    )
    let transport = FakeWebSocketTransport(opened: false)
    let session = PushEventLiveSession(transport: transport, config: config)

    let finished = LockedBox(false)
    let processTask = Task { () -> Result<LiveStreamStep, Error> in
        let result: Result<LiveStreamStep, Error>
        do { result = .success(try await session.process(chunk: [0.1])) }
        catch { result = .failure(error) }
        finished.withLock { $0 = true }
        return result
    }
    try? await Task.sleep(nanoseconds: 100_000_000)
    assert(!finished.value, "process must block while the socket is still connecting (before deadline)")
    now.withLock { $0 = 111 }
    let completed = await pushPollFinished(finished)
    assert(completed, "process must fail once the connect deadline passes instead of hanging")
    switch await processTask.value {
    case .success(let step):
        assertionFailure("Connect timeout must throw, got success \(step)")
    case .failure(let error):
        assertNetworkError(error, "Connect timeout must surface as STTError.networkError")
        if let sttError = error as? STTError, case .networkError(let msg) = sttError {
            assert(!msg.contains("://"), "Connect timeout text must not carry a URL, got [\(msg)]")
        }
    }
    assert(transport.cancelCount >= 1, "Connect timeout must cancel transport, got \(transport.cancelCount)")

    transport.open()
    var thrown: Error?
    do { _ = try await session.process(chunk: [0.2]) }
    catch { thrown = error }
    assertNetworkError(thrown, "A late open must not resurrect a timed-out session")
    assert(transport.sentMessages.isEmpty, "No audio may be sent after the connect timeout, got \(transport.sentMessages.count)")
}

private func testPushBridgeOpenedWithoutSetupGateIgnoresDeadline() async throws {
    // The deadline bounds the open only: once open, a provider without a
    // setup gate is not timed out by the clock again.
    let now = LockedBox<Double>(100)
    let config = PushEventLiveSessionConfig(
        parseEvent: fixtureParser,
        isTerminalEvent: { _ in false },
        clock: { now.value }
    )
    let transport = FakeWebSocketTransport(opened: true)
    let session = PushEventLiveSession(transport: transport, config: config)
    try await session.waitUntilOpen()

    now.withLock { $0 = 500 }
    _ = try await session.process(chunk: [0.1])
    assert(transport.sentMessages.count == 1, "Audio after open must still be sent past the connect deadline")
}

private func testPushBridgeSetupCompleteBeforeDeadline() async throws {
    let now = LockedBox<Double>(100)
    let config = makeSetupGatedFixture(now: now)
    let transport = FakeWebSocketTransport(opened: true)
    let session = PushEventLiveSession(transport: transport, config: config)
    try await session.waitUntilOpen()

    let finished = LockedBox(false)
    let processTask = Task { () -> Result<LiveStreamStep, Error> in
        let result: Result<LiveStreamStep, Error>
        do { result = .success(try await session.process(chunk: [0.1, 0.2])) }
        catch { result = .failure(error) }
        finished.withLock { $0 = true }
        return result
    }
    try? await Task.sleep(nanoseconds: 100_000_000)
    assert(!finished.value, "Setup-gated process must block until setupComplete")
    assert(transport.sentMessages.isEmpty, "No audio may be sent before setupComplete, got \(transport.sentMessages)")
    now.withLock { $0 = 105 } // before the 10s deadline
    transport.deliver(.string("setup"))
    let result = await processTask.value
    guard case .success = result else {
        assertionFailure("SetupComplete before deadline must succeed, got \(result)")
        return
    }
    assert(!transport.sentMessages.isEmpty, "Audio must flush after setupComplete")
}

// MARK: - Abnormal disconnect during stop drain (#73)

private func testPushBridgeReceiveFailureDuringStopDrain() async throws {
    let (session, transport) = makeFixtureSession(
        config: makeFixtureConfig(stopTimeout: 2, closeMessages: [.string("close")])
    )
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])
    transport.deliver(.string("final:one"))
    let peeked = await pushPollPeek(session) { $0.committedDelta == "one" }
    assert(peeked.committedDelta == "one", "Final must be buffered before stop, got [\(peeked.committedDelta)]")

    let stopTask = Task { () -> Result<LiveStreamStep, Error> in
        do { return .success(try await session.stop()) }
        catch { return .failure(error) }
    }
    let sawClose = await pushPollUntil {
        transport.sentMessages.contains(.string("close"))
    }
    assert(sawClose, "Stop must send the close hook")

    // Remote disconnect during drain, before any terminal event: the
    // buffered prefix must NOT be returned as a successful complete
    // transcript.
    transport.failReceive(with: FixtureError.boom)
    let result = await stopTask.value
    switch result {
    case .success(let step):
        assertionFailure("Abnormal disconnect during stop drain must throw, got success [\(step.committedDelta)]")
    case .failure(let error):
        assertNetworkError(error, "Abnormal disconnect during stop drain must surface as STTError.networkError")
    }
}

private func testPushBridgeTerminalThenReceiveFailureDuringStop() async throws {
    let (session, transport) = makeFixtureSession(
        config: makeFixtureConfig(stopTimeout: 2, closeMessages: [.string("close")])
    )
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])
    transport.deliver(.string("final:one"))
    transport.deliver(.string("done"))
    let peeked = await pushPollPeek(session) { $0.committedDelta == "one" }
    assert(peeked.committedDelta == "one", "Final must be buffered before stop, got [\(peeked.committedDelta)]")

    let stopTask = Task { () -> Result<LiveStreamStep, Error> in
        do { return .success(try await session.stop()) }
        catch { return .failure(error) }
    }
    let sawClose = await pushPollUntil {
        transport.sentMessages.contains(.string("close"))
    }
    assert(sawClose, "Stop must send the close hook")

    // Legit close after the terminal event: receive error is noise.
    transport.failReceive(with: FixtureError.boom)
    let result = await stopTask.value
    guard case .success(let step) = result else {
        assertionFailure("Receive failure after terminal must not fail stop, got \(result)")
        return
    }
    assert(step.committedDelta == "one", "Stop after terminal must flush buffered finals, got [\(step.committedDelta)]")
}

private func testPushBridgeCleanCloseBeforeTerminalFailsStop() async throws {
    // #73: on a terminal-event provider (socketCloseCompletesDrain == false),
    // a clean server close (CancellationError) before any terminal event
    // must fail stop() instead of silently returning a truncated prefix.
    let (session, transport) = makeFixtureSession(
        config: makeFixtureConfig(stopTimeout: 2, closeMessages: [.string("close")])
    )
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])
    transport.deliver(.string("final:one"))
    let peeked = await pushPollPeek(session) { $0.committedDelta == "one" }
    assert(peeked.committedDelta == "one", "Final must be buffered before stop, got [\(peeked.committedDelta)]")

    let stopTask = Task { () -> Result<LiveStreamStep, Error> in
        do { return .success(try await session.stop()) }
        catch { return .failure(error) }
    }
    let sawClose = await pushPollUntil {
        transport.sentMessages.contains(.string("close"))
    }
    assert(sawClose, "Stop must send the close hook")

    transport.failReceive(with: CancellationError())
    let result = await stopTask.value
    switch result {
    case .success(let step):
        assertionFailure("Clean close before terminal must throw on terminal-event provider, got success [\(step.committedDelta)]")
    case .failure(let error):
        assertNetworkError(error, "Clean close before terminal must surface as STTError.networkError")
    }
}

private func testPushBridgeAbnormalCloseAfterTerminalDuringSettle() async throws {
    // #76 settle bypass: an abnormal socket close during the settle
    // window must fail stop() even though the terminal event already
    // arrived — the settle exists to collect trailing finals, and an
    // abnormal close means more may have been lost.
    let now = LockedBox<Double>(100)
    let transport = FakeWebSocketTransport(opened: true)
    let session = PushEventLiveSession(
        transport: transport,
        config: makeSettlingFixtureConfig(now: now, settle: 2)
    )
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])
    transport.deliver(.string("final:one"))
    transport.deliver(.string("done")) // terminal at t=100
    _ = await pushPollPeek(session) { $0.committedDelta == "one" }
    try? await Task.sleep(nanoseconds: 50_000_000)

    let stopTask = Task { () -> Result<LiveStreamStep, Error> in
        do { return .success(try await session.stop()) }
        catch { return .failure(error) }
    }
    let sawClose = await pushPollUntil {
        transport.sentMessages.contains(.string("close"))
    }
    assert(sawClose, "Stop must send the close hook")

    // Still inside the settle window (terminal at 100, settle 2s).
    now.withLock { $0 = 100.5 }
    transport.failReceive(with: WebSocketAbnormalCloseError(closeCode: 1006))
    let result = await stopTask.value
    switch result {
    case .success(let step):
        assertionFailure("Abnormal close during settle must throw, got success [\(step.committedDelta)]")
    case .failure(let error):
        assertNetworkError(error, "Abnormal close during settle must surface as STTError.networkError")
        if let sttError = error as? STTError, case .networkError(let msg) = sttError {
            assert(msg.contains("1006"), "Abnormal close error must carry the close code, got [\(msg)]")
        }
    }
}

private func testPushBridgeCleanCloseCompletesSocketCloseDrain() async throws {
    // Clean server socket-close (the production transport surfaces
    // normal/goingAway closes as CancellationError) is the documented
    // drain-complete signal for socketCloseCompletesDrain providers:
    // stop() succeeds with the buffered finals, no failure latched.
    var config = makeFixtureConfig(stopTimeout: 2, closeMessages: [.string("close")])
    config.socketCloseCompletesDrain = true
    let (session, transport) = makeFixtureSession(config: config)
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])

    let stopTask = Task { () -> Result<LiveStreamStep, Error> in
        do { return .success(try await session.stop()) }
        catch { return .failure(error) }
    }
    let sawClose = await pushPollUntil {
        transport.sentMessages.contains(.string("close"))
    }
    assert(sawClose, "Stop must send the close hook")

    transport.deliver(.string("final:tail words"))
    _ = await pushPollPeek(session) { $0.committedDelta == "tail words" }
    transport.failReceive(with: CancellationError())
    let result = await stopTask.value
    guard case .success(let flushed) = result else {
        assertionFailure("Clean socket close must complete drain successfully, got \(result)")
        return
    }
    assert(flushed.committedDelta == "tail words", "Stop after clean close must flush buffered finals, got [\(flushed.committedDelta)]")
}

// MARK: - Terminal settle window (#76)

private func makeSettlingFixtureConfig(
    now: LockedBox<Double>,
    settle: TimeInterval
) -> PushEventLiveSessionConfig {
    PushEventLiveSessionConfig(
        frameSizeSamples: 16_000,
        stopTimeout: 10,
        parseEvent: fixtureParser,
        audioMessages: { [.data($0)] },
        closeMessages: { [.string("close")] },
        isTerminalEvent: { message in
            if case .string("done") = message { return true }
            return false
        },
        terminalSettleInterval: settle,
        clock: { now.value }
    )
}

private func testPushBridgeTerminalSettleWindow() async throws {
    let now = LockedBox<Double>(100)
    let transport = FakeWebSocketTransport(opened: true)
    let session = PushEventLiveSession(
        transport: transport,
        config: makeSettlingFixtureConfig(now: now, settle: 2)
    )
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])
    transport.deliver(.string("final:one"))
    transport.deliver(.string("done")) // terminal at t=100
    _ = await pushPollPeek(session) { $0.committedDelta == "one" }
    // Give the receive loop a beat to mark the terminal at t=100.
    try? await Task.sleep(nanoseconds: 50_000_000)

    let finished = LockedBox(false)
    let stopTask = Task { () -> Result<LiveStreamStep, Error> in
        let result: Result<LiveStreamStep, Error>
        do { result = .success(try await session.stop()) }
        catch { result = .failure(error) }
        finished.withLock { $0 = true }
        return result
    }
    let sawClose = await pushPollUntil {
        transport.sentMessages.contains(.string("close"))
    }
    assert(sawClose, "Stop must send the close hook")

    // A final trailing the terminal within the settle window is kept.
    now.withLock { $0 = 100.5 }
    transport.deliver(.string("final:two"))
    _ = await pushPollPeek(session) { $0.committedDelta == "one two" }
    try? await Task.sleep(nanoseconds: 150_000_000)
    assert(!finished.value, "Stop must not complete before the settle window elapses")

    now.withLock { $0 = 102.5 } // past terminal(100) + settle(2)
    let completed = await pushPollFinished(finished)
    assert(completed, "Stop must complete once the settle window elapses")
    let result = await stopTask.value
    guard case .success(let flushed) = result else {
        assertionFailure("Settled stop must succeed, got \(result)")
        return
    }
    assert(flushed.committedDelta == "one two", "Trailing final within settle must be included, got [\(flushed.committedDelta)]")
}

private func testPushBridgeFinalExtendsSettleWindow() async throws {
    // #76 activity-based settle: a final arriving after the terminal
    // event (still within the settle window) extends the window from
    // that final, so a burst of trailing finals in separate messages
    // cannot be cut off by a window anchored only at the terminal.
    let now = LockedBox<Double>(100)
    let transport = FakeWebSocketTransport(opened: true)
    let session = PushEventLiveSession(
        transport: transport,
        config: makeSettlingFixtureConfig(now: now, settle: 1.5)
    )
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])
    transport.deliver(.string("final:one"))
    transport.deliver(.string("done")) // terminal at t=100
    _ = await pushPollPeek(session) { $0.committedDelta == "one" }
    try? await Task.sleep(nanoseconds: 50_000_000)

    let finished = LockedBox(false)
    let stopTask = Task { () -> Result<LiveStreamStep, Error> in
        let result: Result<LiveStreamStep, Error>
        do { result = .success(try await session.stop()) }
        catch { result = .failure(error) }
        finished.withLock { $0 = true }
        return result
    }
    let sawClose = await pushPollUntil {
        transport.sentMessages.contains(.string("close"))
    }
    assert(sawClose, "Stop must send the close hook")

    // Final at t=101.4 (inside the 1.5s window from the t=100
    // terminal): the settle window re-anchors here, so drain cannot
    // complete before t=102.9.
    now.withLock { $0 = 101.4 }
    transport.deliver(.string("final:two"))
    _ = await pushPollPeek(session) { $0.committedDelta == "one two" }
    try? await Task.sleep(nanoseconds: 150_000_000)
    assert(!finished.value, "Stop must not complete before the extended settle window elapses")

    // Past the original window (101.5) but inside the extended one.
    now.withLock { $0 = 101.6 }
    try? await Task.sleep(nanoseconds: 200_000_000)
    assert(!finished.value, "Final within settle must extend the window past the original deadline")

    now.withLock { $0 = 103.0 } // past latest final (101.4) + settle (1.5)
    let completed = await pushPollFinished(finished)
    assert(completed, "Stop must complete once the extended settle window elapses")
    let result = await stopTask.value
    guard case .success(let flushed) = result else {
        assertionFailure("Extended-settle stop must succeed, got \(result)")
        return
    }
    assert(flushed.committedDelta == "one two", "Trailing final must be included, got [\(flushed.committedDelta)]")
}

private func testPushBridgeZeroSettleCompletesAtTerminal() async throws {
    let now = LockedBox<Double>(100)
    let transport = FakeWebSocketTransport(opened: true)
    let session = PushEventLiveSession(
        transport: transport,
        config: makeSettlingFixtureConfig(now: now, settle: 0)
    )
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])
    transport.deliver(.string("final:one"))
    transport.deliver(.string("done"))
    let flushed = try await session.stop()
    assert(flushed.committedDelta == "one", "Zero settle must complete at terminal, got [\(flushed.committedDelta)]")
}

private func pushPollFinished(_ finished: LockedBox<Bool>) async -> Bool {
    for _ in 0..<100 {
        if finished.value { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return finished.value
}
