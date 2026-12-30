import Foundation
import KansoCore

// #58: Gemini Live transcription fixture tests. Recorded Gemini Live API
// (BidiGenerateContent) message sequences are replayed through a fake
// WebSocket transport; no network or real API keys. The batch Gemini path
// stays covered by the inline tests in main.swift.

func runGeminiLiveTests() async throws {
    testGeminiLiveRequestShape()
    print("✔ Gemini live request shape (endpoint, key auth) verified")
    try await testGeminiLiveMissingKey()
    print("✔ Gemini live missing-key stream error verified")
    try await testGeminiLivePreOpenBuffering()
    print("✔ Gemini live setup/activityStart gating + pre-open buffering verified")
    testGeminiLiveSetupMessageCustomModelAndLanguage()
    print("✔ Gemini live setup message (custom live model, language, manual VAD) verified")
    try await testGeminiLiveInterimFinalNewInterim()
    print("✔ Gemini live interim-to-final-to-new-interim verified")
    try await testGeminiLiveModelTurnAndSetupCompleteIgnored()
    print("✔ Gemini live modelTurn/setupComplete non-leakage verified")
    try await testGeminiLiveAudioSubdivision()
    print("✔ Gemini live PCM16 subdivision + MIME verified")
    try await testGeminiLiveFinalAfterRelease()
    print("✔ Gemini live final-after-release activityEnd/audioStreamEnd drain verified")
    try await testGeminiLiveInputTranscriptionAfterTurnCompleteWithinSettle()
    print("✔ Gemini inputTranscription after turnComplete within settle window (#76) verified")
    try await testGeminiLiveErrorEventSurfaces()
    print("✔ Gemini live error event surfacing verified")
    try await testGeminiLiveMidStreamClosure()
    print("✔ Gemini live mid-stream socket closure verified")
    try await testGeminiLiveConnectFailure()
    print("✔ Gemini live connect failure verified")
    testGeminiLiveEventParser()
    print("✔ Gemini live event parser + terminal predicate verified")
    testGeminiLiveFactoryDefaults()
    print("✔ Gemini live factory defaults (distinct live model) verified")
}

// MARK: - Fixtures

/// One recorded `serverContent.interimInputTranscription` message.
private func geminiInterimMessage(_ text: String) -> WebSocketMessage {
    .string("{\"serverContent\":{\"interimInputTranscription\":{\"text\":\"\(text)\"}}}")
}

/// One recorded finalized `serverContent.inputTranscription` message.
private func geminiFinalMessage(_ text: String, languageCode: String? = nil) -> WebSocketMessage {
    if let languageCode {
        return .string("{\"serverContent\":{\"inputTranscription\":{\"text\":\"\(text)\",\"languageCode\":\"\(languageCode)\"}}}")
    }
    return .string("{\"serverContent\":{\"inputTranscription\":{\"text\":\"\(text)\"}}}")
}

private let geminiSetupCompleteMessage = WebSocketMessage.string("{\"setupComplete\":{}}")

private let geminiTurnCompleteMessage = WebSocketMessage.string(
    "{\"serverContent\":{\"generationComplete\":true,\"turnComplete\":true}}"
)

/// Expected manual-VAD literals (independent of the engine's constants).
private let expectedActivityStartMessage = WebSocketMessage.string("{\"realtimeInput\":{\"activityStart\":{}}}")
private let expectedActivityEndMessage = WebSocketMessage.string("{\"realtimeInput\":{\"activityEnd\":{}}}")
private let expectedAudioStreamEndMessage = WebSocketMessage.string("{\"realtimeInput\":{\"audioStreamEnd\":true}}")

private func makeGeminiFixtureEngine(
    transport: GeminiFakeTransport,
    apiKey: String? = "gemini-test-key",
    batchModel: String = "gemini-3.5-transcribe",
    liveModel: String = "gemini-transcribe-live-1"
) -> (engine: GeminiSTTEngine, factory: GeminiFakeTransportFactory) {
    let factory = GeminiFakeTransportFactory(transport: transport)
    let engine = GeminiSTTEngine(
        config: GeminiSTTConfig(apiKey: apiKey, model: batchModel, liveModel: liveModel),
        transportFactory: factory
    )
    return (engine, factory)
}

