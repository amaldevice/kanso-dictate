import Foundation

/// OpenAI Realtime transcription protocol constants and pure helpers
/// (#59): qualification, endpoint derivation, wire messages, the
/// delta/completed event mapping, and 16 kHz → 24 kHz PCM upsampling.
///
/// Recorded decisions:
/// - **Capability is conditional.** Live streaming exists only when
///   the configured base URL is OpenAI's (`api.openai.com`) *and* the
///   configured model is a realtime-capable transcription model.
///   Every other OpenAI-compatible endpoint (Groq, Fireworks,
///   Together, Mistral, self-hosted) and OpenAI with a batch-model
///   name stays on the unchanged batch path; the factory only builds
///   `OpenAIRealtimeSTTEngine` (the `LiveStreamingEngine` conformer
///   the coordinator gates on) for qualifying configurations.
/// - **Turn detection is manual.** The session config sends
///   `turn_detection: null`, so there are no automatic item
///   boundaries during a dictation: one item per push-to-talk
///   session. Deltas preview as accumulated pending text; on release
///   `stop()` sends `input_audio_buffer.commit` and the bridge waits
///   (bounded by its stop timeout) for that item's
///   `...transcription.completed` event, whose transcript is the
///   only committed text. The recommended realtime model also does
///   not support server voice-activity detection, so manual commits
///   are the one behaviour that works for every qualified model.
/// - **Audio rate.** The recorder emits 16 kHz mono floats and the
///   Realtime API accepts PCM only at 24 kHz, so each PCM16 frame is
///   linearly upsampled 3:2 before base64 `input_audio_buffer.append`.
public enum OpenAIRealtimeTranscription {
    /// Currently recommended realtime transcription model; used as
    /// the session-config model whenever the user's model setting
    /// does not name a realtime-capable one.
    public static let recommendedModel = "gpt-live-transcribe"

    /// File-compatible batch model sent by the live wrapper's batch
    /// fallback (#75): `/v1/audio/transcriptions` rejects the
    /// realtime-only models with `verbose_json`, so a qualifying
    /// config whose live model is one of those uses this model with
    /// `json` instead.
    public static let batchFallbackModel = "gpt-4o-mini-transcribe"

    /// Realtime-capable models that do not support `verbose_json`
    /// (and are not the batch fallback itself): for these, and only
    /// these, the batch fallback substitutes `batchFallbackModel`.
    /// `gpt-4o-transcribe` / `gpt-4o-mini-transcribe` are
    /// file-compatible as themselves (with `json`).
    public static let modelsWithoutVerboseJSON: [String] = [
        "gpt-live-transcribe",
        "gpt-transcribe",
        "gpt-realtime-whisper",
    ]

    /// Batch model for a resolved live model (#75): the mini
    /// fallback only when the live model doesn't support
    /// `verbose_json`; otherwise the live model unchanged.
    public static func batchFallbackModel(forLiveModel model: String?) -> String {
        let normalized = normalizedModel(model)
        return modelsWithoutVerboseJSON.contains(normalized) ? batchFallbackModel : normalized
    }

    /// Transcription model names the Realtime transcription endpoint
    /// accepts (session-config model ids).
    public static let realtimeCapableModels: [String] = [
        "gpt-live-transcribe",
        "gpt-transcribe",
        "gpt-realtime-whisper",
        "gpt-4o-transcribe",
        "gpt-4o-mini-transcribe",
    ]

    public static let openAIHost = "api.openai.com"

    /// `input_audio_buffer.commit`: sent by `stop()` on release.
    public static let commitMessage = "{\"type\":\"input_audio_buffer.commit\"}"

