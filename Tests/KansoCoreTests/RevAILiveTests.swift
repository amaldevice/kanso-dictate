import Foundation
import KansoCore

// #61: Rev.ai streaming live fixture tests. Recorded Rev.ai streaming
// hypothesis sequences (partial/final `elements`, per Rev's streaming
// docs example session) are replayed through a fake WebSocket
// transport; no network or real access tokens. The batch Rev.ai path
// stays covered by the inline tests in main.swift.

func runRevAILiveTests() async throws {
    testRevAILiveRequestShape()
    print("✔ Rev.ai live request shape (endpoint, token, raw PCM content type) verified")
    try await testRevAILiveMissingKey()
    print("✔ Rev.ai live missing-token stream error verified")
    try await testRevAILivePartialOnly()
    print("✔ Rev.ai live partial-only pending (incl. shortening rewrite) verified")
    try await testRevAILivePartialFinalNewSegment()
    print("✔ Rev.ai live partial-to-final-to-new-segment verified")
    try await testRevAILiveMultipleFinalsPerChunk()
    print("✔ Rev.ai live multiple finals per chunk verified")
    try await testRevAILiveRecordedFinalsReconstructExactly()
    print("✔ Rev.ai live recorded finals reconstruct committed transcript exactly verified")
    try await testRevAILiveFinalAfterRelease()
    print("✔ Rev.ai live final-after-release EOS drain verified")
    try await testRevAILivePreOpenBuffering()
    print("✔ Rev.ai live pre-open audio buffering verified")
    try await testRevAILiveUnknownAndMalformedEvents()
    print("✔ Rev.ai live unknown/malformed event handling verified")
    try await testRevAILiveErrorEventSurfaces()
    print("✔ Rev.ai live error event surfacing verified")
    try await testRevAILiveMidStreamClosure()
    print("✔ Rev.ai live mid-stream socket closure verified")
    try await testRevAILiveConnectFailure()
    print("✔ Rev.ai live connect failure (invalid token) verified")
    testRevAILiveEventParser()
    print("✔ Rev.ai live event parser verified")
}

// MARK: - Fixtures

/// One recorded Rev.ai streaming hypothesis message: `elements` are the
/// text/punct pieces whose values concatenate verbatim into the
/// hypothesis text (Rev docs example-session shape).
private func revAIHypothesisMessage(
    type: String,
    elements: [(kind: String, value: String)]
) -> WebSocketMessage {
    let elementsJSON = elements
        .map { "{\"type\":\"\($0.kind)\",\"value\":\"\($0.value)\"}" }
        .joined(separator: ",")
    let json = "{\"type\":\"\(type)\",\"ts\":1.01,\"end_ts\":3.2,\"elements\":[\(elementsJSON)]}"
    return .string(json)
}

private func revAIPartialMessage(words: [String]) -> WebSocketMessage {
    var elements: [(kind: String, value: String)] = []
    for (index, word) in words.enumerated() {
        if index > 0 { elements.append((kind: "punct", value: " ")) }
        elements.append((kind: "text", value: word))
    }
    return revAIHypothesisMessage(type: "partial", elements: elements)
}

private func revAIFinalMessage(elements: [(kind: String, value: String)]) -> WebSocketMessage {
    revAIHypothesisMessage(type: "final", elements: elements)
}

private let revAIConnectedMessage = WebSocketMessage.string(
    "{\"type\":\"connected\",\"id\":\"s1d24ax2fd21\"}"
)

/// Expected EOS literal (independent of the engine's constant): Rev's
/// end-of-stream text message — unlike a WebSocket close frame, it
/// lets the server return the trailing final hypothesis first.
private let expectedEOSMessage = WebSocketMessage.string("EOS")

private func makeRevAIFixtureEngine(
    transport: RevAIFakeTransport,
    apiKey: String? = "revai-test-token"
) -> (engine: RevAISTTEngine, factory: RevAIFakeTransportFactory) {
    let factory = RevAIFakeTransportFactory(transport: transport)
    let engine = RevAISTTEngine(
        config: RevAISTTConfig(apiKey: apiKey),
        transportFactory: factory
    )
    return (engine, factory)
}

