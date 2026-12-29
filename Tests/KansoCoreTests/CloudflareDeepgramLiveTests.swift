import Foundation
import AppKit
import KansoCore

// #62: Cloudflare Deepgram live preview/insertion fixture tests. The
// recorded Deepgram streaming sequences from #53 are replayed through a
// fake transport against the Cloudflare-shaped route/auth (Workers AI
// realtime WebSocket, Bearer token, @cf/deepgram/nova-3 in the path);
// no network or real credentials. The shared event parsing/commit
// mapping is DeepgramSTTEngine's (parameterized, not copied), so the
// same interim/final/stop-flush semantics are pinned here for the
// Cloudflare route. The Whisper batch path stays covered by the inline
// Cloudflare tests in main.swift (regression-asserted below too).

func runCloudflareDeepgramLiveTests() async throws {
    testCloudflareLiveRequestShape()
    print("✔ Cloudflare live request shape (Workers AI wss route, Bearer auth, model in path) verified")
    try await testCloudflareLiveMissingConfig()
    print("✔ Cloudflare live missing account/token stream errors verified")
    try await testCloudflareLiveUnsupportedModel()
    print("✔ Cloudflare live unsupported model stream error verified")
    try await testCloudflareLiveSharedFixtures()
    print("✔ Cloudflare live shared Deepgram fixtures (interim/final/multiple/speech_final) verified")
    try await testCloudflareLiveFinalAfterRelease()
    print("✔ Cloudflare live final-after-release CloseStream drain verified")
    try await testCloudflareLivePreOpenBuffering()
    print("✔ Cloudflare live pre-open audio buffering verified")
    try await testCloudflareLiveErrorAndConnectFailure()
    print("✔ Cloudflare live Error-event/connect failure surfacing verified")
    testCloudflareBatchUnchangedWithLiveModel()
    print("✔ Cloudflare Whisper batch path unchanged with live model configured verified")
    testCloudflareLiveFactoryDefaults()
    print("✔ Cloudflare live-model factory defaults (migration-safe) verified")
    await testCloudflareCoordinatorPreviewMismatch()
    print("✔ Cloudflare coordinator preview (Deepgram) vs batch paste (Whisper) mismatch verified")
    await testCloudflareCoordinatorLiveInsertion()
    print("✔ Cloudflare coordinator live insertion through current toggle verified")
}

// MARK: - Fixtures (same recorded Deepgram event shapes as #53)

private func cfResultsMessage(
    transcript: String,
    isFinal: Bool,
    speechFinal: Bool = false
) -> WebSocketMessage {
    let json = "{\"type\":\"Results\",\"start\":0.0,\"duration\":1.0,"
        + "\"is_final\":\(isFinal),\"speech_final\":\(speechFinal),"
        + "\"channel\":{\"alternatives\":[{\"transcript\":\"\(transcript)\",\"confidence\":0.99}]}}"
    return .string(json)
}

private let cfMetadataMessage = WebSocketMessage.string(
    "{\"type\":\"Metadata\",\"transaction_key\":\"deprecated\",\"request_id\":\"req-1\","
        + "\"sha256\":\"abc\",\"created\":\"2024-08-29T22:37:55.202Z\",\"duration\":0.0,\"channels\":0}"
)

/// Expected CloseStream literal (independent of the engines' constants).
private let cfExpectedCloseStream = WebSocketMessage.string("{\"type\":\"CloseStream\"}")

private func makeCloudflareFixtureEngine(
    transport: CloudflareFakeTransport,
    accountID: String? = "test-acct-id",
    apiToken: String? = "cf-test-token",
    liveModel: String = CloudflareSTTConfig.defaultLiveModel,
    session: URLSession = .shared
) -> (engine: CloudflareSTTEngine, factory: CloudflareFakeTransportFactory) {
    let factory = CloudflareFakeTransportFactory(transport: transport)
    let engine = CloudflareSTTEngine(
        config: CloudflareSTTConfig(accountID: accountID, apiToken: apiToken, liveModel: liveModel),
        session: session,
        transportFactory: factory
    )
    return (engine, factory)
}

