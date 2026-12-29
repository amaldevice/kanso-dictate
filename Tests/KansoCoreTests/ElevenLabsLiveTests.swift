import Foundation
import KansoCore

// #60: ElevenLabs Scribe Realtime live preview/insertion fixture tests.
// Recorded Scribe realtime event sequences are replayed through a fake
// WebSocket transport, and the single-use session-token REST setup runs
// against a fake URLSession transport; no network or real API keys. The
// batch Scribe path stays covered by the inline tests in main.swift
// (regression-asserted below too).

func runElevenLabsLiveTests() async throws {
    testElevenLabsLiveRequestShape()
    print("✔ ElevenLabs live request shape (token REST + wss realtime, pcm_16000, VAD) verified")
    testElevenLabsLiveModelMapping()
    print("✔ ElevenLabs batch-to-realtime model mapping verified")
    try await testElevenLabsLiveMissingKey()
    print("✔ ElevenLabs live missing-key stream error verified")
    try await testElevenLabsLiveTokenSetup()
    print("✔ ElevenLabs session-token setup success/failure verified")
    try await testElevenLabsLiveInterimOnly()
    print("✔ ElevenLabs partial-only pending verified")
    try await testElevenLabsLivePartialCommittedNewPartial()
    print("✔ ElevenLabs partial-to-committed-to-new-partial verified")
    try await testElevenLabsLiveRecordedCommitsReconstructExactly()
    print("✔ ElevenLabs recorded commits reconstruct committed transcript exactly verified")
    try await testElevenLabsLiveFinalAfterRelease()
    print("✔ ElevenLabs final-after-release commit/drain verified")
    try await testElevenLabsLiveSecondCommitWithinSettleWindow()
    print("✔ ElevenLabs second commit within settle window (#76) verified")
    try await testElevenLabsLivePreOpenBuffering()
    print("✔ ElevenLabs pre-open audio buffering verified")
    try await testElevenLabsLiveUnknownMalformedAndErrorEvents()
    print("✔ ElevenLabs unknown/malformed/error event handling verified")
    try await testElevenLabsLiveMidStreamClosureAndConnectFailure()
    print("✔ ElevenLabs mid-stream closure/connect failure surfacing verified")
    try await testElevenLabsBatchUnchanged()
    print("✔ ElevenLabs batch Scribe path unchanged verified")
    testElevenLabsLiveEventParser()
    print("✔ ElevenLabs live event parser verified")
}

// MARK: - Fixtures

/// One recorded Scribe realtime `partial_transcript` message.
private func elPartialMessage(_ text: String) -> WebSocketMessage {
    .string("{\"message_type\":\"partial_transcript\",\"text\":\"\(text)\"}")
}

/// One recorded Scribe realtime `committed_transcript` message.
private func elCommittedMessage(_ text: String) -> WebSocketMessage {
    .string("{\"message_type\":\"committed_transcript\",\"text\":\"\(text)\"}")
}

private let elSessionStartedMessage = WebSocketMessage.string(
    "{\"message_type\":\"session_started\",\"session_id\":\"sess-1\","
        + "\"config\":{\"model_id\":\"scribe_v2_realtime\",\"audio_format\":\"pcm_16000\"}}"
)

/// Decodes one sent `input_audio_chunk` JSON message (independent of the
/// engine's encoder, so the wire shape is pinned by literal expectations).
private func elDecodeAudioChunk(_ message: WebSocketMessage) -> [String: Any]? {
    guard case .string(let text) = message,
          let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
          let dict = object as? [String: Any] else { return nil }
    return dict
}

private func elSentAudioChunks(_ transport: ElevenLabsFakeTransport) -> [[String: Any]] {
    transport.sentMessages.compactMap(elDecodeAudioChunk)
        .filter { ($0["message_type"] as? String) == "input_audio_chunk" }
}

/// Expected final-commit literal fields (independent of the engine).
private func elIsCommitChunk(_ dict: [String: Any]) -> Bool {
    (dict["commit"] as? Bool) == true
}

private func makeElevenLabsFixtureEngine(
    transport: ElevenLabsFakeTransport,
    apiKey: String? = "el-test-key",
    model: String = "scribe_v2",
    stubSession: URLSession
) -> (engine: ElevenLabsSTTEngine, factory: ElevenLabsFakeTransportFactory) {
    let factory = ElevenLabsFakeTransportFactory(transport: transport)
    let engine = ElevenLabsSTTEngine(
        config: ElevenLabsSTTConfig(apiKey: apiKey, model: model),
        session: stubSession,
        transportFactory: factory
    )
    return (engine, factory)
}