private func makeGeminiSession(
    opened: Bool = true,
    language: String? = nil,
    apiKey: String? = "gemini-test-key",
    batchModel: String = "gemini-3.5-transcribe",
    liveModel: String = "gemini-transcribe-live-1"
) async throws -> (
    bridge: PushEventLiveSession,
    transport: GeminiFakeTransport,
    factory: GeminiFakeTransportFactory,
    engine: GeminiSTTEngine
) {
    let transport = GeminiFakeTransport(opened: opened)
    let (engine, factory) = makeGeminiFixtureEngine(
        transport: transport,
        apiKey: apiKey,
        batchModel: batchModel,
        liveModel: liveModel
    )
    let raw = try await engine.makeLiveStreamSession(language: language)
    let bridge = raw as! PushEventLiveSession
    if opened {
        // The real server answers the setup with `setupComplete`;
        // setup-gated audio waits for it (the bridge latches it
        // even if it is parsed before the on-open sends finish).
        transport.deliver(geminiSetupCompleteMessage)
    }
    return (bridge, transport, factory, engine)
}

/// Drains a fixture session the way the real server would after
/// activityEnd/audioStreamEnd: deliver turnComplete, which the bridge
/// treats as the drain-terminal event (the socket itself stays open).
private func stopGeminiSession(
    _ session: PushEventLiveSession,
    transport: GeminiFakeTransport
) async {
    let task = Task { try? await session.stop() }
    _ = await gmPollUntil { transport.sentMessages.contains(expectedAudioStreamEndMessage) }
    transport.deliver(geminiTurnCompleteMessage)
    _ = await task.value
}

