import Foundation
import AppKit
import KansoCore

// #56: Speechmatics realtime live preview/insertion fixture tests.
// Recorded Speechmatics realtime message sequences (RecognitionStarted /
// AudioAdded acks, growing AddPartialTranscript partials, AddTranscript
// finals, EndOfStream -> EndOfTranscript drain, Error) are replayed
// through a fake WebSocket transport; no network or real API keys. The
// batch jobs path stays covered by the inline tests in main.swift and is
// regression-asserted below (preview-mode paste + fallback).

func runSpeechmaticsLiveTests() async throws {
    testSpeechmaticsLiveRequestShape()
    print("✔ Speechmatics live request shape (wss route, Bearer auth) verified")
    testSpeechmaticsStartRecognitionMessage()
    print("✔ Speechmatics StartRecognition configuration (operating_point, default language en, partials on) verified")
    try await testSpeechmaticsLiveMissingAndInvalidConfig()
    print("✔ Speechmatics live missing-key/invalid-config stream errors verified")
    try await testSpeechmaticsLiveConfigBeforeAudio()
    print("✔ Speechmatics live StartRecognition-before-audio + pre-open buffering verified")
    try await testSpeechmaticsLiveCumulativePartialsReplace()
    print("✔ Speechmatics live cumulative partials replace pending verified")
    try await testSpeechmaticsLivePartialToFinalToNextSegment()
    print("✔ Speechmatics live partial-to-final-to-new-segment verified")
    try await testSpeechmaticsLiveMultipleFinalsInOrder()
    print("✔ Speechmatics live multiple finals in arrival order verified")
    try await testSpeechmaticsLiveAcksIgnored()
    print("✔ Speechmatics live acknowledgements/info ignored verified")
    try await testSpeechmaticsLiveEndOfStreamDrain()
    print("✔ Speechmatics live EndOfStream/EndOfTranscript drain verified")
    testSpeechmaticsEndOfStreamMessage()
    print("✔ Speechmatics EndOfStream last_seq_no helper verified")
    try await testSpeechmaticsLiveEndOfStreamSeqNo()
    try await testSpeechmaticsLiveEndOfStreamZeroFrames()
    print("✔ Speechmatics live session EndOfStream carries transmitted frame count verified")
    try await testSpeechmaticsLiveErrorEventSurfaces()
    print("✔ Speechmatics live Error event surfacing verified")
    try await testSpeechmaticsLiveConnectFailure()
    print("✔ Speechmatics live connect failure (invalid key) verified")
    testSpeechmaticsLiveEventParser()
    print("✔ Speechmatics live event parser verified")
    testSpeechmaticsBatchUnchanged()
    print("✔ Speechmatics batch jobs path unchanged verified")
    await testSpeechmaticsCoordinatorPreviewBatchPaste()
    print("✔ Speechmatics coordinator preview + batch paste on release verified")
    await testSpeechmaticsCoordinatorLiveInsertion()
    print("✔ Speechmatics coordinator live insertion through generalized toggle verified")
}

// MARK: - Fixtures (recorded Speechmatics realtime message shapes)

private func smPartialMessage(transcript: String) -> WebSocketMessage {
    .string(
        "{\"message\":\"AddPartialTranscript\",\"format\":\"2.0\","
            + "\"metadata\":{\"start_time\":0.0,\"end_time\":1.0,\"transcript\":\"\(transcript)\"},"
            + "\"results\":[{\"type\":\"word\",\"start_time\":0.0,\"end_time\":0.4,"
            + "\"alternatives\":[{\"content\":\"\(transcript)\",\"confidence\":0.9}]}]}"
    )
}

private func smFinalMessage(transcript: String) -> WebSocketMessage {
    .string(
        "{\"message\":\"AddTranscript\",\"format\":\"2.0\","
            + "\"metadata\":{\"start_time\":0.0,\"end_time\":1.2,\"transcript\":\"\(transcript)\"},"
            + "\"results\":[{\"type\":\"word\",\"start_time\":0.0,\"end_time\":0.4,"
            + "\"alternatives\":[{\"content\":\"\(transcript)\",\"confidence\":0.99}]}]}"
    )
}

private let smRecognitionStartedMessage = WebSocketMessage.string(
    "{\"message\":\"RecognitionStarted\",\"id\":\"sess-1\","
        + "\"language_pack_info\":{\"language_description\":\"Indonesian\",\"word_delimiter\":\" \"}}"
)

private let smAudioAddedMessage = WebSocketMessage.string(
    "{\"message\":\"AudioAdded\",\"seq_no\":1}"
)

private let smInfoMessage = WebSocketMessage.string(
    "{\"message\":\"Info\",\"type\":\"recognition_quality\",\"reason\":\"broadcast model\",\"quality\":\"broadcast\"}"
)

private let smWarningMessage = WebSocketMessage.string(
    "{\"message\":\"Warning\",\"type\":\"idle_timeout\",\"reason\":\"Session will timeout in 15m due to inactivity\"}"
)

private let smEndOfTranscriptMessage = WebSocketMessage.string("{\"message\":\"EndOfTranscript\"}")

private let smErrorMessage = WebSocketMessage.string(
    "{\"message\":\"Error\",\"type\":\"quota_exceeded\",\"reason\":\"quota exceeded\"}"
)

/// Expected EndOfStream literal for a given transmitted-frame count
/// (independent of the engine's encoder; sorted-keys JSON).
private func smExpectedEndOfStream(lastSeqNo: Int) -> WebSocketMessage {
    .string("{\"last_seq_no\":\(lastSeqNo),\"message\":\"EndOfStream\"}")
}

/// True when any sent text message is an EndOfStream (any seq no).
private func smSentContainsEndOfStream(_ transport: SpeechmaticsFakeTransport) -> Bool {
    transport.sentMessages.contains { message in
        if case .string(let text) = message { return text.contains("\"EndOfStream\"") }
        return false
    }
}

