import Foundation
import AppKit
import KansoCore

// #59: OpenAI Realtime transcription live preview/insertion fixture
// tests. Recorded OpenAI Realtime event sequences (transcription
// deltas, per-item completed transcripts, errors) are replayed
// through a fake WebSocket transport; no network or real API keys.
//
// Locked behaviour under test: live capability is conditional on the
// configured endpoint being OpenAI's AND the configured model being
// a realtime-capable transcription model (the factory-built engine
// conforms to LiveStreamingEngine only then; every other
// OpenAI-compatible endpoint/model stays batch-only). Deltas
// accumulate as pending for the current item and are never
// committed; the completed item's transcript is authoritative and
// the only committed text. Turn detection is manual: on release the
// audio buffer is committed and the completed event is awaited.

func runOpenAIRealtimeLiveTests() async throws {
    testOpenAIRealtimeQualification()
    print("✔ OpenAI realtime endpoint+model qualification matrix verified")
    testOpenAIRealtimeFactoryGating()
    print("✔ OpenAI realtime factory gating (OpenAI vs Groq/presets) verified")
    testOpenAIRealtimeRequestShape()
    print("✔ OpenAI realtime request shape (endpoint derivation, Bearer auth) verified")
    try await testOpenAIRealtimeMissingKey()
    print("✔ OpenAI realtime missing-key stream error verified")
    try await testOpenAIRealtimeUnsupportedCombination()
    print("✔ OpenAI realtime unsupported endpoint/model typed error verified")
    try await testOpenAIRealtimeSessionUpdateBeforeAudio()
    print("✔ OpenAI realtime session.update precedes base64 PCM16 appends verified")
    try await testOpenAIRealtimeDeltaCompletedMapping()
    print("✔ OpenAI realtime delta->pending / completed->commit mapping verified")
    try await testOpenAIRealtimePreOpenBuffering()
    print("✔ OpenAI realtime pre-open audio buffering verified")
    try await testOpenAIRealtimeErrorFailedCloseSequences()
    print("✔ OpenAI realtime error/failed/close sequences verified")
    testOpenAIRealtimeEventParser()
    print("✔ OpenAI realtime event parser verified")
    testOpenAIRealtimeUpsampling()
    print("✔ OpenAI realtime 16kHz->24kHz PCM upsampling verified")
    testOpenAIRealtimeBatchUnchanged()
    print("✔ OpenAI-compatible batch path unchanged for qualifying and non-qualifying configs verified")
    testOpenAIRealtimeBatchFallbackModel()
    print("✔ OpenAI realtime qualifying batch fallback (gpt-4o-mini-transcribe + json, live model preserved) verified")
    await testOpenAIRealtimeCoordinatorPreview()
    print("✔ OpenAI realtime coordinator preview (batch paste on release) verified")
    await testOpenAIRealtimeCoordinatorInsertion()
    print("✔ OpenAI realtime coordinator live insertion (completed transcript authoritative) verified")
}

// MARK: - Fixtures (recorded OpenAI Realtime server events)

private func oaiDeltaMessage(itemID: String = "item_1", delta: String) -> WebSocketMessage {
    .string("{\"type\":\"conversation.item.input_audio_transcription.delta\",\"item_id\":\"\(itemID)\",\"content_index\":0,\"delta\":\"\(delta)\"}")
}

private func oaiCompletedMessage(itemID: String = "item_1", transcript: String) -> WebSocketMessage {
    .string("{\"type\":\"conversation.item.input_audio_transcription.completed\",\"item_id\":\"\(itemID)\",\"content_index\":0,\"transcript\":\"\(transcript)\"}")
}

private let oaiSessionCreatedMessage = WebSocketMessage.string(
    "{\"type\":\"session.created\",\"event_id\":\"evt_1\",\"session\":{\"id\":\"sess_1\",\"type\":\"transcription\"}}"
)
private let oaiSessionUpdatedMessage = WebSocketMessage.string(
    "{\"type\":\"session.updated\",\"event_id\":\"evt_2\",\"session\":{\"id\":\"sess_1\",\"type\":\"transcription\"}}"
)
private let oaiBufferCommittedMessage = WebSocketMessage.string(
    "{\"type\":\"input_audio_buffer.committed\",\"event_id\":\"evt_3\",\"previous_item_id\":null,\"item_id\":\"item_1\"}"
)
private let oaiErrorMessage = WebSocketMessage.string(
    "{\"type\":\"error\",\"event_id\":\"evt_4\",\"error\":{\"type\":\"invalid_request_error\",\"code\":\"bad\",\"message\":\"quota exceeded\"}}"
)
private let oaiFailedMessage = WebSocketMessage.string(
    "{\"type\":\"conversation.item.input_audio_transcription.failed\",\"item_id\":\"item_1\",\"content_index\":0,\"error\":{\"type\":\"transcription_error\",\"message\":\"audio too short\"}}"
)

/// Expected commit literal (independent of the engine's constant).
private let oaiExpectedCommitMessage = WebSocketMessage.string("{\"type\":\"input_audio_buffer.commit\"}")

private func makeOpenAIFixtureEngine(
    transport: OpenAIFakeTransport,
    baseURL: String = "https://api.openai.com/v1",
    apiKey: String? = "oai-test-key",
    model: String = "gpt-4o-transcribe",
    session: URLSession = .shared
) -> (engine: OpenAIRealtimeSTTEngine, factory: OpenAIFakeTransportFactory) {
    let factory = OpenAIFakeTransportFactory(transport: transport)
    let engine = OpenAIRealtimeSTTEngine(
        config: OpenAICompatibleConfig(baseURL: URL(string: baseURL)!, apiKey: apiKey, model: model),
        session: session,
        transportFactory: factory
    )
    return (engine, factory)
}

