import Foundation
import KansoCore

// #53: Deepgram live preview fixture tests. Recorded Deepgram streaming
// event sequences are replayed through a fake WebSocket transport; no
// network or real API keys. The batch Deepgram path stays covered by the
// inline tests in main.swift.

func runDeepgramLiveTests() async throws {
    testDeepgramLiveRequestShape()
    print("✔ Deepgram live request shape (endpoint, Token auth, linear16) verified")
    try await testDeepgramLiveMissingKey()
    print("✔ Deepgram live missing-key stream error verified")
    try await testDeepgramLiveInterimOnly()
    print("✔ Deepgram live interim-only pending verified")
    try await testDeepgramLiveInterimFinalNewInterim()
    print("✔ Deepgram live interim-to-final-to-new-interim verified")
    try await testDeepgramLiveMultipleFinalsPerChunk()
    print("✔ Deepgram live multiple finals per chunk verified")
    try await testDeepgramLiveRecordedFinalsReconstructExactly()
    print("✔ Deepgram live recorded finals reconstruct committed transcript exactly verified")
    try await testDeepgramLiveSpeechFinalDoesNotTruncate()
    print("✔ Deepgram live speech_final/UtteranceEnd non-truncation verified")
    try await testDeepgramLiveFinalAfterRelease()
    print("✔ Deepgram live final-after-release CloseStream drain verified")
    try await testDeepgramLivePreOpenBuffering()
    print("✔ Deepgram live pre-open audio buffering verified")
    try await testDeepgramLiveUnknownAndMalformedEvents()
    print("✔ Deepgram live unknown/malformed event handling verified")
    try await testDeepgramLiveErrorEventSurfaces()
    print("✔ Deepgram live Error event surfacing verified")
    try await testDeepgramLiveMidStreamClosure()
    print("✔ Deepgram live mid-stream socket closure verified")
    try await testDeepgramLiveConnectFailure()
    print("✔ Deepgram live connect failure (invalid key) verified")
    testDeepgramLiveEventParser()
    print("✔ Deepgram live event parser verified")
}

// MARK: - Fixtures

/// One recorded Deepgram `Results` streaming message.
private func deepgramResultsMessage(
    transcript: String,
    isFinal: Bool,
    speechFinal: Bool = false
) -> WebSocketMessage {
    let json = "{\"type\":\"Results\",\"start\":0.0,\"duration\":1.0,"
        + "\"is_final\":\(isFinal),\"speech_final\":\(speechFinal),"
        + "\"channel\":{\"alternatives\":[{\"transcript\":\"\(transcript)\",\"confidence\":0.99}]}}"
    return .string(json)
}

private let deepgramMetadataMessage = WebSocketMessage.string(
    "{\"type\":\"Metadata\",\"transaction_key\":\"deprecated\",\"request_id\":\"req-1\","
        + "\"sha256\":\"abc\",\"created\":\"2024-08-29T22:37:55.202Z\",\"duration\":0.0,\"channels\":0}"
)

private let deepgramUtteranceEndMessage = WebSocketMessage.string(
    "{\"type\":\"UtteranceEnd\",\"last_word_end\":1.23}"
)

/// Expected CloseStream literal (independent of the engine's constant).
private let expectedCloseStreamMessage = WebSocketMessage.string("{\"type\":\"CloseStream\"}")

private func makeDeepgramFixtureEngine(
    transport: DeepgramFakeTransport,
    apiKey: String? = "dg-test-key"
) -> (engine: DeepgramSTTEngine, factory: DeepgramFakeTransportFactory) {
    let factory = DeepgramFakeTransportFactory(transport: transport)
    let engine = DeepgramSTTEngine(
        config: DeepgramSTTConfig(apiKey: apiKey, model: "nova-3"),
        transportFactory: factory
    )
    return (engine, factory)
}

