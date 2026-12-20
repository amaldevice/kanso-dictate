import Foundation

/// Stateful parser for Mistral Voxtral Realtime pushed events (#57).
///
/// Locked mapping: `transcription.text.delta` fragments accumulate into
/// the current segment's pending text and are never committed early;
/// `transcription.done` carries the full final transcript, which is
/// authoritative — it replaces whatever the deltas accumulated to and
/// is the only text committed. The push bridge's interim model replaces
/// pending per event, so delta accumulation happens here: each parsed
/// delta returns the running concatenation as the interim.
public final class MistralRealtimeEventParser: @unchecked Sendable {
    private let lock = NSLock()
    private var accumulatedPending = ""

    public init() {}

    public func parse(_ message: WebSocketMessage) throws -> PushTranscriptEvent {
        let data = message.data
        struct ErrorDetail: Decodable {
            let message: String?
        }
        struct LiveEvent: Decodable {
            let type: String?
            let text: String?
            let delta: String?
            let language: String?
            let message: String?
            let error: ErrorDetail?
        }
        let decoded: LiveEvent
        do {
            decoded = try JSONDecoder().decode(LiveEvent.self, from: data)
        } catch {
            throw STTError.decodingError("Malformed Mistral realtime event: \(error.localizedDescription)")
        }
        let type = decoded.type ?? ""
        if type == "transcription.done" {
            let finalText = (decoded.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            lock.withLock { accumulatedPending = "" }
            return .final(finalText, language: decoded.language)
        }
        if type == "transcription.text.delta" || type.hasSuffix(".delta") {
            let fragment = decoded.text ?? decoded.delta ?? ""
            let accumulated = lock.withLock { () -> String in
                accumulatedPending += fragment
                return accumulatedPending
            }
            return .interim(accumulated, language: decoded.language)
        }
        if type == "error" || type.contains("error") {
            let detail = decoded.error?.message ?? decoded.message ?? "unknown stream error"
            throw STTError.networkError("Mistral realtime stream error: \(detail)")
        }
        // session.created / session.updated and other non-transcript
        // messages carry no text.
        return .ignored
    }

    /// True for any `transcription.done` message. Mid-session segment
    /// dones are not drain-terminal on their own: the live session
    /// config below also requires the close signal (sent on release)
    /// before a done completes the stop drain.
    public static func isDoneEvent(_ message: WebSocketMessage) -> Bool {
        let data = message.data
        struct TypeOnly: Decodable { let type: String? }
        return (try? JSONDecoder().decode(TypeOnly.self, from: data))?.type == "transcription.done"
    }
}

/// Mistral Voxtral Realtime live engine (#57), beside the existing
/// batch preset (`voxtral-mini-latest` over the OpenAI-compatible
/// transcriptions endpoint, which stays plain `OpenAICompatibleSTTEngine`).
///
/// This is a distinct model and protocol: `voxtral-mini-transcribe-realtime-3`
/// over a dedicated WebSocket (`wss://api.mistral.ai/v1/audio/transcriptions/realtime?model=…`),
/// with `session.update` (PCM s16le 16 kHz + target-streaming-delay)
/// sent before any audio, subdivided base64 `input_audio.append`
/// frames, deltas accumulating as pending, and the `transcription.done`
/// final text committed as authoritative. Release sends
/// `input_audio.end` and drains to the done event (bounded by the
/// bridge stop timeout).
///
/// Capability is conditional by construction: the factory only builds
/// this engine for an explicit realtime selection on a Mistral
/// endpoint (`DictationCoordinator.makeEngine`), so the coordinator's
/// `as? LiveStreamingEngine` gate never attaches live to a batch-only
/// model. `transcribe` delegates to the unchanged batch engine, so
/// preview mode still ends with the batch paste using the batch model.
public final class MistralRealtimeSTTEngine: SpeechToTextEngine, @unchecked Sendable {
    /// Distinct realtime model family (NOT the batch preset model).
    public static let defaultRealtimeModel = "voxtral-mini-transcribe-realtime-3"
    /// Recorded default target streaming delay: Mistral's recommended
    /// 480 ms starting point (accepted values are multiples of 80 from
    /// 80 to 1200, or 2400; higher trades latency for accuracy).
    public static let defaultTargetStreamingDelayMs = 480
    /// Audio frames of 100 ms at 16 kHz, subdivided by the bridge.
    public static let frameSizeSamples = 1600