private func makeCloudflareSession(
    opened: Bool = true,
    liveModel: String = CloudflareSTTConfig.defaultLiveModel
) async throws -> (
    bridge: PushEventLiveSession,
    transport: CloudflareFakeTransport,
    factory: CloudflareFakeTransportFactory,
    engine: CloudflareSTTEngine
) {
    let transport = CloudflareFakeTransport(opened: opened)
    let (engine, factory) = makeCloudflareFixtureEngine(transport: transport, liveModel: liveModel)
    let raw = try await engine.makeLiveStreamSession(language: nil)
    let bridge = raw as! PushEventLiveSession
    return (bridge, transport, factory, engine)
}

private func stopCloudflareSession(
    _ session: PushEventLiveSession,
    transport: CloudflareFakeTransport
) async {
    let task = Task { try? await session.stop() }
    _ = await cfPollUntil { transport.sentMessages.contains(cfExpectedCloseStream) }
    transport.simulateServerClose()
    _ = await task.value
}

private func cfPollPeek(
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

@MainActor
private func cfPollUntil(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<100 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

private func cfAssertHTTPError(_ error: Error?, status: Int, contains fragment: String, _ message: String) {
    if let sttError = error as? STTError, case .httpError(let code, let text) = sttError {
        assert(code == status, "\(message) (got HTTP \(code): \(text))")
        assert(text.contains(fragment), "\(message) (message [\(text)] must contain [\(fragment)])")
        return
    }
    assertionFailure("\(message) (got \(String(describing: error)))")
}

private func cfAssertNetworkError(_ error: Error?, _ message: String) {
    if let sttError = error as? STTError, case .networkError = sttError {
        return
    }
    assertionFailure("\(message) (got \(String(describing: error)))")
}

// MARK: - Fake transport (mirrors the DeepgramLiveTests fake's contract)

private final class CloudflareFakeTransportFactory: WebSocketTransportFactory, @unchecked Sendable {
    let transport: CloudflareFakeTransport
    private let requestsBox = LockedBox<[URLRequest]>([])

    init(transport: CloudflareFakeTransport) {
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
private final class CloudflareFakeTransport: WebSocketTransport, @unchecked Sendable {
    private struct State {
        var opened = false
        var cancelled = false
        var serverClosed = false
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
                    // Clean close (the production normal-close
                    // signal): CancellationError completes the drain.
                    failure = CancellationError()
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

    /// Clean server termination after CloseStream (drain-complete):
    /// pending receives get `CancellationError`.
    func simulateServerClose() {
        var receiveWaiters: [CheckedContinuation<WebSocketMessage, Error>] = []
        box.withLock { state in
            state.serverClosed = true
            receiveWaiters = state.receiveWaiters
            state.receiveWaiters = []
        }
        receiveWaiters.forEach { $0.resume(throwing: CancellationError()) }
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

// MARK: - Request shape / missing config / unsupported model

private func testCloudflareLiveRequestShape() {
    let transport = CloudflareFakeTransport(opened: true)
    let (engine, _) = makeCloudflareFixtureEngine(transport: transport)
    // The Cloudflare engine is a live-capable engine (compile-time conformance).
    let liveEngine: any LiveStreamingEngine = engine
    assert(liveEngine.identifier == "cloudflare.whisper-large-v3-turbo")

    let request = try! engine.buildLiveRequest(language: nil)
    let url = request.url!
    assert(url.scheme == "wss", "Cloudflare live endpoint must be wss://, got \(url.scheme ?? "nil")")
    assert(url.host == "api.cloudflare.com", "Cloudflare live host mismatch: \(url.host ?? "nil")")
    assert(
        url.path == "/client/v4/accounts/test-acct-id/ai/run/@cf/deepgram/nova-3",
        "Cloudflare live path must carry the Deepgram model in the run route, got \(url.path)"
    )
    let items = Dictionary(
        uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") }
    )
    assert(items["model"] == nil, "Cloudflare route carries the model in the path, not a ?model= query, got \(items)")
    assert(items["language"] == "multi", "Detection (multi) must be the default (shared Deepgram resolution), got \(items["language"] ?? "nil")")
    assert(items["encoding"] == "linear16", "Live encoding must be linear16, got \(items["encoding"] ?? "nil")")
    assert(items["sample_rate"] == "16000", "Live sample_rate must be 16000, got \(items["sample_rate"] ?? "nil")")
    assert(items["interim_results"] == "true", "Interim results must be enabled, got \(items["interim_results"] ?? "nil")")
    assert(items["smart_format"] == "true", "Smart format must match Deepgram live, got \(items["smart_format"] ?? "nil")")
    assert(
        request.value(forHTTPHeaderField: "Authorization") == "Bearer cf-test-token",
        "Cloudflare live must use Bearer auth with the stored token"
    )
    assert((request.httpMethod ?? "GET") == "GET", "WebSocket upgrade must be a GET, got \(request.httpMethod ?? "nil")")

    // Configured Indonesian passes through via the shared Deepgram resolution.
    let idRequest = try! engine.buildLiveRequest(language: "id-ID")
    let idLang = URLComponents(url: idRequest.url!, resolvingAgainstBaseURL: false)?
        .queryItems?.first { $0.name == "language" }?.value
    assert(idLang == "id", "Regional Indonesian must resolve to id, got \(idLang ?? "nil")")

    // Stored identifiers are trimmed before use, like the batch path.
    let (spacedEngine, _) = makeCloudflareFixtureEngine(
        transport: transport,
        accountID: "  test-acct-id  ",
        apiToken: "  cf-test-token  "
    )
    let spaced = try! spacedEngine.buildLiveRequest(language: nil)
    assert(spaced.url!.path.contains("/accounts/test-acct-id/"), "Account ID must be trimmed, got \(spaced.url!.path)")
    assert(spaced.value(forHTTPHeaderField: "Authorization") == "Bearer cf-test-token", "Token must be trimmed")

    // The full @cf/deepgram/... form normalizes to the same route.
    let (fullFormEngine, _) = makeCloudflareFixtureEngine(
        transport: transport,
        liveModel: "@cf/deepgram/nova-3"
    )
    let fullForm = try! fullFormEngine.buildLiveRequest(language: nil)
    assert(
        fullForm.url!.path == "/client/v4/accounts/test-acct-id/ai/run/@cf/deepgram/nova-3",
        "Full model ID must normalize to the nova-3 route, got \(fullForm.url!.path)"
    )
}

private func testCloudflareLiveMissingConfig() async throws {
    let transport = CloudflareFakeTransport(opened: true)

    // Missing account ID: same 401 vocabulary as the batch path, pre-connect
    // (the coordinator's live-error path then falls back to batch).
    let (noAccount, noAccountFactory) = makeCloudflareFixtureEngine(transport: transport, accountID: nil)
    var thrown: Error?
    do { _ = try noAccount.buildLiveRequest(language: nil) }
    catch { thrown = error }
    cfAssertHTTPError(thrown, status: 401, contains: "account ID", "Missing Cloudflare account ID must be HTTP 401")

    var sessionThrown: Error?
    do { _ = try await noAccount.makeLiveStreamSession(language: nil) }
    catch { sessionThrown = error }
    cfAssertHTTPError(sessionThrown, status: 401, contains: "account ID", "Session without account ID must be HTTP 401")
    assert(noAccountFactory.requests.isEmpty, "No transport may be created without an account ID")

    // Missing token (nil and whitespace-only behave identically).
    let (noToken, noTokenFactory) = makeCloudflareFixtureEngine(transport: transport, apiToken: nil)
    thrown = nil
    do { _ = try await noToken.makeLiveStreamSession(language: nil) }
    catch { thrown = error }
    cfAssertHTTPError(thrown, status: 401, contains: "API token", "Missing Cloudflare token must be HTTP 401")
    assert(noTokenFactory.requests.isEmpty, "No transport may be created without a token")

    let (blankToken, blankFactory) = makeCloudflareFixtureEngine(transport: transport, apiToken: "   ")
    thrown = nil
    do { _ = try await blankToken.makeLiveStreamSession(language: "id") }
    catch { thrown = error }
    cfAssertHTTPError(thrown, status: 401, contains: "API token", "Blank Cloudflare token must be HTTP 401")
    assert(blankFactory.requests.isEmpty, "No transport may be created for a blank token")
}

private func testCloudflareLiveUnsupportedModel() async throws {
    let transport = CloudflareFakeTransport(opened: true)

    // Flux-class models are not supported on the shared Nova event mapping:
    // session creation fails pre-connect with a standard HTTP error, so
    // preview falls back to the Whisper batch path (unchanged).
    let (fluxEngine, fluxFactory) = makeCloudflareFixtureEngine(transport: transport, liveModel: "flux")
    var thrown: Error?
    do { _ = try fluxEngine.buildLiveRequest(language: nil) }
    catch { thrown = error }
    cfAssertHTTPError(thrown, status: 400, contains: "Unsupported", "Unsupported live model must be HTTP 400")

    thrown = nil
    do { _ = try await fluxEngine.makeLiveStreamSession(language: nil) }
    catch { thrown = error }
    cfAssertHTTPError(thrown, status: 400, contains: "Unsupported", "Unsupported live model session must be HTTP 400")
    assert(fluxFactory.requests.isEmpty, "No transport may be created for an unsupported live model")

    let (fullFluxEngine, _) = makeCloudflareFixtureEngine(transport: transport, liveModel: "@cf/deepgram/flux")
    thrown = nil
    do { _ = try fullFluxEngine.buildLiveRequest(language: nil) }
    catch { thrown = error }
    cfAssertHTTPError(thrown, status: 400, contains: "Unsupported", "Full-form unsupported live model must be HTTP 400")
}

// MARK: - Shared Deepgram fixtures replayed on the Cloudflare route

private func testCloudflareLiveSharedFixtures() async throws {
    let (session, transport, _, _) = try await makeCloudflareSession()
    try await session.waitUntilOpen()

    // Interim-only: pending replaces, never commits (identical to Deepgram).
    transport.deliver(cfResultsMessage(transcript: "hel", isFinal: false))
    var peeked = await cfPollPeek(session) { $0.pendingText == "hel" }
    assert(peeked.pendingText == "hel", "Interim must become pending, got [\(peeked.pendingText)]")
    assert(peeked.committedDelta.isEmpty, "Interim must never commit, got [\(peeked.committedDelta)]")

    transport.deliver(cfResultsMessage(transcript: "hello", isFinal: false))
    peeked = await cfPollPeek(session) { $0.pendingText == "hello" }
    assert(peeked.pendingText == "hello", "Newer interim must replace pending, got [\(peeked.pendingText)]")

    // Final commits and clears the segment interim; next interim starts fresh.
    transport.deliver(cfResultsMessage(transcript: "Hello", isFinal: true))
    peeked = await cfPollPeek(session) { $0.committedDelta == "Hello" }
    assert(peeked.committedDelta == "Hello", "Final must append to committed, got [\(peeked.committedDelta)]")
    assert(peeked.pendingText.isEmpty, "Final must clear the segment interim, got [\(peeked.pendingText)]")

    transport.deliver(cfResultsMessage(transcript: "world", isFinal: false))
    peeked = await cfPollPeek(session) { $0.pendingText == "world" }
    assert(peeked.pendingText == "world", "New-segment interim must become pending, got [\(peeked.pendingText)]")
    assert(peeked.committedDelta == "Hello", "Committed must be monotonic, got [\(peeked.committedDelta)]")

    // speech_final + Metadata must never truncate committed text.
    transport.deliver(cfMetadataMessage)
    transport.deliver(cfResultsMessage(transcript: "world", isFinal: true, speechFinal: true))
    peeked = await cfPollPeek(session) { $0.committedDelta == "Hello world" }
    assert(peeked.committedDelta == "Hello world", "speech_final must not truncate, got [\(peeked.committedDelta)]")

    // Multiple finals between chunks drain in arrival order, exactly once.
    transport.deliver(cfResultsMessage(transcript: "one", isFinal: true))
    transport.deliver(cfResultsMessage(transcript: " two", isFinal: true))
    peeked = await cfPollPeek(session) { $0.committedDelta == "Hello world one two" }
    let step = try await session.process(chunk: [0.1])
    assert(step.committedDelta == "Hello world one two", "Finals must append in arrival order, got [\(step.committedDelta)]")
    let next = try await session.process(chunk: [0.1])
    assert(next.committedDelta.isEmpty, "Finals must not repeat, got [\(next.committedDelta)]")

    await stopCloudflareSession(session, transport: transport)
}

private func testCloudflareLiveFinalAfterRelease() async throws {
    let (session, transport, factory, _) = try await makeCloudflareSession()
    try await session.waitUntilOpen()
    assert(factory.requests.count == 1, "Session must open exactly one transport")
    assert(
        factory.requests.first?.url!.path == "/client/v4/accounts/test-acct-id/ai/run/@cf/deepgram/nova-3",
        "Transport must be created for the Cloudflare live route"
    )

    let chunk: [Float] = [0.1, 0.2, 0.3]
    _ = try await session.process(chunk: chunk)
    let expectedAudio = WebSocketMessage.data(PCM16Converter.pcm16Data(from: chunk))
    assert(transport.sentMessages.contains(expectedAudio), "Recorder chunk must be sent as linear16 PCM16")

    // Release: stop() sends the shared Deepgram CloseStream, the server
    // flushes its final, then terminates the socket (drain completes).
    let stopTask = Task { try await session.stop() }
    let sawClose = await cfPollUntil { transport.sentMessages.contains(cfExpectedCloseStream) }
    assert(sawClose, "Release must send the shared CloseStream signal")

    transport.deliver(cfResultsMessage(transcript: "tail words", isFinal: true))
    _ = await cfPollPeek(session) { $0.committedDelta == "tail words" }
    transport.simulateServerClose()

    let flushed = try await stopTask.value
    assert(flushed.committedDelta == "tail words", "Stop flush must return the drained final, got [\(flushed.committedDelta)]")

    let sent = transport.sentMessages
    let closeCount = sent.filter { $0 == cfExpectedCloseStream }.count
    assert(closeCount == 1, "CloseStream must be sent exactly once, got \(closeCount)")
    let audioIndex = sent.firstIndex(of: expectedAudio)
    let closeIndex = sent.firstIndex(of: cfExpectedCloseStream)
    assert(audioIndex != nil && closeIndex != nil && audioIndex! < closeIndex!, "Audio must precede CloseStream")

    let again = try await session.stop()
    assert(again == LiveStreamStep.empty, "Second stop must return empty, got \(again)")
}

private func testCloudflareLivePreOpenBuffering() async throws {
    let (session, transport, _, _) = try await makeCloudflareSession(opened: false)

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
    assert(transport.sentMessages.isEmpty, "No audio may be sent before the socket opens")

    transport.open()
    let result = await processTask.value
    guard case .success = result else {
        assertionFailure("Pre-open chunk must succeed after open, got \(result)")
        return
    }
    let expected = [WebSocketMessage.data(PCM16Converter.pcm16Data(from: chunk))]
    assert(transport.sentMessages == expected, "Buffered audio must be sent once open, got \(transport.sentMessages)")

    await stopCloudflareSession(session, transport: transport)
}

private func testCloudflareLiveErrorAndConnectFailure() async throws {
    // Provider Error event (e.g. quota) surfaces as a stream network error.
    let (session, transport, _, _) = try await makeCloudflareSession()
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])

    transport.deliver(.string("{\"type\":\"Error\",\"message\":\"quota exceeded\"}"))
    var surfaced: Error?
    for _ in 0..<100 {
        do { _ = try await session.process(chunk: [0.1]) }
        catch { surfaced = error; break }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    cfAssertNetworkError(surfaced, "Error event must surface as a stream error")

    // Invalid-token handshake: connect failure surfaces via process/stop,
    // preserving the coordinator's batch fallback / incomplete-history paths.
    let failingTransport = CloudflareFakeTransport(opened: false)
    failingTransport.failConnect(with: STTError.networkError("WebSocket closed before opening (code 401)"))
    let (engine, factory) = makeCloudflareFixtureEngine(transport: failingTransport)
    let raw = try await engine.makeLiveStreamSession(language: nil)
    let failingSession = raw as! PushEventLiveSession
    assert(factory.requests.count == 1, "Connect must be attempted once with the stored token")

    surfaced = nil
    for _ in 0..<100 {
        do { _ = try await failingSession.process(chunk: [0.1]) }
        catch { surfaced = error; break }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    cfAssertNetworkError(surfaced, "Connect failure must surface as a stream error")

    var stopThrown: Error?
    do { _ = try await failingSession.stop() }
    catch { stopThrown = error }
    cfAssertNetworkError(stopThrown, "Stop after connect failure must throw the latched failure")
}

// MARK: - Batch regression + factory

private func testCloudflareBatchUnchangedWithLiveModel() {
    let engine = CloudflareSTTEngine(
        config: CloudflareSTTConfig(accountID: "test-acct-id", apiToken: "cf-test-token", liveModel: "nova-3")
    )
    assert(engine.identifier == "cloudflare.whisper-large-v3-turbo", "Batch identifier must be unchanged")
    let audio = Data([0x52, 0x49, 0x46, 0x46, 0x00, 0x01])
    let request = try! engine.buildRequest(audioData: audio, language: nil, prompt: nil)
    assert(
        request.url!.path == "/client/v4/accounts/test-acct-id/ai/run/@cf/openai/whisper-large-v3-turbo",
        "Batch must remain the Whisper run route, got \(request.url!.path)"
    )
    assert(request.value(forHTTPHeaderField: "Authorization") == "Bearer cf-test-token")
    // The decided mismatch, structurally: live model != batch model.
    assert(CloudflareSTTConfig.defaultLiveModel == "nova-3")
    assert(CloudflareSTTConfig.liveModelID == "@cf/deepgram/nova-3")
    assert(CloudflareSTTConfig.modelID == "@cf/openai/whisper-large-v3-turbo")
    assert(CloudflareSTTConfig.liveModelID != CloudflareSTTConfig.modelID)
}

private func testCloudflareLiveFactoryDefaults() {
    let suite = "test.cloudflare.live.factory.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let secrets = InMemorySecretStore()
    defaults.set(STTProviderMode.cloudflare.rawValue, forKey: "stt_provider_mode")
    defaults.set("  acct-123  ", forKey: "cloudflare_account_id")
    try! secrets.write("  tok-123  ", account: "cloudflare_api_token")

    // Absent live-model key (existing users): migration-safe nova-3 default.
    var built = DictationCoordinator.makeEngineFromPreferences(defaults: defaults, secrets: secrets) as! CloudflareSTTEngine
    assert(built.config.accountID == "acct-123", "Factory must pass trimmed account ID, got [\(built.config.accountID ?? "nil")]")
    assert(built.config.apiToken == "tok-123", "Factory must pass trimmed token")
    assert(
        built.config.liveModel == CloudflareSTTConfig.defaultLiveModel,
        "Absent live-model key must default to \(CloudflareSTTConfig.defaultLiveModel), got [\(built.config.liveModel)]"
    )

    // Blank live-model key: same safe default.
    defaults.set("   ", forKey: "cloudflare_live_model")
    built = DictationCoordinator.makeEngineFromPreferences(defaults: defaults, secrets: secrets) as! CloudflareSTTEngine
    assert(built.config.liveModel == CloudflareSTTConfig.defaultLiveModel, "Blank live model must default")

    // Stored value passes through trimmed.
    defaults.set("  nova-3  ", forKey: "cloudflare_live_model")
    built = DictationCoordinator.makeEngineFromPreferences(defaults: defaults, secrets: secrets) as! CloudflareSTTEngine
    assert(built.config.liveModel == "nova-3", "Stored live model must pass through trimmed, got [\(built.config.liveModel)]")

    defaults.removePersistentDomain(forName: suite)
}

// MARK: - Coordinator level: preview/batch mismatch + live insertion

/// Minimal chunk recorder (mirrors CoordinatorPipelineTests' mock shape).
private final class CloudflareChunkRecorder: ChunkedAudioRecordingService, @unchecked Sendable {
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
private func cfCoordinatorPollUntil(_ condition: () -> Bool) async {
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
private func cfPushChunksUntil(recorder: CloudflareChunkRecorder, _ condition: () -> Bool) async {
    for _ in 0..<200 {
        if condition() { return }
        recorder.pushChunk([0.1])
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
}

@MainActor
private func makeCloudflareCoordinator(
    recorder: CloudflareChunkRecorder,
    engine: CloudflareSTTEngine,
    pasteboard: NSPasteboard,
    frontmost: LockedBox<pid_t?>
) -> (coordinator: DictationCoordinator, historyStore: HistoryStore, cleanup: () -> Void) {
    let injector = TextInjector(restoreDelayMs: 0, pasteboard: pasteboard, frontmostPIDProvider: { frontmost.value })
    let tempHistoryURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("test_cloudflare_history_\(UUID().uuidString).json")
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

@MainActor
private func testCloudflareCoordinatorPreviewMismatch() async {
    // Decided behaviour (#62): preview shows Deepgram Nova-3 finals, but in
    // preview mode (live insertion off) the release paste is the Cloudflare
    // Whisper batch transcript — wording may differ; Whisper is authoritative.
    let transport = CloudflareFakeTransport(opened: true)
    let (engine, _) = makeCloudflareFixtureEngine(
        transport: transport,
        session: makeGeminiStubSession()
    )
    let pasteboard = NSPasteboard.withUniqueName()
    pasteboard.clearContents()
    pasteboard.setString("ORIGINAL", forType: .string)
    let frontmost = LockedBox<pid_t?>(100)
    let recorder = CloudflareChunkRecorder(stubbedDuration: 3.0)
    let (coordinator, historyStore, cleanup) = makeCloudflareCoordinator(
        recorder: recorder, engine: engine, pasteboard: pasteboard, frontmost: frontmost
    )
    defer { cleanup() }
    coordinator.liveInsertionEnabled = false

    StubURLProtocol.requestCount = 0
    let batchPathBox = LockedBox<String?>(nil)
    StubURLProtocol.requestHandler = { request in
        batchPathBox.withLock { $0 = request.url?.path }
        return (
            geminiHTTPResponse(url: request.url!, status: 200),
            Data("{\"result\":{\"text\":\"Whisper batch words.\",\"duration\":2.5},\"success\":true}".utf8)
        )
    }

    coordinator.startDictation()
    assert(coordinator.state == .recording)

    recorder.pushChunk([0.1])
    transport.deliver(cfResultsMessage(transcript: "deepgram preview", isFinal: false))
    await cfPushChunksUntil(recorder: recorder) { coordinator.livePendingText == "deepgram preview" }
    assert(coordinator.livePendingText == "deepgram preview", "Deepgram interim must preview, got [\(coordinator.livePendingText)]")

    transport.deliver(cfResultsMessage(transcript: "Deepgram preview words", isFinal: true))
    await cfPushChunksUntil(recorder: recorder) { coordinator.liveCommittedText == "Deepgram preview words" }
    assert(coordinator.liveCommittedText == "Deepgram preview words", "Deepgram final must preview, got [\(coordinator.liveCommittedText)]")
    assert(pasteboard.string(forType: .string) == "ORIGINAL", "Preview mode must never insert into the target app")

    coordinator.stopDictation()
    _ = await cfPollUntil { transport.sentMessages.contains(cfExpectedCloseStream) }
    transport.simulateServerClose()
    await cfCoordinatorPollUntil { coordinator.state == .idle }

    assert(coordinator.state == .idle, "Preview cycle should finish at .idle, got \(coordinator.state)")
    assert(
        coordinator.lastTranscribedText == "Whisper batch words.",
        "Preview-mode paste must be the Whisper batch text (decided mismatch), got [\(coordinator.lastTranscribedText)]"
    )
    assert(historyStore.records.count == 1, "Exactly one history record expected")
    assert(historyStore.records.first?.text == "Whisper batch words.", "History must hold the Whisper batch text")
    assert(historyStore.records.first?.isIncomplete == false, "Batch fallback success must not be incomplete")
    assert(StubURLProtocol.requestCount == 1, "Exactly one Whisper batch call expected, got \(StubURLProtocol.requestCount)")
    assert(
        batchPathBox.value == "/client/v4/accounts/test-acct-id/ai/run/@cf/openai/whisper-large-v3-turbo",
        "Paste must come from the Whisper batch route, got \(batchPathBox.value ?? "nil")"
    )
}

@MainActor
private func testCloudflareCoordinatorLiveInsertion() async {
    // Insertion gating uses the tree's current mechanism: the coordinator's
    // `liveInsertionEnabled` (key whistle_live_insertion_enabled) gates any
    // LiveStreamingEngine in startLiveLoop. #54's generalized toggle must
    // reconcile key/UI (see Settings) — behaviour here must stay identical.
    let transport = CloudflareFakeTransport(opened: true)
    let (engine, _) = makeCloudflareFixtureEngine(
        transport: transport,
        session: makeGeminiStubSession()
    )
    let pasteboard = NSPasteboard.withUniqueName()
    pasteboard.clearContents()
    pasteboard.setString("ORIGINAL", forType: .string)
    let frontmost = LockedBox<pid_t?>(100)
    let recorder = CloudflareChunkRecorder(stubbedDuration: 3.0)
    let (coordinator, historyStore, cleanup) = makeCloudflareCoordinator(
        recorder: recorder, engine: engine, pasteboard: pasteboard, frontmost: frontmost
    )
    defer { cleanup() }
    coordinator.liveInsertionEnabled = true

    StubURLProtocol.requestCount = 0
    StubURLProtocol.requestHandler = { request in
        (
            geminiHTTPResponse(url: request.url!, status: 200),
            Data("{\"result\":{\"text\":\"must not be pasted\",\"duration\":1.0},\"success\":true}".utf8)
        )
    }

    coordinator.startDictation()
    assert(coordinator.state == .recording)

    recorder.pushChunk([0.1])
    transport.deliver(cfResultsMessage(transcript: "turn off the", isFinal: false))
    await cfPushChunksUntil(recorder: recorder) { coordinator.livePendingText == "turn off the" }
    assert(coordinator.liveInsertedText.isEmpty, "Pending must never be inserted")
    assert(pasteboard.string(forType: .string) == "ORIGINAL", "Clipboard untouched until first commit")

    transport.deliver(cfResultsMessage(transcript: "Turn off the", isFinal: true))
    await cfPushChunksUntil(recorder: recorder) { coordinator.liveInsertedText == "Turn off the" }
    assert(pasteboard.string(forType: .string) == "Turn off the", "First Deepgram final must be staged, got '\(pasteboard.string(forType: .string) ?? "nil")'")

    transport.deliver(cfResultsMessage(transcript: "kitchen lights.", isFinal: true))
    await cfPushChunksUntil(recorder: recorder) { coordinator.liveInsertedText == "Turn off the kitchen lights." }
    assert(coordinator.liveInsertedText == "Turn off the kitchen lights.", "Second final must append, got [\(coordinator.liveInsertedText)]")

    coordinator.stopDictation()
    _ = await cfPollUntil { transport.sentMessages.contains(cfExpectedCloseStream) }
    transport.deliver(cfResultsMessage(transcript: " Please.", isFinal: true))
    transport.simulateServerClose()
    await cfCoordinatorPollUntil { coordinator.state == .idle }

    assert(coordinator.state == .idle, "Insertion cycle should finish at .idle, got \(coordinator.state)")
    assert(
        coordinator.lastTranscribedText == "Turn off the kitchen lights. Please.",
        "History text must be the joined Deepgram finals, got [\(coordinator.lastTranscribedText)]"
    )
    assert(historyStore.records.count == 1, "Exactly one history record expected")
    assert(historyStore.records.first?.text == "Turn off the kitchen lights. Please.")
    assert(historyStore.records.first?.isIncomplete == false, "Successful insertion must not be flagged incomplete")
    assert(pasteboard.string(forType: .string) == "ORIGINAL", "Clipboard must be restored after final flush")
    assert(StubURLProtocol.requestCount == 0, "Insertion mode must never paste via Whisper batch, got \(StubURLProtocol.requestCount) calls")
}
