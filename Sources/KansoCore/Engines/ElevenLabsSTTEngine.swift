import Foundation

/// Configuration for the ElevenLabs Scribe Remote STT Engine.
public struct ElevenLabsSTTConfig: Sendable, Equatable {
    public static let defaultModel = "scribe_v2"
    public static let transcribeURL = URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!
    /// Recorded realtime model default (#60): the batch `scribe_v2`
    /// model has no realtime endpoint; live sessions use the named
    /// realtime Scribe model below.
    public static let defaultLiveModel = "scribe_v2_realtime"
    /// Realtime model ids accepted on the live endpoint; a batch-model
    /// setting naming one passes through, anything else maps to
    /// `defaultLiveModel` (see `resolvedLiveModel(for:)`).
    public static let supportedLiveModels = ["scribe_v2_realtime", "scribe_v3_live"]
    /// Recorded commit-strategy default (#60): `vad` commits a segment
    /// when the provider detects silence, which is what makes committed
    /// text appear across pauses during one dictation. The provider's
    /// `manual` default would commit nothing until the client commits,
    /// leaving live insertion nothing to insert mid-dictation.
    public static let defaultCommitStrategy = "vad"
    public static let liveURL = URL(string: "wss://api.elevenlabs.io/v1/speech-to-text/realtime")!
    public static let sessionTokenURL = URL(string: "https://api.elevenlabs.io/v1/single-use-token/realtime_scribe")!

    /// Explicit batch-to-live model mapping: realtime model ids pass
    /// through; the batch setting (`scribe_v2` by default) and any
    /// unknown/empty value map to the recorded `defaultLiveModel`.
    public static func resolvedLiveModel(for batchModel: String) -> String {
        let trimmed = batchModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return supportedLiveModels.contains(trimmed) ? trimmed : defaultLiveModel
    }

    public let apiKey: String?
    public let model: String
    public let timeoutInterval: TimeInterval

    public init(
        apiKey: String? = nil,
        model: String = defaultModel,
        timeoutInterval: TimeInterval = 30.0
    ) {
        self.apiKey = apiKey
        self.model = model
        self.timeoutInterval = timeoutInterval
    }
}

/// Remote STT engine backed by ElevenLabs Scribe (`POST /v1/speech-to-text`).
/// Also conforms to `LiveStreamingEngine` (#60): live sessions stream
/// Scribe realtime partial/committed transcripts to the HUD while
/// recording (and insert committed text live when the generalized
/// live-insertion preference is on); the batch Scribe call below remains
/// the preview-mode final paste and the fallback on live failure.
/// Auth uses the `xi-api-key` header, NOT Bearer.
public final class ElevenLabsSTTEngine: SpeechToTextEngine, @unchecked Sendable {
    public let identifier: String
    public let displayName: String
    public let isLocal: Bool = false
    public let config: ElevenLabsSTTConfig

    private let session: URLSession
    private let transportFactory: any WebSocketTransportFactory

    private let setupLatencyLock = NSLock()
    private var storedLastLiveSetupLatency: TimeInterval?

    /// Wall-clock seconds spent on the most recent live-session setup
    /// (single-use-token REST call + request/transport construction).
    /// Recorded per #60 so the token flow's added setup latency is
    /// measurable in dogfood; approximate, not a billing input.
    public var lastLiveSetupLatency: TimeInterval? {
        setupLatencyLock.withLock { storedLastLiveSetupLatency }
    }

    private func recordLiveSetupLatency(_ value: TimeInterval) {
        setupLatencyLock.withLock { storedLastLiveSetupLatency = value }
    }

    public init(
        config: ElevenLabsSTTConfig,
        session: URLSession = .shared,
        transportFactory: any WebSocketTransportFactory = URLSessionWebSocketTransportFactory()
    ) {
        self.config = config
        self.identifier = "elevenlabs.\(config.model.replacingOccurrences(of: "_", with: "-"))"
        self.displayName = "ElevenLabs (\(config.model))"
        self.session = session
        self.transportFactory = transportFactory
    }

    private var trimmedKey: String? {
        guard let key = config.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { return nil }
        return key
    }