private func gmPollPeek(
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

private func gmPollUntil(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<100 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

private func gmPollProcessError(_ session: PushEventLiveSession) async -> Error? {
    for _ in 0..<100 {
        do { _ = try await session.process(chunk: [0.1]) }
        catch { return error }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return nil
}

private func gmAssertNetworkError(_ error: Error?, _ message: String) {
    if let sttError = error as? STTError, case .networkError = sttError {
        return
    }
    assertionFailure("\(message) (got \(String(describing: error)))")
}

private func geminiJSONDict(_ message: WebSocketMessage) -> [String: Any] {
    let text: String
    switch message {
    case .string(let string): text = string
    case .data(let data): text = String(decoding: data, as: UTF8.self)
    }
    return (try! JSONSerialization.jsonObject(with: Data(text.utf8))) as! [String: Any]
}

private func geminiNested(_ dict: [String: Any], _ keys: [String]) -> Any? {
    var current: Any? = dict
    for key in keys {
        current = (current as? [String: Any])?[key]
    }
    return current
}

/// Decodes every sent message that is a Gemini realtime audio frame.
private func geminiAudioPayloads(_ messages: [WebSocketMessage]) -> [(mime: String, data: String)] {
    messages.compactMap { message in
        guard case .string(let text) = message,
              let root = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let audio = (root["realtimeInput"] as? [String: Any])?["audio"] as? [String: Any],
              let mime = audio["mimeType"] as? String,
              let data = audio["data"] as? String
        else { return nil }
        return (mime: mime, data: data)
    }
}

// MARK: - Fake transport (mirrors the #52 bridge fake's contract)

private final class GeminiFakeTransportFactory: WebSocketTransportFactory, @unchecked Sendable {
    let transport: GeminiFakeTransport
    private let requestsBox = LockedBox<[URLRequest]>([])

    init(transport: GeminiFakeTransport) {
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
/// `simulateServerClose()` mimics the server terminating the socket.
private final class GeminiFakeTransport: WebSocketTransport, @unchecked Sendable {
    private struct State {
        var opened = false
        var cancelled = false
        var serverClosed = false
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
                    failure = WebSocketAbnormalCloseError(closeCode: 1006)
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

    /// Mimics the server terminating the connection: pending and future
    /// receives fail, further sends fail.
    func simulateServerClose() {
        var receiveWaiters: [CheckedContinuation<WebSocketMessage, Error>] = []
        box.withLock { state in
            state.serverClosed = true
            receiveWaiters = state.receiveWaiters
            state.receiveWaiters = []
        }
        let error = WebSocketAbnormalCloseError(closeCode: 1006)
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

private func testGeminiLiveRequestShape() {
    let transport = GeminiFakeTransport(opened: true)
    let (engine, _) = makeGeminiFixtureEngine(
        transport: transport,
        apiKey: "  gemini-test-key  ",
        batchModel: "custom-batch-model",
        liveModel: "custom-live-model"
    )

    let request = try! engine.buildLiveRequest(language: nil)
    let url = request.url!
    assert(url.scheme == "wss", "Live endpoint must be wss://, got \(url.scheme ?? "nil")")
    assert(url.host == "generativelanguage.googleapis.com", "Live host mismatch: \(url.host ?? "nil")")
    assert(
        url.path == "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent",
        "Live path mismatch: \(url.path)"
    )
    let items = Dictionary(
        uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") }
    )
    assert(items["key"] == nil, "Live URL must not carry the key, got \(items)")
    assert(!url.absoluteString.contains("gemini-test-key"), "Live URL must not contain the key value")
    assert(
        request.value(forHTTPHeaderField: "x-goog-api-key") == "gemini-test-key",
        "Live must carry the trimmed key header like batch"
    )
    assert((request.httpMethod ?? "GET") == "GET", "WebSocket upgrade must be a GET, got \(request.httpMethod ?? "nil")")

    // The live model is distinct from the batch model and never leaks the
    // other way: a custom batch model choice does not change the live
    // default, and the batch endpoint still targets the batch model.
    let (defaultLiveEngine, _) = makeGeminiFixtureEngine(transport: transport, batchModel: "custom-batch-model")
    assert(
        defaultLiveEngine.config.liveModel == "gemini-transcribe-live-1",
        "Custom batch model must not overwrite the distinct live default, got [\(defaultLiveEngine.config.liveModel)]"
    )
    assert(defaultLiveEngine.config.model == "custom-batch-model")
    let batchRequest = try! defaultLiveEngine.buildRequest(audioData: Data([0x52, 0x49]), language: nil, prompt: nil)
    assert(
        batchRequest.url?.absoluteString.contains("models/custom-batch-model:generateContent") == true,
        "Batch path must keep targeting the batch model"
    )
}

private func testGeminiLiveMissingKey() async throws {
    let transport = GeminiFakeTransport(opened: true)
    let (engine, factory) = makeGeminiFixtureEngine(transport: transport, apiKey: nil)

    var thrown: Error?
    do { _ = try engine.buildLiveRequest(language: nil) }
    catch { thrown = error }
    if let sttError = thrown as? STTError, case .httpError(let status, _) = sttError {
        assert(status == 401, "Missing live key must be HTTP 401 like batch, got \(status)")
    } else {
        assertionFailure("Missing live key must throw STTError.httpError(401), got \(String(describing: thrown))")
    }

    // Session creation fails the same way, before any connection attempt:
    // the coordinator's existing live-error path falls back to batch.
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
    let (blankEngine, blankFactory) = makeGeminiFixtureEngine(transport: transport, apiKey: "   ")
    var blankThrown: Error?
    do { _ = try await blankEngine.makeLiveStreamSession(language: "id") }
    catch { blankThrown = error }
    assert(blankThrown != nil, "Whitespace-only key must fail session creation")
    assert(blankFactory.requests.isEmpty, "No transport may be created for a blank key")
}

// MARK: - Session setup gating

private func testGeminiLivePreOpenBuffering() async throws {
    let (session, transport, _, _) = try await makeGeminiSession(opened: false)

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
    assert(transport.sentMessages.isEmpty, "No setup or audio may be sent before the socket opens, got \(transport.sentMessages)")

    transport.open()
    // Setup-gated: opening alone is not enough — the buffered audio
    // still waits for the server's `setupComplete` acknowledgement.
    try? await Task.sleep(nanoseconds: 100_000_000)
    assert(!finished.value, "Process must not return before setupComplete arrives")
    transport.deliver(geminiSetupCompleteMessage)
    let result = await processTask.value
    guard case .success = result else {
        assertionFailure("Pre-open chunk must succeed after open, got \(result)")
        return
    }

    // Wire order after open: session setup, manual activity-start, then
    // the buffered audio — audio never precedes session setup.
    let sent = transport.sentMessages
    assert(sent.count == 3, "After open expect setup + activityStart + one audio frame, got \(sent)")

    let setup = geminiJSONDict(sent[0])
    let setupBody = geminiNested(setup, ["setup"]) as? [String: Any]
    assert(setupBody != nil, "First message must be the session setup, got \(sent[0])")
    assert(
        (setupBody?["model"] as? String) == "models/gemini-transcribe-live-1",
        "Setup must name the distinct live model, got \(String(describing: setupBody?["model"]))"
    )
    let generationConfig = setupBody?["generationConfig"] as? [String: Any]
    assert(
        (generationConfig?["responseModalities"] as? [String]) == ["TEXT"],
        "Setup must request TEXT response modality, got \(String(describing: generationConfig))"
    )
    let transcriptionConfig = setupBody?["inputAudioTranscription"] as? [String: Any]
    assert(transcriptionConfig != nil, "Setup must enable input audio transcription")
    assert(
        (transcriptionConfig?["mode"] as? String) == "VERBATIM",
        "Setup must pin VERBATIM so finals append per segment (SMART returns cumulative text), got \(String(describing: transcriptionConfig))"
    )
    assert(
        transcriptionConfig?["languageCodes"] == nil,
        "No configured language must omit languageCodes (auto-detect), got \(String(describing: transcriptionConfig))"
    )
    let vadConfig = geminiNested(setup, ["setup", "realtimeInputConfig", "automaticActivityDetection"]) as? [String: Any]
    assert(
        (vadConfig?["disabled"] as? Bool) == true,
        "Automatic activity detection must be disabled for manual VAD, got \(String(describing: vadConfig))"
    )

    assert(sent[1] == expectedActivityStartMessage, "Second message must be manual activityStart, got \(sent[1])")

    let payloads = geminiAudioPayloads(sent)
    assert(payloads.count == 1, "Buffered chunk must send exactly one audio frame, got \(payloads)")
    assert(payloads.first?.mime == "audio/pcm;rate=16000", "Audio MIME must be audio/pcm;rate=16000, got \(payloads.first?.mime ?? "nil")")
    let expectedBase64 = PCM16Converter.pcm16Data(from: chunk).base64EncodedString()
    assert(payloads.first?.data == expectedBase64, "Audio payload must be the PCM16 conversion of the chunk")

    await stopGeminiSession(session, transport: transport)
}

private func testGeminiLiveSetupMessageCustomModelAndLanguage() {
    let transport = GeminiFakeTransport(opened: true)
    let (engine, _) = makeGeminiFixtureEngine(
        transport: transport,
        batchModel: "my-custom-batch",
        liveModel: "my-custom-live"
    )

    let message = try! engine.buildSessionSetupMessage(language: "id")
    let setup = geminiJSONDict(message)
    let setupBody = geminiNested(setup, ["setup"]) as? [String: Any]
    assert(
        (setupBody?["model"] as? String) == "models/my-custom-live",
        "Stored live-model override must be recorded in setup, got \(String(describing: setupBody?["model"]))"
    )
    let transcriptionConfig = setupBody?["inputAudioTranscription"] as? [String: Any]
    assert(
        (transcriptionConfig?["languageCodes"] as? [String]) == ["id-ID"],
        "Configured Indonesian must map to id-ID like batch, got \(String(describing: transcriptionConfig))"
    )
    // The override never disturbs the editable batch model field.
    assert(engine.config.model == "my-custom-batch", "Batch model must stay as configured")
    assert(engine.config.liveModel == "my-custom-live")

    // An already-prefixed live model is not double-prefixed.
    let (prefixedEngine, _) = makeGeminiFixtureEngine(transport: transport, liveModel: "models/already-prefixed")
    let prefixedSetup = geminiJSONDict(try! prefixedEngine.buildSessionSetupMessage(language: nil))
    let prefixedBody = geminiNested(prefixedSetup, ["setup"]) as? [String: Any]
    assert(
        (prefixedBody?["model"] as? String) == "models/already-prefixed",
        "Prefixed live model must not be double-prefixed, got \(String(describing: prefixedBody?["model"]))"
    )
}

// MARK: - Transcript mapping fixtures

private func testGeminiLiveInterimFinalNewInterim() async throws {
    let (session, transport, _, _) = try await makeGeminiSession()
    try await session.waitUntilOpen()
    _ = await gmPollUntil { transport.sentMessages.contains(expectedActivityStartMessage) }

    transport.deliver(geminiSetupCompleteMessage)
    transport.deliver(geminiInterimMessage("hel"))
    var peeked = await gmPollPeek(session) { $0.pendingText == "hel" }
    assert(peeked.pendingText == "hel", "Interim must become pending, got [\(peeked.pendingText)]")
    assert(peeked.committedDelta.isEmpty, "Interim must never commit, got [\(peeked.committedDelta)]")

    // Newer interim for the same segment replaces pending wholesale.
    transport.deliver(geminiInterimMessage("hello"))
    peeked = await gmPollPeek(session) { $0.pendingText == "hello" }
    assert(peeked.pendingText == "hello", "Newer interim must replace pending, got [\(peeked.pendingText)]")

    let step = try await session.process(chunk: [0.1, 0.2])
    assert(step.committedDelta.isEmpty, "Interim-only chunk must commit nothing, got [\(step.committedDelta)]")
    assert(step.pendingText == "hello", "Interim-only chunk must keep pending, got [\(step.pendingText)]")

    transport.deliver(geminiFinalMessage("Hello."))
    peeked = await gmPollPeek(session) { $0.committedDelta == "Hello." }
    assert(peeked.committedDelta == "Hello.", "Final must append to committed, got [\(peeked.committedDelta)]")
    assert(peeked.pendingText.isEmpty, "Final must clear the segment interim, got [\(peeked.pendingText)]")

    // Interim text for the next segment starts fresh after the final.
    transport.deliver(geminiInterimMessage("turn off"))
    peeked = await gmPollPeek(session) { $0.pendingText == "turn off" }
    assert(peeked.pendingText == "turn off", "New-segment interim must become pending, got [\(peeked.pendingText)]")
    assert(peeked.committedDelta == "Hello.", "Committed must be monotonic (never revised), got [\(peeked.committedDelta)]")

    let drained = try await session.process(chunk: [0.1])
    assert(drained.committedDelta == "Hello.", "Drained delta mismatch: [\(drained.committedDelta)]")
    assert(drained.pendingText == "turn off", "Pending mismatch: [\(drained.pendingText)]")

    await stopGeminiSession(session, transport: transport)
}

private func testGeminiLiveModelTurnAndSetupCompleteIgnored() async throws {
    let (session, transport, _, _) = try await makeGeminiSession()
    try await session.waitUntilOpen()
    _ = await gmPollUntil { transport.sentMessages.contains(expectedActivityStartMessage) }

    transport.deliver(geminiSetupCompleteMessage)
    transport.deliver(geminiFinalMessage("real dictation"))
    _ = await gmPollPeek(session) { $0.committedDelta == "real dictation" }

    // Model-turn text is the model's reply channel, never dictation text.
    transport.deliver(.string(
        "{\"serverContent\":{\"modelTurn\":{\"parts\":[{\"text\":\"IGNORED MODEL REPLY\"}]}}}"
    ))
    transport.deliver(.string(
        "{\"serverContent\":{\"outputTranscription\":{\"text\":\"IGNORED OUTPUT TRANSCRIPT\"}}}"
    ))
    transport.deliver(.string("{\"sessionResumptionUpdate\":{\"newHandle\":\"abc\"}}"))
    _ = try await session.process(chunk: [0.1])
    // Give the receive loop a moment, then assert nothing leaked.
    try? await Task.sleep(nanoseconds: 50_000_000)
    let step = try await session.process(chunk: [0.1])
    assert(step.committedDelta.isEmpty, "Model-turn/output messages must never commit, got [\(step.committedDelta)]")
    assert(step.pendingText.isEmpty, "Model-turn/output messages must never pend, got [\(step.pendingText)]")
    let peeked = await session.peekStep()
    assert(peeked.committedDelta.isEmpty && peeked.pendingText.isEmpty, "Ignored messages must leave no trace, got \(peeked)")

    await stopGeminiSession(session, transport: transport)
}

private func testGeminiLiveAudioSubdivision() async throws {
    let (session, transport, _, _) = try await makeGeminiSession()
    try await session.waitUntilOpen()
    _ = await gmPollUntil { transport.sentMessages.contains(expectedActivityStartMessage) }

    // One 1 s recorder chunk (16 000 samples) subdivides into 100 ms
    // frames of 1 600 samples per the Gemini Live chunk guidance.
    let chunk = [Float](repeating: 0.1, count: 3_200)
    _ = try await session.process(chunk: chunk)

    let payloads = geminiAudioPayloads(transport.sentMessages)
    assert(payloads.count == 2, "3 200 samples must subdivide into two 1 600-sample frames, got \(payloads.count) frames")
    assert(
        payloads.allSatisfy { $0.mime == "audio/pcm;rate=16000" },
        "Every frame must carry the PCM16 16 kHz MIME type, got \(payloads)"
    )
    var joined = Data()
    for payload in payloads {
        joined.append(Data(base64Encoded: payload.data) ?? Data())
    }
    assert(
        joined == PCM16Converter.pcm16Data(from: chunk),
        "Subdivided frames must concatenate back to the chunk's PCM16 bytes with nothing dropped"
    )

    await stopGeminiSession(session, transport: transport)
}

// MARK: - Release / close semantics

private func testGeminiLiveFinalAfterRelease() async throws {
    let (session, transport, factory, _) = try await makeGeminiSession()
    try await session.waitUntilOpen()
    _ = await gmPollUntil { transport.sentMessages.contains(expectedActivityStartMessage) }
    assert(factory.requests.count == 1, "Session must open exactly one transport")

    let chunk: [Float] = [0.1, 0.2, 0.3]
    _ = try await session.process(chunk: chunk)
    assert(
        geminiAudioPayloads(transport.sentMessages).count == 1,
        "Recorder chunk must be sent as one PCM16 audio frame"
    )

    // Release: stop() sends activityEnd then audioStreamEnd (manual VAD
    // end-of-turn), then the server flushes its final segment and signals
    // turn completion before we disconnect.
    let stopTask = Task { try await session.stop() }
    let sawStreamEnd = await gmPollUntil { transport.sentMessages.contains(expectedAudioStreamEndMessage) }
    assert(sawStreamEnd, "Release must send the audioStreamEnd signal")

    transport.deliver(geminiFinalMessage("tail words"))
    let peeked = await gmPollPeek(session) { $0.committedDelta == "tail words" }
    assert(peeked.committedDelta == "tail words", "Post-release final must be buffered for the flush, got [\(peeked.committedDelta)]")
    transport.deliver(geminiTurnCompleteMessage)

    let flushed = try await stopTask.value
    assert(flushed.committedDelta == "tail words", "Stop flush must return the drained final, got [\(flushed.committedDelta)]")

    let sent = transport.sentMessages
    let activityStarts = sent.filter { $0 == expectedActivityStartMessage }.count
    let activityEnds = sent.filter { $0 == expectedActivityEndMessage }.count
    let streamEnds = sent.filter { $0 == expectedAudioStreamEndMessage }.count
    assert(activityStarts == 1, "activityStart must be sent exactly once, got \(activityStarts)")
    assert(activityEnds == 1, "activityEnd must be sent exactly once, got \(activityEnds)")
    assert(streamEnds == 1, "audioStreamEnd must be sent exactly once, got \(streamEnds)")

    let startIndex = sent.firstIndex(of: expectedActivityStartMessage)
    let endIndex = sent.firstIndex(of: expectedActivityEndMessage)
    let streamEndIndex = sent.firstIndex(of: expectedAudioStreamEndMessage)
    assert(
        startIndex != nil && endIndex != nil && streamEndIndex != nil
            && startIndex! < endIndex! && endIndex! < streamEndIndex!,
        "Manual VAD order must be activityStart ... activityEnd, audioStreamEnd, sent=\(sent)"
    )
    // The audio frame sits between activityStart and activityEnd.
    assert(
        geminiAudioPayloads(sent).count == 1,
        "Exactly one audio frame must be sent inside the manual-VAD window"
    )

    // Idempotent: a second stop redelivers nothing.
    let again = try await session.stop()
    assert(again == LiveStreamStep.empty, "Second stop must return empty, got \(again)")
}

private func testGeminiLiveInputTranscriptionAfterTurnCompleteWithinSettle() async throws {
    let (session, transport, _, _) = try await makeGeminiSession()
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
    let sawStreamEnd = await gmPollUntil { transport.sentMessages.contains(expectedAudioStreamEndMessage) }
    assert(sawStreamEnd, "Release must send the audioStreamEnd signal")

    // turnComplete can arrive just before a delayed inputTranscription
    // final in a separate message (#76): stop must settle briefly
    // instead of completing at turnComplete and dropping the final.
    let terminalAt = Date()
    transport.deliver(geminiTurnCompleteMessage)
    try? await Task.sleep(nanoseconds: 200_000_000)
    assert(!finished.value, "Stop must not complete at turnComplete; settle window must hold it open")
    transport.deliver(geminiFinalMessage("late words"))

    let result = await stopTask.value
    guard case .success(let flushed) = result else {
        assertionFailure("Stop within settle window must succeed, got \(result)")
        return
    }
    assert(flushed.committedDelta == "late words", "Delayed inputTranscription within settle must be included, got [\(flushed.committedDelta)]")
    let elapsed = Date().timeIntervalSince(terminalAt)
    assert(elapsed >= 1.4, "Stop must complete only after the settle window, took \(elapsed)s")
}

// MARK: - Failures

private func testGeminiLiveErrorEventSurfaces() async throws {
    let (session, transport, _, _) = try await makeGeminiSession()
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])

    transport.deliver(.string("{\"error\":{\"message\":\"quota exceeded\",\"status\":\"RESOURCE_EXHAUSTED\"}}"))
    let surfaced = await gmPollProcessError(session)
    gmAssertNetworkError(surfaced, "Gemini Live error message must surface as a stream error")
}

private func testGeminiLiveMidStreamClosure() async throws {
    let (session, transport, _, _) = try await makeGeminiSession()
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])

    transport.deliver(geminiFinalMessage("before close"))
    _ = await gmPollPeek(session) { $0.committedDelta == "before close" }

    // Socket dies mid-dictation (not via our release signals): the
    // failure latches and surfaces, and stop rethrows it.
    transport.simulateServerClose()
    let surfaced = await gmPollProcessError(session)
    gmAssertNetworkError(surfaced, "Mid-stream closure must surface as a stream error")

    var stopThrown: Error?
    do { _ = try await session.stop() }
    catch { stopThrown = error }
    gmAssertNetworkError(stopThrown, "Stop after mid-stream closure must throw the latched failure")
}

private func testGeminiLiveConnectFailure() async throws {
    // Invalid-key handshake: the transport refuses to open. The session
    // must fail as a stream error (batch fallback is the coordinator's
    // existing live-error path), never crash dictation.
    let transport = GeminiFakeTransport(opened: false)
    transport.failConnect(with: STTError.networkError("WebSocket closed before opening (code 401)"))
    let (engine, factory) = makeGeminiFixtureEngine(transport: transport)

    let raw = try await engine.makeLiveStreamSession(language: nil)
    let session = raw as! PushEventLiveSession
    assert(factory.requests.count == 1, "Connect must be attempted once with the stored key")

    let surfaced = await gmPollProcessError(session)
    gmAssertNetworkError(surfaced, "Connect failure must surface as a stream error")

    var stopThrown: Error?
    do { _ = try await session.stop() }
    catch { stopThrown = error }
    gmAssertNetworkError(stopThrown, "Stop after connect failure must throw the latched failure")
}

// MARK: - Event parser (public seam)

private func testGeminiLiveEventParser() {
    let interim = try! GeminiSTTEngine.parseLiveEvent(geminiInterimMessage("hel"))
    assert(interim == .interim("hel"), "interimInputTranscription must be interim, got \(interim)")

    let final = try! GeminiSTTEngine.parseLiveEvent(geminiFinalMessage("Hello.", languageCode: "en-US"))
    assert(final == .final("Hello.", language: "en-US"), "inputTranscription must be final with language, got \(final)")

    let padded = try! GeminiSTTEngine.parseLiveEvent(geminiFinalMessage("  Hello.  "))
    assert(padded == .final("Hello."), "Transcripts must be trimmed like batch, got \(padded)")

    // Final wins when one message carries both interim and final text.
    let both = try! GeminiSTTEngine.parseLiveEvent(.string(
        "{\"serverContent\":{\"interimInputTranscription\":{\"text\":\"hel\"},\"inputTranscription\":{\"text\":\"hello\"}}}"
    ))
    assert(both == .final("hello"), "Final must win over interim in the same message, got \(both)")

    // An unset final text (server cleared the segment) is an empty final.
    let emptyFinal = try! GeminiSTTEngine.parseLiveEvent(.string(
        "{\"serverContent\":{\"inputTranscription\":{}}}"
    ))
    assert(emptyFinal == .final(""), "Unset final text must be an empty final, got \(emptyFinal)")

    let setupComplete = try! GeminiSTTEngine.parseLiveEvent(geminiSetupCompleteMessage)
    assert(setupComplete == .setupComplete, "setupComplete must emit the setup-complete signal (no text), got \(setupComplete)")

    let modelTurn = try! GeminiSTTEngine.parseLiveEvent(.string(
        "{\"serverContent\":{\"modelTurn\":{\"parts\":[{\"text\":\"model reply\"}]},\"generationComplete\":true}}"
    ))
    assert(modelTurn == .ignored, "modelTurn text must never leak into dictation, got \(modelTurn)")

    let outputTranscription = try! GeminiSTTEngine.parseLiveEvent(.string(
        "{\"serverContent\":{\"outputTranscription\":{\"text\":\"model reply\"}}}"
    ))
    assert(outputTranscription == .ignored, "outputTranscription must be ignored, got \(outputTranscription)")

    let turnCompleteOnly = try! GeminiSTTEngine.parseLiveEvent(geminiTurnCompleteMessage)
    assert(turnCompleteOnly == .ignored, "turnComplete alone carries no text, got \(turnCompleteOnly)")

    // Binary frames carrying JSON text parse the same as string frames.
    let jsonData = Data("{\"serverContent\":{\"interimInputTranscription\":{\"text\":\"bytes\"}}}".utf8)
    let fromData = try! GeminiSTTEngine.parseLiveEvent(.data(jsonData))
    assert(fromData == .interim("bytes"), "Data-framed JSON must parse, got \(fromData)")

    var malformedThrown: Error?
    do { _ = try GeminiSTTEngine.parseLiveEvent(.string("not json at all")) }
    catch { malformedThrown = error }
    if let sttError = malformedThrown as? STTError, case .decodingError = sttError {
        // expected
    } else {
        assertionFailure("Malformed JSON must throw decodingError, got \(String(describing: malformedThrown))")
    }

    var errorThrown: Error?
    do { _ = try GeminiSTTEngine.parseLiveEvent(.string("{\"error\":{\"message\":\"boom\"}}")) }
    catch { errorThrown = error }
    gmAssertNetworkError(errorThrown, "Error messages must throw a stream error")

    var stringErrorThrown: Error?
    do { _ = try GeminiSTTEngine.parseLiveEvent(.string("{\"error\":\"boom\"}")) }
    catch { stringErrorThrown = error }
    gmAssertNetworkError(stringErrorThrown, "String-form error messages must throw a stream error")

    // Terminal predicate: turn/generation completion ends the stop drain;
    // finals and setupComplete never do.
    assert(GeminiSTTEngine.isTerminalLiveEvent(geminiTurnCompleteMessage), "turnComplete must be terminal for stop drain")
    assert(
        GeminiSTTEngine.isTerminalLiveEvent(.string("{\"serverContent\":{\"generationComplete\":true}}")),
        "generationComplete must be terminal for stop drain"
    )
    assert(
        !GeminiSTTEngine.isTerminalLiveEvent(geminiFinalMessage("hello")),
        "A final alone must not end the drain (more finals may follow)"
    )
    assert(
        !GeminiSTTEngine.isTerminalLiveEvent(geminiSetupCompleteMessage),
        "setupComplete must not be terminal"
    )
    assert(
        !GeminiSTTEngine.isTerminalLiveEvent(.string("not json")),
        "Malformed messages must not be terminal"
    )
}

// MARK: - Factory defaults

private func testGeminiLiveFactoryDefaults() {
    let suite = "test.gemini.live.factory.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let secrets = InMemorySecretStore()
    defaults.set(STTProviderMode.gemini.rawValue, forKey: "stt_provider_mode")
    try! secrets.write("AIza-gemini-secret", account: "gemini_api_key")
    defaults.set("my-custom-batch", forKey: "gemini_model")

    // Absent live-model key (existing users with a custom batch model):
    // the distinct live default applies and the batch choice is intact.
    var built = DictationCoordinator.makeEngineFromPreferences(defaults: defaults, secrets: secrets) as! GeminiSTTEngine
    assert(built.config.model == "my-custom-batch", "Factory must keep the custom batch model, got [\(built.config.model)]")
    assert(
        built.config.liveModel == "gemini-transcribe-live-1",
        "Absent live-model key must default to gemini-transcribe-live-1, got [\(built.config.liveModel)]"
    )
    assert(
        DictationCoordinator.isLiveCapable(providerMode: .gemini, defaults: defaults, secrets: secrets),
        "Factory Gemini engine must be live-capable (generalized toggle gating)"
    )

    // Blank live-model key: same safe default.
    defaults.set("   ", forKey: "gemini_live_model")
    built = DictationCoordinator.makeEngineFromPreferences(defaults: defaults, secrets: secrets) as! GeminiSTTEngine
    assert(built.config.liveModel == "gemini-transcribe-live-1", "Blank live model must default")
    assert(built.config.model == "my-custom-batch", "Blank live model must not disturb the batch model")

    // Stored override passes through trimmed; batch model unchanged.
    defaults.set("  my-custom-live  ", forKey: "gemini_live_model")
    built = DictationCoordinator.makeEngineFromPreferences(defaults: defaults, secrets: secrets) as! GeminiSTTEngine
    assert(built.config.liveModel == "my-custom-live", "Stored live model must pass through trimmed, got [\(built.config.liveModel)]")
    assert(built.config.model == "my-custom-batch", "Live override must not overwrite the batch model field")

    defaults.removePersistentDomain(forName: suite)
}