private func installElevenLabsTokenSuccess() {
    ElevenLabsStubURLProtocol.requestCount = 0
    ElevenLabsStubURLProtocol.requestHandler = { request in
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
        )!
        return (response, Data("{\"token\":\"sutkn_test_token\"}".utf8))
    }
}

private func makeElevenLabsSession(
    opened: Bool = true,
    language: String? = nil
) async throws -> (
    bridge: PushEventLiveSession,
    transport: ElevenLabsFakeTransport,
    factory: ElevenLabsFakeTransportFactory,
    engine: ElevenLabsSTTEngine
) {
    installElevenLabsTokenSuccess()
    let transport = ElevenLabsFakeTransport(opened: opened)
    let (engine, factory) = makeElevenLabsFixtureEngine(
        transport: transport,
        stubSession: makeElevenLabsStubSession()
    )
    let raw = try await engine.makeLiveStreamSession(language: language)
    let bridge = raw as! PushEventLiveSession
    return (bridge, transport, factory, engine)
}

/// Drains a fixture session: wait for the final-commit chunk, then close
/// the socket the way a server ending the session would.
private func stopElevenLabsSession(
    _ session: PushEventLiveSession,
    transport: ElevenLabsFakeTransport
) async {
    let task = Task { try? await session.stop() }
    _ = await elPollUntil { elSentAudioChunks(transport).contains(where: elIsCommitChunk) }
    // Clean server-side termination: receive-end completes the drain.
    transport.simulateCleanServerClose()
    _ = await task.value
}

