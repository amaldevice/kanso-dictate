import Foundation
import KansoCore

// #57: Mistral Voxtral Realtime fixture tests. Recorded realtime event
// sequences are replayed through a fake WebSocket transport; no network
// or real API keys. Live capability is conditional: only factory-built
// engines configured for the realtime model (explicitly enabled +
// Mistral endpoint + realtime-family model) conform to
// `LiveStreamingEngine`; the batch preset keeps today's batch behaviour
// exactly. Batch regression is pinned through the stub URL session.

func runMistralRealtimeLiveTests() async throws {
    testMistralCapabilityGating()
    print("✔ Mistral realtime capability gating (factory) verified")
    testMistralLiveRequestShape()
    print("✔ Mistral realtime request shape (endpoint, Bearer auth, model) verified")
    try await testMistralLiveMissingKey()
    print("✔ Mistral realtime missing-key stream error verified")
    try await testMistralSessionUpdateBeforeAudio()
    print("✔ Mistral session.update before subdivided base64 audio verified")
    try await testMistralDeltasAccumulatePendingOnly()
    print("✔ Mistral deltas accumulate pending, never committed early verified")
    try await testMistralDoneTextWinsOverDeltas()
    print("✔ Mistral done text authoritative over concatenated deltas verified")
    try await testMistralDoneAfterRelease()
    print("✔ Mistral input_audio.end + done drain on release verified")
    try await testMistralErrorEventSurfaces()
    print("✔ Mistral error event surfacing verified")
    testMistralEventParser()
    print("✔ Mistral realtime event parser verified")
    try await testMistralBatchPathUnchanged()
    print("✔ Mistral batch preset path unchanged (incl. realtime-engine batch delegation) verified")
}

// MARK: - Fixtures (recorded Mistral realtime shapes)

private func mzDeltaMessage(_ text: String) -> WebSocketMessage {
    .string("{\"type\":\"transcription.text.delta\",\"text\":\"\(text)\"}")
}

private func mzDoneMessage(text: String, language: String = "en") -> WebSocketMessage {
    .string("{\"type\":\"transcription.done\",\"model\":\"voxtral-mini-transcribe-realtime-3\",\"text\":\"\(text)\",\"language\":\"\(language)\"}")
}

private let mzSessionCreatedMessage = WebSocketMessage.string(
    "{\"type\":\"session.created\",\"session\":{\"request_id\":\"req-1\",\"model\":\"voxtral-mini-transcribe-realtime-3\",\"audio_format\":{\"encoding\":\"pcm_s16le\",\"sample_rate\":16000},\"target_streaming_delay_ms\":null}}"
)

/// Expected input_audio.end literal (independent of the engine's constant).
private let mzExpectedEndMessage = WebSocketMessage.string("{\"type\":\"input_audio.end\"}")

private let mzRealtimeModel = "voxtral-mini-transcribe-realtime-3"

private func makeMistralFixtureEngine(
    transport: MistralFakeTransport,
    apiKey: String? = "mistral-test-key",
    batchModel: String = "voxtral-mini-latest",
    realtimeModel: String = mzRealtimeModel
) -> (engine: MistralRealtimeSTTEngine, factory: MistralFakeTransportFactory) {
    let factory = MistralFakeTransportFactory(transport: transport)
    let engine = MistralRealtimeSTTEngine(
        config: OpenAICompatibleConfig(
            baseURL: URL(string: "https://api.mistral.ai/v1")!,
            apiKey: apiKey,
            model: batchModel
        ),
        realtimeModel: realtimeModel,
        transportFactory: factory
    )
    return (engine, factory)
}

private func makeMistralSession(
    opened: Bool = true,
    apiKey: String? = "mistral-test-key"
) async throws -> (
    bridge: PushEventLiveSession,
    transport: MistralFakeTransport,
    factory: MistralFakeTransportFactory,
    engine: MistralRealtimeSTTEngine
) {
    let transport = MistralFakeTransport(opened: opened)
    let (engine, factory) = makeMistralFixtureEngine(transport: transport, apiKey: apiKey)
    let raw = try await engine.makeLiveStreamSession(language: nil)
    let bridge = raw as! PushEventLiveSession
    return (bridge, transport, factory, engine)
}