    /// Builds the Scribe multipart request carrying the WAV file + model id.
    /// Scribe v2 exposes no vocabulary-bias field, so prompt is intentionally unused.
    public func buildRequest(audioData: Data, language: String?, boundary: String = "Boundary-\(UUID().uuidString)") throws -> URLRequest {
        guard !audioData.isEmpty else { throw STTError.emptyAudioData }
        guard let key = trimmedKey else {
            throw STTError.httpError(statusCode: 401, message: "Missing ElevenLabs API key. Paste one from the ElevenLabs dashboard in Settings.")
        }
        var request = URLRequest(url: ElevenLabsSTTConfig.transcribeURL)
        request.httpMethod = "POST"
        request.timeoutInterval = config.timeoutInterval
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        func appendField(name: String, value: String) {
            body.append(contentsOf: "--\(boundary)\r\n".utf8)
            body.append(contentsOf: "Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8)
            body.append(contentsOf: "\(value)\r\n".utf8)
        }
        appendField(name: "model_id", value: config.model)
        if let language, !language.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            appendField(name: "language_code", value: language)
        }
        body.append(contentsOf: "--\(boundary)\r\n".utf8)
        body.append(contentsOf: "Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n".utf8)
        body.append(contentsOf: "Content-Type: audio/wav\r\n\r\n".utf8)
        body.append(audioData)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
        request.httpBody = body
        return request
    }

    public func transcribe(audioData: Data, language: String?, prompt: String?) async throws -> TranscriptionResult {
        let request = try buildRequest(audioData: audioData, language: language)
        let startTime = CFAbsoluteTimeGetCurrent()
        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: request) } catch {
            throw STTError.networkError(error.localizedDescription)
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw STTError.networkError("Invalid non-HTTP response received.")
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            throw mapHTTPError(statusCode: httpResponse.statusCode, serverMessage: parseErrorMessage(from: data, statusCode: httpResponse.statusCode))
        }
        return try parseSuccessResponse(from: data, fallbackDuration: CFAbsoluteTimeGetCurrent() - startTime, language: language)
    }

    private func mapHTTPError(statusCode: Int, serverMessage: String) -> STTError {
        switch statusCode {
        case 400: return .httpError(statusCode: statusCode, message: "Invalid ElevenLabs request (check audio/model): \(serverMessage)")
        case 401, 403: return .httpError(statusCode: statusCode, message: "Invalid ElevenLabs API key: \(serverMessage)")
        case 429: return .httpError(statusCode: statusCode, message: "ElevenLabs quota exceeded: \(serverMessage)")
        case 500...599: return .httpError(statusCode: statusCode, message: "ElevenLabs service unavailable (HTTP \(statusCode)): \(serverMessage)")
        default: return .httpError(statusCode: statusCode, message: serverMessage)
        }
    }

    private func parseErrorMessage(from data: Data, statusCode: Int) -> String {
        struct Detail: Decodable { let message: String? }
        struct Wrapper: Decodable { let detail: Detail?; let message: String?; let error: String? }
        if let decoded = try? JSONDecoder().decode(Wrapper.self, from: data) {
            for msg in [decoded.detail?.message, decoded.message, decoded.error] { if let msg, !msg.isEmpty { return msg } }
        }
        if let text = String(data: data, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        return "Unknown error (HTTP \(statusCode))"
    }

    private func parseSuccessResponse(from data: Data, fallbackDuration: Double, language: String?) throws -> TranscriptionResult {
        struct ScribeResponse: Decodable { let text: String?; let duration: Double?; let duration_seconds: Double?; let language_code: String? }
        do {
            let decoded = try JSONDecoder().decode(ScribeResponse.self, from: data)
            guard let raw = decoded.text else { throw STTError.decodingError("Scribe response missing text.") }
            return TranscriptionResult(
                text: raw.trimmingCharacters(in: .whitespacesAndNewlines),
                durationSeconds: decoded.duration ?? decoded.duration_seconds ?? fallbackDuration,
                engineIdentifier: identifier,
                language: decoded.language_code.map { $0 == "eng" ? "en" : $0 } ?? language,
                timestamp: Date()
            )
        } catch let err as STTError { throw err } catch { throw STTError.decodingError(error.localizedDescription) }
    }
}