private func makeRevAISession(
    opened: Bool = true,
    language: String? = nil,
    apiKey: String? = "revai-test-token"
) async throws -> (
    bridge: PushEventLiveSession,
    transport: RevAIFakeTransport,
    factory: RevAIFakeTransportFactory,
    engine: RevAISTTEngine
) {
    let transport = RevAIFakeTransport(opened: opened)
    let (engine, factory) = makeRevAIFixtureEngine(transport: transport, apiKey: apiKey)
    let raw = try await engine.makeLiveStreamSession(language: language)
    let bridge = raw as! PushEventLiveSession
    return (bridge, transport, factory, engine)
}

/// Drains a fixture session the way the real server would: wait for
/// the EOS signal, deliver nothing more, then close the socket.
private func stopRevAISession(
    _ session: PushEventLiveSession,
    transport: RevAIFakeTransport
) async {
    let task = Task { try? await session.stop() }
    _ = await revPollUntil { transport.sentMessages.contains(expectedEOSMessage) }
    transport.simulateCleanServerClose()
    _ = await task.value
}

private func revPollPeek(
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

private func revPollUntil(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<100 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

private func revAssertNetworkError(_ error: Error?, _ message: String) {
    if let sttError = error as? STTError, case .networkError = sttError {
        return
    }
    assertionFailure("\(message) (got \(String(describing: error)))")
}

// MARK: - Fake transport (mirrors the #52 bridge fake's contract)

private final class RevAIFakeTransportFactory: WebSocketTransportFactory, @unchecked Sendable {
    let transport: RevAIFakeTransport
    private let requestsBox = LockedBox<[URLRequest]>([])

    init(transport: RevAIFakeTransport) {
        self.transport = transport
    }

    var requests: [URLRequest] { requestsBox.value }

    func makeTransport(request: URLRequest) throws -> any WebSocketTransport {
        requestsBox.withLock { $0.append(request) }
        return transport
    }
}

/// Controllable fake: `connect()` suspends until `open()` (or a
/// failure), `send` before open throws, `receive()` suspends until
/// `deliver(_:)`. `simulateServerClose()` mimics the real Rev.ai
/// server terminating the socket (e.g. after EOS + trailing final).
private final class RevAIFakeTransport: WebSocketTransport, @unchecked Sendable {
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

    /// Mimics the server cleanly terminating the connection after
    /// EOS (drain-complete): pending receives get
    /// `CancellationError`, further sends fail.
    func simulateCleanServerClose() {
        simulateServerClose(abnormal: false)
    }

    /// Mimics an abnormal mid-stream drop: pending receives get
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

// MARK: - Request shape / missing token

private func testRevAILiveRequestShape() {
    let transport = RevAIFakeTransport(opened: true)
    let (engine, _) = makeRevAIFixtureEngine(transport: transport)

    // The engine additionally conforms to the live-streaming
    // capability beside its unchanged batch submit/poll path.
    let asLive: (any LiveStreamingEngine)? = engine
    assert(asLive != nil, "Rev.ai engine must conform to LiveStreamingEngine")

    let request = try! engine.buildLiveRequest(language: nil)
    let url = request.url!
    assert(url.scheme == "wss", "Live endpoint must be wss://, got \(url.scheme ?? "nil")")
    assert(url.host == "api.rev.ai", "Live host mismatch: \(url.host ?? "nil")")
    assert(url.path == "/speechtotext/v1/stream", "Live path mismatch: \(url.path)")
    let items = Dictionary(
        uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") }
    )
    assert(items["access_token"] == "revai-test-token", "Live must carry the stored token as access_token, got \(items)")
    assert(
        items["content_type"] == "audio/x-raw;layout=interleaved;rate=16000;format=S16LE;channels=1",
        "Live content type must select raw 16 kHz S16LE PCM, got \(items["content_type"] ?? "nil")"
    )
    // Recorded streaming-language decision (#61): mirror batch — no
    // language is sent unless one is configured (the coordinator
    // passes nil in prod today, exactly as batch omits
    // `options.language`), so Rev applies its documented default
    // (`en`). Rev streaming has no auto-detect mode.
    assert(items["language"] == nil, "Unconfigured streaming must omit language (Rev default), got \(items)")
    assert(request.value(forHTTPHeaderField: "Authorization") == "Bearer revai-test-token", "Live must use Bearer auth like batch")
    assert((request.httpMethod ?? "GET") == "GET", "WebSocket upgrade must be a GET, got \(request.httpMethod ?? "nil")")

    // A configured code passes through (trimmed), like batch's
    // `options.language`.
    let esRequest = try! engine.buildLiveRequest(language: "es")
    let esLang = URLComponents(url: esRequest.url!, resolvingAgainstBaseURL: false)?
        .queryItems?.first { $0.name == "language" }?.value
    assert(esLang == "es", "Configured streaming language must pass through, got \(esLang ?? "nil")")
    let paddedLang = URLComponents(
        url: try! engine.buildLiveRequest(language: "  fr  ").url!,
        resolvingAgainstBaseURL: false
    )?.queryItems?.first { $0.name == "language" }?.value
    assert(paddedLang == "fr", "Configured language must be trimmed, got \(paddedLang ?? "nil")")
    let blankLang = URLComponents(
        url: try! engine.buildLiveRequest(language: "   ").url!,
        resolvingAgainstBaseURL: false
    )?.queryItems?.first { $0.name == "language" }?.value
    assert(blankLang == nil, "Blank language must be omitted (Rev default), got \(blankLang ?? "nil")")

    // Stored tokens are trimmed before use, like the batch path.
    let (spacedEngine, _) = makeRevAIFixtureEngine(
        transport: transport,
        apiKey: "  revai-test-token  "
    )
    let spaced = try! spacedEngine.buildLiveRequest(language: nil)
    let spacedItems = Dictionary(
        uniqueKeysWithValues: (URLComponents(url: spaced.url!, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") }
    )
    assert(spacedItems["access_token"] == "revai-test-token", "Live token must be trimmed")
    assert(spaced.value(forHTTPHeaderField: "Authorization") == "Bearer revai-test-token", "Live Bearer token must be trimmed")
}

private func testRevAILiveMissingKey() async throws {
    let transport = RevAIFakeTransport(opened: true)
    let (engine, factory) = makeRevAIFixtureEngine(transport: transport, apiKey: nil)

    var thrown: Error?
    do { _ = try engine.buildLiveRequest(language: nil) }
    catch { thrown = error }
    if let sttError = thrown as? STTError, case .httpError(let status, _) = sttError {
        assert(status == 401, "Missing live token must be HTTP 401 like batch, got \(status)")
    } else {
        assertionFailure("Missing live token must throw STTError.httpError(401), got \(String(describing: thrown))")
    }

    // Session creation fails the same way, before any connection
    // attempt: the coordinator's existing live-error path then falls
    // back to batch (preview) or incomplete history (insertion).
    var sessionThrown: Error?
    do { _ = try await engine.makeLiveStreamSession(language: nil) }
    catch { sessionThrown = error }
    if let sttError = sessionThrown as? STTError, case .httpError(let status, _) = sttError {
        assert(status == 401, "Missing live token session must be HTTP 401, got \(status)")
    } else {
        assertionFailure("makeLiveStreamSession without token must throw httpError(401), got \(String(describing: sessionThrown))")
    }
    assert(factory.requests.isEmpty, "No transport may be created without a token")

    // Whitespace-only tokens are missing tokens.
    let (blankEngine, blankFactory) = makeRevAIFixtureEngine(transport: transport, apiKey: "   ")
    var blankThrown: Error?
    do { _ = try await blankEngine.makeLiveStreamSession(language: "es") }
    catch { blankThrown = error }
    assert(blankThrown != nil, "Whitespace-only token must fail session creation")
    assert(blankFactory.requests.isEmpty, "No transport may be created for a blank token")
}

// MARK: - Transcript mapping fixtures

private func testRevAILivePartialOnly() async throws {
    let (session, transport, _, _) = try await makeRevAISession()
    try await session.waitUntilOpen()

    transport.deliver(revAIPartialMessage(words: ["turn", "off"]))
    var peeked = await revPollPeek(session) { $0.pendingText == "turn off" }
    assert(peeked.pendingText == "turn off", "Partial must become pending, got [\(peeked.pendingText)]")
    assert(peeked.committedDelta.isEmpty, "Partial must never commit, got [\(peeked.committedDelta)]")

    transport.deliver(revAIPartialMessage(words: ["turn", "off", "the", "lights", "please"]))
    peeked = await revPollPeek(session) { $0.pendingText == "turn off the lights please" }
    assert(peeked.pendingText == "turn off the lights please", "Newer partial must replace pending, got [\(peeked.pendingText)]")

    // A later partial that shortens/rewrites its predecessor replaces
    // it wholesale — never appended to, never committed.
    transport.deliver(revAIPartialMessage(words: ["turn", "off", "the", "lights"]))
    peeked = await revPollPeek(session) { $0.pendingText == "turn off the lights" }
    assert(peeked.pendingText == "turn off the lights", "Shorter partial must replace pending, got [\(peeked.pendingText)]")
    assert(peeked.committedDelta.isEmpty, "Partials must never commit, got [\(peeked.committedDelta)]")

    let step = try await session.process(chunk: [0.1, 0.2])
    assert(step.committedDelta.isEmpty, "Partial-only chunk must commit nothing, got [\(step.committedDelta)]")
    assert(step.pendingText == "turn off the lights", "Partial-only chunk must keep pending, got [\(step.pendingText)]")

    await stopRevAISession(session, transport: transport)
}

private func testRevAILivePartialFinalNewSegment() async throws {
    let (session, transport, _, _) = try await makeRevAISession()
    try await session.waitUntilOpen()

    transport.deliver(revAIPartialMessage(words: ["one", "tooth"]))
    _ = await revPollPeek(session) { $0.pendingText == "one tooth" }

    // Final element values concatenate verbatim, punct included:
    // "One" + " " + "two" + "." == "One two."
    transport.deliver(revAIFinalMessage(elements: [
        (kind: "text", value: "One"),
        (kind: "punct", value: " "),
        (kind: "text", value: "two"),
        (kind: "punct", value: "."),
    ]))
    var peeked = await revPollPeek(session) { $0.committedDelta == "One two." }
    assert(peeked.committedDelta == "One two.", "Final must append to committed, got [\(peeked.committedDelta)]")
    assert(peeked.pendingText.isEmpty, "Final must clear the segment partial, got [\(peeked.pendingText)]")

    // Partial text for the next segment starts fresh after the final.
    transport.deliver(revAIPartialMessage(words: ["five", "six"]))
    peeked = await revPollPeek(session) { $0.pendingText == "five six" }
    assert(peeked.pendingText == "five six", "New-segment partial must become pending, got [\(peeked.pendingText)]")
    assert(peeked.committedDelta == "One two.", "Committed must be monotonic (never revised), got [\(peeked.committedDelta)]")

    let step = try await session.process(chunk: [0.1])
    assert(step.committedDelta == "One two.", "Drained delta mismatch: [\(step.committedDelta)]")
    assert(step.pendingText == "five six", "Pending mismatch: [\(step.pendingText)]")

    await stopRevAISession(session, transport: transport)
}

private func testRevAILiveMultipleFinalsPerChunk() async throws {
    let (session, transport, _, _) = try await makeRevAISession()
    try await session.waitUntilOpen()

    transport.deliver(revAIFinalMessage(elements: [(kind: "text", value: "one")]))
    transport.deliver(revAIFinalMessage(elements: [(kind: "text", value: "two")]))
    transport.deliver(revAIFinalMessage(elements: [
        (kind: "punct", value: " "),
        (kind: "text", value: "three"),
    ]))
    let peeked = await revPollPeek(session) { $0.committedDelta == "one two three" }
    assert(peeked.committedDelta == "one two three", "Finals must append in arrival order, got [\(peeked.committedDelta)]")

    let step = try await session.process(chunk: [0.1])
    assert(step.committedDelta == "one two three", "Multiple finals must drain as one delta, got [\(step.committedDelta)]")

    // Draining is destructive: committed finals are delivered exactly once.
    let next = try await session.process(chunk: [0.1])
    assert(next.committedDelta.isEmpty, "Finals must not repeat on the next chunk, got [\(next.committedDelta)]")

    await stopRevAISession(session, transport: transport)
}

/// #61: recorded Rev.ai finals (with revising partials interleaved)
/// drained through the bridge must fold — via the coordinator's join
/// rule, exactly as the live loop and insertion finish fold them —
/// into the committed transcript with no missing or duplicated text
/// at segment boundaries. Expected values are independent literals.
private func testRevAILiveRecordedFinalsReconstructExactly() async throws {
    let (session, transport, _, _) = try await makeRevAISession()
    try await session.waitUntilOpen()

    // Partial cut mid-segment: pending only, never committed. A later
    // partial rewrites it shorter.
    transport.deliver(revAIPartialMessage(words: ["Turn", "off", "the", "li"]))
    _ = await revPollPeek(session) { $0.pendingText == "Turn off the li" }
    transport.deliver(revAIPartialMessage(words: ["Turn", "off", "the"]))
    _ = await revPollPeek(session) { $0.pendingText == "Turn off the" }
    var step = try await session.process(chunk: [0.1])
    assert(step.committedDelta.isEmpty, "Mid-segment partial must commit nothing, got [\(step.committedDelta)]")
    assert(step.pendingText == "Turn off the", "Shortened partial must snapshot pending, got [\(step.pendingText)]")

    transport.deliver(revAIFinalMessage(elements: [
        (kind: "text", value: "Turn"),
        (kind: "punct", value: " "),
        (kind: "text", value: "off"),
        (kind: "punct", value: " "),
        (kind: "text", value: "the"),
    ]))
    transport.deliver(revAIPartialMessage(words: ["lights", "pleas"]))
    _ = await revPollPeek(session) { $0.committedDelta == "Turn off the" }
    step = try await session.process(chunk: [0.1])
    assert(step.committedDelta == "Turn off the", "First final mismatch: [\(step.committedDelta)]")
    assert(step.pendingText == "lights pleas", "Next-segment partial must stay pending, got [\(step.pendingText)]")

    // Two finals in one gap: the bridge joins them into one delta.
    transport.deliver(revAIFinalMessage(elements: [(kind: "text", value: "lights")]))
    transport.deliver(revAIFinalMessage(elements: [
        (kind: "punct", value: " "),
        (kind: "text", value: "please"),
        (kind: "punct", value: "."),
    ]))
    _ = await revPollPeek(session) { $0.committedDelta == "lights please." }
    step = try await session.process(chunk: [0.1])
    let delta1 = "Turn off the"
    let delta2 = "lights please."
    assert(step.committedDelta == delta2, "Gap finals must join as one delta, got [\(step.committedDelta)]")

    // Release flush: a final arriving after EOS, before the server
    // closes the socket.
    let stopTask = Task { try await session.stop() }
    let sawEOS = await revPollUntil { transport.sentMessages.contains(expectedEOSMessage) }
    assert(sawEOS, "Release must send Rev.ai's EOS signal")
    transport.deliver(revAIFinalMessage(elements: [
        (kind: "text", value: "Thank"),
        (kind: "punct", value: " "),
        (kind: "text", value: "you"),
        (kind: "punct", value: "."),
    ]))
    _ = await revPollPeek(session) { $0.committedDelta == "Thank you." }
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
        "No partial fragment may leak into committed text, got [\(committed)]"
    )
}

// MARK: - Release / close semantics

private func testRevAILiveFinalAfterRelease() async throws {
    let (session, transport, factory, _) = try await makeRevAISession()
    try await session.waitUntilOpen()
    assert(factory.requests.count == 1, "Session must open exactly one transport")

    let chunk: [Float] = [0.1, 0.2, 0.3]
    _ = try await session.process(chunk: chunk)
    let expectedAudio = WebSocketMessage.data(PCM16Converter.pcm16Data(from: chunk))
    assert(transport.sentMessages.contains(expectedAudio), "Recorder chunk must be sent as S16LE PCM16")

    // Release: stop() sends EOS, then the server flushes its trailing
    // final hypothesis before closing the socket (Rev streaming docs:
    // a WebSocket close frame would forfeit that final).
    let stopTask = Task { try await session.stop() }
    let sawEOS = await revPollUntil { transport.sentMessages.contains(expectedEOSMessage) }
    assert(sawEOS, "Release must send Rev.ai's EOS signal")

    transport.deliver(revAIFinalMessage(elements: [
        (kind: "text", value: "tail"),
        (kind: "punct", value: " "),
        (kind: "text", value: "words"),
        (kind: "punct", value: "."),
    ]))
    let peeked = await revPollPeek(session) { $0.committedDelta == "tail words." }
    assert(peeked.committedDelta == "tail words.", "Post-EOS final must be buffered for the flush, got [\(peeked.committedDelta)]")
    transport.simulateCleanServerClose()

    let flushed = try await stopTask.value
    assert(flushed.committedDelta == "tail words.", "Stop flush must return the drained final, got [\(flushed.committedDelta)]")

    let sent = transport.sentMessages
    let eosCount = sent.filter { $0 == expectedEOSMessage }.count
    assert(eosCount == 1, "EOS must be sent exactly once, got \(eosCount)")
    let audioIndex = sent.firstIndex(of: expectedAudio)
    let eosIndex = sent.firstIndex(of: expectedEOSMessage)
    assert(
        audioIndex != nil && eosIndex != nil && audioIndex! < eosIndex!,
        "Audio must precede EOS, sent=\(sent)"
    )

    // Idempotent: a second stop redelivers nothing.
    let again = try await session.stop()
    assert(again == LiveStreamStep.empty, "Second stop must return empty, got \(again)")
}

private func testRevAILivePreOpenBuffering() async throws {
    let (session, transport, _, _) = try await makeRevAISession(opened: false)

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

    await stopRevAISession(session, transport: transport)
}

// MARK: - Failures

private func testRevAILiveUnknownAndMalformedEvents() async throws {
    let (session, transport, _, _) = try await makeRevAISession()
    try await session.waitUntilOpen()

    // `connected` and unknown/non-transcript messages are ignored,
    // never errors.
    transport.deliver(revAIConnectedMessage)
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

private func testRevAILiveErrorEventSurfaces() async throws {
    let (session, transport, _, _) = try await makeRevAISession()
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])

    transport.deliver(.string("{\"type\":\"error\",\"message\":\"insufficient credits\"}"))
    var surfaced: Error?
    for _ in 0..<100 {
        do { _ = try await session.process(chunk: [0.1]) }
        catch { surfaced = error; break }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    revAssertNetworkError(surfaced, "Rev.ai error event must surface as a stream error")
}

private func testRevAILiveMidStreamClosure() async throws {
    let (session, transport, _, _) = try await makeRevAISession()
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])

    transport.deliver(revAIFinalMessage(elements: [(kind: "text", value: "before close")]))
    _ = await revPollPeek(session) { $0.committedDelta == "before close" }

    // Socket dies mid-dictation (not via our EOS): the failure latches
    // and surfaces, and stop rethrows it instead of succeeding.
    transport.simulateAbnormalServerClose()
    var surfaced: Error?
    for _ in 0..<100 {
        do { _ = try await session.process(chunk: [0.1]) }
        catch { surfaced = error; break }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    revAssertNetworkError(surfaced, "Mid-stream closure must surface as a stream error")

    var stopThrown: Error?
    do { _ = try await session.stop() }
    catch { stopThrown = error }
    revAssertNetworkError(stopThrown, "Stop after mid-stream closure must throw the latched failure")
}

private func testRevAILiveConnectFailure() async throws {
    // Invalid-token handshake: Rev closes with code 4001 before the
    // socket opens. The session must fail as a stream error (batch
    // fallback is the coordinator's existing live-error path in
    // preview mode; insertion records incomplete history), never
    // crash dictation.
    let transport = RevAIFakeTransport(opened: false)
    transport.failConnect(with: STTError.networkError("WebSocket closed before opening (code 4001)"))
    let (engine, factory) = makeRevAIFixtureEngine(transport: transport)
    assert(engine.config.apiKey == "revai-test-token")

    let raw = try await engine.makeLiveStreamSession(language: nil)
    let session = raw as! PushEventLiveSession
    assert(factory.requests.count == 1, "Connect must be attempted once with the stored token")

    var surfaced: Error?
    for _ in 0..<100 {
        do { _ = try await session.process(chunk: [0.1]) }
        catch { surfaced = error; break }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    revAssertNetworkError(surfaced, "Connect failure must surface as a stream error")

    var stopThrown: Error?
    do { _ = try await session.stop() }
    catch { stopThrown = error }
    revAssertNetworkError(stopThrown, "Stop after connect failure must throw the latched failure")
}

// MARK: - Event parser (public seam)

private func testRevAILiveEventParser() {
    let partial = try! RevAISTTEngine.parseLiveEvent(
        revAIPartialMessage(words: ["hello", "world"])
    )
    assert(partial == .interim("hello world"), "partial must be interim, got \(partial)")

    // Element values concatenate verbatim, punct pieces included —
    // no inserted spaces (Rev docs example final).
    let final = try! RevAISTTEngine.parseLiveEvent(
        revAIFinalMessage(elements: [
            (kind: "text", value: "One"),
            (kind: "punct", value: " "),
            (kind: "text", value: "two"),
            (kind: "punct", value: "."),
        ])
    )
    assert(final == .final("One two."), "final elements must join verbatim, got \(final)")

    // Outer whitespace is trimmed like batch.
    let padded = try! RevAISTTEngine.parseLiveEvent(
        revAIFinalMessage(elements: [
            (kind: "punct", value: " "),
            (kind: "text", value: "hello"),
            (kind: "punct", value: " "),
        ])
    )
    assert(padded == .final("hello"), "Hypothesis text must be trimmed, got \(padded)")

    // When a hypothesis offers alternatives, the best (first) wins.
    let alternatives = try! RevAISTTEngine.parseLiveEvent(
        .string("{\"type\":\"final\",\"alternatives\":[{\"transcript\":\"best take\"},{\"transcript\":\"worse take\"}]}")
    )
    assert(alternatives == .final("best take"), "Best alternative must win, got \(alternatives)")

    let hypotheses = try! RevAISTTEngine.parseLiveEvent(
        .string("{\"type\":\"partial\",\"hypotheses\":[{\"transcript\":\"first guess\"},{\"transcript\":\"second guess\"}]}")
    )
    assert(hypotheses == .interim("first guess"), "Best hypothesis must win, got \(hypotheses)")

    let connected = try! RevAISTTEngine.parseLiveEvent(revAIConnectedMessage)
    assert(connected == .ignored, "connected must be ignored, got \(connected)")

    let unknown = try! RevAISTTEngine.parseLiveEvent(.string("{\"type\":\"SomethingNew\",\"payload\":42}"))
    assert(unknown == .ignored, "Unknown types must be ignored, got \(unknown)")

    // Binary frames carrying JSON text parse the same as string frames.
    let jsonData = Data("{\"type\":\"partial\",\"elements\":[{\"type\":\"text\",\"value\":\"bytes\"}]}".utf8)
    let fromData = try! RevAISTTEngine.parseLiveEvent(.data(jsonData))
    assert(fromData == .interim("bytes"), "Data-framed JSON must parse, got \(fromData)")

    var malformedThrown: Error?
    do { _ = try RevAISTTEngine.parseLiveEvent(.string("not json at all")) }
    catch { malformedThrown = error }
    if let sttError = malformedThrown as? STTError, case .decodingError = sttError {
        // expected
    } else {
        assertionFailure("Malformed JSON must throw decodingError, got \(String(describing: malformedThrown))")
    }

    var missingContentThrown: Error?
    do {
        _ = try RevAISTTEngine.parseLiveEvent(.string("{\"type\":\"final\",\"ts\":0.0}"))
    } catch { missingContentThrown = error }
    if let sttError = missingContentThrown as? STTError, case .decodingError = sttError {
        // expected
    } else {
        assertionFailure("Hypothesis without elements/alternatives must throw decodingError, got \(String(describing: missingContentThrown))")
    }

    var errorThrown: Error?
    do {
        _ = try RevAISTTEngine.parseLiveEvent(.string("{\"type\":\"error\",\"message\":\"boom\"}"))
    } catch { errorThrown = error }
    revAssertNetworkError(errorThrown, "Error-type messages must throw a stream error")
}