private func makeDeepgramSession(
    opened: Bool = true,
    language: String? = nil,
    apiKey: String? = "dg-test-key"
) async throws -> (
    bridge: PushEventLiveSession,
    transport: DeepgramFakeTransport,
    factory: DeepgramFakeTransportFactory,
    engine: DeepgramSTTEngine
) {
    let transport = DeepgramFakeTransport(opened: opened)
    let (engine, factory) = makeDeepgramFixtureEngine(transport: transport, apiKey: apiKey)
    let raw = try await engine.makeLiveStreamSession(language: language)
    let bridge = raw as! PushEventLiveSession
    return (bridge, transport, factory, engine)
}

/// Drains a fixture session the way the real server would: wait for the
/// CloseStream signal, deliver nothing more, then close the socket.
private func stopDeepgramSession(
    _ session: PushEventLiveSession,
    transport: DeepgramFakeTransport
) async {
    let task = Task { try? await session.stop() }
    _ = await dgPollUntil { transport.sentMessages.contains(expectedCloseStreamMessage) }
    transport.simulateCleanServerClose()
    _ = await task.value
}

private func dgPollPeek(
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

private func dgPollUntil(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<100 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

private func dgAssertNetworkError(_ error: Error?, _ message: String) {
    if let sttError = error as? STTError, case .networkError = sttError {
        return
    }
    assertionFailure("\(message) (got \(String(describing: error)))")
}

// MARK: - Fake transport (mirrors the #52 bridge fake's contract)

private final class DeepgramFakeTransportFactory: WebSocketTransportFactory, @unchecked Sendable {
    let transport: DeepgramFakeTransport
    private let requestsBox = LockedBox<[URLRequest]>([])

    init(transport: DeepgramFakeTransport) {
        self.transport = transport
    }

    var requests: [URLRequest] { requestsBox.value }

    func makeTransport(request: URLRequest) throws -> any WebSocketTransport {
        requestsBox.withLock { $0.append(request) }
        return transport
    }
}

/// Controllable fake: `connect()` suspends until `open()` (or a failure),
/// `send` before open throws, `receive()` suspends until `deliver(_:)`.
/// `simulateServerClose()` mimics the real Deepgram server terminating
/// the socket (e.g. after CloseStream).
private final class DeepgramFakeTransport: WebSocketTransport, @unchecked Sendable {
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

    /// Mimics the server cleanly terminating the connection after the
    /// close hook (the drain-complete signal): pending receives get
    /// `CancellationError`, further sends fail.
    func simulateCleanServerClose() {
        simulateServerClose(abnormal: false)
    }

    /// Mimics an abnormal mid-stream drop (no close frame): pending
    /// receives get `WebSocketAbnormalCloseError`.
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

// MARK: - Request shape / missing key

private func testDeepgramLiveRequestShape() {
    let transport = DeepgramFakeTransport(opened: true)
    let (engine, _) = makeDeepgramFixtureEngine(transport: transport)

    let request = try! engine.buildLiveRequest(language: nil)
    let url = request.url!
    assert(url.scheme == "wss", "Live endpoint must be wss://, got \(url.scheme ?? "nil")")
    assert(url.host == "api.deepgram.com", "Live host mismatch: \(url.host ?? "nil")")
    assert(url.path == "/v1/listen", "Live path mismatch: \(url.path)")
    let items = Dictionary(
        uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") }
    )
    assert(items["model"] == "nova-3", "Live model mismatch: \(items)")
    assert(items["language"] == "multi", "Detection (multi) must be the default, got \(items["language"] ?? "nil")")
    assert(items["encoding"] == "linear16", "Live encoding must be linear16, got \(items["encoding"] ?? "nil")")
    assert(items["sample_rate"] == "16000", "Live sample_rate must be 16000, got \(items["sample_rate"] ?? "nil")")
    assert(items["interim_results"] == "true", "Interim results must be enabled, got \(items["interim_results"] ?? "nil")")
    assert(items["smart_format"] == "true", "Smart format must match batch, got \(items["smart_format"] ?? "nil")")
    assert(request.value(forHTTPHeaderField: "Authorization") == "Token dg-test-key", "Live must use Token auth like batch")
    assert((request.httpMethod ?? "GET") == "GET", "WebSocket upgrade must be a GET, got \(request.httpMethod ?? "nil")")

    // Configured Indonesian passes through (and regional variants collapse),
    // matching the batch engine's resolvedLanguage behaviour.
    let idRequest = try! engine.buildLiveRequest(language: "id")
    let idItems = Dictionary(
        uniqueKeysWithValues: (URLComponents(url: idRequest.url!, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") }
    )
    assert(idItems["language"] == "id", "Configured Indonesian must pass through, got \(idItems["language"] ?? "nil")")
    let idRegional = try! engine.buildLiveRequest(language: "id-ID")
    let idRegionalLang = URLComponents(url: idRegional.url!, resolvingAgainstBaseURL: false)?
        .queryItems?.first { $0.name == "language" }?.value
    assert(idRegionalLang == "id", "Regional Indonesian must resolve to id, got \(idRegionalLang ?? "nil")")
    let enLang = URLComponents(
        url: try! engine.buildLiveRequest(language: "en-US").url!,
        resolvingAgainstBaseURL: false
    )?.queryItems?.first { $0.name == "language" }?.value
    assert(enLang == "en", "English must resolve to en, got \(enLang ?? "nil")")

    // Stored keys are trimmed before use, like the batch path.
    let (spacedEngine, _) = makeDeepgramFixtureEngine(
        transport: transport,
        apiKey: "  dg-test-key  "
    )
    let spaced = try! spacedEngine.buildLiveRequest(language: nil)
    assert(spaced.value(forHTTPHeaderField: "Authorization") == "Token dg-test-key", "Live key must be trimmed")
}

private func testDeepgramLiveMissingKey() async throws {
    let transport = DeepgramFakeTransport(opened: true)
    let (engine, factory) = makeDeepgramFixtureEngine(transport: transport, apiKey: nil)

    var thrown: Error?
    do { _ = try engine.buildLiveRequest(language: nil) }
    catch { thrown = error }
    if let sttError = thrown as? STTError, case .httpError(let status, _) = sttError {
        assert(status == 401, "Missing live key must be HTTP 401 like batch, got \(status)")
    } else {
        assertionFailure("Missing live key must throw STTError.httpError(401), got \(String(describing: thrown))")
    }

    // Session creation fails the same way, before any connection attempt:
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

    // Whitespace-only keys are missing keys.
    let (blankEngine, blankFactory) = makeDeepgramFixtureEngine(transport: transport, apiKey: "   ")
    var blankThrown: Error?
    do { _ = try await blankEngine.makeLiveStreamSession(language: "id") }
    catch { blankThrown = error }
    assert(blankThrown != nil, "Whitespace-only key must fail session creation")
    assert(blankFactory.requests.isEmpty, "No transport may be created for a blank key")
}

// MARK: - Transcript mapping fixtures

private func testDeepgramLiveInterimOnly() async throws {
    let (session, transport, _, _) = try await makeDeepgramSession()
    try await session.waitUntilOpen()

    transport.deliver(deepgramResultsMessage(transcript: "hel", isFinal: false))
    var peeked = await dgPollPeek(session) { $0.pendingText == "hel" }
    assert(peeked.pendingText == "hel", "Interim must become pending, got [\(peeked.pendingText)]")
    assert(peeked.committedDelta.isEmpty, "Interim must never commit, got [\(peeked.committedDelta)]")

    transport.deliver(deepgramResultsMessage(transcript: "hello", isFinal: false))
    peeked = await dgPollPeek(session) { $0.pendingText == "hello" }
    assert(peeked.pendingText == "hello", "Newer interim must replace pending, got [\(peeked.pendingText)]")

    let step = try await session.process(chunk: [0.1, 0.2])
    assert(step.committedDelta.isEmpty, "Interim-only chunk must commit nothing, got [\(step.committedDelta)]")
    assert(step.pendingText == "hello", "Interim-only chunk must keep pending, got [\(step.pendingText)]")

    await stopDeepgramSession(session, transport: transport)
}

private func testDeepgramLiveInterimFinalNewInterim() async throws {
    let (session, transport, _, _) = try await makeDeepgramSession()
    try await session.waitUntilOpen()

    transport.deliver(deepgramResultsMessage(transcript: "turn off", isFinal: false))
    _ = await dgPollPeek(session) { $0.pendingText == "turn off" }

    transport.deliver(deepgramResultsMessage(transcript: "Turn off", isFinal: true))
    var peeked = await dgPollPeek(session) { $0.committedDelta == "Turn off" }
    assert(peeked.committedDelta == "Turn off", "Final must append to committed, got [\(peeked.committedDelta)]")
    assert(peeked.pendingText.isEmpty, "Final must clear the segment interim, got [\(peeked.pendingText)]")

    // Interim text for the next segment starts fresh after the final.
    transport.deliver(deepgramResultsMessage(transcript: "the lights", isFinal: false))
    peeked = await dgPollPeek(session) { $0.pendingText == "the lights" }
    assert(peeked.pendingText == "the lights", "New-segment interim must become pending, got [\(peeked.pendingText)]")
    assert(peeked.committedDelta == "Turn off", "Committed must be monotonic (never revised), got [\(peeked.committedDelta)]")

    let step = try await session.process(chunk: [0.1])
    assert(step.committedDelta == "Turn off", "Drained delta mismatch: [\(step.committedDelta)]")
    assert(step.pendingText == "the lights", "Pending mismatch: [\(step.pendingText)]")

    await stopDeepgramSession(session, transport: transport)
}

private func testDeepgramLiveMultipleFinalsPerChunk() async throws {
    let (session, transport, _, _) = try await makeDeepgramSession()
    try await session.waitUntilOpen()

    transport.deliver(deepgramResultsMessage(transcript: "one", isFinal: true))
    transport.deliver(deepgramResultsMessage(transcript: "two", isFinal: true))
    transport.deliver(deepgramResultsMessage(transcript: " three", isFinal: true))
    let peeked = await dgPollPeek(session) { $0.committedDelta == "one two three" }
    assert(peeked.committedDelta == "one two three", "Finals must append in arrival order, got [\(peeked.committedDelta)]")

    let step = try await session.process(chunk: [0.1])
    assert(step.committedDelta == "one two three", "Multiple finals must drain as one delta, got [\(step.committedDelta)]")

    // Draining is destructive: committed finals are delivered exactly once.
    let next = try await session.process(chunk: [0.1])
    assert(next.committedDelta.isEmpty, "Finals must not repeat on the next chunk, got [\(next.committedDelta)]")

    await stopDeepgramSession(session, transport: transport)
}

/// #54: recorded Deepgram finals (with mid-word interims interleaved)
/// drained through the bridge must fold — via the coordinator's join
/// rule, exactly as the live loop and insertion finish fold them —
/// into the committed transcript with no missing or duplicated text
/// at segment boundaries. Expected values are independent literals.
private func testDeepgramLiveRecordedFinalsReconstructExactly() async throws {
    let (session, transport, _, _) = try await makeDeepgramSession()
    try await session.waitUntilOpen()

    // Interim cut mid-word: pending only, never committed.
    transport.deliver(deepgramResultsMessage(transcript: "Turn off the li", isFinal: false))
    _ = await dgPollPeek(session) { $0.pendingText == "Turn off the li" }
    var step = try await session.process(chunk: [0.1])
    assert(step.committedDelta.isEmpty, "Mid-word interim must commit nothing, got [\(step.committedDelta)]")
    assert(step.pendingText == "Turn off the li", "Interim must snapshot pending, got [\(step.pendingText)]")

    transport.deliver(deepgramResultsMessage(transcript: "Turn off the", isFinal: true))
    transport.deliver(deepgramResultsMessage(transcript: "lights pleas", isFinal: false))
    _ = await dgPollPeek(session) { $0.committedDelta == "Turn off the" && $0.pendingText == "lights pleas" }
    step = try await session.process(chunk: [0.1])
    assert(step.committedDelta == "Turn off the", "First final mismatch: [\(step.committedDelta)]")
    assert(step.pendingText == "lights pleas", "Next-segment interim must stay pending, got [\(step.pendingText)]")

    // Two finals in one gap: the bridge joins them into one delta.
    transport.deliver(deepgramResultsMessage(transcript: "lights", isFinal: true))
    transport.deliver(deepgramResultsMessage(transcript: " please.", isFinal: true))
    _ = await dgPollPeek(session) { $0.committedDelta == "lights please." }
    step = try await session.process(chunk: [0.1])
    let delta1 = "Turn off the"
    let delta2 = "lights please."
    assert(step.committedDelta == delta2, "Gap finals must join as one delta, got [\(step.committedDelta)]")

    // Release flush: a final arriving after CloseStream, before the
    // server terminates the socket.
    let stopTask = Task { try await session.stop() }
    let sawClose = await dgPollUntil { transport.sentMessages.contains(expectedCloseStreamMessage) }
    assert(sawClose, "Release must send Deepgram's CloseStream signal")
    transport.deliver(deepgramResultsMessage(transcript: "Thank you.", isFinal: true))
    _ = await dgPollPeek(session) { $0.committedDelta == "Thank you." }
    transport.simulateCleanServerClose()
    let flushed = try await stopTask.value
    assert(flushed.committedDelta == "Thank you.", "Flush mismatch: [\(flushed.committedDelta)]")

    // The exact fold the coordinator applies to live deltas in both
    // the loop and finishLiveInsertion.
    var committed = ""
    for delta in [delta1, delta2, flushed.committedDelta] {
        committed = DictationCoordinator.joinedTranscript(committed, delta)
    }
    assert(
        committed == "Turn off the lights please. Thank you.",
        "Recorded finals must reconstruct exactly with no missing/duplicated boundary text, got [\(committed)]"
    )
    assert(
        !committed.contains("Turn off the li ") && !committed.contains("pleas Thank"),
        "No interim fragment may leak into committed text, got [\(committed)]"
    )
}

private func testDeepgramLiveSpeechFinalDoesNotTruncate() async throws {
    let (session, transport, _, _) = try await makeDeepgramSession()
    try await session.waitUntilOpen()

    transport.deliver(deepgramMetadataMessage)
    transport.deliver(deepgramResultsMessage(transcript: "hello", isFinal: true, speechFinal: true))
    transport.deliver(deepgramUtteranceEndMessage)
    var peeked = await dgPollPeek(session) { $0.committedDelta == "hello" }
    assert(peeked.committedDelta == "hello", "speech_final/endpointing must never truncate committed, got [\(peeked.committedDelta)]")

    // A second utterance after endpointing appends after the first.
    transport.deliver(deepgramResultsMessage(transcript: "world", isFinal: false))
    peeked = await dgPollPeek(session) { $0.pendingText == "world" }
    assert(peeked.committedDelta == "hello", "Second utterance interim must not revise committed, got [\(peeked.committedDelta)]")
    assert(peeked.pendingText == "world", "Second utterance interim must be pending, got [\(peeked.pendingText)]")

    transport.deliver(deepgramResultsMessage(transcript: "world", isFinal: true, speechFinal: true))
    peeked = await dgPollPeek(session) { $0.committedDelta == "hello world" }
    assert(peeked.committedDelta == "hello world", "Second utterance final must append, got [\(peeked.committedDelta)]")

    let step = try await session.process(chunk: [0.1])
    assert(step.committedDelta == "hello world", "Committed must accumulate across endpointing, got [\(step.committedDelta)]")

    await stopDeepgramSession(session, transport: transport)
}

// MARK: - Release / close semantics

private func testDeepgramLiveFinalAfterRelease() async throws {
    let (session, transport, factory, _) = try await makeDeepgramSession()
    try await session.waitUntilOpen()
    assert(factory.requests.count == 1, "Session must open exactly one transport")

    let chunk: [Float] = [0.1, 0.2, 0.3]
    _ = try await session.process(chunk: chunk)
    let expectedAudio = WebSocketMessage.data(PCM16Converter.pcm16Data(from: chunk))
    assert(transport.sentMessages.contains(expectedAudio), "Recorder chunk must be sent as linear16 PCM16")

    // Release: stop() sends CloseStream, then the server flushes its final
    // result before terminating the socket (Deepgram CloseStream docs).
    let stopTask = Task { try await session.stop() }
    let sawClose = await dgPollUntil { transport.sentMessages.contains(expectedCloseStreamMessage) }
    assert(sawClose, "Release must send Deepgram's CloseStream signal")

    transport.deliver(deepgramResultsMessage(transcript: "tail words", isFinal: true))
    let peeked = await dgPollPeek(session) { $0.committedDelta == "tail words" }
    assert(peeked.committedDelta == "tail words", "Post-close final must be buffered for the flush, got [\(peeked.committedDelta)]")
    transport.simulateCleanServerClose()

    let flushed = try await stopTask.value
    assert(flushed.committedDelta == "tail words", "Stop flush must return the drained final, got [\(flushed.committedDelta)]")

    let sent = transport.sentMessages
    let closeCount = sent.filter { $0 == expectedCloseStreamMessage }.count
    assert(closeCount == 1, "CloseStream must be sent exactly once, got \(closeCount)")
    let audioIndex = sent.firstIndex(of: expectedAudio)
    let closeIndex = sent.firstIndex(of: expectedCloseStreamMessage)
    assert(
        audioIndex != nil && closeIndex != nil && audioIndex! < closeIndex!,
        "Audio must precede CloseStream, sent=\(sent)"
    )

    // Idempotent: a second stop redelivers nothing.
    let again = try await session.stop()
    assert(again == LiveStreamStep.empty, "Second stop must return empty, got \(again)")
}

private func testDeepgramLivePreOpenBuffering() async throws {
    let (session, transport, _, _) = try await makeDeepgramSession(opened: false)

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

    await stopDeepgramSession(session, transport: transport)
}

// MARK: - Failures

private func testDeepgramLiveUnknownAndMalformedEvents() async throws {
    let (session, transport, _, _) = try await makeDeepgramSession()
    try await session.waitUntilOpen()

    // Unknown/non-transcript messages are ignored, never errors.
    transport.deliver(deepgramMetadataMessage)
    transport.deliver(deepgramUtteranceEndMessage)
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

private func testDeepgramLiveErrorEventSurfaces() async throws {
    let (session, transport, _, _) = try await makeDeepgramSession()
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])

    transport.deliver(.string("{\"type\":\"Error\",\"message\":\"quota exceeded\"}"))
    var surfaced: Error?
    for _ in 0..<100 {
        do { _ = try await session.process(chunk: [0.1]) }
        catch { surfaced = error; break }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    dgAssertNetworkError(surfaced, "Deepgram Error event must surface as a stream error")
}

private func testDeepgramLiveMidStreamClosure() async throws {
    let (session, transport, _, _) = try await makeDeepgramSession()
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])

    transport.deliver(deepgramResultsMessage(transcript: "before close", isFinal: true))
    _ = await dgPollPeek(session) { $0.committedDelta == "before close" }

    // Socket dies mid-dictation (not via our CloseStream): the failure
    // latches and surfaces, and stop rethrows it instead of succeeding.
    transport.simulateAbnormalServerClose()
    var surfaced: Error?
    for _ in 0..<100 {
        do { _ = try await session.process(chunk: [0.1]) }
        catch { surfaced = error; break }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    dgAssertNetworkError(surfaced, "Mid-stream closure must surface as a stream error")

    var stopThrown: Error?
    do { _ = try await session.stop() }
    catch { stopThrown = error }
    dgAssertNetworkError(stopThrown, "Stop after mid-stream closure must throw the latched failure")
}

private func testDeepgramLiveConnectFailure() async throws {
    // Invalid-key handshake: the transport refuses to open. The session
    // must fail as a stream error (batch fallback is the coordinator's
    // existing live-error path), never crash dictation.
    let transport = DeepgramFakeTransport(opened: false)
    transport.failConnect(with: STTError.networkError("WebSocket closed before opening (code 401)"))
    let (engine, factory) = makeDeepgramFixtureEngine(transport: transport)
    assert(engine.config.apiKey == "dg-test-key")

    let raw = try await engine.makeLiveStreamSession(language: nil)
    let session = raw as! PushEventLiveSession
    assert(factory.requests.count == 1, "Connect must be attempted once with the stored key")

    var surfaced: Error?
    for _ in 0..<100 {
        do { _ = try await session.process(chunk: [0.1]) }
        catch { surfaced = error; break }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    dgAssertNetworkError(surfaced, "Connect failure must surface as a stream error")

    var stopThrown: Error?
    do { _ = try await session.stop() }
    catch { stopThrown = error }
    dgAssertNetworkError(stopThrown, "Stop after connect failure must throw the latched failure")
}

// MARK: - Event parser (public seam)

private func testDeepgramLiveEventParser() {
    let interim = try! DeepgramSTTEngine.parseLiveEvent(
        deepgramResultsMessage(transcript: "hello", isFinal: false)
    )
    assert(interim == .interim("hello"), "is_final=false must be interim, got \(interim)")

    let final = try! DeepgramSTTEngine.parseLiveEvent(
        deepgramResultsMessage(transcript: "hello", isFinal: true, speechFinal: true)
    )
    assert(final == .final("hello"), "is_final=true must be final (speech_final never truncates), got \(final)")

    let padded = try! DeepgramSTTEngine.parseLiveEvent(
        deepgramResultsMessage(transcript: "  hello  ", isFinal: true)
    )
    assert(padded == .final("hello"), "Transcripts must be trimmed like batch, got \(padded)")

    let metadata = try! DeepgramSTTEngine.parseLiveEvent(deepgramMetadataMessage)
    assert(metadata == .ignored, "Metadata must be ignored (it also arrives at connect), got \(metadata)")

    let utteranceEnd = try! DeepgramSTTEngine.parseLiveEvent(deepgramUtteranceEndMessage)
    assert(utteranceEnd == .ignored, "UtteranceEnd must be ignored, got \(utteranceEnd)")

    // Binary frames carrying JSON text parse the same as string frames.
    let jsonData = Data("{\"type\":\"Results\",\"is_final\":false,\"channel\":{\"alternatives\":[{\"transcript\":\"bytes\"}]}}".utf8)
    let fromData = try! DeepgramSTTEngine.parseLiveEvent(.data(jsonData))
    assert(fromData == .interim("bytes"), "Data-framed JSON must parse, got \(fromData)")

    var malformedThrown: Error?
    do { _ = try DeepgramSTTEngine.parseLiveEvent(.string("not json at all")) }
    catch { malformedThrown = error }
    if let sttError = malformedThrown as? STTError, case .decodingError = sttError {
        // expected
    } else {
        assertionFailure("Malformed JSON must throw decodingError, got \(String(describing: malformedThrown))")
    }

    var missingTranscriptThrown: Error?
    do {
        _ = try DeepgramSTTEngine.parseLiveEvent(
            .string("{\"type\":\"Results\",\"is_final\":true,\"channel\":{\"alternatives\":[]}}")
        )
    } catch { missingTranscriptThrown = error }
    if let sttError = missingTranscriptThrown as? STTError, case .decodingError = sttError {
        // expected
    } else {
        assertionFailure("Results without a transcript must throw decodingError, got \(String(describing: missingTranscriptThrown))")
    }

    var errorThrown: Error?
    do {
        _ = try DeepgramSTTEngine.parseLiveEvent(.string("{\"type\":\"Error\",\"message\":\"boom\"}"))
    } catch { errorThrown = error }
    dgAssertNetworkError(errorThrown, "Error-type messages must throw a stream error")
}