/// Live streaming (#60): Scribe realtime over WebSocket.
///
/// Authentication decision (recorded per ticket): use the provider's
/// client-side streaming flow — create a single-use session token via
/// `POST /v1/single-use-token/realtime_scribe` with the stored
/// `xi-api-key`, then connect with `?token=`. The direct `xi-api-key`
/// WebSocket alternative exists for server-side clients; the token flow
/// keeps the long-lived key off the streaming connection (tokens are
/// single-use and expire after 15 minutes) at the cost of one REST
/// round-trip per dictation, measured in `lastLiveSetupLatency`.
/// Missing/invalid key or token-setup failure throws before connecting,
/// so the coordinator's live-error path preserves the batch fallback.
extension ElevenLabsSTTEngine: LiveStreamingEngine {
    /// Live model resolved from the batch model setting.
    public var resolvedLiveModel: String {
        ElevenLabsSTTConfig.resolvedLiveModel(for: config.model)
    }

    public func makeLiveStreamSession(language: String?) async throws -> any LiveStreamSession {
        let startedAt = CFAbsoluteTimeGetCurrent()
        do {
            guard let key = trimmedKey else {
                throw STTError.httpError(statusCode: 401, message: "Missing ElevenLabs API key. Paste one from the ElevenLabs dashboard in Settings.")
            }
            let token = try await createSessionToken(apiKey: key)
            let request = try buildLiveRequest(language: language, token: token)
            let liveSession = try Self.makeLiveSession(request: request, transportFactory: transportFactory)
            recordLiveSetupLatency(CFAbsoluteTimeGetCurrent() - startedAt)
            return liveSession
        } catch {
            recordLiveSetupLatency(CFAbsoluteTimeGetCurrent() - startedAt)
            throw error
        }
    }