/// Parses the single sent EndOfStream message as JSON, if present.
private func smSentEndOfStreamJSON(_ transport: SpeechmaticsFakeTransport) -> [String: Any]? {
    for message in transport.sentMessages {
        guard case .string(let text) = message, text.contains("\"EndOfStream\"") else { continue }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }
    return nil
}

private func makeSpeechmaticsFixtureEngine(
    transport: SpeechmaticsFakeTransport,
    apiKey: String? = "sm-test-key",
    model: String = "enhanced",
    session: URLSession = .shared
) -> (engine: SpeechmaticsSTTEngine, factory: SpeechmaticsFakeTransportFactory) {
    let factory = SpeechmaticsFakeTransportFactory(transport: transport)
    let engine = SpeechmaticsSTTEngine(
        config: SpeechmaticsSTTConfig(
            apiKey: apiKey,
            model: model,
            pollInterval: 0.01,
            maxPollAttempts: 10
        ),
        session: session,
        transportFactory: factory
    )
    return (engine, factory)
}

private func makeSpeechmaticsSession(
    opened: Bool = true,
    language: String? = nil,
    apiKey: String? = "sm-test-key"
) async throws -> (
    bridge: PushEventLiveSession,
    transport: SpeechmaticsFakeTransport,
    factory: SpeechmaticsFakeTransportFactory,
    engine: SpeechmaticsSTTEngine
) {
    let transport = SpeechmaticsFakeTransport(opened: opened)
    let (engine, factory) = makeSpeechmaticsFixtureEngine(transport: transport, apiKey: apiKey)
    let raw = try await engine.makeLiveStreamSession(language: language)
    let bridge = raw as! PushEventLiveSession
    return (bridge, transport, factory, engine)
}

/// Drains a fixture session the way the real server would after
/// EndOfStream: deliver EndOfTranscript (the terminal message).
private func stopSpeechmaticsSession(
    _ session: PushEventLiveSession,
    transport: SpeechmaticsFakeTransport
) async {
    let task = Task { try? await session.stop() }
    _ = await smPollUntil { smSentContainsEndOfStream(transport) }
    transport.deliver(smEndOfTranscriptMessage)
    _ = await task.value
}