private func elPollPeek(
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

private func elPollUntil(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<100 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

private func elAssertNetworkError(_ error: Error?, _ message: String) {
    if let sttError = error as? STTError, case .networkError = sttError {
        return
    }
    assertionFailure("\(message) (got \(String(describing: error)))")
}

// MARK: - Fake REST transport (session-token setup seam)

private final class ElevenLabsStubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    nonisolated(unsafe) static var requestCount = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        ElevenLabsStubURLProtocol.requestCount += 1
        do {
            let (response, data) = try ElevenLabsStubURLProtocol.requestHandler!(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}

private func makeElevenLabsStubSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ElevenLabsStubURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - Fake WebSocket transport (mirrors the #52/#53 bridge fakes)

private final class ElevenLabsFakeTransportFactory: WebSocketTransportFactory, @unchecked Sendable {
    let transport: ElevenLabsFakeTransport
    private let requestsBox = LockedBox<[URLRequest]>([])

    init(transport: ElevenLabsFakeTransport) {
        self.transport = transport
    }

    var requests: [URLRequest] { requestsBox.value }

    func makeTransport(request: URLRequest) throws -> any WebSocketTransport {
        requestsBox.withLock { $0.append(request) }
        return transport
    }
}

private final class ElevenLabsFakeTransport: WebSocketTransport, @unchecked Sendable {
    private struct State {
        var opened = false
        var cancelled = false
        var serverClosed = false
        var abnormalServerClose = false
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
                if let receiveError = state.receiveError {
                    failure = receiveError
                } else if state.cancelled {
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
            if state.cancelled || state.serverClosed || state.receiveError != nil { return }
            if !state.receiveWaiters.isEmpty {
                waiter = state.receiveWaiters.removeFirst()
            } else {
                state.buffered.append(message)
            }
        }
        waiter?.resume(returning: message)
    }

    /// Abnormal server-side drop (no close frame): pending receives
    /// get `WebSocketAbnormalCloseError`.
    func simulateAbnormalServerClose() {
        simulateServerClose(abnormal: true)
    }

    /// Clean server termination ending the session: pending
    /// receives get `CancellationError`.
    func simulateCleanServerClose() {
        simulateServerClose(abnormal: false)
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

private func testElevenLabsLiveRequestShape() {
    let transport = ElevenLabsFakeTransport(opened: true)
    let (engine, _) = makeElevenLabsFixtureEngine(
        transport: transport,
        stubSession: makeElevenLabsStubSession()
    )

    // Session-token REST request: POST with the stored xi-api-key (the
    // provider's client-side flow), never Bearer.
    let tokenRequest = try! engine.buildTokenRequest()
    assert(tokenRequest.httpMethod == "POST", "Token setup must be POST, got \(tokenRequest.httpMethod ?? "nil")")
    assert(tokenRequest.url?.host == "api.elevenlabs.io", "Token host mismatch: \(tokenRequest.url?.host ?? "nil")")
    assert(
        tokenRequest.url?.path == "/v1/single-use-token/realtime_scribe",
        "Token path mismatch: \(tokenRequest.url?.path ?? "nil")"
    )
    assert(
        tokenRequest.value(forHTTPHeaderField: "xi-api-key") == "el-test-key",
        "Token setup must use xi-api-key like batch"
    )
    assert(
        tokenRequest.value(forHTTPHeaderField: "Authorization") == nil,
        "ElevenLabs auth is xi-api-key, NOT Bearer"
    )

    // Realtime WebSocket request: single-use token in the query, PCM16
    // 16 kHz, recorded VAD commit strategy, mapped realtime model.
    let request = try! engine.buildLiveRequest(language: nil, token: "sutkn_test_token")
    let url = request.url!
    assert(url.scheme == "wss", "Live endpoint must be wss://, got \(url.scheme ?? "nil")")
    assert(url.host == "api.elevenlabs.io", "Live host mismatch: \(url.host ?? "nil")")
    assert(url.path == "/v1/speech-to-text/realtime", "Live path mismatch: \(url.path)")
    let items = Dictionary(
        uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") }
    )
    assert(items["model_id"] == "scribe_v2_realtime", "Batch scribe_v2 must map to scribe_v2_realtime, got \(items)")
    assert(items["audio_format"] == "pcm_16000", "Live audio must be pcm_16000, got \(items["audio_format"] ?? "nil")")
    assert(items["commit_strategy"] == "vad", "Recorded commit-strategy default must be vad, got \(items["commit_strategy"] ?? "nil")")
    assert(items["token"] == "sutkn_test_token", "Session token must ride the query, got \(items)")
    assert(items["language_code"] == nil, "No configured language must mean detection (no language_code), got \(items)")

    // A configured language passes through like the batch path.
    let idRequest = try! engine.buildLiveRequest(language: "id-ID", token: "sutkn_test_token")
    let idLang = URLComponents(url: idRequest.url!, resolvingAgainstBaseURL: false)?
        .queryItems?.first { $0.name == "language_code" }?.value
    assert(idLang == "id-ID", "Configured language must pass through as language_code, got \(idLang ?? "nil")")

    // Stored keys are trimmed before use, like the batch path.
    let (spacedEngine, _) = makeElevenLabsFixtureEngine(
        transport: transport,
        apiKey: "  el-test-key  ",
        stubSession: makeElevenLabsStubSession()
    )
    let spaced = try! spacedEngine.buildTokenRequest()
    assert(spaced.value(forHTTPHeaderField: "xi-api-key") == "el-test-key", "Live key must be trimmed")
}

private func testElevenLabsLiveModelMapping() {
    assert(
        ElevenLabsSTTConfig.resolvedLiveModel(for: "scribe_v2") == "scribe_v2_realtime",
        "Batch default scribe_v2 must map to scribe_v2_realtime"
    )
    assert(
        ElevenLabsSTTConfig.resolvedLiveModel(for: "scribe_v2_realtime") == "scribe_v2_realtime",
        "An already-realtime model must pass through"
    )
    assert(
        ElevenLabsSTTConfig.resolvedLiveModel(for: "scribe_v3_live") == "scribe_v3_live",
        "scribe_v3_live must pass through"
    )
    assert(
        ElevenLabsSTTConfig.resolvedLiveModel(for: "") == "scribe_v2_realtime",
        "Empty model must fall back to the recorded realtime default"
    )
    assert(
        ElevenLabsSTTConfig.resolvedLiveModel(for: "some-unknown-model") == "scribe_v2_realtime",
        "Unknown batch models must map to the recorded realtime default"
    )
    assert(
        ElevenLabsSTTConfig.resolvedLiveModel(for: "  scribe_v2  ") == "scribe_v2_realtime",
        "Model mapping must trim whitespace"
    )
    assert(
        ElevenLabsSTTConfig.defaultLiveModel == "scribe_v2_realtime",
        "Recorded live-model default must be scribe_v2_realtime"
    )
}

private func testElevenLabsLiveMissingKey() async throws {
    installElevenLabsTokenSuccess()
    let transport = ElevenLabsFakeTransport(opened: true)
    let (engine, factory) = makeElevenLabsFixtureEngine(
        transport: transport,
        apiKey: nil,
        stubSession: makeElevenLabsStubSession()
    )

    var thrown: Error?
    do { _ = try engine.buildTokenRequest() }
    catch { thrown = error }
    if let sttError = thrown as? STTError, case .httpError(let status, _) = sttError {
        assert(status == 401, "Missing live key must be HTTP 401 like batch, got \(status)")
    } else {
        assertionFailure("Missing live key must throw STTError.httpError(401), got \(String(describing: thrown))")
    }

    // Session creation fails before any REST setup or connection attempt:
    // the coordinator's existing live-error path then falls back to batch.
    var sessionThrown: Error?
    do { _ = try await engine.makeLiveStreamSession(language: nil) }
    catch { sessionThrown = error }
    if let sttError = sessionThrown as? STTError, case .httpError(let status, _) = sttError {
        assert(status == 401, "Missing live key session must be HTTP 401, got \(status)")
    } else {
        assertionFailure("makeLiveStreamSession without key must throw httpError(401), got \(String(describing: sessionThrown))")
    }
    assert(factory.requests.isEmpty, "No transport may be created without a key")
    assert(ElevenLabsStubURLProtocol.requestCount == 0, "No token REST call may be made without a key")

    // Whitespace-only keys are missing keys.
    let (blankEngine, blankFactory) = makeElevenLabsFixtureEngine(
        transport: transport,
        apiKey: "   ",
        stubSession: makeElevenLabsStubSession()
    )
    var blankThrown: Error?
    do { _ = try await blankEngine.makeLiveStreamSession(language: nil) }
    catch { blankThrown = error }
    assert(blankThrown != nil, "Whitespace-only key must fail session creation")
    assert(blankFactory.requests.isEmpty, "No transport may be created for a blank key")
}

// MARK: - Token setup seam

private func testElevenLabsLiveTokenSetup() async throws {
    // Success: one REST token call, token in the WS query, setup latency
    // recorded for dogfood measurement.
    do {
        let (session, transport, factory, engine) = try await makeElevenLabsSession()
        assert(ElevenLabsStubURLProtocol.requestCount == 1, "Session creation must create exactly one token")
        assert(factory.requests.count == 1, "Session must open exactly one transport")
        let tokenInQuery = URLComponents(url: factory.requests[0].url!, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "token" }?.value
        assert(tokenInQuery == "sutkn_test_token", "WS must carry the created token, got \(tokenInQuery ?? "nil")")
        assert(engine.lastLiveSetupLatency != nil, "Token/setup latency must be recorded after session creation")
        await stopElevenLabsSession(session, transport: transport)
    }

    // Invalid key: the token REST call rejects; session creation surfaces
    // the mapped HTTP error before connecting, preserving batch fallback.
    do {
        ElevenLabsStubURLProtocol.requestCount = 0
        ElevenLabsStubURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil
            )!
            return (response, Data("{\"detail\":{\"message\":\"invalid key\"}}".utf8))
        }
        let transport = ElevenLabsFakeTransport(opened: true)
        let (engine, factory) = makeElevenLabsFixtureEngine(
            transport: transport,
            stubSession: makeElevenLabsStubSession()
        )
        var thrown: Error?
        do { _ = try await engine.makeLiveStreamSession(language: nil) }
        catch { thrown = error }
        if let sttError = thrown as? STTError, case .httpError(let status, _) = sttError {
            assert(status == 401, "Invalid-key token setup must map to HTTP 401, got \(status)")
        } else {
            assertionFailure("Token setup failure must throw httpError(401), got \(String(describing: thrown))")
        }
        assert(factory.requests.isEmpty, "No transport may be created when token setup fails")
        assert(engine.lastLiveSetupLatency != nil, "Failed setup latency must still be recorded")
    }

    // Malformed success payload (200 without a token): decoding error,
    // still pre-connect.
    do {
        ElevenLabsStubURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            return (response, Data("{}".utf8))
        }
        let transport = ElevenLabsFakeTransport(opened: true)
        let (engine, factory) = makeElevenLabsFixtureEngine(
            transport: transport,
            stubSession: makeElevenLabsStubSession()
        )
        var thrown: Error?
        do { _ = try await engine.makeLiveStreamSession(language: nil) }
        catch { thrown = error }
        if let sttError = thrown as? STTError, case .decodingError = sttError {
            // expected
        } else {
            assertionFailure("Tokenless 200 must throw decodingError, got \(String(describing: thrown))")
        }
        assert(factory.requests.isEmpty, "No transport may be created on a malformed token response")
    }
}

// MARK: - Transcript mapping fixtures

private func testElevenLabsLiveInterimOnly() async throws {
    let (session, transport, _, _) = try await makeElevenLabsSession()
    try await session.waitUntilOpen()

    transport.deliver(elSessionStartedMessage)
    transport.deliver(elPartialMessage("hel"))
    var peeked = await elPollPeek(session) { $0.pendingText == "hel" }
    assert(peeked.pendingText == "hel", "Partial must become pending, got [\(peeked.pendingText)]")
    assert(peeked.committedDelta.isEmpty, "Partial must never commit, got [\(peeked.committedDelta)]")

    transport.deliver(elPartialMessage("hello"))
    peeked = await elPollPeek(session) { $0.pendingText == "hello" }
    assert(peeked.pendingText == "hello", "Newer partial must replace pending, got [\(peeked.pendingText)]")

    let step = try await session.process(chunk: [0.1, 0.2])
    assert(step.committedDelta.isEmpty, "Partial-only chunk must commit nothing, got [\(step.committedDelta)]")
    assert(step.pendingText == "hello", "Partial-only chunk must keep pending, got [\(step.pendingText)]")

    await stopElevenLabsSession(session, transport: transport)
}

private func testElevenLabsLivePartialCommittedNewPartial() async throws {
    let (session, transport, _, _) = try await makeElevenLabsSession()
    try await session.waitUntilOpen()

    transport.deliver(elPartialMessage("turn off"))
    _ = await elPollPeek(session) { $0.pendingText == "turn off" }

    transport.deliver(elCommittedMessage("Turn off"))
    var peeked = await elPollPeek(session) { $0.committedDelta == "Turn off" }
    assert(peeked.committedDelta == "Turn off", "Committed must append, got [\(peeked.committedDelta)]")
    assert(peeked.pendingText.isEmpty, "Committed must clear the segment partial, got [\(peeked.pendingText)]")

    transport.deliver(elPartialMessage("the lights"))
    peeked = await elPollPeek(session) { $0.pendingText == "the lights" }
    assert(peeked.pendingText == "the lights", "New-segment partial must become pending, got [\(peeked.pendingText)]")
    assert(peeked.committedDelta == "Turn off", "Committed must be monotonic (never revised), got [\(peeked.committedDelta)]")

    // A second committed in the same gap appends in arrival order.
    transport.deliver(elCommittedMessage("the lights"))
    transport.deliver(elCommittedMessage(" please."))
    peeked = await elPollPeek(session) { $0.committedDelta == "Turn off the lights please." }
    assert(
        peeked.committedDelta == "Turn off the lights please.",
        "Multiple commits must append in arrival order, got [\(peeked.committedDelta)]"
    )

    let step = try await session.process(chunk: [0.1])
    assert(step.committedDelta == "Turn off the lights please.", "Drained delta mismatch: [\(step.committedDelta)]")

    // Draining is destructive: committed text is delivered exactly once.
    let next = try await session.process(chunk: [0.1])
    assert(next.committedDelta.isEmpty, "Commits must not repeat on the next chunk, got [\(next.committedDelta)]")

    await stopElevenLabsSession(session, transport: transport)
}

/// Recorded partial/committed sequences drained through the bridge must
/// fold — via the coordinator's join rule, exactly as the live loop and
/// insertion finish fold them — into the committed transcript with no
/// missing or duplicated text at segment boundaries. Expected values are
/// independent literals.
private func testElevenLabsLiveRecordedCommitsReconstructExactly() async throws {
    let (session, transport, _, _) = try await makeElevenLabsSession()
    try await session.waitUntilOpen()

    transport.deliver(elPartialMessage("Turn off the li"))
    _ = await elPollPeek(session) { $0.pendingText == "Turn off the li" }
    var step = try await session.process(chunk: [0.1])
    assert(step.committedDelta.isEmpty, "Mid-word partial must commit nothing, got [\(step.committedDelta)]")
    assert(step.pendingText == "Turn off the li", "Partial must snapshot pending, got [\(step.pendingText)]")

    transport.deliver(elCommittedMessage("Turn off the"))
    transport.deliver(elPartialMessage("lights pleas"))
    _ = await elPollPeek(session) { $0.committedDelta == "Turn off the" && $0.pendingText == "lights pleas" }
    step = try await session.process(chunk: [0.1])
    assert(step.committedDelta == "Turn off the", "First commit mismatch: [\(step.committedDelta)]")
    assert(step.pendingText == "lights pleas", "Next-segment partial must stay pending, got [\(step.pendingText)]")

    transport.deliver(elCommittedMessage("lights"))
    transport.deliver(elCommittedMessage(" please."))
    _ = await elPollPeek(session) { $0.committedDelta == "lights please." }
    step = try await session.process(chunk: [0.1])
    let delta1 = "Turn off the"
    let delta2 = "lights please."
    assert(step.committedDelta == delta2, "Gap commits must join as one delta, got [\(step.committedDelta)]")

    // Release flush: the final commit arrives after our commit chunk.
    let stopTask = Task { try await session.stop() }
    let sawCommit = await elPollUntil { elSentAudioChunks(transport).contains(where: elIsCommitChunk) }
    assert(sawCommit, "Release must send the final commit chunk")
    transport.deliver(elCommittedMessage("Thank you."))
    let flushed = try await stopTask.value
    assert(flushed.committedDelta == "Thank you.", "Flush mismatch: [\(flushed.committedDelta)]")

    var committed = ""
    for delta in [delta1, delta2, flushed.committedDelta] {
        committed = DictationCoordinator.joinedTranscript(committed, delta)
    }
    assert(
        committed == "Turn off the lights please. Thank you.",
        "Recorded commits must reconstruct exactly with no missing/duplicated boundary text, got [\(committed)]"
    )
    assert(
        !committed.contains("Turn off the li ") && !committed.contains("pleas Thank"),
        "No partial fragment may leak into committed text, got [\(committed)]"
    )
}

// MARK: - Release / close semantics

private func testElevenLabsLiveFinalAfterRelease() async throws {
    let (session, transport, factory, _) = try await makeElevenLabsSession()
    try await session.waitUntilOpen()
    assert(factory.requests.count == 1, "Session must open exactly one transport")

    let chunk: [Float] = [0.1, 0.2, 0.3]
    _ = try await session.process(chunk: chunk)
    let sentAudio = elSentAudioChunks(transport)
    assert(sentAudio.count == 1, "One recorder chunk must send one audio chunk here, got \(sentAudio.count)")
    let audio = sentAudio[0]
    assert(audio["commit"] as? Bool == false, "Streaming chunks must not commit, got \(audio)")
    assert((audio["sample_rate"] as? NSNumber)?.intValue == 16000, "Sample rate must be 16000, got \(audio)")
    let audioBytes = Data(base64Encoded: (audio["audio_base_64"] as? String) ?? "") ?? Data()
    assert(
        audioBytes == PCM16Converter.pcm16Data(from: chunk),
        "Recorder chunk must be sent as base64 PCM16 audio_base_64"
    )

    // Release: stop() sends the empty final-commit chunk, then the server
    // answers with the tail committed transcript; that post-close commit
    // completes the drain (no socket close needed) and flushes once.
    let stopTask = Task { try await session.stop() }
    let sawCommit = await elPollUntil { elSentAudioChunks(transport).contains(where: elIsCommitChunk) }
    assert(sawCommit, "Release must send the final commit chunk")

    transport.deliver(elCommittedMessage("tail words"))
    let flushed = try await stopTask.value
    assert(flushed.committedDelta == "tail words", "Stop flush must return the drained commit, got [\(flushed.committedDelta)]")

    let chunks = elSentAudioChunks(transport)
    let commitChunks = chunks.filter(elIsCommitChunk)
    assert(commitChunks.count == 1, "Final commit must be sent exactly once, got \(commitChunks.count)")
    assert(
        (commitChunks[0]["audio_base_64"] as? String) == "",
        "Final commit chunk must carry empty audio, got \(commitChunks[0])"
    )
    assert(
        chunks.firstIndex(where: { ($0["commit"] as? Bool) == false })! <
            chunks.firstIndex(where: elIsCommitChunk)!,
        "Audio must precede the final commit"
    )

    // Idempotent: a second stop redelivers nothing.
    let again = try await session.stop()
    assert(again == LiveStreamStep.empty, "Second stop must return empty, got \(again)")
}

private func testElevenLabsLiveSecondCommitWithinSettleWindow() async throws {
    let (session, transport, _, _) = try await makeElevenLabsSession()
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1, 0.2, 0.3])

    let finished = LockedBox(false)
    let stopTask = Task { () -> Result<LiveStreamStep, Error> in
        let result: Result<LiveStreamStep, Error>
        do { result = .success(try await session.stop()) }
        catch { result = .failure(error) }
        finished.withLock { $0 = true }
        return result
    }
    let sawCommit = await elPollUntil { elSentAudioChunks(transport).contains(where: elIsCommitChunk) }
    assert(sawCommit, "Release must send the final commit chunk")

    // First post-close commit is the terminal signal, but an earlier
    // in-flight VAD commit may still land right behind it (#76): stop
    // must settle briefly instead of completing at the first commit.
    let terminalAt = Date()
    transport.deliver(elCommittedMessage("first"))
    _ = await elPollPeek(session) { $0.committedDelta == "first" }
    try? await Task.sleep(nanoseconds: 200_000_000)
    assert(!finished.value, "Stop must not complete at the first commit; settle window must hold it open")
    transport.deliver(elCommittedMessage("second"))

    let result = await stopTask.value
    guard case .success(let flushed) = result else {
        assertionFailure("Stop within settle window must succeed, got \(result)")
        return
    }
    assert(flushed.committedDelta == "first second", "Second commit within settle must be included, got [\(flushed.committedDelta)]")
    let elapsed = Date().timeIntervalSince(terminalAt)
    assert(elapsed >= 1.4, "Stop must complete only after the settle window, took \(elapsed)s")
}

private func testElevenLabsLivePreOpenBuffering() async throws {
    let (session, transport, _, _) = try await makeElevenLabsSession(opened: false)

    // 9000 samples: subdivided into the provider frame size (8000 + 1000).
    let chunk = [Float](repeating: 0.5, count: 9_000)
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
    let chunks = elSentAudioChunks(transport)
    assert(chunks.count == 2, "9000 samples must subdivide into 2 frames (8000+1000), got \(chunks.count)")
    let sizes = chunks.map { (Data(base64Encoded: ($0["audio_base_64"] as? String) ?? "") ?? Data()).count }
    assert(sizes == [16_000, 2_000], "Frame byte sizes must be 8000+1000 samples of PCM16, got \(sizes)")

    await stopElevenLabsSession(session, transport: transport)
}

// MARK: - Failures

private func testElevenLabsLiveUnknownMalformedAndErrorEvents() async throws {
    let (session, transport, _, _) = try await makeElevenLabsSession()
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])

    // Non-transcript messages are ignored, never errors — including the
    // timestamps variant, which must never double-commit plain text.
    transport.deliver(elSessionStartedMessage)
    transport.deliver(.string("{\"message_type\":\"committed_transcript_with_timestamps\",\"text\":\"shadow\",\"words\":[]}"))
    transport.deliver(.string("{\"message_type\":\"something_new\",\"text\":\"nope\"}"))
    let step = try await session.process(chunk: [0.1])
    assert(step == LiveStreamStep.empty, "Unknown messages must not affect the step, got \(step)")

    // Provider error messages surface as stream errors.
    transport.deliver(.string("{\"message_type\":\"auth_error\",\"error\":\"invalid key\"}"))
    var surfaced: Error?
    for _ in 0..<100 {
        do { _ = try await session.process(chunk: [0.1]) }
        catch { surfaced = error; break }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    elAssertNetworkError(surfaced, "auth_error event must surface as a stream error")
}