private func makeOpenAISession(
    opened: Bool = true,
    baseURL: String = "https://api.openai.com/v1",
    model: String = "gpt-4o-transcribe"
) async throws -> (
    bridge: PushEventLiveSession,
    transport: OpenAIFakeTransport,
    factory: OpenAIFakeTransportFactory,
    engine: OpenAIRealtimeSTTEngine
) {
    let transport = OpenAIFakeTransport(opened: opened)
    let (engine, factory) = makeOpenAIFixtureEngine(transport: transport, baseURL: baseURL, model: model)
    let raw = try await engine.makeLiveStreamSession(language: nil)
    let bridge = raw as! PushEventLiveSession
    if opened {
        // The real server answers `session.update` with
        // `session.updated`; setup-gated audio waits for it (the
        // bridge latches it even if parsed before the on-open
        // send finishes).
        transport.deliver(oaiSessionUpdatedMessage)
    }
    return (bridge, transport, factory, engine)
}

/// Drains a fixture session the way the real server would after a
/// manual commit: wait for the commit signal, deliver the completed
/// event, and let the bridge finish (terminal = completed).
private func stopOpenAISession(
    _ session: PushEventLiveSession,
    transport: OpenAIFakeTransport,
    completedTranscript: String? = nil
) async {
    let task = Task { try? await session.stop() }
    _ = await oaiPollUntil { transport.sentMessages.contains(oaiExpectedCommitMessage) }
    if let completedTranscript {
        transport.deliver(oaiCompletedMessage(transcript: completedTranscript))
    }
    _ = await task.value
}