    /// Creates a single-use realtime Scribe session token (REST, stored
    /// key). Failures map through the batch path's `mapHTTPError` so an
    /// invalid key reads the same in live setup and batch transcription.
    private func createSessionToken(apiKey: String) async throws -> String {
        let request = Self.buildTokenRequest(apiKey: apiKey, timeoutInterval: config.timeoutInterval)
        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: request) } catch {
            throw STTError.networkError(error.localizedDescription)
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw STTError.networkError("Invalid non-HTTP response received.")
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            throw mapHTTPError(statusCode: httpResponse.statusCode, serverMessage: parseErrorMessage(from: data, statusCode: httpResponse.statusCode))
        }
        struct TokenResponse: Decodable { let token: String? }
        do {
            let decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
            guard let token = decoded.token?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
                throw STTError.decodingError("ElevenLabs session-token response missing token.")
            }
            return token
        } catch let err as STTError {
            throw err
        } catch {
            throw STTError.decodingError(error.localizedDescription)
        }
    }

    /// Builds the single-use-token REST request (stored key, like batch).
    /// A missing key throws the same 401 as `buildRequest`.
    public func buildTokenRequest() throws -> URLRequest {
        guard let key = trimmedKey else {
            throw STTError.httpError(statusCode: 401, message: "Missing ElevenLabs API key. Paste one from the ElevenLabs dashboard in Settings.")
        }
        return Self.buildTokenRequest(apiKey: key, timeoutInterval: config.timeoutInterval)
    }

    public static func buildTokenRequest(apiKey: String, timeoutInterval: TimeInterval) -> URLRequest {
        var request = URLRequest(url: ElevenLabsSTTConfig.sessionTokenURL)
        request.httpMethod = "POST"
        request.timeoutInterval = timeoutInterval
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        return request
    }

    /// Builds the realtime upgrade request: created session token in the
    /// query, PCM16 16 kHz, recorded VAD commit strategy, mapped live
    /// model, and `language_code` only when a language is configured
    /// (otherwise provider detection, matching batch).
    public func buildLiveRequest(language: String?, token: String) throws -> URLRequest {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            throw STTError.httpError(statusCode: 400, message: "Missing ElevenLabs live session token. Live setup did not return a token; check your ElevenLabs API key in Settings.")
        }
        var components = URLComponents(url: ElevenLabsSTTConfig.liveURL, resolvingAgainstBaseURL: false)!
        var items: [URLQueryItem] = [
            URLQueryItem(name: "model_id", value: resolvedLiveModel),
            URLQueryItem(name: "audio_format", value: "pcm_16000"),
            URLQueryItem(name: "commit_strategy", value: ElevenLabsSTTConfig.defaultCommitStrategy),
            URLQueryItem(name: "token", value: trimmedToken),
        ]
        if let language {
            let trimmedLanguage = language.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedLanguage.isEmpty {
                items.append(URLQueryItem(name: "language_code", value: trimmedLanguage))
            }
        }
        components.queryItems = items
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = config.timeoutInterval
        return request
    }

    /// Builds the push-event bridge for an already-built live request:
    /// PCM16 is sent as base64 `input_audio_chunk` JSON (subdivided to
    /// 0.5 s frames per provider guidance); release sends the empty
    /// final-commit chunk, and the first committed transcript answering
    /// it completes the bridge drain. Audio before socket-open is
    /// buffered in order by the bridge.
    public static func makeLiveSession(
        request: URLRequest,
        transportFactory: any WebSocketTransportFactory
    ) throws -> any LiveStreamSession {
        let transport = try transportFactory.makeTransport(request: request)
        let closeSignal = ElevenLabsCloseSignal()
        let config = PushEventLiveSessionConfig(
            frameSizeSamples: 8_000,
            parseEvent: Self.parseLiveEvent,
            audioMessages: { [.string(Self.encodeAudioChunk($0, commit: false))] },
            closeMessages: {
                closeSignal.fire()
                return [.string(Self.encodeAudioChunk(Data(), commit: true))]
            },
            isTerminalEvent: { message in
                guard closeSignal.isFired else { return false }
                return Self.messageType(of: message) == "committed_transcript"
            },
            // The first post-close commit may be an earlier in-flight
            // VAD segment; settle briefly so the final segment lands
            // before stop completes (#76).
            terminalSettleInterval: 1.5
        )
        return PushEventLiveSession(transport: transport, config: config)
    }

    /// Encodes one `input_audio_chunk` wire message (base64 PCM16,
    /// 16 kHz); the empty-audio `commit: true` form is the session-close
    /// message `stop()` sends before draining.
    public static func encodeAudioChunk(_ pcmData: Data, commit: Bool) -> String {
        let commitFlag = commit ? "true" : "false"
        return "{\"message_type\":\"input_audio_chunk\",\"audio_base_64\":\"\(pcmData.base64EncodedString())\",\"commit\":\(commitFlag),\"sample_rate\":16000}"
    }

    private static func messageType(of message: WebSocketMessage) -> String? {
        let data = message.data
        struct Head: Decodable { let message_type: String? }
        return (try? JSONDecoder().decode(Head.self, from: data))?.message_type
    }

    private static let liveErrorMessageTypes: Set<String> = [
        "error", "auth_error", "quota_exceeded", "transcriber_error", "input_error",
        "invalid_request", "commit_throttled", "unaccepted_terms", "rate_limited",
        "queue_overflow", "resource_exhausted", "session_time_limit_exceeded",
        "chunk_size_exceeded", "insufficient_audio_activity",
    ]

    /// Parses one pushed Scribe message into the bridge's event model:
    /// `partial_transcript` replaces pending and is never committed;
    /// `committed_transcript` appends to committed in arrival order.
    /// `session_started`, the timestamps/diarization/entity variants,
    /// and unknown types are ignored (never double-committed); provider
    /// error types throw a stream error, malformed JSON a decoding error.
    public static func parseLiveEvent(_ message: WebSocketMessage) throws -> PushTranscriptEvent {
        let data = message.data
        struct LiveMessage: Decodable {
            let message_type: String?
            let text: String?
            let error: String?
        }
        let decoded: LiveMessage
        do {
            decoded = try JSONDecoder().decode(LiveMessage.self, from: data)
        } catch {
            throw STTError.decodingError("Malformed ElevenLabs live event: \(error.localizedDescription)")
        }
        guard let type = decoded.message_type else {
            throw STTError.decodingError("ElevenLabs live event missing message_type.")
        }
        switch type {
        case "partial_transcript":
            guard let text = decoded.text else {
                throw STTError.decodingError("ElevenLabs partial_transcript missing text.")
            }
            return .interim(text.trimmingCharacters(in: .whitespacesAndNewlines))
        case "committed_transcript":
            guard let text = decoded.text else {
                throw STTError.decodingError("ElevenLabs committed_transcript missing text.")
            }
            return .final(text.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            if liveErrorMessageTypes.contains(type) {
                let detail = decoded.error ?? "unknown stream error"
                throw STTError.networkError("ElevenLabs live stream error (\(type)): \(detail)")
            }
            return .ignored
        }
    }
}

/// One-shot signal set by the bridge close hook so only a committed
/// transcript answering the final commit completes the stop drain
/// (earlier VAD commits must not end it before the tail arrives).
private final class ElevenLabsCloseSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func fire() {
        lock.withLock { fired = true }
    }

    var isFired: Bool {
        lock.withLock { fired }
    }
}