    private static func normalizedModel(_ model: String?) -> String {
        (model ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Whether the model names a realtime-capable transcription model.
    public static func isRealtimeCapableModel(_ model: String?) -> Bool {
        realtimeCapableModels.contains(normalizedModel(model))
    }

    /// Whether the base URL points at OpenAI's own API host.
    public static func isOpenAIEndpoint(_ baseURL: URL) -> Bool {
        baseURL.host?.lowercased() == openAIHost
    }

    /// The full live-qualification rule: OpenAI endpoint **and**
    /// realtime-capable model.
    public static func qualifies(baseURL: URL, model: String?) -> Bool {
        isOpenAIEndpoint(baseURL) && isRealtimeCapableModel(model)
    }

    /// Session-config model: the user's model when it names a
    /// realtime-capable one, otherwise the recommended default.
    public static func resolvedTranscriptionModel(_ model: String?) -> String {
        let normalized = normalizedModel(model)
        return realtimeCapableModels.contains(normalized) ? normalized : recommendedModel
    }

    /// Derives the Realtime transcription WebSocket endpoint from a
    /// configured batch base URL, mirroring the batch engine's
    /// suffix-aware `endpointURL`: `https://api.openai.com/v1`
    /// (with optional trailing slash or `/audio/transcriptions`
    /// suffix) → `wss://api.openai.com/v1/realtime?intent=transcription`.
    public static func realtimeEndpointURL(from baseURL: URL) -> URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
            ?? URLComponents()
        switch components.scheme?.lowercased() {
        case "http", "ws":
            components.scheme = "ws"
        default:
            components.scheme = "wss"
        }
        var path = components.path
        while path.hasSuffix("/") {
            path = String(path.dropLast())
        }
        if path.hasSuffix("/audio/transcriptions") {
            path = String(path.dropLast("/audio/transcriptions".count))
        }
        if path.isEmpty {
            path = "/v1"
        }
        components.path = path + "/realtime"
        components.queryItems = [URLQueryItem(name: "intent", value: "transcription")]
        return components.url ?? baseURL
    }

    /// The `session.update` transcription configuration sent on open,
    /// before any audio (the bridge flushes queued audio only after
    /// the on-open messages). No language field is sent: the app has
    /// no per-provider language setting, so the session auto-detects.
    public static func sessionUpdateMessage(model: String) throws -> WebSocketMessage {
        let payload: [String: Any] = [
            "type": "session.update",
            "session": [
                "type": "transcription",
                "audio": [
                    "input": [
                        "format": ["type": "audio/pcm", "rate": 24000],
                        "transcription": ["model": model],
                        "turn_detection": NSNull(),
                    ] as [String: Any],
                ] as [String: Any],
            ] as [String: Any],
        ]
        do {
            let data = try JSONSerialization.data(withJSONObject: payload)
            guard let json = String(data: data, encoding: .utf8) else {
                throw STTError.decodingError("Could not encode OpenAI Realtime session.update as UTF-8.")
            }
            return .string(json)
        } catch let error as STTError {
            throw error
        } catch {
            // Fail loudly: a bare `session.update` would leave the
            // session unconfigured while audio streams anyway.
            throw STTError.decodingError("Could not encode OpenAI Realtime session.update: \(error.localizedDescription)")
        }
    }

    /// One `input_audio_buffer.append` for a 16 kHz PCM16 frame:
    /// upsampled to 24 kHz, base64-encoded.
    public static func audioAppendMessage(fromPCM16Frame frame: Data) -> WebSocketMessage {
        let audio = upsampled24000HzPCM16(frame).base64EncodedString()
        return .string("{\"type\":\"input_audio_buffer.append\",\"audio\":\"\(audio)\"}")
    }

    /// Linear-interpolation upsampling of little-endian PCM16 from
    /// 16 kHz to 24 kHz (3 output samples per 2 input samples).
    /// Interpolation is per frame; frame-boundary artefacts are
    /// inaudible to transcription. Odd trailing bytes are ignored.
    public static func upsampled24000HzPCM16(_ data: Data) -> Data {
        var samples: [Int16] = []
        samples.reserveCapacity(data.count / 2)
        var index = data.startIndex
        while index + 1 < data.endIndex {
            let low = UInt16(data[index])
            let high = UInt16(data[index + 1])
            samples.append(Int16(bitPattern: low | (high << 8)))
            index += 2
        }
        guard !samples.isEmpty else { return Data() }
        let outputCount = samples.count * 3 / 2
        var result = Data(capacity: outputCount * 2)
        for i in 0..<outputCount {
            let position = Double(i) * 2.0 / 3.0
            let lower = Int(position)
            let fraction = position - Double(lower)
            let a = Double(samples[lower])
            let b = lower + 1 < samples.count ? Double(samples[lower + 1]) : a
            let value = a + (b - a) * fraction
            let clamped = max(-32768.0, min(32767.0, value.rounded()))
            var le = Int16(clamped).littleEndian
            withUnsafeBytes(of: &le) { result.append(contentsOf: $0) }
        }
        return result
    }

    /// Terminal-event predicate for the bridge drain: with manual
    /// turn detection no `completed` event can arrive before the
    /// release commit, so the first one received while `stop()` is
    /// draining is the flushed item's final transcript.
    public static func isCompletedEvent(_ message: WebSocketMessage) -> Bool {
        serverEventType(of: message) == "conversation.item.input_audio_transcription.completed"
    }

    private static func serverEventType(of message: WebSocketMessage) -> String? {
        let data = message.data
        struct Envelope: Decodable { let type: String? }
        return (try? JSONDecoder().decode(Envelope.self, from: data))?.type
    }

    /// Parses one pushed Realtime message into the bridge's event
    /// model. Deltas accumulate per `item_id` in `accumulator` and
    /// surface as `.interim` with the accumulated pending text for
    /// the current item (never committed); the completed item's
    /// transcript surfaces as `.final` verbatim (authoritative, even
    /// when it differs from the concatenated deltas). `session.updated`
    /// emits the setup-complete signal; other session/buffer
    /// lifecycle events are ignored; `error` and
    /// `...transcription.failed` throw stream errors, as does
    /// malformed JSON.
    public static func parseLiveEvent(
        _ message: WebSocketMessage,
        accumulator: OpenAIRealtimeDeltaAccumulator
    ) throws -> PushTranscriptEvent {
        let data = message.data
        struct StreamError: Decodable {
            let message: String?
            let code: String?
        }
        struct LiveMessage: Decodable {
            let type: String?
            let item_id: String?
            let delta: String?
            let transcript: String?
            let error: StreamError?
        }
        let decoded: LiveMessage
        do {
            decoded = try JSONDecoder().decode(LiveMessage.self, from: data)
        } catch {
            throw STTError.decodingError("Malformed OpenAI Realtime live event: \(error.localizedDescription)")
        }
        switch decoded.type {
        case "session.updated":
            // Setup acknowledgement: releases setup-gated audio.
            return .setupComplete
        case "conversation.item.input_audio_transcription.delta":
            guard let delta = decoded.delta else {
                throw STTError.decodingError("OpenAI Realtime transcription delta missing delta text.")
            }
            let pending = accumulator.append(delta: delta, itemID: decoded.item_id ?? "")
            return .interim(pending)
        case "conversation.item.input_audio_transcription.completed":
            guard let transcript = decoded.transcript else {
                throw STTError.decodingError("OpenAI Realtime transcription completed event missing transcript.")
            }
            accumulator.clear(itemID: decoded.item_id ?? "")
            return .final(transcript.trimmingCharacters(in: .whitespacesAndNewlines))
        case "conversation.item.input_audio_transcription.failed":
            let detail = decoded.error?.message ?? decoded.error?.code ?? "unknown transcription failure"
            throw STTError.networkError("OpenAI Realtime transcription failed: \(detail)")
        case "error":
            let detail = decoded.error?.message ?? decoded.error?.code ?? "unknown stream error"
            throw STTError.networkError("OpenAI Realtime error: \(detail)")
        default:
            return .ignored
        }
    }
}

/// Per-item pending-delta accumulator for one live session. The
/// bridge's `.interim` replaces pending wholesale, so deltas (which
/// arrive as fragments) are concatenated here per `item_id` first.
public final class OpenAIRealtimeDeltaAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var pendingByItem: [String: String] = [:]