    public let identifier: String
    public let displayName: String
    public let isLocal: Bool = false
    /// Batch configuration (model/endpoint/key); the preview-mode batch
    /// paste on release uses exactly this, unchanged.
    public let config: OpenAICompatibleConfig
    public let realtimeModel: String
    public let targetStreamingDelayMs: Int

    private let batchEngine: OpenAICompatibleSTTEngine
    private let transportFactory: any WebSocketTransportFactory

    public init(
        config: OpenAICompatibleConfig,
        realtimeModel: String = MistralRealtimeSTTEngine.defaultRealtimeModel,
        targetStreamingDelayMs: Int = MistralRealtimeSTTEngine.defaultTargetStreamingDelayMs,
        session: URLSession = .shared,
        transportFactory: any WebSocketTransportFactory = URLSessionWebSocketTransportFactory()
    ) {
        let resolvedRealtimeModel = Self.normalizedRealtimeModel(realtimeModel)
        self.config = config
        self.realtimeModel = resolvedRealtimeModel
        self.targetStreamingDelayMs = targetStreamingDelayMs
        self.identifier = "remote.\(resolvedRealtimeModel)"
        self.displayName = "Mistral Voxtral Realtime (\(self.realtimeModel))"
        self.batchEngine = OpenAICompatibleSTTEngine(config: config, session: session)
        self.transportFactory = transportFactory
    }

    private var trimmedKey: String? {
        guard let key = config.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            return nil
        }
        return key
    }

    /// Batch transcription, delegated unchanged to the OpenAI-compatible
    /// engine (preview mode pastes this on release; live insertion
    /// never re-pastes it).
    public func transcribe(
        audioData: Data,
        language: String?,
        prompt: String?
    ) async throws -> TranscriptionResult {
        try await batchEngine.transcribe(audioData: audioData, language: language, prompt: prompt)
    }

    // MARK: - Selection predicates (factory + Settings share these)

    /// The Mistral endpoint gate: realtime lives only on Mistral's host.
    public static func isMistralBaseURL(_ baseURL: URL) -> Bool {
        baseURL.host == "api.mistral.ai"
    }

    public static func isMistralBaseURLString(_ baseURLString: String) -> Bool {
        guard let url = URL(string: baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return false
        }
        return isMistralBaseURL(url)
    }

    /// Realtime-family model names only (the batch preset model
    /// `voxtral-mini-latest` is deliberately not one).
    public static func isRealtimeModel(_ model: String) -> Bool {
        model.trimmingCharacters(in: .whitespacesAndNewlines)
            .hasPrefix("voxtral-mini-transcribe-realtime")
    }

    /// Trims the stored realtime model; empty/absent falls back to the
    /// distinct realtime default.
    public static func normalizedRealtimeModel(_ rawModel: String?) -> String {
        let trimmed = rawModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? defaultRealtimeModel : trimmed
    }

    // MARK: - Wire messages