private func testElevenLabsLiveMidStreamClosureAndConnectFailure() async throws {
    // Mid-stream closure.
    do {
        let (session, transport, _, _) = try await makeElevenLabsSession()
        try await session.waitUntilOpen()
        _ = try await session.process(chunk: [0.1])

        transport.deliver(elCommittedMessage("before close"))
        _ = await elPollPeek(session) { $0.committedDelta == "before close" }

        transport.simulateAbnormalServerClose()
        var surfaced: Error?
        for _ in 0..<100 {
            do { _ = try await session.process(chunk: [0.1]) }
            catch { surfaced = error; break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        elAssertNetworkError(surfaced, "Mid-stream closure must surface as a stream error")

        var stopThrown: Error?
        do { _ = try await session.stop() }
        catch { stopThrown = error }
        elAssertNetworkError(stopThrown, "Stop after mid-stream closure must throw the latched failure")
    }

    // Connect failure (e.g. the handshake rejects the token): a stream
    // error the coordinator turns into the batch fallback.
    do {
        installElevenLabsTokenSuccess()
        let transport = ElevenLabsFakeTransport(opened: false)
        transport.failConnect(with: STTError.networkError("WebSocket closed before opening (code 401)"))
        let (engine, factory) = makeElevenLabsFixtureEngine(
            transport: transport,
            stubSession: makeElevenLabsStubSession()
        )
        let raw = try await engine.makeLiveStreamSession(language: nil)
        let session = raw as! PushEventLiveSession
        assert(factory.requests.count == 1, "Connect must be attempted once with the created token")

        var surfaced: Error?
        for _ in 0..<100 {
            do { _ = try await session.process(chunk: [0.1]) }
            catch { surfaced = error; break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        elAssertNetworkError(surfaced, "Connect failure must surface as a stream error")

        var stopThrown: Error?
        do { _ = try await session.stop() }
        catch { stopThrown = error }
        elAssertNetworkError(stopThrown, "Stop after connect failure must throw the latched failure")
    }
}

// MARK: - Batch regression

private func testElevenLabsBatchUnchanged() async throws {
    ElevenLabsStubURLProtocol.requestHandler = { request in
        if request.url?.path == "/v1/speech-to-text" {
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            return (response, Data("{\"text\":\" batch words \",\"duration\":1.5}".utf8))
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
        )!
        return (response, Data("{\"token\":\"sutkn_test_token\"}".utf8))
    }
    let transport = ElevenLabsFakeTransport(opened: true)
    let (engine, _) = makeElevenLabsFixtureEngine(
        transport: transport,
        stubSession: makeElevenLabsStubSession()
    )

    // Batch request still carries the configured batch model + xi-api-key.
    let request = try! engine.buildRequest(audioData: Data([0x52]), language: nil)
    assert(request.value(forHTTPHeaderField: "xi-api-key") == "el-test-key", "Batch must keep xi-api-key auth")
    let body = String(data: request.httpBody!, encoding: .utf8) ?? ""
    assert(body.contains("scribe_v2"), "Batch must keep the configured batch model, body=\(body)")

    // Batch transcribe still parses the REST response (preview-mode paste).
    let result = try await engine.transcribe(audioData: Data([0x52]), language: nil, prompt: nil)
    assert(result.text == "batch words", "Batch result must stay trimmed batch text, got [\(result.text)]")
    assert(result.engineIdentifier == engine.identifier, "Batch identifier must be unchanged")
}

// MARK: - Event parser (public seam)

private func testElevenLabsLiveEventParser() {
    let partial = try! ElevenLabsSTTEngine.parseLiveEvent(elPartialMessage("hello"))
    assert(partial == .interim("hello"), "partial_transcript must be interim, got \(partial)")

    let committed = try! ElevenLabsSTTEngine.parseLiveEvent(elCommittedMessage("hello."))
    assert(committed == .final("hello."), "committed_transcript must be final, got \(committed)")

    let padded = try! ElevenLabsSTTEngine.parseLiveEvent(
        .string("{\"message_type\":\"committed_transcript\",\"text\":\"  padded  \"}")
    )
    assert(padded == .final("padded"), "Transcripts must be trimmed like batch, got \(padded)")

    let started = try! ElevenLabsSTTEngine.parseLiveEvent(elSessionStartedMessage)
    assert(started == .ignored, "session_started must be ignored, got \(started)")

    let withTimestamps = try! ElevenLabsSTTEngine.parseLiveEvent(
        .string("{\"message_type\":\"committed_transcript_with_timestamps\",\"text\":\"hello.\",\"words\":[]}")
    )
    assert(withTimestamps == .ignored, "committed_transcript_with_timestamps must not double-commit, got \(withTimestamps)")

    let unknown = try! ElevenLabsSTTEngine.parseLiveEvent(
        .string("{\"message_type\":\"brand_new_event\",\"text\":\"nope\"}")
    )
    assert(unknown == .ignored, "Unknown event types must be ignored, got \(unknown)")

    // Binary frames carrying JSON text parse the same as string frames.
    let jsonData = Data("{\"message_type\":\"partial_transcript\",\"text\":\"bytes\"}".utf8)
    let fromData = try! ElevenLabsSTTEngine.parseLiveEvent(.data(jsonData))
    assert(fromData == .interim("bytes"), "Data-framed JSON must parse, got \(fromData)")

    var malformedThrown: Error?
    do { _ = try ElevenLabsSTTEngine.parseLiveEvent(.string("not json at all")) }
    catch { malformedThrown = error }
    if let sttError = malformedThrown as? STTError, case .decodingError = sttError {
        // expected
    } else {
        assertionFailure("Malformed JSON must throw decodingError, got \(String(describing: malformedThrown))")
    }

    var missingTextThrown: Error?
    do {
        _ = try ElevenLabsSTTEngine.parseLiveEvent(.string("{\"message_type\":\"partial_transcript\"}"))
    } catch { missingTextThrown = error }
    if let sttError = missingTextThrown as? STTError, case .decodingError = sttError {
        // expected
    } else {
        assertionFailure("partial_transcript without text must throw decodingError, got \(String(describing: missingTextThrown))")
    }

    // Every provider error type surfaces as a stream network error.
    for type in [
        "error", "auth_error", "quota_exceeded", "transcriber_error", "input_error",
        "invalid_request", "commit_throttled", "unaccepted_terms", "rate_limited",
        "queue_overflow", "resource_exhausted", "session_time_limit_exceeded",
        "chunk_size_exceeded", "insufficient_audio_activity",
    ] {
        var thrown: Error?
        do {
            _ = try ElevenLabsSTTEngine.parseLiveEvent(
                .string("{\"message_type\":\"\(type)\",\"error\":\"boom\"}")
            )
        } catch { thrown = error }
        elAssertNetworkError(thrown, "\(type) event must throw a stream error")
    }
}
