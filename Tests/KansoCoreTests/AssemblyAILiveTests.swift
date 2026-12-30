import Foundation
import AppKit
import KansoCore

// #55: AssemblyAI live preview/insertion fixture tests. Recorded
// AssemblyAI v3 streaming Turn sequences are replayed through a fake
// WebSocket transport; no network or real API keys. The batch
// AssemblyAI path stays covered by the inline tests in main.swift
// (regression-asserted below too).

func runAssemblyAILiveTests() async throws {
    testAssemblyAILiveRequestShape()
    print("✔ AssemblyAI live request shape (v3 wss endpoint, raw-key auth, mapped streaming model) verified")
    testAssemblyAILiveModelMapping()
    print("✔ AssemblyAI batch-to-streaming model mapping verified")
    try await testAssemblyAILiveUnmappedModel()
    print("✔ AssemblyAI unmapped batch model stream error verified")
    try await testAssemblyAILiveMissingKey()
    print("✔ AssemblyAI live missing-key stream error verified")
    try await testAssemblyAILiveInterimFinalNewInterim()
    print("✔ AssemblyAI live Turn interim-to-final-to-new-interim verified")
    try await testAssemblyAILiveMultipleTurnsPerChunk()
    print("✔ AssemblyAI live multiple end-of-turn Turns per chunk verified")
    try await testAssemblyAILiveEmptyTurnsIgnored()
    print("✔ AssemblyAI live empty Turns ignored verified")
    try await testAssemblyAILiveFinalAfterRelease()
    print("✔ AssemblyAI live final-after-release Terminate drain verified")
    try await testAssemblyAILivePreOpenBuffering()
    print("✔ AssemblyAI live pre-open audio buffering verified")
    try await testAssemblyAILiveUnknownAndMalformedEvents()
    print("✔ AssemblyAI live unknown/malformed event handling verified")
    try await testAssemblyAILiveErrorEventsAndClosures()
    print("✔ AssemblyAI live Error event / mid-stream closure / connect failure surfacing verified")
    testAssemblyAILiveEventParser()
    print("✔ AssemblyAI live event parser verified")
    testAssemblyAIBatchUnchangedWithStreamingModelMapping()
    print("✔ AssemblyAI batch path unchanged (batch model still sent to batch endpoint) verified")
    await testAssemblyAICoordinatorPreviewBatchPaste()
    print("✔ AssemblyAI coordinator preview mode pastes batch transcript on release verified")
    await testAssemblyAICoordinatorLiveInsertion()
    print("✔ AssemblyAI coordinator live insertion through generalized toggle verified")
}

// MARK: - Fixtures

/// One recorded AssemblyAI v3 `Turn` streaming message (current
/// dialect: `type` discriminator, `transcript`, `end_of_turn`).
private func aaiTurnMessage(
    transcript: String,
    endOfTurn: Bool,
    languageCode: String? = nil
) -> WebSocketMessage {
    var json = "{\"type\":\"Turn\",\"turn_order\":0,\"turn_is_formatted\":\(endOfTurn),"
        + "\"end_of_turn\":\(endOfTurn),\"transcript\":\"\(transcript)\","
        + "\"end_of_turn_confidence\":\(endOfTurn ? 1 : 0),\"words\":[]"
    if let languageCode {
        json += ",\"language_code\":\"\(languageCode)\""
    }
    json += "}"
    return .string(json)
}

/// Older v3 dialect of the same Turn (`message_type` discriminator).
private func aaiLegacyTurnMessage(transcript: String, endOfTurn: Bool) -> WebSocketMessage {
    let json = "{\"message_type\":\"Turn\",\"transcript\":\"\(transcript)\","
        + "\"end_of_turn\":\(endOfTurn),\"turn_order\":0,\"turn_is_formatted\":\(endOfTurn)}"
    return .string(json)
}

private let aaiBeginMessage = WebSocketMessage.string(
    "{\"type\":\"Begin\",\"id\":\"session-1\",\"expires_at\":1795709223}"
)
private let aaiLegacySessionBeginsMessage = WebSocketMessage.string(
    "{\"message_type\":\"SessionBegins\",\"session_id\":\"session-1\",\"expires_at\":1795709223}"
)
private let aaiSpeechStartedMessage = WebSocketMessage.string(
    "{\"type\":\"SpeechStarted\",\"timestamp\":1216,\"confidence\":0.98}"
)
private let aaiTerminationMessage = WebSocketMessage.string(
    "{\"type\":\"Termination\",\"audio_duration_seconds\":13,\"session_duration_seconds\":14}"
)

/// Expected Terminate literal (independent of the engine's constant).
private let aaiExpectedTerminate = WebSocketMessage.string("{\"type\":\"Terminate\"}")

private func makeAssemblyAIFixtureEngine(
    transport: AssemblyAIFakeTransport,
    apiKey: String? = "aai-test-key",
    model: String = "universal-2",
    session: URLSession = .shared
) -> (engine: AssemblyAISTTEngine, factory: AssemblyAIFakeTransportFactory) {
    let factory = AssemblyAIFakeTransportFactory(transport: transport)
    let engine = AssemblyAISTTEngine(
        config: AssemblyAISTTConfig(apiKey: apiKey, model: model),
        session: session,
        transportFactory: factory
    )
    return (engine, factory)
}

private func makeAssemblyAISession(
    opened: Bool = true,
    model: String = "universal-2"
) async throws -> (
    bridge: PushEventLiveSession,
    transport: AssemblyAIFakeTransport,
    factory: AssemblyAIFakeTransportFactory,
    engine: AssemblyAISTTEngine
) {
    let transport = AssemblyAIFakeTransport(opened: opened)
    let (engine, factory) = makeAssemblyAIFixtureEngine(transport: transport, model: model)
    let raw = try await engine.makeLiveStreamSession(language: nil)
    let bridge = raw as! PushEventLiveSession
    return (bridge, transport, factory, engine)
}