/// Drains a fixture session the way the real server would: wait for
/// input_audio.end, deliver the done transcript, expect stop to return it.
private func stopMistralSession(
    _ session: PushEventLiveSession,
    transport: MistralFakeTransport,
    doneText: String? = nil
) async {
    let task = Task { try? await session.stop() }
    _ = await mzPollUntil { transport.sentMessages.contains(mzExpectedEndMessage) }
    if let doneText {
        transport.deliver(mzDoneMessage(text: doneText))
    }
    _ = await task.value
}

private func mzPollPeek(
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

private func mzPollUntil(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<100 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

private func mzAssertNetworkError(_ error: Error?, _ message: String) {
    if let sttError = error as? STTError, case .networkError = sttError {
        return
    }
    assertionFailure("\(message) (got \(String(describing: error)))")
}

private func mzJSONObject(_ message: WebSocketMessage) -> [String: Any] {
    let data: Data
    switch message {
    case .string(let text): data = Data(text.utf8)
    case .data(let bytes): data = bytes
    }
    return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
}

// MARK: - Fake transport (mirrors the DeepgramLiveTests fake's contract)

private final class MistralFakeTransportFactory: WebSocketTransportFactory, @unchecked Sendable {
    let transport: MistralFakeTransport
    private let requestsBox = LockedBox<[URLRequest]>([])

    init(transport: MistralFakeTransport) {
        self.transport = transport
    }

    var requests: [URLRequest] { requestsBox.value }

    func makeTransport(request: URLRequest) throws -> any WebSocketTransport {
        requestsBox.withLock { $0.append(request) }
        return transport
    }
}

private final class MistralFakeTransport: WebSocketTransport, @unchecked Sendable {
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

// MARK: - Capability gating (factory-built engines)

private func mzDefaults(_ values: [String: Any]) -> UserDefaults {
    let suite = "mistral57.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    for (key, value) in values {
        defaults.set(value, forKey: key)
    }
    return defaults
}

/// The Mistral key lives in the secret store, never in the defaults.
private func mzSecrets() -> InMemorySecretStore {
    let secrets = InMemorySecretStore()
    try! secrets.write("mistral-test-key", account: "stt_api_key")
    return secrets
}

private func mzRemoteDefaults(
    baseURL: String = "https://api.mistral.ai/v1",
    model: String = "voxtral-mini-latest",
    realtimeEnabled: Bool? = nil,
    realtimeModel: String? = nil
) -> UserDefaults {
    var values: [String: Any] = [
        "stt_provider_mode": STTProviderMode.remote.rawValue,
        "stt_base_url": baseURL,
        "stt_model": model,
    ]
    if let realtimeEnabled { values["mistral_realtime_enabled"] = realtimeEnabled }
    if let realtimeModel { values["mistral_realtime_model"] = realtimeModel }
    return mzDefaults(values)
}

private func testMistralCapabilityGating() {
    let secrets = mzSecrets()
    // Batch preset defaults (Mistral preset one-click fill): plain batch
    // engine, live capability does NOT silently attach.
    let batchDefaults = mzRemoteDefaults()
    let batchEngine = DictationCoordinator.makeEngineFromPreferences(defaults: batchDefaults, secrets: secrets)
    assert(batchEngine is OpenAICompatibleSTTEngine, "Batch preset must build the plain OpenAI-compatible engine, got \(type(of: batchEngine))")
    assert(!(batchEngine is MistralRealtimeSTTEngine), "Batch preset must not build the realtime engine")
    assert(!DictationCoordinator.isLiveCapable(batchEngine), "Batch preset model must stay batch-only")
    assert(
        !DictationCoordinator.isLiveCapable(providerMode: .remote, defaults: batchDefaults, secrets: secrets),
        "Settings capability query must report batch-only for the batch preset"
    )

    // Explicit realtime selection on the Mistral endpoint: live-capable
    // realtime engine, distinct identifier from the batch engine.
    let realtimeDefaults = mzRemoteDefaults(realtimeEnabled: true, realtimeModel: mzRealtimeModel)
    let realtimeEngine = DictationCoordinator.makeEngineFromPreferences(defaults: realtimeDefaults, secrets: secrets)
    assert(realtimeEngine is MistralRealtimeSTTEngine, "Realtime selection must build MistralRealtimeSTTEngine, got \(type(of: realtimeEngine))")
    assert(DictationCoordinator.isLiveCapable(realtimeEngine), "Realtime-configured engine must be live-capable")
    assert(
        DictationCoordinator.isLiveCapable(providerMode: .remote, defaults: realtimeDefaults, secrets: secrets),
        "Settings capability query must report live-capable for the realtime selection"
    )
    assert(
        realtimeEngine.identifier != batchEngine.identifier,
        "Realtime engine identifier must differ from batch so a mode switch restarts the live loop (realtime=\(realtimeEngine.identifier), batch=\(batchEngine.identifier))"
    )
    if let mistral = realtimeEngine as? MistralRealtimeSTTEngine {
        assert(mistral.realtimeModel == mzRealtimeModel, "Factory must wire the selected realtime model, got \(mistral.realtimeModel)")
        assert(mistral.config.model == "voxtral-mini-latest", "Batch model must be preserved for the preview batch paste, got \(mistral.config.model)")
    }

    // Realtime opted in but a non-Mistral endpoint: stays batch-only.
    let groqDefaults = mzRemoteDefaults(
        baseURL: "https://api.groq.com/openai/v1",
        model: "whisper-large-v3-turbo",
        realtimeEnabled: true,
        realtimeModel: mzRealtimeModel
    )
    let groqEngine = DictationCoordinator.makeEngineFromPreferences(defaults: groqDefaults, secrets: secrets)
    assert(groqEngine is OpenAICompatibleSTTEngine && !(groqEngine is MistralRealtimeSTTEngine), "Non-Mistral endpoints must stay batch-only")
    assert(!DictationCoordinator.isLiveCapable(groqEngine), "Non-Mistral endpoint must not be live-capable")

    // Realtime opted in on Mistral but the model field still names the
    // batch model: batch behaviour exactly (live must not silently attach).
    let wrongModelDefaults = mzRemoteDefaults(realtimeEnabled: true, realtimeModel: "voxtral-mini-latest")
    let wrongModelEngine = DictationCoordinator.makeEngineFromPreferences(defaults: wrongModelDefaults, secrets: secrets)
    assert(!(wrongModelEngine is MistralRealtimeSTTEngine), "Batch model in the realtime field must not attach live")
    assert(!DictationCoordinator.isLiveCapable(wrongModelEngine), "Batch model selection must stay batch-only")

    // Other presets (Fireworks) never become live via Mistral defaults.
    let fireworksDefaults = mzRemoteDefaults(
        baseURL: STTRemotePreset.fireworks.baseURL.absoluteString,
        model: STTRemotePreset.fireworks.model
    )
    let fireworksEngine = DictationCoordinator.makeEngineFromPreferences(defaults: fireworksDefaults, secrets: secrets)
    assert(!DictationCoordinator.isLiveCapable(fireworksEngine), "Fireworks preset must stay batch-only")

    // Batch preset model unchanged (the realtime model is selected
    // separately in Settings, not carried on the preset).
    assert(STTRemotePreset.voxtral.model == "voxtral-mini-latest", "Batch preset model unchanged")
}

// MARK: - Request shape / missing key

private func testMistralLiveRequestShape() {
    let transport = MistralFakeTransport(opened: true)
    let (engine, _) = makeMistralFixtureEngine(transport: transport)

    let request = try! engine.buildLiveRequest(language: nil)
    let url = request.url!
    assert(url.scheme == "wss", "Realtime endpoint must be wss://, got \(url.scheme ?? "nil")")
    assert(url.host == "api.mistral.ai", "Realtime host mismatch: \(url.host ?? "nil")")
    assert(url.path == "/v1/audio/transcriptions/realtime", "Realtime path mismatch: \(url.path)")
    let items = Dictionary(
        uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") }
    )
    assert(items["model"] == mzRealtimeModel, "Realtime model query mismatch: \(items)")
    assert(
        request.value(forHTTPHeaderField: "Authorization") == "Bearer mistral-test-key",
        "Realtime must use Bearer auth like batch"
    )
}

private func testMistralLiveMissingKey() async throws {
    let transport = MistralFakeTransport(opened: true)
    let (engine, factory) = makeMistralFixtureEngine(transport: transport, apiKey: nil)

    var thrown: Error?
    do { _ = try engine.buildLiveRequest(language: nil) }
    catch { thrown = error }
    if let sttError = thrown as? STTError, case .httpError(let status, _) = sttError {
        assert(status == 401, "Missing realtime key must be HTTP 401 like other live engines, got \(status)")
    } else {
        assertionFailure("Missing realtime key must throw STTError.httpError(401), got \(String(describing: thrown))")
    }

    var sessionThrown: Error?
    do { _ = try await engine.makeLiveStreamSession(language: nil) }
    catch { sessionThrown = error }
    if let sttError = sessionThrown as? STTError, case .httpError(let status, _) = sttError {
        assert(status == 401, "Missing key session must be HTTP 401, got \(status)")
    } else {
        assertionFailure("makeLiveStreamSession without key must throw httpError(401), got \(String(describing: sessionThrown))")
    }
    assert(factory.requests.isEmpty, "No transport may be created without a key")
}

// MARK: - Session handshake + audio encoding

private func testMistralSessionUpdateBeforeAudio() async throws {
    let (session, transport, _, _) = try await makeMistralSession()
    try await session.waitUntilOpen()

    // session.created is server chatter: ignored, no text effect.
    transport.deliver(mzSessionCreatedMessage)

    // 3200 samples at the 1600-sample (100 ms) frame size = 2 frames.
    let chunk = [Float](repeating: 0.5, count: 3200)
    _ = try await session.process(chunk: chunk)

    let sent = transport.sentMessages
    assert(sent.count >= 3, "Expected session.update + 2 audio appends, got \(sent)")

    let update = mzJSONObject(sent[0])
    assert(update["type"] as? String == "session.update", "First message must be session.update before any audio, got \(sent[0])")
    let sessionConfig = update["session"] as? [String: Any] ?? [:]
    let audioFormat = sessionConfig["audio_format"] as? [String: Any] ?? [:]
    assert(audioFormat["encoding"] as? String == "pcm_s16le", "Audio format must be pcm_s16le, got \(audioFormat)")
    assert((audioFormat["sample_rate"] as? NSNumber)?.intValue == 16000, "Sample rate must be 16000, got \(audioFormat)")
    assert(
        (sessionConfig["target_streaming_delay_ms"] as? NSNumber)?.intValue == 480,
        "Recorded default target-streaming-delay (480 ms) must be sent, got \(sessionConfig)"
    )

    let appends = Array(sent.dropFirst(1).prefix(2))
    var decodedPCM = Data()
    for append in appends {
        let object = mzJSONObject(append)
        assert(object["type"] as? String == "input_audio.append", "Audio must be input_audio.append, got \(object)")
        let base64 = object["audio"] as? String ?? ""
        guard let frameData = Data(base64Encoded: base64) else {
            assertionFailure("input_audio.append audio must be base64, got [\(base64)]")
            return
        }
        assert(frameData.count == 3200, "Each 1600-sample frame must be 3200 PCM16 bytes, got \(frameData.count)")
        decodedPCM.append(frameData)
    }
    // 0.5 * 32767 = 16383 = 0x3FFF, little-endian FF 3F — independent literal.
    assert(decodedPCM.count == 6400, "3200 samples must encode to 6400 PCM16 bytes, got \(decodedPCM.count)")
    assert(Array(decodedPCM.prefix(2)) == [0xFF, 0x3F], "PCM16 encoding mismatch: \(Array(decodedPCM.prefix(2)))")

    await stopMistralSession(session, transport: transport, doneText: "done")
}

// MARK: - Transcript mapping (locked: deltas pending, done authoritative)

private func testMistralDeltasAccumulatePendingOnly() async throws {
    let (session, transport, _, _) = try await makeMistralSession()
    try await session.waitUntilOpen()

    transport.deliver(mzDeltaMessage("Hello "))
    var peeked = await mzPollPeek(session) { $0.pendingText == "Hello " }
    assert(peeked.pendingText == "Hello ", "First delta must be pending, got [\(peeked.pendingText)]")
    assert(peeked.committedDelta.isEmpty, "Deltas must never commit early, got [\(peeked.committedDelta)]")

    transport.deliver(mzDeltaMessage("there"))
    peeked = await mzPollPeek(session) { $0.pendingText == "Hello there" }
    assert(peeked.pendingText == "Hello there", "Deltas must accumulate into the pending segment, got [\(peeked.pendingText)]")
    assert(peeked.committedDelta.isEmpty, "Accumulated deltas must still commit nothing, got [\(peeked.committedDelta)]")

    let step = try await session.process(chunk: [0.1])
    assert(step.committedDelta.isEmpty, "Delta-only chunk must commit nothing, got [\(step.committedDelta)]")
    assert(step.pendingText == "Hello there", "Pending mismatch: [\(step.pendingText)]")

    await stopMistralSession(session, transport: transport, doneText: "Hello there")
}

/// Locked mapping pin: when concatenated deltas and the done text
/// disagree, the done text is authoritative and is what gets committed.
private func testMistralDoneTextWinsOverDeltas() async throws {
    let (session, transport, _, _) = try await makeMistralSession()
    try await session.waitUntilOpen()

    transport.deliver(mzDeltaMessage("Hello "))
    transport.deliver(mzDeltaMessage("there"))
    _ = await mzPollPeek(session) { $0.pendingText == "Hello there" }

    transport.deliver(mzDoneMessage(text: "Hello their."))
    let peeked = await mzPollPeek(session) { $0.committedDelta == "Hello their." }
    assert(peeked.committedDelta == "Hello their.", "Done text must win over concatenated deltas, got [\(peeked.committedDelta)]")
    assert(peeked.pendingText.isEmpty, "Done must clear the accumulated pending segment, got [\(peeked.pendingText)]")

    let step = try await session.process(chunk: [0.1])
    assert(step.committedDelta == "Hello their.", "Committed delta must be exactly the done text, got [\(step.committedDelta)]")

    let next = try await session.process(chunk: [0.1])
    assert(next.committedDelta.isEmpty, "Done text must be delivered exactly once, got [\(next.committedDelta)]")

    // Cleanup stop still needs a post-release done: the mid-session
    // segment done above committed its text but does not latch the
    // drain (close-gated terminal, #57 fix).
    await stopMistralSession(session, transport: transport, doneText: "Hello their.")
}

private func testMistralDoneAfterRelease() async throws {
    let (session, transport, factory, _) = try await makeMistralSession()
    try await session.waitUntilOpen()
    assert(factory.requests.count == 1, "Session must open exactly one transport")

    transport.deliver(mzDeltaMessage("tail "))
    transport.deliver(mzDeltaMessage("words"))
    _ = await mzPollPeek(session) { $0.pendingText == "tail words" }
    _ = try await session.process(chunk: [0.1, 0.2])

    // A mid-session segment done commits its text but must NOT latch
    // the stop drain: the flush below still waits for the done that
    // answers input_audio.end (close-gated terminal, #57 fix).
    transport.deliver(mzDoneMessage(text: "first segment."))
    _ = await mzPollPeek(session) { $0.committedDelta == "first segment." }
    let drainedSegment = try await session.process(chunk: [0.1])
    assert(drainedSegment.committedDelta == "first segment.", "Segment done text must commit mid-session, got [\(drainedSegment.committedDelta)]")

    // Release: stop() sends input_audio.end, then the done event carries
    // the authoritative final text; no socket close needed to drain.
    let stopTask = Task { try await session.stop() }
    let sawEnd = await mzPollUntil { transport.sentMessages.contains(mzExpectedEndMessage) }
    assert(sawEnd, "Release must send input_audio.end")
    transport.deliver(mzDoneMessage(text: "tail words."))
    let flushed = try await stopTask.value
    assert(flushed.committedDelta == "tail words.", "Stop flush must return the done text, got [\(flushed.committedDelta)]")

    let sent = transport.sentMessages
    let endCount = sent.filter { $0 == mzExpectedEndMessage }.count
    assert(endCount == 1, "input_audio.end must be sent exactly once, got \(endCount)")
    if let first = sent.first {
        assert(mzJSONObject(first)["type"] as? String == "session.update", "session.update must precede audio and end")
    }
    let appendIndex = sent.firstIndex { mzJSONObject($0)["type"] as? String == "input_audio.append" }
    let endIndex = sent.firstIndex(of: mzExpectedEndMessage)
    assert(
        appendIndex != nil && endIndex != nil && appendIndex! < endIndex!,
        "Audio must precede input_audio.end, sent=\(sent)"
    )

    let again = try await session.stop()
    assert(again == LiveStreamStep.empty, "Second stop must return empty, got \(again)")
}

// MARK: - Failures

private func testMistralErrorEventSurfaces() async throws {
    let (session, transport, _, _) = try await makeMistralSession()
    try await session.waitUntilOpen()
    _ = try await session.process(chunk: [0.1])

    transport.deliver(.string("{\"type\":\"error\",\"error\":{\"message\":\"quota exceeded\"}}"))
    var surfaced: Error?
    for _ in 0..<100 {
        do { _ = try await session.process(chunk: [0.1]) }
        catch { surfaced = error; break }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    mzAssertNetworkError(surfaced, "Mistral error event must surface as a stream error")

    var stopThrown: Error?
    do { _ = try await session.stop() }
    catch { stopThrown = error }
    mzAssertNetworkError(stopThrown, "Stop after an error event must throw the latched failure")
}

// MARK: - Event parser (public seam)

private func testMistralEventParser() {
    let parser = MistralRealtimeEventParser()

    let created = try! parser.parse(mzSessionCreatedMessage)
    assert(created == .ignored, "session.created must be ignored, got \(created)")

    let delta1 = try! parser.parse(mzDeltaMessage("Hel"))
    assert(delta1 == .interim("Hel"), "First delta must be pending fragment, got \(delta1)")
    let delta2 = try! parser.parse(mzDeltaMessage("lo"))
    assert(delta2 == .interim("Hello"), "Deltas must accumulate into pending, got \(delta2)")

    let done = try! parser.parse(mzDoneMessage(text: "Hello!"))
    assert(done == .final("Hello!", language: "en"), "Done text must be final (authoritative over accumulated deltas), got \(done)")

    // Accumulator resets after done: the next segment starts fresh.
    let nextDelta = try! parser.parse(mzDeltaMessage("Next"))
    assert(nextDelta == .interim("Next"), "Pending must reset after done, got \(nextDelta)")

    let updated = try! parser.parse(.string("{\"type\":\"session.updated\",\"session\":{}}"))
    assert(updated == .ignored, "session.updated must be ignored, got \(updated)")

    assert(MistralRealtimeEventParser.isDoneEvent(mzDoneMessage(text: "x")), "transcription.done must be recognised as a done message")
    assert(!MistralRealtimeEventParser.isDoneEvent(mzDeltaMessage("x")), "deltas must not be terminal")

    var malformedThrown: Error?
    do { _ = try MistralRealtimeEventParser().parse(.string("not json at all")) }
    catch { malformedThrown = error }
    if let sttError = malformedThrown as? STTError, case .decodingError = sttError {
        // expected
    } else {
        assertionFailure("Malformed JSON must throw decodingError, got \(String(describing: malformedThrown))")
    }

    var errorThrown: Error?
    do {
        _ = try MistralRealtimeEventParser().parse(
            .string("{\"type\":\"error\",\"error\":{\"message\":\"boom\"}}")
        )
    } catch { errorThrown = error }
    mzAssertNetworkError(errorThrown, "Error-type messages must throw a stream error")
}

// MARK: - Batch regression

private func testMistralBatchPathUnchanged() async throws {
    let secrets = mzSecrets()
    // The factory's batch engine for the Mistral preset is the plain
    // OpenAI-compatible engine with the exact pre-#57 request shape.
    let batchDefaults = mzRemoteDefaults()
    let factoryEngine = DictationCoordinator.makeEngineFromPreferences(defaults: batchDefaults, secrets: secrets)
    guard let batchEngine = factoryEngine as? OpenAICompatibleSTTEngine else {
        assertionFailure("Batch preset must build OpenAICompatibleSTTEngine, got \(type(of: factoryEngine))")
        return
    }
    assert(
        batchEngine.endpointURL.absoluteString == "https://api.mistral.ai/v1/audio/transcriptions",
        "Batch endpoint unchanged, got \(batchEngine.endpointURL)"
    )
    let batchRequest = try batchEngine.buildRequest(audioData: Data([0x01, 0x02]), language: nil, prompt: nil, boundary: "MZBOUNDARY")
    let batchBody = String(data: batchRequest.httpBody ?? Data(), encoding: .utf8) ?? ""
    assert(batchBody.contains("name=\"model\"\r\n\r\nvoxtral-mini-latest"), "Batch preset one-click fill model unchanged, body=\(batchBody)")

    // The realtime engine's batch `transcribe` (preview-mode paste on
    // release) delegates to the same batch engine/config, unchanged.
    StubURLProtocol.requestCount = 0
    let seenURL = LockedBox<String?>(nil)
    let seenBody = LockedBox("")
    StubURLProtocol.requestHandler = { request in
        seenURL.withLock { $0 = request.url?.absoluteString }
        // URLSession may move the body onto httpBodyStream for protocol
        // stubs; read whichever carrier holds it.
        let bodyData: Data = {
            if let httpBody = request.httpBody { return httpBody }
            guard let stream = request.httpBodyStream else { return Data() }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 8192)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer[..<count])
            }
            return data
        }()
        seenBody.withLock { $0 = String(data: bodyData, encoding: .utf8) ?? "" }
        return (
            geminiHTTPResponse(url: request.url!, status: 200),
            Data("{\"text\":\"batch hello\",\"duration\":1.5}".utf8)
        )
    }
    let session = makeGeminiStubSession()
    let engine = MistralRealtimeSTTEngine(
        config: OpenAICompatibleConfig(
            baseURL: URL(string: "https://api.mistral.ai/v1")!,
            apiKey: "mistral-test-key",
            model: "voxtral-mini-latest"
        ),
        realtimeModel: mzRealtimeModel,
        session: session,
        transportFactory: MistralFakeTransportFactory(transport: MistralFakeTransport(opened: true))
    )
    let result = try await engine.transcribe(audioData: Data([0x01, 0x02, 0x03]), language: nil, prompt: nil)
    assert(result.text == "batch hello", "Realtime engine batch delegation must return batch text, got \(result.text)")
    assert(seenURL.value == "https://api.mistral.ai/v1/audio/transcriptions", "Batch delegation URL unchanged, got \(seenURL.value ?? "nil")")
    assert(seenBody.value.contains("name=\"model\"\r\n\r\nvoxtral-mini-latest"), "Batch delegation must use the batch model, body=\(seenBody.value)")
}