    public init() {}

    /// Appends one delta fragment and returns the item's accumulated
    /// pending text.
    public func append(delta: String, itemID: String) -> String {
        lock.withLock {
            let accumulated = (pendingByItem[itemID] ?? "") + delta
            pendingByItem[itemID] = accumulated
            return accumulated
        }
    }

    /// Drops an item's accumulated deltas once its completed
    /// transcript has been emitted as the authoritative final.
    public func clear(itemID: String) {
        lock.withLock { pendingByItem[itemID] = nil }
    }
}

/// Live-capable wrapper over `OpenAICompatibleSTTEngine` (#59).
///
/// The plain batch engine deliberately does **not** conform to
/// `LiveStreamingEngine`: the coordinator gates live preview and
/// insertion purely on that conformance, so exposing it
/// unconditionally would make Groq/Fireworks/Together/self-hosted
/// configs look live-capable. The factory builds this wrapper only
/// for qualifying configurations (OpenAI endpoint + realtime-capable
/// model); every other remote config keeps the batch-only engine
/// and its exact current behaviour. Batch transcription delegates
/// to the wrapped engine, so preview mode still finishes with the
/// same-provider batch paste on release; for a qualifying config
/// whose live model lacks `verbose_json` support the wrapped engine
/// sends the file-compatible fallback model (#75), while the live
/// path keeps the configured realtime model (`liveModel`).
public final class OpenAIRealtimeSTTEngine: LiveStreamingEngine, @unchecked Sendable {
    public let batchEngine: OpenAICompatibleSTTEngine
    /// Configured model for the live path, before any batch-fallback
    /// model substitution on `batchEngine`.
    public let liveModel: String
    public let identifier: String
    public let displayName: String
    public let isLocal: Bool

    private let transportFactory: any WebSocketTransportFactory

    public var config: OpenAICompatibleConfig { batchEngine.config }