private func smPollPeek(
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

private func smPollUntil(_ condition: @Sendable () -> Bool) async -> Bool {
    for _ in 0..<100 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

private func smAssertNetworkError(_ error: Error?, _ message: String) {
    if let sttError = error as? STTError, case .networkError = sttError {
        return
    }
    assertionFailure("\(message) (got \(String(describing: error)))")
}

private func smAssertHTTPError(_ error: Error?, status: Int, _ message: String) {
    if let sttError = error as? STTError, case .httpError(let code, _) = sttError, code == status {
        return
    }
    assertionFailure("\(message) (got \(String(describing: error)))")
}

/// Parses the first sent text message as a JSON object (test-side
/// decoding, independent of the engine's encoder).
private func smSentJSON(_ transport: SpeechmaticsFakeTransport, index: Int = 0) -> [String: Any]? {
    let sent = transport.sentMessages
    guard sent.indices.contains(index), case .string(let text) = sent[index] else { return nil }
    return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
}

// MARK: - Fake transport (mirrors the Deepgram live fake's contract)

private final class SpeechmaticsFakeTransportFactory: WebSocketTransportFactory, @unchecked Sendable {
    let transport: SpeechmaticsFakeTransport
    private let requestsBox = LockedBox<[URLRequest]>([])

    init(transport: SpeechmaticsFakeTransport) {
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
private final class SpeechmaticsFakeTransport: WebSocketTransport, @unchecked Sendable {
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

// MARK: - Request shape / StartRecognition / config failures

private func testSpeechmaticsLiveRequestShape() {
    let transport = SpeechmaticsFakeTransport(opened: true)
    let (engine, _) = makeSpeechmaticsFixtureEngine(transport: transport)

    let request = try! engine.buildLiveRequest(language: nil)
    let url = request.url!
    assert(url.scheme == "wss", "Live endpoint must be wss://, got \(url.scheme ?? "nil")")
    assert(url.host == "global.rt.speechmatics.com", "Live host mismatch: \(url.host ?? "nil")")
    assert(url.path == "/v2", "Live path mismatch: \(url.path)")
    assert(
        request.value(forHTTPHeaderField: "Authorization") == "Bearer sm-test-key",
        "Live must use Bearer auth with the stored key like batch"
    )
    assert((request.httpMethod ?? "GET") == "GET", "WebSocket upgrade must be a GET, got \(request.httpMethod ?? "nil")")

    // Stored keys are trimmed before use, like the batch path.
    let (spacedEngine, _) = makeSpeechmaticsFixtureEngine(transport: transport, apiKey: "  sm-test-key  ")
    let spaced = try! spacedEngine.buildLiveRequest(language: nil)
    assert(spaced.value(forHTTPHeaderField: "Authorization") == "Bearer sm-test-key", "Live key must be trimmed")
}

private func testSpeechmaticsStartRecognitionMessage() {
    let transport = SpeechmaticsFakeTransport(opened: true)
    let (engine, _) = makeSpeechmaticsFixtureEngine(transport: transport)

    // Default: nil language falls back to the config default ("en") —
    // realtime enhanced needs a valid language (#74). operating_point
    // from the existing model setting, partials enabled.
    let text = try! engine.buildStartRecognitionMessage(language: nil)
    let object = try! JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
    assert(object["message"] as? String == "StartRecognition", "First message must be StartRecognition, got \(object)")
    let audioFormat = object["audio_format"] as! [String: Any]
    assert(audioFormat["type"] as? String == "raw", "Audio format must be raw, got \(audioFormat)")
    assert(audioFormat["encoding"] as? String == "pcm_s16le", "Audio encoding must be pcm_s16le, got \(audioFormat)")
    assert((audioFormat["sample_rate"] as? NSNumber)?.intValue == 16000, "Sample rate must be 16000, got \(audioFormat)")
    let transcription = object["transcription_config"] as! [String: Any]
    assert(transcription["operating_point"] as? String == "enhanced", "Operating point must come from existing model setting, got \(transcription)")
    assert((transcription["enable_partials"] as? NSNumber)?.boolValue == true, "Partials must be enabled for live preview, got \(transcription)")
    assert(transcription["language"] as? String == "en", "Nil language must fall back to default \"en\", got \(transcription)")

    // Blank supplied language also falls back to the default.
    let blankText = try! engine.buildStartRecognitionMessage(language: "   ")
    let blankObject = try! JSONSerialization.jsonObject(with: Data(blankText.utf8)) as! [String: Any]
    let blankTranscription = blankObject["transcription_config"] as! [String: Any]
    assert(blankTranscription["language"] as? String == "en", "Blank language must fall back to default \"en\", got \(blankTranscription)")

    // A configured language passes through (trimmed), like batch.
    let idText = try! engine.buildStartRecognitionMessage(language: "  id  ")
    let idObject = try! JSONSerialization.jsonObject(with: Data(idText.utf8)) as! [String: Any]
    let idTranscription = idObject["transcription_config"] as! [String: Any]
    assert(idTranscription["language"] as? String == "id", "Configured language must pass through trimmed, got \(idTranscription)")

    // #74: the config default language is normalized once, in init,
    // against the single-source defaultLiveLanguage ("en").
    assert(SpeechmaticsSTTConfig.defaultLiveLanguage == "en", "defaultLiveLanguage must be \"en\"")
    assert(
        SpeechmaticsSTTConfig(apiKey: "k", defaultLanguage: "   ").defaultLanguage == "en",
        "Blank defaultLanguage must normalize to defaultLiveLanguage"
    )
    assert(
        SpeechmaticsSTTConfig(apiKey: "k", defaultLanguage: "  id ").defaultLanguage == "id",
        "defaultLanguage must be trimmed in init"
    )

    // #74: the default language applies only where required — the
    // enhanced operating point (case-insensitive). Other operating
    // points omit the key when unspecified (auto-detect, like batch).
    let (standardEngine, _) = makeSpeechmaticsFixtureEngine(transport: transport, model: "standard")
    let standardText = try! standardEngine.buildStartRecognitionMessage(language: nil)
    let standardObject = try! JSONSerialization.jsonObject(with: Data(standardText.utf8)) as! [String: Any]
    let standardTranscription = standardObject["transcription_config"] as! [String: Any]
    assert(
        standardTranscription["language"] == nil,
        "Non-enhanced operating point with nil language must omit the language key, got \(standardTranscription)"
    )

    // Explicit language always wins, including on non-enhanced points.
    let standardIdText = try! standardEngine.buildStartRecognitionMessage(language: "id")
    let standardIdObject = try! JSONSerialization.jsonObject(with: Data(standardIdText.utf8)) as! [String: Any]
    let standardIdTranscription = standardIdObject["transcription_config"] as! [String: Any]
    assert(standardIdTranscription["language"] as? String == "id", "Explicit language must win on non-enhanced points, got \(standardIdTranscription)")

    // Enhanced matching is case-insensitive.
    let (upperEngine, _) = makeSpeechmaticsFixtureEngine(transport: transport, model: "ENHANCED")
    let upperText = try! upperEngine.buildStartRecognitionMessage(language: nil)
    let upperObject = try! JSONSerialization.jsonObject(with: Data(upperText.utf8)) as! [String: Any]
    let upperTranscription = upperObject["transcription_config"] as! [String: Any]
    assert(upperTranscription["language"] as? String == "en", "ENHANCED (any case) with nil language must default to \"en\", got \(upperTranscription)")
}

private func testSpeechmaticsLiveMissingAndInvalidConfig() async throws {
    let transport = SpeechmaticsFakeTransport(opened: true)

    // Missing key: same 401 as batch, before any connection attempt, so
    // the coordinator's live-error path falls back to batch.
    let (keyless, keylessFactory) = makeSpeechmaticsFixtureEngine(transport: transport, apiKey: nil)
    var thrown: Error?
    do { _ = try keyless.buildLiveRequest(language: nil) }
    catch { thrown = error }
    smAssertHTTPError(thrown, status: 401, "Missing live key must be HTTP 401 like batch")

    thrown = nil
    do { _ = try await keyless.makeLiveStreamSession(language: nil) }
    catch { thrown = error }
    smAssertHTTPError(thrown, status: 401, "Missing live key session must be HTTP 401")
    assert(keylessFactory.requests.isEmpty, "No transport may be created without a key")

    // Whitespace-only keys are missing keys.
    let (blank, blankFactory) = makeSpeechmaticsFixtureEngine(transport: transport, apiKey: "   ")
    thrown = nil
    do { _ = try await blank.makeLiveStreamSession(language: "id") }
    catch { thrown = error }
    smAssertHTTPError(thrown, status: 401, "Whitespace-only key must fail session creation with 401")
    assert(blankFactory.requests.isEmpty, "No transport may be created for a blank key")

    // Invalid configuration (blank model) fails the live session as a
    // stream error before connecting, without affecting the batch path.
    let (blankModel, blankModelFactory) = makeSpeechmaticsFixtureEngine(transport: transport, model: "   ")
    thrown = nil
    do { _ = try await blankModel.makeLiveStreamSession(language: nil) }
    catch { thrown = error }
    smAssertHTTPError(thrown, status: 400, "Blank live model must fail session creation with 400")
    assert(blankModelFactory.requests.isEmpty, "No transport may be created for an invalid live config")

    // Batch is unaffected by the live failures above: a keyed engine's
    // jobs request still builds exactly as before.
    let (keyed, _) = makeSpeechmaticsFixtureEngine(transport: transport)
    let batch = try! keyed.buildCreateRequest(
        audioData: Data([0x52, 0x49, 0x46, 0x46]),
        language: nil,
        prompt: nil,
        boundary: "test-boundary"
    )
    assert(batch.value(forHTTPHeaderField: "Authorization") == "Bearer sm-test-key", "Batch auth must be unchanged")
    assert(batch.url?.path == "/v2/jobs", "Batch route must be unchanged, got \(batch.url?.path ?? "nil")")
}

// MARK: - Wire ordering: StartRecognition before any audio

private func testSpeechmaticsLiveConfigBeforeAudio() async throws {
    let (session, transport, factory, _) = try await makeSpeechmaticsSession()
    try await session.waitUntilOpen()
    assert(factory.requests.count == 1, "Session must open exactly one transport")

    let chunk: [Float] = [0.1, 0.2, 0.3]
    _ = try await session.process(chunk: chunk)

    let sent = transport.sentMessages
    guard let firstMessage = sent.first, case .string(let firstText) = firstMessage else {
        assertionFailure("First sent message must be the StartRecognition text message, got \(sent)")
        return
    }
    let first = try! JSONSerialization.jsonObject(with: Data(firstText.utf8)) as! [String: Any]
    assert(first["message"] as? String == "StartRecognition", "StartRecognition must precede all audio, got \(first)")
    let expectedAudio = WebSocketMessage.data(PCM16Converter.pcm16Data(from: chunk))
    assert(sent.contains(expectedAudio), "Recorder chunk must be sent as binary PCM16 s16le")
    let audioIndex = sent.firstIndex(of: expectedAudio)
    assert(audioIndex != nil && audioIndex! > 0, "Audio must follow StartRecognition, sent=\(sent)")

    await stopSpeechmaticsSession(session, transport: transport)

    // Pre-open: audio is buffered until the socket opens, then
    // StartRecognition still precedes the buffered audio.
    let (preSession, preTransport, _, _) = try await makeSpeechmaticsSession(opened: false)
    let preChunk: [Float] = [0.5, -0.5, 0.25]
    let finished = LockedBox(false)
    let processTask = Task { () -> Result<LiveStreamStep, Error> in
        let result: Result<LiveStreamStep, Error>
        do { result = .success(try await preSession.process(chunk: preChunk)) }
        catch { result = .failure(error) }
        finished.withLock { $0 = true }
        return result
    }
    try? await Task.sleep(nanoseconds: 100_000_000)
    assert(!finished.value, "Process must not return before pre-open audio is sent")
    assert(preTransport.sentMessages.isEmpty, "No config or audio may be sent before the socket opens")

    preTransport.open()
    let result = await processTask.value
    guard case .success = result else {
        assertionFailure("Pre-open chunk must succeed after open, got \(result)")
        return
    }
    let preSent = preTransport.sentMessages
    assert(preSent.count == 2, "Buffered send must be StartRecognition + one audio frame, got \(preSent)")
    assert(smSentJSON(preTransport)?["message"] as? String == "StartRecognition", "Config must be sent first once open")
    assert(
        preSent[1] == WebSocketMessage.data(PCM16Converter.pcm16Data(from: preChunk)),
        "Buffered audio must follow the config once open, got \(preSent)"
    )

    await stopSpeechmaticsSession(preSession, transport: preTransport)
}

// MARK: - Transcript mapping fixtures

private func testSpeechmaticsLiveCumulativePartialsReplace() async throws {
    let (session, transport, _, _) = try await makeSpeechmaticsSession()
    try await session.waitUntilOpen()

    // Two partials describe the same growing segment: the second is
    // cumulative, so it replaces pending rather than appending to it.
    transport.deliver(smPartialMessage(transcript: "Turn off the li"))
    var peeked = await smPollPeek(session) { $0.pendingText == "Turn off the li" }
    assert(peeked.pendingText == "Turn off the li", "First partial must become pending, got [\(peeked.pendingText)]")
    assert(peeked.committedDelta.isEmpty, "Partials must never commit, got [\(peeked.committedDelta)]")

    transport.deliver(smPartialMessage(transcript: "Turn off the lights"))
    peeked = await smPollPeek(session) { $0.pendingText == "Turn off the lights" }
    assert(
        peeked.pendingText == "Turn off the lights",
        "Cumulative partial must replace pending (never append), got [\(peeked.pendingText)]"
    )

    let step = try await session.process(chunk: [0.1])
    assert(step.committedDelta.isEmpty, "Partial-only chunk must commit nothing, got [\(step.committedDelta)]")
    assert(step.pendingText == "Turn off the lights", "Pending mismatch: [\(step.pendingText)]")

    await stopSpeechmaticsSession(session, transport: transport)
}

private func testSpeechmaticsLivePartialToFinalToNextSegment() async throws {
    let (session, transport, _, _) = try await makeSpeechmaticsSession()
    try await session.waitUntilOpen()

    transport.deliver(smPartialMessage(transcript: "turn off the lights"))
    _ = await smPollPeek(session) { $0.pendingText == "turn off the lights" }

    transport.deliver(smFinalMessage(transcript: "Turn off the lights."))
    var peeked = await smPollPeek(session) { $0.committedDelta == "Turn off the lights." }
    assert(peeked.committedDelta == "Turn off the lights.", "Final must commit, got [\(peeked.committedDelta)]")
    assert(peeked.pendingText.isEmpty, "Final must clear the segment partial, got [\(peeked.pendingText)]")

    // The next segment's partials start fresh after the final.
    transport.deliver(smPartialMessage(transcript: "pleas"))
    peeked = await smPollPeek(session) { $0.pendingText == "pleas" }
    assert(peeked.pendingText == "pleas", "Next-segment partial must become pending, got [\(peeked.pendingText)]")
    assert(peeked.committedDelta == "Turn off the lights.", "Committed must be monotonic (never revised), got [\(peeked.committedDelta)]")

    let step = try await session.process(chunk: [0.1])
    assert(step.committedDelta == "Turn off the lights.", "Drained delta mismatch: [\(step.committedDelta)]")
    assert(step.pendingText == "pleas", "Pending mismatch: [\(step.pendingText)]")

    await stopSpeechmaticsSession(session, transport: transport)
}

private func testSpeechmaticsLiveMultipleFinalsInOrder() async throws {
    let (session, transport, _, _) = try await makeSpeechmaticsSession()
    try await session.waitUntilOpen()

    transport.deliver(smFinalMessage(transcript: "one"))
    transport.deliver(smFinalMessage(transcript: "two"))
    transport.deliver(smFinalMessage(transcript: " three."))
    let peeked = await smPollPeek(session) { $0.committedDelta == "one two three." }
    assert(peeked.committedDelta == "one two three.", "Finals must commit in arrival order, got [\(peeked.committedDelta)]")

    let step = try await session.process(chunk: [0.1])
    assert(step.committedDelta == "one two three.", "Multiple finals must drain as one delta, got [\(step.committedDelta)]")

    // Draining is destructive: finals are delivered exactly once.
    let next = try await session.process(chunk: [0.1])
    assert(next.committedDelta.isEmpty, "Finals must not repeat on the next chunk, got [\(next.committedDelta)]")

    await stopSpeechmaticsSession(session, transport: transport)
}

private func testSpeechmaticsLiveAcksIgnored() async throws {
    let (session, transport, _, _) = try await makeSpeechmaticsSession()
    try await session.waitUntilOpen()

    // Acknowledgements and informational messages carry no text and
    // must never surface as dictation errors or transcript text.
    transport.deliver(smRecognitionStartedMessage)
    transport.deliver(smAudioAddedMessage)
    transport.deliver(smInfoMessage)
    transport.deliver(smWarningMessage)
    transport.deliver(.string("{\"message\":\"EndOfUtterance\",\"metadata\":{\"start_time\":1.0,\"end_time\":1.0}}"))
    transport.deliver(.string("{\"message\":\"SomethingNew\",\"payload\":42}"))

    let step = try await session.process(chunk: [0.1])
    assert(step == LiveStreamStep.empty, "Acks/info must not affect the step, got \(step)")

    await stopSpeechmaticsSession(session, transport: transport)
}

// MARK: - Release / drain semantics

private func testSpeechmaticsLiveEndOfStreamDrain() async throws {
    let (session, transport, factory, _) = try await makeSpeechmaticsSession()
    try await session.waitUntilOpen()
    assert(factory.requests.count == 1, "Session must open exactly one transport")

    let chunk: [Float] = [0.1, 0.2, 0.3]
    _ = try await session.process(chunk: chunk)
    let expectedAudio = WebSocketMessage.data(PCM16Converter.pcm16Data(from: chunk))
    assert(transport.sentMessages.contains(expectedAudio), "Recorder chunk must be sent as binary PCM16 s16le")

    // Release: stop() sends EndOfStream, the server flushes its final,
    // then sends EndOfTranscript — the drain completes on that terminal
    // message (no socket close needed).
    // One small chunk = one transmitted binary frame, so seq no is 1.
    let expectedEndOfStream = smExpectedEndOfStream(lastSeqNo: 1)
    let stopTask = Task { try await session.stop() }
    let sawEndOfStream = await smPollUntil { transport.sentMessages.contains(expectedEndOfStream) }
    assert(sawEndOfStream, "Release must send EndOfStream with last_seq_no 1, got \(transport.sentMessages)")

    transport.deliver(smFinalMessage(transcript: "tail words"))
    _ = await smPollPeek(session) { $0.committedDelta == "tail words" }
    transport.deliver(smEndOfTranscriptMessage)

    let flushed = try await stopTask.value
    assert(flushed.committedDelta == "tail words", "Flush must return the drained final, got [\(flushed.committedDelta)]")

    let sent = transport.sentMessages
    let endCount = sent.filter { $0 == expectedEndOfStream }.count
    assert(endCount == 1, "EndOfStream must be sent exactly once, got \(endCount)")
    let audioIndex = sent.firstIndex(of: expectedAudio)
    let endIndex = sent.firstIndex(of: expectedEndOfStream)
    assert(
        audioIndex != nil && endIndex != nil && audioIndex! < endIndex!,
        "Audio must precede EndOfStream, sent=\(sent)"
    )

    // Idempotent: a second stop redelivers nothing.
    let again = try await session.stop()
    assert(again == LiveStreamStep.empty, "Second stop must return empty, got \(again)")
}

private func testSpeechmaticsEndOfStreamMessage() {
    // #74: the legacy static form (no seq) is restored as public API;
    // the seq-carrying form remains the used live path.
    assert(
        SpeechmaticsSTTEngine.endOfStreamMessage == "{\"message\":\"EndOfStream\"}",
        "Legacy static EndOfStream form mismatch: \(SpeechmaticsSTTEngine.endOfStreamMessage)"
    )
    // Zero transmitted frames -> last_seq_no 0 (sorted-keys literal).
    assert(
        SpeechmaticsSTTEngine.makeEndOfStreamMessage(lastSeqNo: 0) == "{\"last_seq_no\":0,\"message\":\"EndOfStream\"}",
        "Zero-frame EndOfStream mismatch: \(SpeechmaticsSTTEngine.makeEndOfStreamMessage(lastSeqNo: 0))"
    )
    let five = SpeechmaticsSTTEngine.makeEndOfStreamMessage(lastSeqNo: 5)
    let object = try! JSONSerialization.jsonObject(with: Data(five.utf8)) as! [String: Any]
    assert(object["message"] as? String == "EndOfStream", "EndOfStream message field mismatch: \(object)")
    assert((object["last_seq_no"] as? NSNumber)?.intValue == 5, "EndOfStream last_seq_no must be 5, got \(object)")
}

private func testSpeechmaticsLiveEndOfStreamSeqNo() async throws {
    let (session, transport, _, _) = try await makeSpeechmaticsSession()
    try await session.waitUntilOpen()

    // 16_001 samples subdivides into 2 frames (16_000 + 1) at the
    // session's 16k frame size; plus one small chunk = 3 frames total.
    // Each transmitted binary frame must count toward last_seq_no.
    _ = try await session.process(chunk: Array(repeating: 0.1, count: 16_001))
    _ = try await session.process(chunk: [0.1])
    let audioFrameCount = transport.sentMessages.filter { if case .data = $0 { return true }; return false }.count
    assert(audioFrameCount == 3, "Expected 3 transmitted binary audio frames, got \(audioFrameCount) sent=\(transport.sentMessages.count)")

    let stopTask = Task { try await session.stop() }
    let sawEndOfStream = await smPollUntil { smSentContainsEndOfStream(transport) }
    assert(sawEndOfStream, "Release must send EndOfStream, got \(transport.sentMessages)")
    transport.deliver(smEndOfTranscriptMessage)
    _ = try await stopTask.value

    let endOfStream = smSentEndOfStreamJSON(transport)
    assert(endOfStream != nil, "EndOfStream must be sent text JSON, got \(transport.sentMessages)")
    assert(endOfStream?["message"] as? String == "EndOfStream", "EndOfStream message mismatch: \(String(describing: endOfStream))")
    assert(
        (endOfStream?["last_seq_no"] as? NSNumber)?.intValue == 3,
        "EndOfStream last_seq_no must equal transmitted frame count 3, got \(String(describing: endOfStream))"
    )
}

private func testSpeechmaticsLiveEndOfStreamZeroFrames() async throws {
    let (session, transport, _, _) = try await makeSpeechmaticsSession()
    try await session.waitUntilOpen()

    let stopTask = Task { try await session.stop() }
    let sawEndOfStream = await smPollUntil { smSentContainsEndOfStream(transport) }
    assert(sawEndOfStream, "Release with zero frames must send EndOfStream, got \(transport.sentMessages)")
    transport.deliver(smEndOfTranscriptMessage)
    _ = try await stopTask.value

    let endOfStream = smSentEndOfStreamJSON(transport)
    assert(endOfStream?["message"] as? String == "EndOfStream", "EndOfStream message mismatch: \(String(describing: endOfStream))")
    assert(
        (endOfStream?["last_seq_no"] as? NSNumber)?.intValue == 0,
        "EndOfStream last_seq_no must be 0 when no frames were sent, got \(String(describing: endOfStream))"
    )
}

// MARK: - Failures

private func testSpeechmaticsLiveErrorEventSurfaces() async throws {
    let (session, transport, _, _) = try await makeSpeechmaticsSession()
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])

    transport.deliver(smErrorMessage)
    var surfaced: Error?
    for _ in 0..<100 {
        do { _ = try await session.process(chunk: [0.1]) }
        catch { surfaced = error; break }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    smAssertNetworkError(surfaced, "Speechmatics Error event must surface as a stream error")
}

private func testSpeechmaticsLiveConnectFailure() async throws {
    // Invalid-key handshake: the transport refuses to open. The session
    // must fail as a stream error (batch fallback is the coordinator's
    // existing live-error path), never crash dictation.
    let transport = SpeechmaticsFakeTransport(opened: false)
    transport.failConnect(with: STTError.networkError("WebSocket closed before opening (code 401)"))
    let (engine, factory) = makeSpeechmaticsFixtureEngine(transport: transport)
    assert(engine.config.apiKey == "sm-test-key")

    let raw = try await engine.makeLiveStreamSession(language: nil)
    let session = raw as! PushEventLiveSession
    assert(factory.requests.count == 1, "Connect must be attempted once with the stored key")

    var surfaced: Error?
    for _ in 0..<100 {
        do { _ = try await session.process(chunk: [0.1]) }
        catch { surfaced = error; break }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    smAssertNetworkError(surfaced, "Connect failure must surface as a stream error")

    var stopThrown: Error?
    do { _ = try await session.stop() }
    catch { stopThrown = error }
    smAssertNetworkError(stopThrown, "Stop after connect failure must throw the latched failure")
}

// MARK: - Event parser (public seam)

private func testSpeechmaticsLiveEventParser() {
    let partial = try! SpeechmaticsSTTEngine.parseLiveEvent(smPartialMessage(transcript: "hello wor"))
    assert(partial == .interim("hello wor"), "AddPartialTranscript must be interim, got \(partial)")

    let final = try! SpeechmaticsSTTEngine.parseLiveEvent(smFinalMessage(transcript: "Hello world."))
    assert(final == .final("Hello world."), "AddTranscript must be final, got \(final)")

    let padded = try! SpeechmaticsSTTEngine.parseLiveEvent(smFinalMessage(transcript: "  padded  "))
    assert(padded == .final("padded"), "Transcripts must be trimmed like batch, got \(padded)")

    // Acknowledgements, info/warning, utterance markers: ignored.
    for ack in [
        smRecognitionStartedMessage,
        smAudioAddedMessage,
        smInfoMessage,
        smWarningMessage,
        smEndOfTranscriptMessage,
        .string("{\"message\":\"SomethingNew\",\"payload\":42}"),
    ] {
        let parsed = try! SpeechmaticsSTTEngine.parseLiveEvent(ack)
        assert(parsed == .ignored, "Ack/info message must be ignored, got \(parsed) for \(ack)")
    }

    // Binary frames carrying JSON text parse the same as string frames.
    let jsonData = Data("{\"message\":\"AddTranscript\",\"metadata\":{\"transcript\":\"bytes\"}}".utf8)
    let fromData = try! SpeechmaticsSTTEngine.parseLiveEvent(.data(jsonData))
    assert(fromData == .final("bytes"), "Data-framed JSON must parse, got \(fromData)")

    // Terminal predicate: only EndOfTranscript, even inside data frames.
    assert(SpeechmaticsSTTEngine.isTerminalLiveEvent(smEndOfTranscriptMessage), "EndOfTranscript must be terminal")
    assert(
        SpeechmaticsSTTEngine.isTerminalLiveEvent(.data(Data("{\"message\":\"EndOfTranscript\"}".utf8))),
        "Data-framed EndOfTranscript must be terminal"
    )
    assert(
        !SpeechmaticsSTTEngine.isTerminalLiveEvent(smFinalMessage(transcript: "EndOfTranscript")),
        "A final whose text mentions EndOfTranscript must not be terminal"
    )
    assert(!SpeechmaticsSTTEngine.isTerminalLiveEvent(.string("not json")), "Malformed input must not be terminal")

    var malformedThrown: Error?
    do { _ = try SpeechmaticsSTTEngine.parseLiveEvent(.string("not json at all")) }
    catch { malformedThrown = error }
    if let sttError = malformedThrown as? STTError, case .decodingError = sttError {
        // expected
    } else {
        assertionFailure("Malformed JSON must throw decodingError, got \(String(describing: malformedThrown))")
    }

    var missingTranscriptThrown: Error?
    do {
        _ = try SpeechmaticsSTTEngine.parseLiveEvent(
            .string("{\"message\":\"AddTranscript\",\"metadata\":{},\"results\":[]}")
        )
    } catch { missingTranscriptThrown = error }
    if let sttError = missingTranscriptThrown as? STTError, case .decodingError = sttError {
        // expected
    } else {
        assertionFailure("AddTranscript without metadata.transcript must throw decodingError, got \(String(describing: missingTranscriptThrown))")
    }

    var errorThrown: Error?
    do { _ = try SpeechmaticsSTTEngine.parseLiveEvent(smErrorMessage) }
    catch { errorThrown = error }
    smAssertNetworkError(errorThrown, "Error messages must throw a stream error")
}

// MARK: - Batch regression

private func testSpeechmaticsBatchUnchanged() {
    let engine = SpeechmaticsSTTEngine(config: SpeechmaticsSTTConfig(apiKey: "sm-test-key", model: "enhanced"))
    assert(engine.identifier == "speechmatics.enhanced", "Batch identifier must be unchanged")
    assert(engine.isLocal == false, "Speechmatics must remain remote")
    assert(
        DictationCoordinator.isLiveCapable(engine),
        "Speechmatics must be live-capable since #56 (generalized toggle applies)"
    )

    let audio = Data([0x52, 0x49, 0x46, 0x46, 0x00, 0x01])
    let request = try! engine.buildCreateRequest(audioData: audio, language: "id", prompt: "Kanso", boundary: "test-boundary")
    assert(request.url?.path == "/v2/jobs", "Batch must remain the jobs route, got \(request.url?.path ?? "nil")")
    assert(request.value(forHTTPHeaderField: "Authorization") == "Bearer sm-test-key")
}

// MARK: - Coordinator level: preview batch paste + live insertion

/// Minimal chunk recorder (mirrors CoordinatorPipelineTests' mock shape).
private final class SpeechmaticsChunkRecorder: ChunkedAudioRecordingService, @unchecked Sendable {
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
private func smCoordinatorPollUntil(_ condition: () -> Bool) async {
    var waits = 0
    while waits < 200 && !condition() {
        try? await Task.sleep(nanoseconds: 20_000_000)
        waits += 1
    }
}

/// Pushes more chunks while polling: a delivered event is only drained
/// by the bridge on the next `process`, and the receive loop may ingest
/// it after an immediately-following chunk — repeated chunks make the
/// coordinator-level assertions deterministic without changing semantics.
@MainActor
private func smPushChunksUntil(recorder: SpeechmaticsChunkRecorder, _ condition: () -> Bool) async {
    for _ in 0..<200 {
        if condition() { return }
        recorder.pushChunk([0.1])
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
}

@MainActor
private func makeSpeechmaticsCoordinator(
    recorder: SpeechmaticsChunkRecorder,
    engine: SpeechmaticsSTTEngine,
    pasteboard: NSPasteboard,
    frontmost: LockedBox<pid_t?>
) -> (coordinator: DictationCoordinator, historyStore: HistoryStore, cleanup: () -> Void) {
    let injector = TextInjector(restoreDelayMs: 0, pasteboard: pasteboard, frontmostPIDProvider: { frontmost.value })
    let tempHistoryURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("test_speechmatics_history_\(UUID().uuidString).json")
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

/// Speechmatics batch stub (create -> poll done -> transcript), shaped
/// like the inline main.swift Speechmatics tests.
private func smInstallBatchStub(transcript: String) {
    StubURLProtocol.requestHandler = { request in
        let path = request.url!.path
        if path == "/v2/jobs" {
            return (geminiHTTPResponse(url: request.url!, status: 200), Data("{\"id\":\"job1\"}".utf8))
        } else if path == "/v2/jobs/job1" {
            return (geminiHTTPResponse(url: request.url!, status: 200), Data("{\"job\":{\"id\":\"job1\",\"status\":\"done\"}}".utf8))
        } else {
            assert(path == "/v2/jobs/job1/transcript", "Transcript path mismatch: \(path)")
            return (geminiHTTPResponse(url: request.url!, status: 200), Data("{\"content\":\"\(transcript)\"}".utf8))
        }
    }
}

@MainActor
private func testSpeechmaticsCoordinatorPreviewBatchPaste() async {
    // Preview mode (generalized toggle off): HUD shows realtime
    // partials/finals, but the release paste is the unchanged batch
    // jobs transcript.
    let transport = SpeechmaticsFakeTransport(opened: true)
    let (engine, _) = makeSpeechmaticsFixtureEngine(
        transport: transport,
        session: makeGeminiStubSession()
    )
    let pasteboard = NSPasteboard.withUniqueName()
    pasteboard.clearContents()
    pasteboard.setString("ORIGINAL", forType: .string)
    let frontmost = LockedBox<pid_t?>(100)
    let recorder = SpeechmaticsChunkRecorder(stubbedDuration: 3.0)
    let (coordinator, historyStore, cleanup) = makeSpeechmaticsCoordinator(
        recorder: recorder, engine: engine, pasteboard: pasteboard, frontmost: frontmost
    )
    defer { cleanup() }
    coordinator.liveInsertionEnabled = false

    StubURLProtocol.requestCount = 0
    smInstallBatchStub(transcript: "Batch paste words.")

    coordinator.startDictation()
    assert(coordinator.state == .recording)

    recorder.pushChunk([0.1])
    transport.deliver(smPartialMessage(transcript: "turn off the li"))
    await smPushChunksUntil(recorder: recorder) { coordinator.livePendingText == "turn off the li" }
    assert(coordinator.livePendingText == "turn off the li", "Growing partial must preview, got [\(coordinator.livePendingText)]")

    transport.deliver(smPartialMessage(transcript: "turn off the lights"))
    await smPushChunksUntil(recorder: recorder) { coordinator.livePendingText == "turn off the lights" }
    assert(
        coordinator.livePendingText == "turn off the lights",
        "Cumulative partial must replace preview pending, got [\(coordinator.livePendingText)]"
    )

    transport.deliver(smFinalMessage(transcript: "Turn off the lights."))
    await smPushChunksUntil(recorder: recorder) { coordinator.liveCommittedText == "Turn off the lights." }
    assert(coordinator.liveCommittedText == "Turn off the lights.", "Final must preview committed, got [\(coordinator.liveCommittedText)]")
    assert(pasteboard.string(forType: .string) == "ORIGINAL", "Preview mode must never insert into the target app")

    coordinator.stopDictation()
    _ = await smPollUntil { smSentContainsEndOfStream(transport) }
    transport.deliver(smFinalMessage(transcript: " Thank you."))
    transport.deliver(smEndOfTranscriptMessage)
    await smCoordinatorPollUntil { coordinator.state == .idle }

    assert(coordinator.state == .idle, "Preview cycle should finish at .idle, got \(coordinator.state)")
    assert(
        coordinator.lastTranscribedText == "Batch paste words.",
        "Preview-mode paste must be the batch jobs text, got [\(coordinator.lastTranscribedText)]"
    )
    assert(historyStore.records.count == 1, "Exactly one history record expected")
    assert(historyStore.records.first?.text == "Batch paste words.", "History must hold the batch text")
    assert(historyStore.records.first?.isIncomplete == false, "Batch fallback success must not be incomplete")
    assert(StubURLProtocol.requestCount == 3, "Exactly create+poll+transcript batch calls expected, got \(StubURLProtocol.requestCount)")
    assert(
        smSentJSON(transport)?["message"] as? String == "StartRecognition",
        "Live session must send StartRecognition before audio"
    )
}

@MainActor
private func testSpeechmaticsCoordinatorLiveInsertion() async {
    // Insertion mode (generalized toggle on): only finals paste at the
    // cursor, partials never insert, and no batch paste runs.
    let transport = SpeechmaticsFakeTransport(opened: true)
    let (engine, _) = makeSpeechmaticsFixtureEngine(
        transport: transport,
        session: makeGeminiStubSession()
    )
    let pasteboard = NSPasteboard.withUniqueName()
    pasteboard.clearContents()
    pasteboard.setString("ORIGINAL", forType: .string)
    let frontmost = LockedBox<pid_t?>(100)
    let recorder = SpeechmaticsChunkRecorder(stubbedDuration: 3.0)
    let (coordinator, historyStore, cleanup) = makeSpeechmaticsCoordinator(
        recorder: recorder, engine: engine, pasteboard: pasteboard, frontmost: frontmost
    )
    defer { cleanup() }
    coordinator.liveInsertionEnabled = true

    StubURLProtocol.requestCount = 0
    smInstallBatchStub(transcript: "must not be pasted")

    coordinator.startDictation()
    assert(coordinator.state == .recording)

    recorder.pushChunk([0.1])
    transport.deliver(smPartialMessage(transcript: "turn off the li"))
    await smPushChunksUntil(recorder: recorder) { coordinator.livePendingText == "turn off the li" }
    assert(coordinator.liveInsertedText.isEmpty, "Pending partial must never be inserted")
    assert(pasteboard.string(forType: .string) == "ORIGINAL", "Clipboard untouched until first final")

    transport.deliver(smFinalMessage(transcript: "Turn off the lights."))
    await smPushChunksUntil(recorder: recorder) { coordinator.liveInsertedText == "Turn off the lights." }
    assert(
        pasteboard.string(forType: .string) == "Turn off the lights.",
        "First final must be staged at the cursor, got '\(pasteboard.string(forType: .string) ?? "nil")'"
    )

    transport.deliver(smFinalMessage(transcript: " Thank you."))
    await smPushChunksUntil(recorder: recorder) { coordinator.liveInsertedText == "Turn off the lights. Thank you." }
    assert(
        coordinator.liveInsertedText == "Turn off the lights. Thank you.",
        "Second final must append in order, got [\(coordinator.liveInsertedText)]"
    )

    coordinator.stopDictation()
    _ = await smPollUntil { smSentContainsEndOfStream(transport) }
    transport.deliver(smFinalMessage(transcript: " Please."))
    transport.deliver(smEndOfTranscriptMessage)
    await smCoordinatorPollUntil { coordinator.state == .idle }

    assert(coordinator.state == .idle, "Insertion cycle should finish at .idle, got \(coordinator.state)")
    assert(
        coordinator.lastTranscribedText == "Turn off the lights. Thank you. Please.",
        "History text must be the joined realtime finals, got [\(coordinator.lastTranscribedText)]"
    )
    assert(historyStore.records.count == 1, "Exactly one history record expected")
    assert(historyStore.records.first?.text == "Turn off the lights. Thank you. Please.")
    assert(historyStore.records.first?.isIncomplete == false, "Successful insertion must not be flagged incomplete")
    assert(pasteboard.string(forType: .string) == "ORIGINAL", "Clipboard must be restored after final flush")
    assert(StubURLProtocol.requestCount == 0, "Insertion mode must never paste via batch, got \(StubURLProtocol.requestCount) calls")
}