private func stopAssemblyAISession(
    _ session: PushEventLiveSession,
    transport: AssemblyAIFakeTransport
) async {
    let task = Task { try? await session.stop() }
    _ = await aaiPollUntil { transport.sentMessages.contains(aaiExpectedTerminate) }
    transport.simulateCleanServerClose()
    _ = await task.value
}

private func aaiPollPeek(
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

private func aaiPollUntil(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<100 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

private func aaiAssertHTTPError(_ error: Error?, status: Int, contains fragment: String, _ message: String) {
    if let sttError = error as? STTError, case .httpError(let code, let text) = sttError {
        assert(code == status, "\(message) (got HTTP \(code): \(text))")
        assert(text.contains(fragment), "\(message) (message [\(text)] must contain [\(fragment)])")
        return
    }
    assertionFailure("\(message) (got \(String(describing: error)))")
}

private func aaiAssertNetworkError(_ error: Error?, _ message: String) {
    if let sttError = error as? STTError, case .networkError = sttError {
        return
    }
    assertionFailure("\(message) (got \(String(describing: error)))")
}

// MARK: - Fake transport (mirrors the DeepgramLiveTests fake's contract)

private final class AssemblyAIFakeTransportFactory: WebSocketTransportFactory, @unchecked Sendable {
    let transport: AssemblyAIFakeTransport
    private let requestsBox = LockedBox<[URLRequest]>([])

    init(transport: AssemblyAIFakeTransport) {
        self.transport = transport
    }

    var requests: [URLRequest] { requestsBox.value }

    func makeTransport(request: URLRequest) throws -> any WebSocketTransport {
        requestsBox.withLock { $0.append(request) }
        return transport
    }
}

/// Controllable fake: `connect()` suspends until `open()` (or a failure),
/// send before open throws, `receive()` suspends until `deliver(_:)`.
/// `simulateServerClose()` mimics the real server terminating the socket
/// (e.g. after Terminate/Termination).
private final class AssemblyAIFakeTransport: WebSocketTransport, @unchecked Sendable {
    private struct State {
        var opened = false
        var cancelled = false
        var serverClosed = false
        var abnormalServerClose = false
        var sent: [WebSocketMessage] = []
        var buffered: [WebSocketMessage] = []
        var receiveWaiters: [CheckedContinuation<WebSocketMessage, Error>] = []
        var connectWaiters: [CheckedContinuation<Void, Error>] = []
        var connectError: Error?
    }

    private let box: LockedBox<State>

    init(opened: Bool = false) {
        box = LockedBox(State(opened: opened))
    }

    var sentMessages: [WebSocketMessage] { box.value.sent }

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
            if state.cancelled {
                failure = STTError.networkError("transport cancelled")
            } else if state.serverClosed {
                failure = STTError.networkError("send on closed socket")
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
                if state.cancelled {
                    failure = STTError.networkError("transport cancelled")
                } else if state.serverClosed {
                    // Clean close surfaces as CancellationError (the
                    // production transport's normal-close signal); an
                    // abnormal drop as WebSocketAbnormalCloseError.
                    failure = state.abnormalServerClose
                        ? WebSocketAbnormalCloseError(closeCode: 1006)
                        : CancellationError()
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
            if state.cancelled || state.serverClosed { return }
            if !state.receiveWaiters.isEmpty {
                waiter = state.receiveWaiters.removeFirst()
            } else {
                state.buffered.append(message)
            }
        }
        waiter?.resume(returning: message)
    }

    /// Clean server termination after Terminate (drain-complete):
    /// pending receives get `CancellationError`.
    func simulateCleanServerClose() {
        simulateServerClose(abnormal: false)
    }

    /// Abnormal mid-stream drop: pending receives get
    /// `WebSocketAbnormalCloseError`.
    func simulateAbnormalServerClose() {
        simulateServerClose(abnormal: true)
    }

    private func simulateServerClose(abnormal: Bool) {
        var receiveWaiters: [CheckedContinuation<WebSocketMessage, Error>] = []
        box.withLock { state in
            state.serverClosed = true
            state.abnormalServerClose = abnormal
            receiveWaiters = state.receiveWaiters
            state.receiveWaiters = []
        }
        let error: Error = abnormal
            ? WebSocketAbnormalCloseError(closeCode: 1006)
            : CancellationError()
        receiveWaiters.forEach { $0.resume(throwing: error) }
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
}

// MARK: - Request shape / model mapping / missing key

private func testAssemblyAILiveRequestShape() {
    let transport = AssemblyAIFakeTransport(opened: true)
    let (engine, _) = makeAssemblyAIFixtureEngine(transport: transport)
    // The AssemblyAI engine is live-capable (compile-time + capability seam).
    let liveEngine: any LiveStreamingEngine = engine
    assert(liveEngine.identifier == "assemblyai.universal-2")
    assert(DictationCoordinator.isLiveCapable(engine), "AssemblyAI must be live-capable since #55")

    let request = try! engine.buildLiveRequest(language: nil)
    let url = request.url!
    assert(url.scheme == "wss", "Live endpoint must be wss://, got \(url.scheme ?? "nil")")
    assert(url.host == "streaming.assemblyai.com", "Live host mismatch: \(url.host ?? "nil")")
    assert(url.path == "/v3/ws", "Live path mismatch: \(url.path)")
    let items = Dictionary(
        uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") }
    )
    // The stored batch model (universal-2) must never reach the streaming
    // endpoint: the recorded mapping sends the streaming speech model.
    assert(
        items["speech_model"] == "assemblyai-stt-3-7-realtime",
        "Batch model universal-2 must map to the recorded streaming model, got \(items["speech_model"] ?? "nil")"
    )
    assert(items["speech_model"] != "universal-2", "Batch model name must never be sent to streaming")
    assert(items["sample_rate"] == "16000", "Live sample_rate must be 16000, got \(items["sample_rate"] ?? "nil")")
    assert(items["encoding"] == "pcm_s16le", "Live encoding must be pcm_s16le, got \(items["encoding"] ?? "nil")")
    // No language parameter is a streaming parameter, and no language is
    // configured for remote engines: nothing language-shaped is sent even
    // when a language is passed in (Indonesian streaming limitation is
    // surfaced in Settings/README, not hidden by a bogus parameter).
    assert(items["language_code"] == nil, "Streaming must not send language_code, got \(items)")
    assert(items["language"] == nil, "Streaming must not send language, got \(items)")
    assert(
        request.value(forHTTPHeaderField: "Authorization") == "aai-test-key",
        "Live must use the raw stored key (no Bearer/Token prefix), like batch"
    )
    assert((request.httpMethod ?? "GET") == "GET", "WebSocket upgrade must be a GET, got \(request.httpMethod ?? "nil")")

    let idRequest = try! engine.buildLiveRequest(language: "id")
    let idItems = Dictionary(
        uniqueKeysWithValues: (URLComponents(url: idRequest.url!, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") }
    )
    assert(idItems["language_code"] == nil && idItems["language"] == nil,
           "Configured Indonesian must not become a streaming language parameter, got \(idItems)")

    // Stored keys are trimmed before use, like the batch path.
    let (spacedEngine, _) = makeAssemblyAIFixtureEngine(
        transport: transport,
        apiKey: "  aai-test-key  "
    )
    let spaced = try! spacedEngine.buildLiveRequest(language: nil)
    assert(spaced.value(forHTTPHeaderField: "Authorization") == "aai-test-key", "Live key must be trimmed")
}

private func testAssemblyAILiveModelMapping() {
    // Recorded mapping (#55): stored batch model -> streaming speech model.
    assert(
        try! AssemblyAISTTConfig.streamingModel(forBatchModel: "universal-2") == "assemblyai-stt-3-7-realtime",
        "Default batch model must map to the realtime streaming model"
    )
    assert(
        try! AssemblyAISTTConfig.streamingModel(forBatchModel: "  Universal-2  ") == "assemblyai-stt-3-7-realtime",
        "Mapping must trim and lowercase the stored model"
    )
    assert(
        try! AssemblyAISTTConfig.streamingModel(forBatchModel: "") == AssemblyAISTTConfig.defaultStreamingModel,
        "Blank stored model must fall back to the default streaming model"
    )
    assert(
        AssemblyAISTTConfig.defaultStreamingModel == "assemblyai-stt-3-7-realtime",
        "Decided default streaming model mismatch"
    )
    assert(
        try! AssemblyAISTTConfig.streamingModel(forBatchModel: "universal-3-pro") == "assemblyai-stt-3-7-realtime-agent",
        "Batch flagship must map to the agent streaming model"
    )
    // Already-streaming model names stored in the field pass through.
    assert(
        try! AssemblyAISTTConfig.streamingModel(forBatchModel: "assemblyai-stt-3-7-realtime") == "assemblyai-stt-3-7-realtime",
        "Streaming model name must pass through"
    )
    assert(
        try! AssemblyAISTTConfig.streamingModel(forBatchModel: "universal-3-6-pro") == "universal-3-6-pro",
        "Streaming flagship name must pass through"
    )
    // The mapping is recorded in one place.
    assert(
        AssemblyAISTTConfig.streamingModelMapping["universal-2"] == "assemblyai-stt-3-7-realtime",
        "Recorded mapping must contain the default-model entry"
    )
}

private func testAssemblyAILiveUnmappedModel() async throws {
    let transport = AssemblyAIFakeTransport(opened: true)

    // A batch/invalid-for-streaming model name with no recorded mapping
    // must never silently reach the streaming endpoint: session creation
    // fails pre-connect with a standard HTTP error, so preview mode falls
    // back to the (working) batch path.
    let (engine, factory) = makeAssemblyAIFixtureEngine(transport: transport, model: "not-a-model")
    var thrown: Error?
    do { _ = try engine.buildLiveRequest(language: nil) }
    catch { thrown = error }
    aaiAssertHTTPError(thrown, status: 400, contains: "Unsupported", "Unmapped batch model must be HTTP 400")

    thrown = nil
    do { _ = try await engine.makeLiveStreamSession(language: nil) }
    catch { thrown = error }
    aaiAssertHTTPError(thrown, status: 400, contains: "Unsupported", "Unmapped batch model session must be HTTP 400")
    assert(factory.requests.isEmpty, "No transport may be created for an unmapped model")
}

private func testAssemblyAILiveMissingKey() async throws {
    let transport = AssemblyAIFakeTransport(opened: true)
    let (engine, factory) = makeAssemblyAIFixtureEngine(transport: transport, apiKey: nil)

    var thrown: Error?
    do { _ = try engine.buildLiveRequest(language: nil) }
    catch { thrown = error }
    aaiAssertHTTPError(thrown, status: 401, contains: "API key", "Missing live key must be HTTP 401 like batch")

    // Session creation fails the same way, before any connection attempt:
    // the coordinator's existing live-error path then falls back to batch.
    var sessionThrown: Error?
    do { _ = try await engine.makeLiveStreamSession(language: nil) }
    catch { sessionThrown = error }
    aaiAssertHTTPError(sessionThrown, status: 401, contains: "API key", "Missing-key session must be HTTP 401")
    assert(factory.requests.isEmpty, "No transport may be created without a key")

    // Whitespace-only keys are missing keys.
    let (blankEngine, blankFactory) = makeAssemblyAIFixtureEngine(transport: transport, apiKey: "   ")
    var blankThrown: Error?
    do { _ = try await blankEngine.makeLiveStreamSession(language: "id") }
    catch { blankThrown = error }
    assert(blankThrown != nil, "Whitespace-only key must fail session creation")
    assert(blankFactory.requests.isEmpty, "No transport may be created for a blank key")
}

// MARK: - Transcript mapping fixtures

private func testAssemblyAILiveInterimFinalNewInterim() async throws {
    let (session, transport, _, _) = try await makeAssemblyAISession()
    try await session.waitUntilOpen()

    // Partial Turn (end_of_turn=false) replaces pending, never commits.
    transport.deliver(aaiTurnMessage(transcript: "turn off the li", endOfTurn: false))
    var peeked = await aaiPollPeek(session) { $0.pendingText == "turn off the li" }
    assert(peeked.pendingText == "turn off the li", "Partial Turn must become pending, got [\(peeked.pendingText)]")
    assert(peeked.committedDelta.isEmpty, "Partial Turn must never commit, got [\(peeked.committedDelta)]")

    transport.deliver(aaiTurnMessage(transcript: "Turn off the lights", endOfTurn: false))
    peeked = await aaiPollPeek(session) { $0.pendingText == "Turn off the lights" }
    assert(peeked.pendingText == "Turn off the lights", "Newer partial must replace pending, got [\(peeked.pendingText)]")

    // End-of-turn Turn commits verbatim as one delta and clears pending.
    transport.deliver(aaiTurnMessage(transcript: "Turn off the lights.", endOfTurn: true))
    peeked = await aaiPollPeek(session) { $0.committedDelta == "Turn off the lights." }
    assert(peeked.committedDelta == "Turn off the lights.", "End-of-turn Turn must commit, got [\(peeked.committedDelta)]")
    assert(peeked.pendingText.isEmpty, "Committed Turn must clear the pending partial, got [\(peeked.pendingText)]")

    // A later partial is a new pending tail and must never revise committed.
    transport.deliver(aaiTurnMessage(transcript: "plea", endOfTurn: false))
    peeked = await aaiPollPeek(session) { $0.pendingText == "plea" }
    assert(peeked.pendingText == "plea", "New-turn partial must become pending, got [\(peeked.pendingText)]")
    assert(peeked.committedDelta == "Turn off the lights.", "Committed must be monotonic (never revised), got [\(peeked.committedDelta)]")

    let step = try await session.process(chunk: [0.1])
    assert(step.committedDelta == "Turn off the lights.", "Drained delta mismatch: [\(step.committedDelta)]")
    assert(step.pendingText == "plea", "Pending mismatch: [\(step.pendingText)]")

    await stopAssemblyAISession(session, transport: transport)
}

private func testAssemblyAILiveMultipleTurnsPerChunk() async throws {
    let (session, transport, _, _) = try await makeAssemblyAISession()
    try await session.waitUntilOpen()

    // Several end-of-turn Turns between chunks append in arrival order and
    // drain as one delta, exactly once. Interleaved mid-word partials
    // never leak into committed text.
    transport.deliver(aaiTurnMessage(transcript: "Turn off the li", endOfTurn: false))
    _ = await aaiPollPeek(session) { $0.pendingText == "Turn off the li" }
    transport.deliver(aaiTurnMessage(transcript: "Turn off the", endOfTurn: true))
    transport.deliver(aaiTurnMessage(transcript: "lights pleas", endOfTurn: false))
    transport.deliver(aaiTurnMessage(transcript: "lights", endOfTurn: true))
    transport.deliver(aaiTurnMessage(transcript: " please.", endOfTurn: true))
    let peeked = await aaiPollPeek(session) { $0.committedDelta == "Turn off the lights please." }
    assert(peeked.committedDelta == "Turn off the lights please.", "Turns must append in arrival order, got [\(peeked.committedDelta)]")

    let step = try await session.process(chunk: [0.1])
    assert(step.committedDelta == "Turn off the lights please.", "Multiple Turns must drain as one delta, got [\(step.committedDelta)]")

    let next = try await session.process(chunk: [0.1])
    assert(next.committedDelta.isEmpty, "Turns must not repeat on the next chunk, got [\(next.committedDelta)]")

    // The exact fold the coordinator applies to live deltas.
    let committed = DictationCoordinator.joinedTranscript("", step.committedDelta)
    assert(
        committed == "Turn off the lights please.",
        "Recorded Turns must reconstruct exactly with no missing/duplicated boundary text, got [\(committed)]"
    )
    assert(
        !committed.contains("li ") && !committed.contains("pleas please"),
        "No partial fragment may leak into committed text, got [\(committed)]"
    )

    await stopAssemblyAISession(session, transport: transport)
}

private func testAssemblyAILiveEmptyTurnsIgnored() async throws {
    let (session, transport, _, _) = try await makeAssemblyAISession()
    try await session.waitUntilOpen()

    transport.deliver(aaiTurnMessage(transcript: "hello", endOfTurn: false))
    _ = await aaiPollPeek(session) { $0.pendingText == "hello" }

    // Empty partial: ignored — pending is not cleared or replaced.
    transport.deliver(aaiTurnMessage(transcript: "", endOfTurn: false))
    transport.deliver(aaiTurnMessage(transcript: "   ", endOfTurn: false))
    var step = try await session.process(chunk: [0.1])
    assert(step.pendingText == "hello", "Empty partial Turns must be ignored, got [\(step.pendingText)]")
    assert(step.committedDelta.isEmpty, "Empty partial Turns must commit nothing, got [\(step.committedDelta)]")

    // Empty end-of-turn: ignored — nothing committed, pending untouched.
    transport.deliver(aaiTurnMessage(transcript: "", endOfTurn: true))
    step = try await session.process(chunk: [0.1])
    assert(step.committedDelta.isEmpty, "Empty final Turns must be ignored, got [\(step.committedDelta)]")
    assert(step.pendingText == "hello", "Empty final Turn must not clear pending, got [\(step.pendingText)]")

    await stopAssemblyAISession(session, transport: transport)
}

// MARK: - Release / close semantics

private func testAssemblyAILiveFinalAfterRelease() async throws {
    let (session, transport, factory, _) = try await makeAssemblyAISession()
    try await session.waitUntilOpen()
    assert(factory.requests.count == 1, "Session must open exactly one transport")

    let chunk: [Float] = [0.1, 0.2, 0.3]
    _ = try await session.process(chunk: chunk)
    let expectedAudio = WebSocketMessage.data(PCM16Converter.pcm16Data(from: chunk))
    assert(transport.sentMessages.contains(expectedAudio), "Recorder chunk must be sent as binary PCM16")

    // Release: stop() sends Terminate; the server flushes the in-flight
    // final Turn, then sends Termination and closes (bridge drain).
    let stopTask = Task { try await session.stop() }
    let sawTerminate = await aaiPollUntil { transport.sentMessages.contains(aaiExpectedTerminate) }
    assert(sawTerminate, "Release must send AssemblyAI's Terminate message")

    // Non-Turn session messages during the drain are ignored.
    transport.deliver(aaiSpeechStartedMessage)
    transport.deliver(aaiTurnMessage(transcript: "tail words", endOfTurn: true))
    _ = await aaiPollPeek(session) { $0.committedDelta == "tail words" }
    transport.deliver(aaiTerminationMessage)
    transport.simulateCleanServerClose()

    let flushed = try await stopTask.value
    assert(flushed.committedDelta == "tail words", "Stop flush must return the drained final Turn, got [\(flushed.committedDelta)]")

    let sent = transport.sentMessages
    let terminateCount = sent.filter { $0 == aaiExpectedTerminate }.count
    assert(terminateCount == 1, "Terminate must be sent exactly once, got \(terminateCount)")
    let audioIndex = sent.firstIndex(of: expectedAudio)
    let terminateIndex = sent.firstIndex(of: aaiExpectedTerminate)
    assert(
        audioIndex != nil && terminateIndex != nil && audioIndex! < terminateIndex!,
        "Audio must precede Terminate, sent=\(sent)"
    )

    // Idempotent: a second stop redelivers nothing.
    let again = try await session.stop()
    assert(again == LiveStreamStep.empty, "Second stop must return empty, got \(again)")
}

private func testAssemblyAILivePreOpenBuffering() async throws {
    let (session, transport, _, _) = try await makeAssemblyAISession(opened: false)

    let chunk: [Float] = [0.5, -0.5, 0.25]
    let finished = LockedBox(false)
    let processTask = Task { () -> Result<LiveStreamStep, Error> in
        let result: Result<LiveStreamStep, Error>
        do { result = .success(try await session.process(chunk: chunk)) }
        catch { result = .failure(error) }
        finished.withLock { $0 = true }
        return result
    }
    try? await Task.sleep(nanoseconds: 100_000_000)
    assert(!finished.value, "Process must not return before pre-open audio is sent")
    assert(transport.sentMessages.isEmpty, "No audio may be sent before the socket opens, got \(transport.sentMessages)")

    transport.open()
    let result = await processTask.value
    guard case .success = result else {
        assertionFailure("Pre-open chunk must succeed after open, got \(result)")
        return
    }
    let expected = [WebSocketMessage.data(PCM16Converter.pcm16Data(from: chunk))]
    assert(transport.sentMessages == expected, "Buffered audio must be sent once open (nothing dropped, nothing early), got \(transport.sentMessages)")

    await stopAssemblyAISession(session, transport: transport)
}

// MARK: - Failures

private func testAssemblyAILiveUnknownAndMalformedEvents() async throws {
    let (session, transport, _, _) = try await makeAssemblyAISession()
    try await session.waitUntilOpen()

    // Session-lifecycle and unknown messages are ignored, never errors.
    transport.deliver(aaiBeginMessage)
    transport.deliver(aaiLegacySessionBeginsMessage)
    transport.deliver(aaiSpeechStartedMessage)
    transport.deliver(aaiTerminationMessage)
    transport.deliver(.string("{\"type\":\"SomethingNew\",\"payload\":42}"))
    let step = try await session.process(chunk: [0.1])
    assert(step == LiveStreamStep.empty, "Unknown messages must not affect the step, got \(step)")

    // Malformed (non-JSON) events surface as a stream decoding error.
    transport.deliver(.string("this is not json"))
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

private func testAssemblyAILiveErrorEventsAndClosures() async throws {
    // Server Error frame (quota/rate-limit class failures) surfaces as a
    // stream network error — the coordinator's existing live-error
    // semantics then apply (batch fallback in preview mode, incomplete
    // inserted-prefix history in insertion mode).
    let (session, transport, _, _) = try await makeAssemblyAISession()
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])

    transport.deliver(.string("{\"type\":\"Error\",\"error_code\":1008,\"error\":\"quota exceeded\"}"))
    var surfaced: Error?
    for _ in 0..<100 {
        do { _ = try await session.process(chunk: [0.1]) }
        catch { surfaced = error; break }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    aaiAssertNetworkError(surfaced, "AssemblyAI Error event must surface as a stream error")

    // Socket dies mid-dictation (not via our Terminate): the failure
    // latches and surfaces, and stop rethrows it instead of succeeding.
    let (session2, transport2, _, _) = try await makeAssemblyAISession()
    try await session2.waitUntilOpen()
    _ = try await session2.process(chunk: [0.1])

    transport2.deliver(aaiTurnMessage(transcript: "before close", endOfTurn: true))
    _ = await aaiPollPeek(session2) { $0.committedDelta == "before close" }
    transport2.simulateAbnormalServerClose()

    surfaced = nil
    for _ in 0..<100 {
        do { _ = try await session2.process(chunk: [0.1]) }
        catch { surfaced = error; break }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    aaiAssertNetworkError(surfaced, "Mid-stream closure must surface as a stream error")

    var stopThrown: Error?
    do { _ = try await session2.stop() }
    catch { stopThrown = error }
    aaiAssertNetworkError(stopThrown, "Stop after mid-stream closure must throw the latched failure")

    // Auth failure at handshake (connect refused, e.g. invalid key):
    // surfaces via process/stop as a stream error, never a hang.
    let failingTransport = AssemblyAIFakeTransport(opened: false)
    failingTransport.failConnect(with: STTError.networkError("WebSocket closed before opening (code 401)"))
    let (engine, factory) = makeAssemblyAIFixtureEngine(transport: failingTransport)
    let raw = try await engine.makeLiveStreamSession(language: nil)
    let failingSession = raw as! PushEventLiveSession
    assert(factory.requests.count == 1, "Connect must be attempted once with the stored key")

    surfaced = nil
    for _ in 0..<100 {
        do { _ = try await failingSession.process(chunk: [0.1]) }
        catch { surfaced = error; break }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    aaiAssertNetworkError(surfaced, "Connect failure must surface as a stream error")

    stopThrown = nil
    do { _ = try await failingSession.stop() }
    catch { stopThrown = error }
    aaiAssertNetworkError(stopThrown, "Stop after connect failure must throw the latched failure")
}

// MARK: - Event parser (public seam)

private func testAssemblyAILiveEventParser() {
    let interim = try! AssemblyAISTTEngine.parseLiveEvent(
        aaiTurnMessage(transcript: "hello", endOfTurn: false)
    )
    assert(interim == .interim("hello"), "end_of_turn=false must be interim, got \(interim)")

    let final = try! AssemblyAISTTEngine.parseLiveEvent(
        aaiTurnMessage(transcript: "hello.", endOfTurn: true)
    )
    assert(final == .final("hello."), "end_of_turn=true must be final, got \(final)")

    // The older v3 `message_type` dialect maps identically.
    let legacyInterim = try! AssemblyAISTTEngine.parseLiveEvent(
        aaiLegacyTurnMessage(transcript: "hello", endOfTurn: false)
    )
    assert(legacyInterim == .interim("hello"), "Legacy message_type Turn interim mismatch, got \(legacyInterim)")
    let legacyFinal = try! AssemblyAISTTEngine.parseLiveEvent(
        aaiLegacyTurnMessage(transcript: "hello.", endOfTurn: true)
    )
    assert(legacyFinal == .final("hello."), "Legacy message_type Turn final mismatch, got \(legacyFinal)")

    // Reported language (when language detection is on) rides along.
    let withLanguage = try! AssemblyAISTTEngine.parseLiveEvent(
        aaiTurnMessage(transcript: "hello", endOfTurn: false, languageCode: "en")
    )
    assert(withLanguage == .interim("hello", language: "en"), "language_code must pass through, got \(withLanguage)")

    let padded = try! AssemblyAISTTEngine.parseLiveEvent(
        aaiTurnMessage(transcript: "  hello  ", endOfTurn: true)
    )
    assert(padded == .final("hello"), "Transcripts must be trimmed like batch, got \(padded)")

    // Empty Turns are ignored in both modes (never commit, never clear).
    let emptyInterim = try! AssemblyAISTTEngine.parseLiveEvent(
        aaiTurnMessage(transcript: "", endOfTurn: false)
    )
    assert(emptyInterim == .ignored, "Empty partial Turn must be ignored, got \(emptyInterim)")
    let emptyFinal = try! AssemblyAISTTEngine.parseLiveEvent(
        aaiTurnMessage(transcript: "   ", endOfTurn: true)
    )
    assert(emptyFinal == .ignored, "Empty final Turn must be ignored, got \(emptyFinal)")

    // Session-lifecycle and unknown messages carry no text.
    for message in [aaiBeginMessage, aaiLegacySessionBeginsMessage, aaiSpeechStartedMessage, aaiTerminationMessage] {
        let parsed = try! AssemblyAISTTEngine.parseLiveEvent(message)
        assert(parsed == .ignored, "Lifecycle message must be ignored, got \(parsed) from \(message)")
    }
    let unknown = try! AssemblyAISTTEngine.parseLiveEvent(.string("{\"type\":\"SomethingNew\"}"))
    assert(unknown == .ignored, "Unknown message types must be ignored, got \(unknown)")

    // Binary frames carrying JSON text parse the same as string frames.
    let jsonData = Data("{\"type\":\"Turn\",\"end_of_turn\":false,\"transcript\":\"bytes\"}".utf8)
    let fromData = try! AssemblyAISTTEngine.parseLiveEvent(.data(jsonData))
    assert(fromData == .interim("bytes"), "Data-framed JSON must parse, got \(fromData)")

    // Error frames throw stream errors in both dialects.
    var errorThrown: Error?
    do {
        _ = try AssemblyAISTTEngine.parseLiveEvent(
            .string("{\"type\":\"Error\",\"error_code\":3007,\"error\":\"Audio transmission rate exceeded\"}")
        )
    } catch { errorThrown = error }
    aaiAssertNetworkError(errorThrown, "Error frames must throw a stream error")

    errorThrown = nil
    do {
        _ = try AssemblyAISTTEngine.parseLiveEvent(
            .string("{\"message_type\":\"Error\",\"error\":\"Too many connections\"}")
        )
    } catch { errorThrown = error }
    aaiAssertNetworkError(errorThrown, "Legacy Error frames must throw a stream error")

    // Malformed JSON throws a decoding error.
    var malformedThrown: Error?
    do { _ = try AssemblyAISTTEngine.parseLiveEvent(.string("not json at all")) }
    catch { malformedThrown = error }
    if let sttError = malformedThrown as? STTError, case .decodingError = sttError {
        // expected
    } else {
        assertionFailure("Malformed JSON must throw decodingError, got \(String(describing: malformedThrown))")
    }
}

// MARK: - Batch regression

private func testAssemblyAIBatchUnchangedWithStreamingModelMapping() {
    // The recorded mapping exists only for the streaming endpoint: the
    // batch path keeps sending the stored batch model unchanged.
    let engine = AssemblyAISTTEngine(config: AssemblyAISTTConfig(apiKey: "aai-test-key", model: "universal-2"))
    assert(engine.identifier == "assemblyai.universal-2", "Batch identifier must be unchanged")
    let request = try! engine.buildCreateRequest(audioURL: "https://example.com/audio.wav", language: "id", prompt: nil)
    let body = try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
    assert(body["speech_model"] as? String == "universal-2", "Batch must still send the batch model, got \(body)")
    assert(body["language_code"] as? String == "id", "Batch language_code must be unchanged")
    assert(
        AssemblyAISTTConfig.streamingModelMapping["universal-2"] != "universal-2",
        "Streaming model must differ from the batch model name"
    )
}

// MARK: - Coordinator level: preview batch paste + live insertion

/// Minimal chunk recorder (mirrors CoordinatorPipelineTests' mock shape).
private final class AssemblyAIChunkRecorder: ChunkedAudioRecordingService, @unchecked Sendable {
    var stubbedDuration: Double
    var isRecording: Bool = false

    private let lock = NSLock()
    private var continuation: AsyncStream<[Float]>.Continuation?
    private var _emittedChunkCount = 0

    init(stubbedDuration: Double = 2.0) {
        self.stubbedDuration = stubbedDuration
    }

    var emittedChunkCount: Int { lock.withLock { _emittedChunkCount } }

    func makeChunkStream(chunkSize: Int) -> AsyncStream<[Float]> {
        AsyncStream { continuation in
            self.lock.withLock { self.continuation = continuation }
        }
    }

    func pushChunk(_ samples: [Float]) {
        let cont = lock.withLock { () -> AsyncStream<[Float]>.Continuation? in
            _emittedChunkCount += 1
            return continuation
        }
        cont?.yield(samples)
    }

    func startRecording() throws {
        isRecording = true
    }

    func stopRecording() throws -> AudioRecording {
        isRecording = false
        let cont = lock.withLock { () -> AsyncStream<[Float]>.Continuation? in
            defer { continuation = nil }
            return continuation
        }
        cont?.finish()
        return AudioRecording(
            wavData: Data([0x52, 0x49, 0x46, 0x46]),
            samples: [0.0],
            durationSeconds: stubbedDuration
        )
    }
}

@MainActor
private func aaiCoordinatorPollUntil(_ condition: () -> Bool) async {
    var waits = 0
    while waits < 200 && !condition() {
        try? await Task.sleep(nanoseconds: 20_000_000)
        waits += 1
    }
}

/// Pushes more chunks while polling: a delivered final is only drained by
/// the bridge on the next `process`, and the receive loop may ingest it
/// after an immediately-following chunk — repeated chunks make the
/// coordinator-level assertions deterministic without changing semantics
/// (extra chunks drain empty deltas; insertion is suffix-by-count).
@MainActor
private func aaiPushChunksUntil(recorder: AssemblyAIChunkRecorder, _ condition: () -> Bool) async {
    for _ in 0..<200 {
        if condition() { return }
        recorder.pushChunk([0.1])
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
}

@MainActor
private func makeAssemblyAICoordinator(
    recorder: AssemblyAIChunkRecorder,
    engine: AssemblyAISTTEngine,
    pasteboard: NSPasteboard,
    frontmost: LockedBox<pid_t?>
) -> (coordinator: DictationCoordinator, historyStore: HistoryStore, cleanup: () -> Void) {
    let injector = TextInjector(restoreDelayMs: 0, pasteboard: pasteboard, frontmostPIDProvider: { frontmost.value })
    let tempHistoryURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("test_assemblyai_history_\(UUID().uuidString).json")
    let historyStore = HistoryStore(fileURL: tempHistoryURL)
    let coordinator = DictationCoordinator(
        recorder: recorder,
        injector: injector,
        historyStore: historyStore,
        activeEngine: engine
    )
    let cleanup: () -> Void = { try? FileManager.default.removeItem(at: tempHistoryURL) }
    return (coordinator, historyStore, cleanup)
}

/// Batch stub for the AssemblyAI upload/create/poll sequence.
@MainActor
private func installAssemblyAIBatchStub(completedText: String) {
    StubURLProtocol.requestHandler = { request in
        let path = request.url!.path
        if path == "/v1/upload" {
            return (geminiHTTPResponse(url: request.url!, status: 200), Data("{\"upload_url\":\"https://example.com/audio.wav\"}".utf8))
        } else if path == "/v1/transcript" {
            return (geminiHTTPResponse(url: request.url!, status: 200), Data("{\"id\":\"tr_123\",\"status\":\"processing\"}".utf8))
        } else {
            return (geminiHTTPResponse(url: request.url!, status: 200), Data("{\"id\":\"tr_123\",\"status\":\"completed\",\"text\":\"\(completedText)\",\"audio_duration\":2.5}".utf8))
        }
    }
}

@MainActor
private func testAssemblyAICoordinatorPreviewBatchPaste() async {
    // Preview mode (generalized live-insertion preference off): Turns
    // preview in the HUD while recording; on release the pasted text is
    // the AssemblyAI batch transcript (unchanged batch path), never the
    // streaming preview.
    let transport = AssemblyAIFakeTransport(opened: true)
    let (engine, _) = makeAssemblyAIFixtureEngine(
        transport: transport,
        session: makeGeminiStubSession()
    )
    let pasteboard = isolatedPasteboard()
    pasteboard.clearContents()
    pasteboard.setString("ORIGINAL", forType: .string)
    let frontmost = LockedBox<pid_t?>(100)
    let recorder = AssemblyAIChunkRecorder(stubbedDuration: 3.0)
    let (coordinator, historyStore, cleanup) = makeAssemblyAICoordinator(
        recorder: recorder, engine: engine, pasteboard: pasteboard, frontmost: frontmost
    )
    defer { cleanup() }
    coordinator.liveInsertionEnabled = false

    StubURLProtocol.requestCount = 0
    // Already capitalized: preview-mode delivery applies Final Polish
    // (first-letter capitalization), which must leave this text unchanged.
    installAssemblyAIBatchStub(completedText: "AssemblyAI batch words.")

    coordinator.startDictation()
    assert(coordinator.state == .recording)

    recorder.pushChunk([0.1])
    transport.deliver(aaiTurnMessage(transcript: "streaming preview", endOfTurn: false))
    await aaiPushChunksUntil(recorder: recorder) { coordinator.livePendingText == "streaming preview" }
    assert(coordinator.livePendingText == "streaming preview", "Partial Turn must preview, got [\(coordinator.livePendingText)]")

    transport.deliver(aaiTurnMessage(transcript: "Streaming preview words", endOfTurn: true))
    await aaiPushChunksUntil(recorder: recorder) { coordinator.liveCommittedText == "Streaming preview words" }
    assert(coordinator.liveCommittedText == "Streaming preview words", "End-of-turn Turn must preview committed, got [\(coordinator.liveCommittedText)]")
    assert(pasteboard.string(forType: .string) == "ORIGINAL", "Preview mode must never insert into the target app")

    coordinator.stopDictation()
    _ = await aaiCoordinatorPollUntil { transport.sentMessages.contains(aaiExpectedTerminate) }
    transport.simulateCleanServerClose()
    await aaiCoordinatorPollUntil { coordinator.state == .idle }

    assert(coordinator.state == .idle, "Preview cycle should finish at .idle, got \(coordinator.state)")
    assert(
        coordinator.lastTranscribedText == "AssemblyAI batch words.",
        "Preview-mode paste must be the AssemblyAI batch text, got [\(coordinator.lastTranscribedText)]"
    )
    assert(historyStore.records.count == 1, "Exactly one history record expected")
    assert(historyStore.records.first?.text == "AssemblyAI batch words.", "History must hold the batch text")
    assert(historyStore.records.first?.isIncomplete == false, "Batch success must not be incomplete")
    assert(StubURLProtocol.requestCount == 3, "Exactly the upload+create+poll batch calls expected, got \(StubURLProtocol.requestCount)")
    // A batch paste restores the clipboard shortly after reaching .idle.
    await aaiCoordinatorPollUntil { pasteboard.string(forType: .string) == "ORIGINAL" }
    assert(pasteboard.string(forType: .string) == "ORIGINAL", "Clipboard must be restored after batch paste")
}

@MainActor
private func testAssemblyAICoordinatorLiveInsertion() async {
    // Insertion mode (generalized live-insertion preference on): committed
    // Turns paste into the target app as they end the turn; the batch
    // path never runs, so no batch paste can duplicate inserted text.
    let transport = AssemblyAIFakeTransport(opened: true)
    let (engine, _) = makeAssemblyAIFixtureEngine(
        transport: transport,
        session: makeGeminiStubSession()
    )
    let pasteboard = isolatedPasteboard()
    pasteboard.clearContents()
    pasteboard.setString("ORIGINAL", forType: .string)
    let frontmost = LockedBox<pid_t?>(100)
    let recorder = AssemblyAIChunkRecorder(stubbedDuration: 3.0)
    let (coordinator, historyStore, cleanup) = makeAssemblyAICoordinator(
        recorder: recorder, engine: engine, pasteboard: pasteboard, frontmost: frontmost
    )
    defer { cleanup() }
    coordinator.liveInsertionEnabled = true

    StubURLProtocol.requestCount = 0
    installAssemblyAIBatchStub(completedText: "must not be pasted")

    coordinator.startDictation()
    assert(coordinator.state == .recording)

    recorder.pushChunk([0.1])
    transport.deliver(aaiTurnMessage(transcript: "turn off the", endOfTurn: false))
    await aaiPushChunksUntil(recorder: recorder) { coordinator.livePendingText == "turn off the" }
    assert(coordinator.liveInsertedText.isEmpty, "Pending must never be inserted")
    assert(pasteboard.string(forType: .string) == "ORIGINAL", "Clipboard untouched until first commit")

    transport.deliver(aaiTurnMessage(transcript: "Turn off the", endOfTurn: true))
    await aaiPushChunksUntil(recorder: recorder) { coordinator.liveInsertedText == "Turn off the" }
    assert(pasteboard.string(forType: .string) == "Turn off the", "First end-of-turn Turn must be staged, got '\(pasteboard.string(forType: .string) ?? "nil")'")

    transport.deliver(aaiTurnMessage(transcript: "kitchen lights.", endOfTurn: true))
    await aaiPushChunksUntil(recorder: recorder) { coordinator.liveInsertedText == "Turn off the kitchen lights." }
    assert(coordinator.liveInsertedText == "Turn off the kitchen lights.", "Second Turn must append, got [\(coordinator.liveInsertedText)]")

    coordinator.stopDictation()
    _ = await aaiCoordinatorPollUntil { transport.sentMessages.contains(aaiExpectedTerminate) }
    transport.deliver(aaiTurnMessage(transcript: " Please.", endOfTurn: true))
    transport.simulateCleanServerClose()
    await aaiCoordinatorPollUntil { coordinator.state == .idle }

    assert(coordinator.state == .idle, "Insertion cycle should finish at .idle, got \(coordinator.state)")
    assert(
        coordinator.lastTranscribedText == "Turn off the kitchen lights. Please.",
        "History text must be the joined streaming Turns, got [\(coordinator.lastTranscribedText)]"
    )
    assert(historyStore.records.count == 1, "Exactly one history record expected")
    assert(historyStore.records.first?.text == "Turn off the kitchen lights. Please.")
    assert(historyStore.records.first?.isIncomplete == false, "Successful insertion must not be flagged incomplete")
    assert(pasteboard.string(forType: .string) == "ORIGINAL", "Clipboard must be restored after final flush")
    assert(StubURLProtocol.requestCount == 0, "Insertion mode must never paste via AssemblyAI batch, got \(StubURLProtocol.requestCount) calls")
}