    public init(
        batchEngine: OpenAICompatibleSTTEngine,
        transportFactory: any WebSocketTransportFactory = URLSessionWebSocketTransportFactory()
    ) {
        self.liveModel = batchEngine.config.model
        if OpenAIRealtimeTranscription.qualifies(baseURL: batchEngine.config.baseURL, model: batchEngine.config.model) {
            // Conditional fallback (#75): only realtime-only models
            // without verbose_json support are substituted; the
            // file-compatible gpt-4o transcribe models batch as
            // themselves.
            self.batchEngine = batchEngine.replacingModel(
                OpenAIRealtimeTranscription.batchFallbackModel(forLiveModel: batchEngine.config.model)
            )
        } else {
            self.batchEngine = batchEngine
        }
        // Wrapper identity stays the configured engine's, even when
        // the batch engine was cloned onto the fallback model.
        self.identifier = batchEngine.identifier
        self.displayName = batchEngine.displayName
        self.isLocal = batchEngine.isLocal
        self.transportFactory = transportFactory
    }

    public convenience init(
        config: OpenAICompatibleConfig,
        session: URLSession = .shared,
        transportFactory: any WebSocketTransportFactory = URLSessionWebSocketTransportFactory()
    ) {
        self.init(
            batchEngine: OpenAICompatibleSTTEngine(config: config, session: session),
            transportFactory: transportFactory
        )
    }

    private var trimmedKey: String? {
        guard let key = config.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            return nil
        }
        return key
    }

    /// Batch endpoint, forwarded unchanged.
    public var endpointURL: URL { batchEngine.endpointURL }

    /// Session-config transcription model for the live path.
    public var resolvedTranscriptionModel: String {
        OpenAIRealtimeTranscription.resolvedTranscriptionModel(liveModel)
    }

    /// Builds the multipart batch request via the wrapped engine.
    public func buildRequest(
        audioData: Data,
        language: String?,
        prompt: String?,
        boundary: String = "Boundary-\(UUID().uuidString)"
    ) throws -> URLRequest {
        try batchEngine.buildRequest(audioData: audioData, language: language, prompt: prompt, boundary: boundary)
    }

    public func transcribe(
        audioData: Data,
        language: String?,
        prompt: String?
    ) async throws -> TranscriptionResult {
        try await batchEngine.transcribe(audioData: audioData, language: language, prompt: prompt)
    }

    /// Builds the Realtime transcription upgrade request: derived
    /// `wss` endpoint with the transcription intent and Bearer auth
    /// with the stored key. A non-qualifying endpoint/model throws a
    /// typed 400 explaining the combination is batch-only, and a
    /// missing key throws the shared 401 — both before connecting,
    /// so batch dictation is never disturbed.
    public func buildLiveRequest(language: String?) throws -> URLRequest {
        guard OpenAIRealtimeTranscription.qualifies(baseURL: config.baseURL, model: liveModel) else {
            throw STTError.httpError(
                statusCode: 400,
                message: "OpenAI Realtime live streaming requires OpenAI's endpoint (https://api.openai.com/v1) with a realtime transcription model (\(OpenAIRealtimeTranscription.realtimeCapableModels.joined(separator: ", "))). This endpoint/model combination is batch-only — dictation continues via the batch transcription endpoint."
            )
        }
        guard let key = trimmedKey else {
            throw STTError.httpError(statusCode: 401, message: "Missing OpenAI API key. Paste one from the OpenAI platform in Settings.")
        }
        var request = URLRequest(
            url: OpenAIRealtimeTranscription.realtimeEndpointURL(from: config.baseURL)
        )
        request.timeoutInterval = config.timeoutInterval
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }

    public func makeLiveStreamSession(language: String?) async throws -> any LiveStreamSession {
        // The session config intentionally sends no language hint:
        // the app has no per-provider language setting (auto-detect),
        // matching the batch path's nil language from the coordinator.
        _ = language
        let request = try buildLiveRequest(language: language)
        let transport = try transportFactory.makeTransport(request: request)
        let accumulator = OpenAIRealtimeDeltaAccumulator()
        let model = resolvedTranscriptionModel
        // Encoded eagerly so a serialization failure fails session
        // setup loudly here instead of silently streaming audio
        // into an unconfigured session.
        let setupMessage = try OpenAIRealtimeTranscription.sessionUpdateMessage(model: model)
        let config = PushEventLiveSessionConfig(
            // 0.5 s of 16 kHz audio per append (before upsampling).
            frameSizeSamples: 8_000,
            parseEvent: { message in
                try OpenAIRealtimeTranscription.parseLiveEvent(message, accumulator: accumulator)
            },
            audioMessages: { frame in
                [OpenAIRealtimeTranscription.audioAppendMessage(fromPCM16Frame: frame)]
            },
            onOpenMessages: {
                [setupMessage]
            },
            closeMessages: {
                [.string(OpenAIRealtimeTranscription.commitMessage)]
            },
            isTerminalEvent: { message in
                OpenAIRealtimeTranscription.isCompletedEvent(message)
            },
            // Audio waits for `session.updated`: the server must
            // have applied the transcription session config first.
            requiresSetupComplete: true
        )
        return PushEventLiveSession(transport: transport, config: config)
    }
}