    /// `session.update` sent once the socket opens, before any audio:
    /// PCM s16le at 16 kHz plus the recorded target-streaming-delay
    /// default. Language is omitted (detection) unless one is configured.
    public static func sessionUpdateMessage(targetStreamingDelayMs: Int, language: String?) -> WebSocketMessage {
        var session: [String: Any] = [
            "audio_format": ["encoding": "pcm_s16le", "sample_rate": 16000],
            "target_streaming_delay_ms": targetStreamingDelayMs,
        ]
        if let language {
            let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !trimmed.isEmpty { session["language"] = trimmed }
        }
        let payload: [String: Any] = ["type": "session.update", "session": session]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            return .string(text)
        }
        return .string("{\"type\":\"session.update\",\"session\":{\"audio_format\":{\"encoding\":\"pcm_s16le\",\"sample_rate\":16000},\"target_streaming_delay_ms\":\(targetStreamingDelayMs)}}")
    }

    /// One subdivided PCM16 frame as a base64 `input_audio.append`.
    public static func audioAppendMessage(_ pcmData: Data) -> WebSocketMessage {
        .string("{\"type\":\"input_audio.append\",\"audio\":\"\(pcmData.base64EncodedString())\"}")
    }

    /// Graceful end-of-audio signal sent on release; the server answers
    /// with `transcription.done`.
    public static let inputAudioEndMessage = WebSocketMessage.string("{\"type\":\"input_audio.end\"}")

    // MARK: - Live request

    /// Builds the realtime upgrade request: derived `wss://…/audio/transcriptions/realtime`
    /// endpoint from the configured base URL, `?model=<realtimeModel>`,
    /// Bearer auth with the stored key (same missing-key 401 as the
    /// other live engines, thrown before connecting).
    public func buildLiveRequest(language: String?) throws -> URLRequest {
        guard let key = trimmedKey else {
            throw STTError.httpError(statusCode: 401, message: "Missing Mistral API key. Paste one from Mistral Console in Settings.")
        }
        return try Self.buildLiveRequest(
            baseURL: config.baseURL,
            realtimeModel: realtimeModel,
            authorizationHeader: "Bearer \(key)",
            timeoutInterval: config.timeoutInterval
        )
    }

    public static func buildLiveRequest(
        baseURL: URL,
        realtimeModel: String,
        authorizationHeader: String,
        timeoutInterval: TimeInterval
    ) throws -> URLRequest {
        var components = URLComponents()
        components.scheme = baseURL.scheme == "http" ? "ws" : "wss"
        components.host = baseURL.host
        components.port = baseURL.port
        var path = baseURL.path
        while path.hasSuffix("/") { path.removeLast() }
        if !path.hasSuffix("/audio/transcriptions/realtime") {
            path += "/audio/transcriptions/realtime"
        }
        components.path = path
        components.queryItems = [URLQueryItem(name: "model", value: realtimeModel)]
        guard let url = components.url else {
            throw STTError.invalidEndpoint("Could not construct Mistral realtime URL from base URL '\(baseURL.absoluteString)'")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeoutInterval
        request.setValue(authorizationHeader, forHTTPHeaderField: "Authorization")
        return request
    }
}

/// Live streaming (#57): deltas preview in the HUD (and, with the
/// generalized live-insertion preference on, done-committed text
/// inserts live); with that preference off the unchanged batch path
/// produces the pasted text on release.
extension MistralRealtimeSTTEngine: LiveStreamingEngine {
    public func makeLiveStreamSession(language: String?) async throws -> any LiveStreamSession {
        let request = try buildLiveRequest(language: language)
        let transport = try transportFactory.makeTransport(request: request)
        let parser = MistralRealtimeEventParser()
        let delay = targetStreamingDelayMs
        let sessionLanguage = language
        let closeSignal = MistralCloseSignal()
        let config = PushEventLiveSessionConfig(
            frameSizeSamples: Self.frameSizeSamples,
            parseEvent: { try parser.parse($0) },
            audioMessages: { [Self.audioAppendMessage($0)] },
            // Wire-order only: no setup-complete gating for Mistral.
            // Its parser treats `session.updated` as ignored chatter
            // rather than emitting a setup-complete signal, so audio
            // readiness stays "session.update sent on open, before
            // buffered audio" (unlike Gemini/OpenAI above).
            onOpenMessages: { [Self.sessionUpdateMessage(targetStreamingDelayMs: delay, language: sessionLanguage)] },
            closeMessages: {
                closeSignal.fire()
                return [Self.inputAudioEndMessage]
            },
            // Close-gated terminal (the ElevenLabs pattern): a
            // `transcription.done` only completes the stop drain
            // once release has sent `input_audio.end`. Mid-session
            // segment dones still commit their text via `parse`, but
            // must not latch the drain before the final done arrives.
            isTerminalEvent: { message in
                guard closeSignal.isFired else { return false }
                return MistralRealtimeEventParser.isDoneEvent(message)
            }
        )
        return PushEventLiveSession(transport: transport, config: config)
    }
}

/// One-shot signal set by the bridge close hook so only a
/// `transcription.done` answering `input_audio.end` completes the
/// stop drain (earlier segment dones must not end it).
private final class MistralCloseSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func fire() {
        lock.withLock { fired = true }
    }

    var isFired: Bool {
        lock.withLock { fired }
    }
}