private func oaiPollPeek(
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

private func oaiPollUntil(_ condition: @Sendable () -> Bool) async -> Bool {
    for _ in 0..<100 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

private func oaiAssertHTTPError(_ error: Error?, status: Int, contains fragment: String, _ message: String) {
    if let sttError = error as? STTError, case .httpError(let code, let text) = sttError {
        assert(code == status, "\(message) (got HTTP \(code): \(text))")
        assert(text.contains(fragment), "\(message) (message [\(text)] must contain [\(fragment)])")
        return
    }
    assertionFailure("\(message) (got \(String(describing: error)))")
}

private func oaiAssertNetworkError(_ error: Error?, _ message: String) {
    if let sttError = error as? STTError, case .networkError = sttError {
        return
    }
    assertionFailure("\(message) (got \(String(describing: error)))")
}

private func oaiJSONDict(_ message: WebSocketMessage) -> [String: Any]? {
    let data: Data
    switch message {
    case .string(let text): data = Data(text.utf8)
    case .data(let bytes): data = bytes
    }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

// MARK: - Fake transport (mirrors the Deepgram/Cloudflare fakes)

private final class OpenAIFakeTransportFactory: WebSocketTransportFactory, @unchecked Sendable {
    let transport: OpenAIFakeTransport
    private let requestsBox = LockedBox<[URLRequest]>([])

    init(transport: OpenAIFakeTransport) {
        self.transport = transport
    }

    var requests: [URLRequest] { requestsBox.value }

    func makeTransport(request: URLRequest) throws -> any WebSocketTransport {
        requestsBox.withLock { $0.append(request) }
        return transport
    }
}

/// Controllable fake: `connect()` suspends until `open()` (or a
/// failure), send before open throws, `receive()` suspends until
/// `deliver(_:)`, `simulateServerClose()` mimics a server-side drop.
private final class OpenAIFakeTransport: WebSocketTransport, @unchecked Sendable {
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

// MARK: - Qualification + factory gating

private func testOpenAIRealtimeQualification() {
    let openAI = "https://api.openai.com/v1"
    // Qualifying: OpenAI endpoint + a realtime-capable transcription model.
    for model in ["gpt-live-transcribe", "gpt-transcribe", "gpt-4o-transcribe", "gpt-4o-mini-transcribe", " GPT-4O-TRANSCRIBE "] {
        assert(
            OpenAIRealtimeTranscription.qualifies(baseURL: URL(string: openAI)!, model: model),
            "OpenAI + [\(model)] must qualify for live"
        )
    }
    // OpenAI endpoint with a batch-only model: not live (batch unchanged).
    for model in ["whisper-1", "whisper-large-v3-turbo", ""] {
        assert(
            !OpenAIRealtimeTranscription.qualifies(baseURL: URL(string: openAI)!, model: model),
            "OpenAI + batch model [\(model)] must not qualify for live"
        )
    }
    // Realtime model name on a non-OpenAI endpoint: not live.
    for base in ["https://api.groq.com/openai/v1", "https://api.fireworks.ai/inference/v1",
                 "https://api.together.xyz/v1", "https://api.mistral.ai/v1",
                 "http://localhost:11434/v1"] {
        assert(
            !OpenAIRealtimeTranscription.qualifies(baseURL: URL(string: base)!, model: "gpt-4o-transcribe"),
            "[\(base)] + realtime model must not qualify for live"
        )
    }
    // Resolved session model: a capable user model wins; anything else
    // falls back to the currently recommended realtime model.
    assert(OpenAIRealtimeTranscription.resolvedTranscriptionModel("gpt-4o-mini-transcribe") == "gpt-4o-mini-transcribe")
    assert(OpenAIRealtimeTranscription.resolvedTranscriptionModel("whisper-1") == "gpt-live-transcribe")
    assert(OpenAIRealtimeTranscription.resolvedTranscriptionModel(nil) == "gpt-live-transcribe")
    assert(OpenAIRealtimeTranscription.recommendedModel == "gpt-live-transcribe")
}

private func testOpenAIRealtimeFactoryGating() {
    let suite = "test.openai.realtime.factory.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let secrets = InMemorySecretStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(STTProviderMode.remote.rawValue, forKey: "stt_provider_mode")
    try! secrets.write("oai-test-key", account: "stt_api_key")

    func build(baseURL: String, model: String) -> any SpeechToTextEngine {
        defaults.set(baseURL, forKey: "stt_base_url")
        defaults.set(model, forKey: "stt_model")
        return DictationCoordinator.makeEngineFromPreferences(defaults: defaults, secrets: secrets)
    }

    // Qualifying OpenAI config: the factory-built engine conforms to
    // LiveStreamingEngine (this is what the coordinator gates on),
    // while its batch identity stays the remote one.
    var built = build(baseURL: "https://api.openai.com/v1", model: "gpt-live-transcribe")
    assert(DictationCoordinator.isLiveCapable(built), "OpenAI + gpt-live-transcribe factory engine must be live-capable")
    assert(built is OpenAIRealtimeSTTEngine, "Qualifying config must build the live wrapper, got \(type(of: built))")
    assert(built.identifier == "remote.gpt-live-transcribe", "Live wrapper must keep the batch identifier, got \(built.identifier)")

    built = build(baseURL: "https://api.openai.com/v1/audio/transcriptions", model: "gpt-4o-mini-transcribe")
    assert(DictationCoordinator.isLiveCapable(built), "Suffix-aware OpenAI base URL must still qualify")

    // Same OpenAI endpoint, batch model: batch-only engine, unchanged.
    built = build(baseURL: "https://api.openai.com/v1", model: "whisper-1")
    assert(!DictationCoordinator.isLiveCapable(built), "OpenAI + whisper-1 must remain batch-only")
    assert(built is OpenAICompatibleSTTEngine, "Non-qualifying config must build the plain batch engine")
    assert(!(built is OpenAIRealtimeSTTEngine), "Non-qualifying config must not build the live wrapper")

    // Groq default (the app's default remote config): batch-only.
    built = build(baseURL: "https://api.groq.com/openai/v1", model: "whisper-large-v3-turbo")
    assert(!DictationCoordinator.isLiveCapable(built), "Groq default must remain batch-only")

    // A realtime model name pointed at Groq: still batch-only (the
    // endpoint half of the qualification fails).
    built = build(baseURL: "https://api.groq.com/openai/v1", model: "gpt-4o-transcribe")
    assert(!DictationCoordinator.isLiveCapable(built), "Realtime model on a non-OpenAI endpoint must remain batch-only")

    // Every one-click preset stays batch-only, exactly as today.
    for preset in STTRemotePreset.allCases {
        built = build(baseURL: preset.baseURL.absoluteString, model: preset.model)
        assert(!DictationCoordinator.isLiveCapable(built), "Preset \(preset.rawValue) must remain batch-only")
        assert(built is OpenAICompatibleSTTEngine && !(built is OpenAIRealtimeSTTEngine), "Preset \(preset.rawValue) must build the plain batch engine")
    }
}

// MARK: - Request shape / missing key / unsupported combo

private func testOpenAIRealtimeRequestShape() {
    let transport = OpenAIFakeTransport(opened: true)
    let (engine, _) = makeOpenAIFixtureEngine(transport: transport, apiKey: "  oai-test-key  ")

    let request = try! engine.buildLiveRequest(language: nil)
    let url = request.url!
    assert(url.scheme == "wss", "Live endpoint must be wss://, got \(url.scheme ?? "nil")")
    assert(url.host == "api.openai.com", "Live host mismatch: \(url.host ?? "nil")")
    assert(url.path == "/v1/realtime", "Live path must derive /realtime from the /v1 base, got \(url.path)")
    let items = Dictionary(
        uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") }
    )
    assert(items["intent"] == "transcription", "Live URL must carry the transcription intent, got \(items)")
    assert(items["model"] == nil, "Transcription intent URL must not carry a model param, got \(items)")
    assert(
        request.value(forHTTPHeaderField: "Authorization") == "Bearer oai-test-key",
        "Live must use Bearer auth with the trimmed stored key"
    )
    assert((request.httpMethod ?? "GET") == "GET", "WebSocket upgrade must be a GET, got \(request.httpMethod ?? "nil")")

    // Endpoint derivation is suffix-aware like the batch endpointURL:
    // a base URL already ending in /audio/transcriptions (or with a
    // trailing slash) derives the same Realtime endpoint.
    for base in ["https://api.openai.com/v1/audio/transcriptions", "https://api.openai.com/v1/"] {
        let (variant, _) = makeOpenAIFixtureEngine(transport: transport, baseURL: base)
        let variantURL = try! variant.buildLiveRequest(language: nil).url!
        assert(variantURL.path == "/v1/realtime", "Base [\(base)] must derive /v1/realtime, got \(variantURL.path)")
        assert(variantURL.scheme == "wss", "Base [\(base)] must derive wss, got \(variantURL.scheme ?? "nil")")
    }
}

private func testOpenAIRealtimeMissingKey() async throws {
    let transport = OpenAIFakeTransport(opened: true)
    let (engine, factory) = makeOpenAIFixtureEngine(transport: transport, apiKey: nil)

    var thrown: Error?
    do { _ = try engine.buildLiveRequest(language: nil) }
    catch { thrown = error }
    oaiAssertHTTPError(thrown, status: 401, contains: "OpenAI API key", "Missing live key must be HTTP 401")

    var sessionThrown: Error?
    do { _ = try await engine.makeLiveStreamSession(language: nil) }
    catch { sessionThrown = error }
    oaiAssertHTTPError(sessionThrown, status: 401, contains: "OpenAI API key", "Missing-key session creation must be HTTP 401")
    assert(factory.requests.isEmpty, "No transport may be created without a key")

    // Whitespace-only keys are missing keys.
    let (blankEngine, blankFactory) = makeOpenAIFixtureEngine(transport: transport, apiKey: "   ")
    thrown = nil
    do { _ = try await blankEngine.makeLiveStreamSession(language: nil) }
    catch { thrown = error }
    oaiAssertHTTPError(thrown, status: 401, contains: "OpenAI API key", "Blank live key must be HTTP 401")
    assert(blankFactory.requests.isEmpty, "No transport may be created for a blank key")
}

private func testOpenAIRealtimeUnsupportedCombination() async throws {
    // A directly-built wrapper over a non-qualifying config (the
    // factory never builds one) fails live-session creation with a
    // typed, user-understandable outcome before connecting, leaving
    // the batch engine fully functional.
    let transport = OpenAIFakeTransport(opened: true)
    let (engine, factory) = makeOpenAIFixtureEngine(
        transport: transport,
        baseURL: "https://api.groq.com/openai/v1",
        model: "whisper-large-v3-turbo"
    )

    var thrown: Error?
    do { _ = try engine.buildLiveRequest(language: nil) }
    catch { thrown = error }
    oaiAssertHTTPError(thrown, status: 400, contains: "batch-only", "Unsupported combo must be a typed 400 explaining batch-only")

    thrown = nil
    do { _ = try await engine.makeLiveStreamSession(language: nil) }
    catch { thrown = error }
    oaiAssertHTTPError(thrown, status: 400, contains: "batch-only", "Unsupported combo session must be a typed 400")
    assert(factory.requests.isEmpty, "No transport may be created for an unsupported combo")

    // Batch for the same config is untouched.
    let audio = Data([0x52, 0x49, 0x46, 0x46, 0x00, 0x01])
    let batchRequest = try! engine.buildRequest(audioData: audio, language: nil, prompt: nil)
    assert(batchRequest.url!.path == "/openai/v1/audio/transcriptions", "Batch route must be unchanged, got \(batchRequest.url!.path)")
}

// MARK: - Session wire behaviour

private func testOpenAIRealtimeSessionUpdateBeforeAudio() async throws {
    let (session, transport, _, _) = try await makeOpenAISession()
    try await session.waitUntilOpen()

    // session.update goes out on open, before any audio.
    let opened = await oaiPollUntil { !transport.sentMessages.isEmpty }
    assert(opened, "session.update must be sent on open")
    let update = oaiJSONDict(transport.sentMessages[0])
    assert(update?["type"] as? String == "session.update", "First sent message must be session.update, got \(String(describing: update))")
    let sessionConfig = update?["session"] as? [String: Any]
    assert(sessionConfig?["type"] as? String == "transcription", "Session type must be transcription, got \(String(describing: sessionConfig))")
    let input = ((sessionConfig?["audio"] as? [String: Any])?["input"] as? [String: Any])
    let format = input?["format"] as? [String: Any]
    assert(format?["type"] as? String == "audio/pcm", "Audio format must be audio/pcm, got \(String(describing: format))")
    assert((format?["rate"] as? NSNumber)?.intValue == 24000, "Audio rate must be 24000, got \(String(describing: format?["rate"]))")
    let transcription = input?["transcription"] as? [String: Any]
    assert(transcription?["model"] as? String == "gpt-4o-transcribe", "Session model must be the configured realtime model, got \(String(describing: transcription))")
    let turnDetectionIsNull = (input?["turn_detection"]).map { $0 is NSNull } ?? false
    assert(turnDetectionIsNull, "Turn detection must be explicitly null (manual commits), got \(String(describing: input?["turn_detection"]))")

    // A recorder chunk goes out as base64 PCM16 appends after it:
    // 16 kHz samples upsampled to the 24 kHz wire rate.
    let chunk: [Float] = [0.0, 0.5, -0.5, 0.25]
    _ = try await session.process(chunk: chunk)
    let appends = transport.sentMessages.compactMap { oaiJSONDict($0) }.filter { $0["type"] as? String == "input_audio_buffer.append" }
    assert(appends.count == 1, "One small chunk must produce one append, got \(appends.count)")
    let audioString = appends.first?["audio"] as? String
    let audioData = audioString.flatMap { Data(base64Encoded: $0) }
    // 4 samples at 16 kHz -> 6 samples at 24 kHz -> 12 PCM16 bytes.
    assert(audioData?.count == 12, "Upsampled append must be 6 PCM16 samples (12 bytes), got \(audioData?.count ?? -1)")
    let firstSample = audioData.flatMap { data -> Int16? in
        guard data.count >= 2 else { return nil }
        return Int16(bitPattern: (UInt16(data[0]) | (UInt16(data[1]) << 8)).littleEndian)
    }
    assert(firstSample == 0, "First upsampled sample must be the first input sample (0), got \(String(describing: firstSample))")

    await stopOpenAISession(session, transport: transport, completedTranscript: "done")
}

private func testOpenAIRealtimeDeltaCompletedMapping() async throws {
    let (session, transport, _, _) = try await makeOpenAISession()
    try await session.waitUntilOpen()
    transport.deliver(oaiSessionCreatedMessage)

    // Deltas accumulate as pending for the current item; nothing commits.
    transport.deliver(oaiDeltaMessage(delta: "Turn off "))
    transport.deliver(oaiDeltaMessage(delta: "the li"))
    var peeked = await oaiPollPeek(session) { $0.pendingText == "Turn off the li" }
    assert(peeked.pendingText == "Turn off the li", "Deltas must accumulate into pending, got [\(peeked.pendingText)]")
    assert(peeked.committedDelta.isEmpty, "Deltas must never commit, got [\(peeked.committedDelta)]")

    let step = try await session.process(chunk: [0.1])
    assert(step.committedDelta.isEmpty, "Delta-only chunk must commit nothing, got [\(step.committedDelta)]")
    assert(step.pendingText == "Turn off the li", "Delta-only chunk must keep accumulated pending, got [\(step.pendingText)]")

    // The completed transcript differs from the concatenated deltas
    // and is authoritative: it is the only text committed.
    transport.deliver(oaiCompletedMessage(transcript: "Turn off the lights."))
    peeked = await oaiPollPeek(session) { $0.committedDelta == "Turn off the lights." }
    assert(peeked.committedDelta == "Turn off the lights.", "Completed transcript must commit verbatim, got [\(peeked.committedDelta)]")
    assert(peeked.pendingText.isEmpty, "Completed must clear the item's pending deltas, got [\(peeked.pendingText)]")

    let drained = try await session.process(chunk: [0.1])
    assert(drained.committedDelta == "Turn off the lights.", "Completed text must drain exactly once, got [\(drained.committedDelta)]")
    let again = try await session.process(chunk: [0.1])
    assert(again.committedDelta.isEmpty, "Completed text must not repeat, got [\(again.committedDelta)]")

    // A later item appends after the committed one; its deltas start
    // a fresh pending accumulation.
    transport.deliver(oaiDeltaMessage(itemID: "item_2", delta: "Ple"))
    transport.deliver(oaiDeltaMessage(itemID: "item_2", delta: "ase."))
    peeked = await oaiPollPeek(session) { $0.pendingText == "Please." }
    assert(peeked.pendingText == "Please.", "Second item deltas must accumulate separately, got [\(peeked.pendingText)]")
    assert(peeked.committedDelta.isEmpty, "Second item deltas must not commit early, got [\(peeked.committedDelta)]")

    transport.deliver(oaiCompletedMessage(itemID: "item_2", transcript: "Please."))
    peeked = await oaiPollPeek(session) { $0.committedDelta == "Please." }
    assert(peeked.committedDelta == "Please.", "Second completed transcript must commit, got [\(peeked.committedDelta)]")

    await stopOpenAISession(session, transport: transport, completedTranscript: "done")
}

private func testOpenAIRealtimePreOpenBuffering() async throws {
    let (session, transport, _, _) = try await makeOpenAISession(opened: false)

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
    assert(transport.sentMessages.isEmpty, "No session update or audio may be sent before the socket opens, got \(transport.sentMessages)")

    transport.open()
    // Setup-gated: opening alone is not enough — the buffered
    // audio still waits for `session.updated`.
    try? await Task.sleep(nanoseconds: 100_000_000)
    assert(!finished.value, "Process must not return before session.updated arrives")
    transport.deliver(oaiSessionUpdatedMessage)
    let result = await processTask.value
    guard case .success = result else {
        assertionFailure("Pre-open chunk must succeed after open, got \(result)")
        return
    }
    let sent = transport.sentMessages
    assert(sent.count == 2, "Buffered flush must be session.update then one append, got \(sent)")
    let first = oaiJSONDict(sent[0])
    assert(first?["type"] as? String == "session.update", "Session config must precede buffered audio, got \(String(describing: first))")
    let second = oaiJSONDict(sent[1])
    assert(second?["type"] as? String == "input_audio_buffer.append", "Buffered audio must follow session config, got \(String(describing: second))")

    await stopOpenAISession(session, transport: transport, completedTranscript: "buffered words")
}

private func testOpenAIRealtimeErrorFailedCloseSequences() async throws {
    // Server error event surfaces as a stream network error.
    do {
        let (session, transport, _, _) = try await makeOpenAISession()
        try await session.waitUntilOpen()
        _ = try await session.process(chunk: [0.1])
        transport.deliver(oaiErrorMessage)
        var surfaced: Error?
        for _ in 0..<100 {
            do { _ = try await session.process(chunk: [0.1]) }
            catch { surfaced = error; break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        oaiAssertNetworkError(surfaced, "Realtime error event must surface as a stream error")
    }

    // Per-item transcription failure surfaces the same way.
    do {
        let (session, transport, _, _) = try await makeOpenAISession()
        try await session.waitUntilOpen()
        _ = try await session.process(chunk: [0.1])
        transport.deliver(oaiFailedMessage)
        var surfaced: Error?
        for _ in 0..<100 {
            do { _ = try await session.process(chunk: [0.1]) }
            catch { surfaced = error; break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        oaiAssertNetworkError(surfaced, "Transcription-failed event must surface as a stream error")
    }

    // Mid-stream socket closure (not via our commit) latches a failure.
    do {
        let (session, transport, _, _) = try await makeOpenAISession()
        try await session.waitUntilOpen()
        _ = try await session.process(chunk: [0.1])
        transport.simulateServerClose()
        var surfaced: Error?
        for _ in 0..<100 {
            do { _ = try await session.process(chunk: [0.1]) }
            catch { surfaced = error; break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        oaiAssertNetworkError(surfaced, "Mid-stream closure must surface as a stream error")

        var stopThrown: Error?
        do { _ = try await session.stop() }
        catch { stopThrown = error }
        oaiAssertNetworkError(stopThrown, "Stop after mid-stream closure must throw the latched failure")
    }

    // Invalid-key handshake: connect failure surfaces via process/stop.
    do {
        let failingTransport = OpenAIFakeTransport(opened: false)
        failingTransport.failConnect(with: STTError.networkError("WebSocket closed before opening (code 401)"))
        let (engine, factory) = makeOpenAIFixtureEngine(transport: failingTransport)
        let raw = try await engine.makeLiveStreamSession(language: nil)
        let failingSession = raw as! PushEventLiveSession
        assert(factory.requests.count == 1, "Connect must be attempted once with the stored key")

        var surfaced: Error?
        for _ in 0..<100 {
            do { _ = try await failingSession.process(chunk: [0.1]) }
            catch { surfaced = error; break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        oaiAssertNetworkError(surfaced, "Connect failure must surface as a stream error")

        var stopThrown: Error?
        do { _ = try await failingSession.stop() }
        catch { stopThrown = error }
        oaiAssertNetworkError(stopThrown, "Stop after connect failure must throw the latched failure")
    }
}

// MARK: - Parser / upsampling / batch regression

private func testOpenAIRealtimeEventParser() {
    let accumulator = OpenAIRealtimeDeltaAccumulator()

    let first = try! OpenAIRealtimeTranscription.parseLiveEvent(oaiDeltaMessage(delta: "Hel"), accumulator: accumulator)
    assert(first == .interim("Hel"), "First delta must be pending fragment, got \(first)")
    let second = try! OpenAIRealtimeTranscription.parseLiveEvent(oaiDeltaMessage(delta: "lo"), accumulator: accumulator)
    assert(second == .interim("Hello"), "Deltas must accumulate per item, got \(second)")

    let completed = try! OpenAIRealtimeTranscription.parseLiveEvent(oaiCompletedMessage(transcript: "Hello there."), accumulator: accumulator)
    assert(completed == .final("Hello there."), "Completed transcript must be authoritative final, got \(completed)")

    // After completion the next item accumulates from empty.
    let nextItem = try! OpenAIRealtimeTranscription.parseLiveEvent(oaiDeltaMessage(itemID: "item_2", delta: "Next"), accumulator: accumulator)
    assert(nextItem == .interim("Next"), "New item must accumulate from empty, got \(nextItem)")

    for ignored in [oaiSessionCreatedMessage, oaiBufferCommittedMessage] {
        let event = try! OpenAIRealtimeTranscription.parseLiveEvent(ignored, accumulator: accumulator)
        assert(event == .ignored, "Non-transcript events must be ignored, got \(event) for \(ignored)")
    }

    let updated = try! OpenAIRealtimeTranscription.parseLiveEvent(oaiSessionUpdatedMessage, accumulator: accumulator)
    assert(updated == .setupComplete, "session.updated must emit the setup-complete signal, got \(updated)")

    var thrown: Error?
    do { _ = try OpenAIRealtimeTranscription.parseLiveEvent(oaiErrorMessage, accumulator: accumulator) }
    catch { thrown = error }
    oaiAssertNetworkError(thrown, "error events must throw a stream error carrying the server message")

    thrown = nil
    do { _ = try OpenAIRealtimeTranscription.parseLiveEvent(oaiFailedMessage, accumulator: accumulator) }
    catch { thrown = error }
    oaiAssertNetworkError(thrown, "transcription.failed events must throw a stream error")

    thrown = nil
    do { _ = try OpenAIRealtimeTranscription.parseLiveEvent(.string("not json at all"), accumulator: accumulator) }
    catch { thrown = error }
    if let sttError = thrown as? STTError, case .decodingError = sttError {
        // expected
    } else {
        assertionFailure("Malformed JSON must throw decodingError, got \(String(describing: thrown))")
    }
}

private func testOpenAIRealtimeUpsampling() {
    // Independent literals: 16 kHz PCM16 samples (from the converter
    // scale) upsampled 3:2 to 24 kHz. Input [0, 16383, -16383, 32767]
    // at positions 0, 2/3, 4/3, 2, 8/3, 10/3 interpolates to
    // [0, 10922, 5461, -16383, 16384, 32767].
    let pcm16 = PCM16Converter.pcm16Data(from: [0.0, 0.5, -0.5, 1.0])
    let upsampled = OpenAIRealtimeTranscription.upsampled24000HzPCM16(pcm16)
    assert(upsampled.count == 12, "4 samples at 16k must become 6 at 24k (12 bytes), got \(upsampled.count)")
    var samples: [Int16] = []
    for offset in stride(from: 0, to: upsampled.count, by: 2) {
        samples.append(Int16(bitPattern: (UInt16(upsampled[offset]) | (UInt16(upsampled[offset + 1]) << 8)).littleEndian))
    }
    assert(samples == [0, 10922, 5461, -16383, 16384, 32767], "Linear 3:2 upsampling mismatch: \(samples)")
    assert(OpenAIRealtimeTranscription.upsampled24000HzPCM16(Data()).isEmpty, "Empty input must upsample to empty")
}

private func testOpenAIRealtimeBatchUnchanged() {
    // Qualifying config: batch remains the OpenAI-compatible
    // multipart call; gpt-4o-transcribe is file-compatible as itself
    // (#75 conditional fallback), so preview mode's release paste
    // uses the same provider and model.
    let transport = OpenAIFakeTransport(opened: true)
    let (engine, _) = makeOpenAIFixtureEngine(transport: transport, model: "gpt-4o-transcribe")
    assert(engine.identifier == "remote.gpt-4o-transcribe", "Batch identifier must be unchanged, got \(engine.identifier)")
    assert(engine.endpointURL.path == "/v1/audio/transcriptions", "Batch endpoint must be unchanged, got \(engine.endpointURL.path)")
    let audio = Data([0x52, 0x49, 0x46, 0x46, 0x00, 0x01])
    let request = try! engine.buildRequest(audioData: audio, language: nil, prompt: nil)
    assert(request.url!.path == "/v1/audio/transcriptions", "Batch route must be unchanged, got \(request.url!.path)")
    let body = String(data: request.httpBody!, encoding: .utf8) ?? ""
    assert(
        body.contains("name=\"model\"\r\n\r\ngpt-4o-transcribe"),
        "gpt-4o-transcribe is file-compatible as itself: batch must keep the configured model, body: \(body)"
    )
    assert(
        body.contains("name=\"response_format\"\r\n\r\njson"),
        "gpt-4o-transcribe batch must send response_format json, body: \(body)"
    )

    // Non-qualifying Groq config through the plain batch engine:
    // request shape identical to before #59.
    let groq = OpenAICompatibleSTTEngine(
        config: OpenAICompatibleConfig(
            baseURL: URL(string: "https://api.groq.com/openai/v1")!,
            apiKey: "gsk-test",
            model: "whisper-large-v3-turbo"
        )
    )
    let groqRequest = try! groq.buildRequest(audioData: audio, language: nil, prompt: nil)
    assert(groqRequest.url!.path == "/openai/v1/audio/transcriptions", "Groq batch route must be unchanged, got \(groqRequest.url!.path)")
    assert(groqRequest.value(forHTTPHeaderField: "Authorization") == "Bearer gsk-test")
}

private func testOpenAIRealtimeBatchFallbackModel() {
    // #75: a qualifying live config's batch fallback must not send the
    // realtime model (rejected by /v1/audio/transcriptions for
    // gpt-transcribe-family models) nor verbose_json. The live path
    // keeps the original realtime model.
    let transport = OpenAIFakeTransport(opened: true)
    let (engine, _) = makeOpenAIFixtureEngine(transport: transport, model: "gpt-live-transcribe")
    let audio = Data([0x52, 0x49, 0x46, 0x46, 0x00, 0x01])
    let request = try! engine.buildRequest(audioData: audio, language: nil, prompt: nil)
    let body = String(data: request.httpBody!, encoding: .utf8) ?? ""
    assert(
        body.contains("name=\"model\"\r\n\r\ngpt-4o-mini-transcribe"),
        "Qualifying batch fallback must send gpt-4o-mini-transcribe, body: \(body)"
    )
    assert(
        body.contains("name=\"response_format\"\r\n\r\njson"),
        "Qualifying batch fallback must send response_format json, body: \(body)"
    )
    assert(!body.contains("verbose_json"), "Qualifying batch fallback must not send verbose_json, body: \(body)")
    assert(
        engine.resolvedTranscriptionModel == "gpt-live-transcribe",
        "Live path must keep the original realtime model, got \(engine.resolvedTranscriptionModel)"
    )

    // Non-qualifying whisper-1 stays exactly as before: verbose_json.
    let whisper = OpenAICompatibleSTTEngine(
        config: OpenAICompatibleConfig(
            baseURL: URL(string: "https://api.openai.com/v1")!,
            apiKey: "oai-test-key",
            model: "whisper-1"
        )
    )
    let whisperRequest = try! whisper.buildRequest(audioData: audio, language: nil, prompt: nil)
    let whisperBody = String(data: whisperRequest.httpBody!, encoding: .utf8) ?? ""
    assert(
        whisperBody.contains("name=\"model\"\r\n\r\nwhisper-1"),
        "Non-qualifying batch must send the configured model, body: \(whisperBody)"
    )
    assert(
        whisperBody.contains("name=\"response_format\"\r\n\r\nverbose_json"),
        "Non-qualifying whisper-1 must still send verbose_json, body: \(whisperBody)"
    )

    // #75 narrowed heuristic: a qualifying gpt-4o-transcribe config is
    // file-compatible as itself, so batch keeps that exact model
    // (with json) instead of downgrading to the mini fallback. The
    // live path likewise keeps gpt-4o-transcribe.
    let (gpt4oEngine, _) = makeOpenAIFixtureEngine(transport: transport, model: "gpt-4o-transcribe")
    let gpt4oRequest = try! gpt4oEngine.buildRequest(audioData: audio, language: nil, prompt: nil)
    let gpt4oBody = String(data: gpt4oRequest.httpBody!, encoding: .utf8) ?? ""
    assert(
        gpt4oBody.contains("name=\"model\"\r\n\r\ngpt-4o-transcribe"),
        "gpt-4o-transcribe batch must keep gpt-4o-transcribe, body: \(gpt4oBody)"
    )
    assert(
        gpt4oBody.contains("name=\"response_format\"\r\n\r\njson"),
        "gpt-4o-transcribe batch must send response_format json, body: \(gpt4oBody)"
    )
    assert(
        gpt4oEngine.resolvedTranscriptionModel == "gpt-4o-transcribe",
        "Live path must keep gpt-4o-transcribe, got \(gpt4oEngine.resolvedTranscriptionModel)"
    )

    // #75 narrowed heuristic: json is only for OpenAI gpt-family
    // models. A non-gpt transcribe-named model on a compatible
    // endpoint keeps verbose_json (its provider may accept/require it).
    let nonGpt = OpenAICompatibleSTTEngine(
        config: OpenAICompatibleConfig(
            baseURL: URL(string: "https://api.example.com/v1")!,
            apiKey: "test-key",
            model: "acme-transcribe"
        )
    )
    let nonGptRequest = try! nonGpt.buildRequest(audioData: audio, language: nil, prompt: nil)
    let nonGptBody = String(data: nonGptRequest.httpBody!, encoding: .utf8) ?? ""
    assert(
        nonGptBody.contains("name=\"model\"\r\n\r\nacme-transcribe"),
        "Non-gpt batch must send the configured model, body: \(nonGptBody)"
    )
    assert(
        nonGptBody.contains("name=\"response_format\"\r\n\r\nverbose_json"),
        "Non-gpt transcribe-named model must keep verbose_json, body: \(nonGptBody)"
    )
}

// MARK: - Coordinator level: preview vs insertion

private final class OpenAIChunkRecorder: ChunkedAudioRecordingService, @unchecked Sendable {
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
private func oaiCoordinatorPollUntil(_ condition: () -> Bool) async {
    var waits = 0
    while waits < 200 && !condition() {
        try? await Task.sleep(nanoseconds: 20_000_000)
        waits += 1
    }
}

/// Pushes more chunks while polling: a delivered delta/completed is
/// only drained by the bridge on the next `process`, and the receive
/// loop may ingest it after an immediately-following chunk.
@MainActor
private func oaiPushChunksUntil(recorder: OpenAIChunkRecorder, _ condition: () -> Bool) async {
    for _ in 0..<200 {
        if condition() { return }
        recorder.pushChunk([0.1])
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
}

@MainActor
private func makeOpenAICoordinator(
    recorder: OpenAIChunkRecorder,
    engine: OpenAIRealtimeSTTEngine,
    pasteboard: NSPasteboard,
    frontmost: LockedBox<pid_t?>
) -> (coordinator: DictationCoordinator, historyStore: HistoryStore, cleanup: () -> Void) {
    let injector = TextInjector(restoreDelayMs: 0, pasteboard: pasteboard, frontmostPIDProvider: { frontmost.value })
    let tempHistoryURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("test_openai_realtime_history_\(UUID().uuidString).json")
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
private func testOpenAIRealtimeCoordinatorPreview() async {
    // Preview mode (generalized live insertion off): deltas preview
    // as accumulated pending, nothing is inserted live, and on
    // release the buffer commit awaits the completed event before
    // the usual batch transcription paste for the same provider.
    let transport = OpenAIFakeTransport(opened: true)
    let (engine, _) = makeOpenAIFixtureEngine(
        transport: transport,
        session: makeGeminiStubSession()
    )
    let pasteboard = NSPasteboard.withUniqueName()
    pasteboard.clearContents()
    pasteboard.setString("ORIGINAL", forType: .string)
    let frontmost = LockedBox<pid_t?>(100)
    let recorder = OpenAIChunkRecorder(stubbedDuration: 3.0)
    let (coordinator, historyStore, cleanup) = makeOpenAICoordinator(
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
            Data("{\"text\":\"Batch words.\",\"duration\":2.5}".utf8)
        )
    }

    coordinator.startDictation()
    assert(coordinator.state == .recording)
    // The server acknowledges the session config; setup-gated
    // audio waits for `session.updated` before it can flow.
    transport.deliver(oaiSessionUpdatedMessage)

    recorder.pushChunk([0.1])
    transport.deliver(oaiDeltaMessage(delta: "turn off "))
    transport.deliver(oaiDeltaMessage(delta: "the li"))
    await oaiPushChunksUntil(recorder: recorder) { coordinator.livePendingText == "turn off the li" }
    assert(coordinator.livePendingText == "turn off the li", "Accumulated deltas must preview as pending, got [\(coordinator.livePendingText)]")
    assert(coordinator.liveCommittedText.isEmpty, "Deltas must never preview as committed, got [\(coordinator.liveCommittedText)]")
    assert(pasteboard.string(forType: .string) == "ORIGINAL", "Preview mode must never insert into the target app")

    coordinator.stopDictation()
    _ = await oaiPollUntil { transport.sentMessages.contains(oaiExpectedCommitMessage) }
    transport.deliver(oaiCompletedMessage(transcript: "Turn off the lights."))
    await oaiCoordinatorPollUntil { coordinator.state == .idle }

    assert(coordinator.state == .idle, "Preview cycle should finish at .idle, got \(coordinator.state)")
    assert(
        coordinator.lastTranscribedText == "Batch words.",
        "Preview-mode paste must be the same-provider batch text, got [\(coordinator.lastTranscribedText)]"
    )
    assert(historyStore.records.count == 1, "Exactly one history record expected")
    assert(historyStore.records.first?.text == "Batch words.", "History must hold the batch text")
    assert(historyStore.records.first?.isIncomplete == false, "Batch fallback success must not be incomplete")
    assert(StubURLProtocol.requestCount == 1, "Exactly one batch call expected, got \(StubURLProtocol.requestCount)")
    assert(batchPathBox.value == "/v1/audio/transcriptions", "Paste must come from the batch route, got \(batchPathBox.value ?? "nil")")
}

@MainActor
private func testOpenAIRealtimeCoordinatorInsertion() async {
    // Insertion mode (generalized toggle on): deltas are never
    // inserted; the completed item's transcript — which differs
    // from the concatenated deltas — is the authoritative text
    // inserted at release flush, with no batch paste.
    let transport = OpenAIFakeTransport(opened: true)
    let (engine, _) = makeOpenAIFixtureEngine(
        transport: transport,
        session: makeGeminiStubSession()
    )
    let pasteboard = NSPasteboard.withUniqueName()
    pasteboard.clearContents()
    pasteboard.setString("ORIGINAL", forType: .string)
    let frontmost = LockedBox<pid_t?>(100)
    let recorder = OpenAIChunkRecorder(stubbedDuration: 3.0)
    let (coordinator, historyStore, cleanup) = makeOpenAICoordinator(
        recorder: recorder, engine: engine, pasteboard: pasteboard, frontmost: frontmost
    )
    defer { cleanup() }
    coordinator.liveInsertionEnabled = true

    StubURLProtocol.requestCount = 0
    StubURLProtocol.requestHandler = { request in
        (
            geminiHTTPResponse(url: request.url!, status: 200),
            Data("{\"text\":\"must not be pasted\",\"duration\":1.0}".utf8)
        )
    }

    coordinator.startDictation()
    assert(coordinator.state == .recording)
    // The server acknowledges the session config; setup-gated
    // audio waits for `session.updated` before it can flow.
    transport.deliver(oaiSessionUpdatedMessage)

    recorder.pushChunk([0.1])
    transport.deliver(oaiDeltaMessage(delta: "turn off "))
    transport.deliver(oaiDeltaMessage(delta: "the li"))
    await oaiPushChunksUntil(recorder: recorder) { coordinator.livePendingText == "turn off the li" }
    assert(pasteboard.string(forType: .string) == "ORIGINAL", "Pending deltas must never be inserted")
    assert(coordinator.liveInsertedText.isEmpty, "Nothing may be inserted before the completed transcript")

    coordinator.stopDictation()
    _ = await oaiPollUntil { transport.sentMessages.contains(oaiExpectedCommitMessage) }
    transport.deliver(oaiCompletedMessage(transcript: "Turn off the lights."))
    await oaiCoordinatorPollUntil { coordinator.state == .idle }

    assert(coordinator.state == .idle, "Insertion cycle should finish at .idle, got \(coordinator.state)")
    assert(
        coordinator.lastTranscribedText == "Turn off the lights.",
        "Inserted text must be the completed transcript, not concatenated deltas, got [\(coordinator.lastTranscribedText)]"
    )
    assert(historyStore.records.count == 1, "Exactly one history record expected")
    assert(historyStore.records.first?.text == "Turn off the lights.")
    assert(historyStore.records.first?.isIncomplete == false, "Successful insertion must not be flagged incomplete")
    assert(pasteboard.string(forType: .string) == "ORIGINAL", "Clipboard must be restored after final flush")
    assert(StubURLProtocol.requestCount == 0, "Insertion mode must never paste via batch, got \(StubURLProtocol.requestCount) calls")
}
