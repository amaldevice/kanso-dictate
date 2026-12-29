import Foundation

/// Configuration for the AssemblyAI Remote STT Engine (async batch
/// polling, plus v3 streaming live sessions — see the
/// `LiveStreamingEngine` extension below).
public struct AssemblyAISTTConfig: Sendable, Equatable {
    public static let defaultModel = "universal-2"
    public static let baseURL = URL(string: "https://api.assemblyai.com")!

    /// Decided streaming speech model for the default batch model
    /// (#55): AssemblyAI's notetaker/dictation streaming model
    /// (`speech_model` on `wss://streaming.assemblyai.com/v3/ws`).
    public static let defaultStreamingModel = "assemblyai-stt-3-7-realtime"

    /// Recorded batch → streaming model mapping (#55). The Settings
    /// model field holds a *batch* model name, which must never be sent
    /// to the streaming endpoint silently: live sessions resolve the
    /// stored name through this table (keys normalized by trimming and
    /// lowercasing) and refuse to connect for names with no entry.
    /// Already-streaming names map to themselves; retired streaming
    /// names map to their current replacement.
    public static let streamingModelMapping: [String: String] = [
        "universal-2": "assemblyai-stt-3-7-realtime",
        "universal": "assemblyai-stt-3-7-realtime",
        "assemblyai-stt-3-7": "assemblyai-stt-3-7-realtime",
        "universal-3-pro": "assemblyai-stt-3-7-realtime-agent",
        "universal-3-5-pro": "assemblyai-stt-3-7-realtime-agent",
        "assemblyai-stt-3-7-realtime": "assemblyai-stt-3-7-realtime",
        "assemblyai-stt-3-7-realtime-agent": "assemblyai-stt-3-7-realtime-agent",
        "universal-3-6-pro": "universal-3-6-pro",
        "universal-streaming-multilingual": "assemblyai-stt-3-7-realtime",
        "universal-streaming-english": "assemblyai-stt-3-7-realtime",
    ]

    /// Resolves a stored batch model name to its streaming speech model
    /// via `streamingModelMapping`. Blank names fall back to
    /// `defaultModel` (migration-safe for configs predating the field).
    /// Names with no recorded mapping throw `httpError(400)` before any
    /// connection attempt, so the coordinator's live-error path keeps
    /// the batch transcription available as preview-mode fallback.
    public static func streamingModel(forBatchModel model: String) throws -> String {
        let normalized = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let key = normalized.isEmpty ? defaultModel : normalized
        guard let mapped = streamingModelMapping[key] else {
            let supported = streamingModelMapping.keys.sorted().joined(separator: ", ")
            throw STTError.httpError(
                statusCode: 400,
                message: "Unsupported AssemblyAI model '\(model)' for live streaming. The Settings model is a batch model and has no recorded streaming equivalent; live streaming supports: \(supported). Batch transcription remains available."
            )
        }
        return mapped
    }

    public let apiKey: String?
    public let model: String
    public let timeoutInterval: TimeInterval
    public let pollInterval: TimeInterval
    public let maxPollAttempts: Int

    public init(
        apiKey: String? = nil,
        model: String = defaultModel,
        timeoutInterval: TimeInterval = 30.0,
        pollInterval: TimeInterval = 1.0,
        maxPollAttempts: Int = 60
    ) {
        self.apiKey = apiKey
        self.model = model
        self.timeoutInterval = timeoutInterval
        self.pollInterval = pollInterval
        self.maxPollAttempts = maxPollAttempts
    }
}

/// Remote STT engine backed by AssemblyAI async transcription
/// (`POST /v1/upload` bytes, `POST /v1/transcript`, poll `GET /v1/transcript/{id}`).
/// Also conforms to `LiveStreamingEngine` (#55): live sessions stream
/// v3 `Turn` results to the HUD while recording (and, with the
/// generalized live-insertion preference on, insert end-of-turn Turns
/// into the target app); with that preference off the unchanged batch
/// path produces the pasted text on release.
public final class AssemblyAISTTEngine: SpeechToTextEngine, @unchecked Sendable {
    public let identifier: String
    public let displayName: String
    public let isLocal: Bool = false
    public let config: AssemblyAISTTConfig

    private let session: URLSession
    private let transportFactory: any WebSocketTransportFactory

    public static let baseLiveURL = URL(string: "wss://streaming.assemblyai.com/v3/ws")!

    public init(
        config: AssemblyAISTTConfig,
        session: URLSession = .shared,
        transportFactory: any WebSocketTransportFactory = URLSessionWebSocketTransportFactory()
    ) {
        self.config = config
        self.identifier = "assemblyai.\(config.model)"
        self.displayName = "AssemblyAI (\(config.model))"
        self.session = session
        self.transportFactory = transportFactory
    }

    private var trimmedKey: String? {
        guard let key = config.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { return nil }
        return key
    }

    /// Splits a vocabulary prompt into word-boost terms (cap ~100).
    public static func wordBoost(from prompt: String?) -> [String]? {
        guard let prompt else { return nil }
        let terms = prompt.components(separatedBy: CharacterSet(charactersIn: ",\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !terms.isEmpty else { return nil }
        return Array(terms.prefix(100))
    }

    /// Builds the raw-bytes upload request (`POST /v1/upload`).
    public func buildUploadRequest(audioData: Data) throws -> URLRequest {
        guard !audioData.isEmpty else { throw STTError.emptyAudioData }
        guard let key = trimmedKey else {
            throw STTError.httpError(statusCode: 401, message: "Missing AssemblyAI API key. Paste one from the AssemblyAI dashboard in Settings.")
        }
        var request = URLRequest(url: Self.baseUploadURL)
        request.httpMethod = "POST"
        request.timeoutInterval = config.timeoutInterval
        request.setValue(key, forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = audioData
        return request
    }

    public static var baseUploadURL: URL { AssemblyAISTTConfig.baseURL.appendingPathComponent("/v1/upload") }
    public static var baseTranscriptURL: URL { AssemblyAISTTConfig.baseURL.appendingPathComponent("/v1/transcript") }

    /// Builds the transcript-create request (`POST /v1/transcript`).
    public func buildCreateRequest(audioURL: String, language: String?, prompt: String?) throws -> URLRequest {
        guard let key = trimmedKey else {
            throw STTError.httpError(statusCode: 401, message: "Missing AssemblyAI API key. Paste one from the AssemblyAI dashboard in Settings.")
        }
        var request = URLRequest(url: Self.baseTranscriptURL)
        request.httpMethod = "POST"
        request.timeoutInterval = config.timeoutInterval
        request.setValue(key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["audio_url": audioURL, "speech_model": config.model]
        if let language, !language.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { body["language_code"] = language }
        if let boost = Self.wordBoost(from: prompt) { body["word_boost"] = boost }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// Builds the status-poll request (`GET /v1/transcript/{id}`).
    public func buildPollRequest(transcriptID: String) throws -> URLRequest {
        guard let key = trimmedKey else {
            throw STTError.httpError(statusCode: 401, message: "Missing AssemblyAI API key. Paste one from the AssemblyAI dashboard in Settings.")
        }
        var request = URLRequest(url: Self.baseTranscriptURL.appendingPathComponent(transcriptID))
        request.httpMethod = "GET"
        request.timeoutInterval = config.timeoutInterval
        request.setValue(key, forHTTPHeaderField: "Authorization")
        return request
    }

    public func transcribe(audioData: Data, language: String?, prompt: String?) async throws -> TranscriptionResult {
        struct CompletedPayload: Sendable {
            let text: String
            let duration: Double?
            let language: String?
        }

        let startTime = CFAbsoluteTimeGetCurrent()
        let send: @Sendable (URLRequest) async throws -> Data = { request in
            try await BatchJobPoller.send(
                request,
                using: self.session,
                parseErrorMessage: { self.parseErrorMessage(from: $0, statusCode: $1) },
                mapHTTPError: { self.mapHTTPError(statusCode: $0, serverMessage: $1) }
            )
        }
        return try await BatchJobPoller.run(
            pollInterval: config.pollInterval,
            maxPollAttempts: config.maxPollAttempts,
            submit: {
                let uploadData = try await send(try self.buildUploadRequest(audioData: audioData))
                let audioURL = try self.parseUploadURL(from: uploadData)
                let createData = try await send(try self.buildCreateRequest(audioURL: audioURL, language: language, prompt: prompt))
                return try self.parseTranscriptID(from: createData)
            },
            poll: { transcriptID -> BatchJobPollOutcome<CompletedPayload> in
                let pollData = try await send(try self.buildPollRequest(transcriptID: transcriptID))
                if let done = try self.parsePollResult(from: pollData) {
                    return .ready(CompletedPayload(text: done.text, duration: done.duration, language: done.language ?? language))
                }
                return .pending
            },
            fetch: { _, payload in
                TranscriptionResult(
                    text: payload.text,
                    durationSeconds: payload.duration ?? (CFAbsoluteTimeGetCurrent() - startTime),
                    engineIdentifier: self.identifier,
                    language: payload.language,
                    timestamp: Date()
                )
            },
            timeoutError: { attempts in
                STTError.networkError("AssemblyAI transcription timed out after \(attempts) polls.")
            }
        )
    }

    private func mapHTTPError(statusCode: Int, serverMessage: String) -> STTError {
        switch statusCode {
        case 400: return .httpError(statusCode: statusCode, message: "Invalid AssemblyAI request (check audio/model): \(serverMessage)")
        case 401, 403: return .httpError(statusCode: statusCode, message: "Invalid AssemblyAI API key: \(serverMessage)")
        case 429: return .httpError(statusCode: statusCode, message: "AssemblyAI quota exceeded: \(serverMessage)")
        case 500...599: return .httpError(statusCode: statusCode, message: "AssemblyAI service unavailable (HTTP \(statusCode)): \(serverMessage)")
        default: return .httpError(statusCode: statusCode, message: serverMessage)
        }
    }

    private func parseErrorMessage(from data: Data, statusCode: Int) -> String {
        struct Wrapper: Decodable { let error: String?; let message: String? }
        if let decoded = try? JSONDecoder().decode(Wrapper.self, from: data) {
            for msg in [decoded.error, decoded.message] { if let msg, !msg.isEmpty { return msg } }
        }
        if let text = String(data: data, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        return "Unknown error (HTTP \(statusCode))"
    }

    private func parseUploadURL(from data: Data) throws -> String {
        struct UploadResponse: Decodable { let upload_url: String? }
        do {
            guard let url = try JSONDecoder().decode(UploadResponse.self, from: data).upload_url, !url.isEmpty else {
                throw STTError.decodingError("Upload response missing upload_url.")
            }
            return url
        } catch let err as STTError { throw err } catch { throw STTError.decodingError(error.localizedDescription) }
    }

    private func parseTranscriptID(from data: Data) throws -> String {
        struct CreateResponse: Decodable { let id: String? }
        do {
            guard let id = try JSONDecoder().decode(CreateResponse.self, from: data).id, !id.isEmpty else {
                throw STTError.decodingError("Transcript create response missing id.")
            }
            return id
        } catch let err as STTError { throw err } catch { throw STTError.decodingError(error.localizedDescription) }
    }

    /// Returns the completed result, nil while queued/processing; throws on error status.
    private func parsePollResult(from data: Data) throws -> (text: String, duration: Double?, language: String?)? {
        struct PollResponse: Decodable { let status: String?; let text: String?; let audio_duration: Double?; let error: String?; let language_code: String? }
        do {
            let decoded = try JSONDecoder().decode(PollResponse.self, from: data)
            switch decoded.status {
            case "completed":
                guard let raw = decoded.text else { throw STTError.decodingError("Completed transcript missing text.") }
                return (raw.trimmingCharacters(in: .whitespacesAndNewlines), decoded.audio_duration, decoded.language_code)
            case "error": throw STTError.httpError(statusCode: 500, message: "AssemblyAI transcription failed: \(decoded.error ?? "unknown error")")
            default: return nil
            }
        } catch let err as STTError { throw err } catch { throw STTError.decodingError(error.localizedDescription) }
    }
}

/// Live streaming (#55): the same engine streams AssemblyAI v3
/// `Turn` results over a WebSocket while recording. Whether committed
/// Turns preview-only in the HUD or insert live into the target app is
/// the coordinator's generalized live-insertion preference, not this
/// engine's concern. Audio is the recorder's PCM16 in frames of at
/// most one second, sent as captured (the coordinator consumes the
/// recorder chunk stream in real time); the bridge buffers pre-open
/// audio in order and paces sends to no faster than real time (at
/// most ~1 s of audio ahead of the wall clock since the socket
/// opened) so a pre-open burst cannot trip the server's
/// transmission-rate limit. Streaming is billed per
/// session duration and its language set is narrower than batch
/// (Indonesian is not a streaming language) — surfaced in Settings
/// and the README; batch remains the preview-mode paste and the
/// failure fallback.
extension AssemblyAISTTEngine: LiveStreamingEngine {
    /// AssemblyAI's graceful end-of-session signal:
    /// `{"type":"Terminate"}`. The server flushes in-flight Turns,
    /// sends a final `Termination`, then closes the socket.
    public static let terminateMessage = "{\"type\":\"Terminate\"}"

    public func makeLiveStreamSession(language: String?) async throws -> any LiveStreamSession {
        let request = try buildLiveRequest(language: language)
        let transport = try transportFactory.makeTransport(request: request)
        let config = PushEventLiveSessionConfig(
            frameSizeSamples: 16_000,
            parseEvent: Self.parseLiveEvent,
            audioMessages: { [.data($0)] },
            closeMessages: { [.string(Self.terminateMessage)] },
            // Server socket-close after Terminate completes the drain
            // (no terminal event exists, #73).
            socketCloseCompletesDrain: true,
            // #55 real-time pacing: steady-state 1 s recorder chunks
            // are never delayed (each arrives ~1 s after the last);
            // only a buffered burst runs into the pacing delay.
            paceAudioToRealTime: true
        )
        return PushEventLiveSession(transport: transport, config: config)
    }

    /// Builds the v3 streaming upgrade request
    /// (`wss://streaming.assemblyai.com/v3/ws`): raw-key `Authorization`
    /// (no Bearer prefix, exactly like batch), 16 kHz PCM, and the
    /// streaming speech model resolved from the stored batch model by
    /// the recorded mapping in `AssemblyAISTTConfig`. A missing key
    /// throws the same 401 as batch, and an unmapped batch model throws
    /// 400 — both before connecting, so the coordinator's live-error
    /// path preserves the batch fallback. No language parameter is sent
    /// (`language_code` is not a streaming parameter; the model detects
    /// among its supported streaming languages), so this ignores
    /// `language` deliberately.
    public func buildLiveRequest(language: String?) throws -> URLRequest {
        guard let key = trimmedKey else {
            throw STTError.httpError(statusCode: 401, message: "Missing AssemblyAI API key. Paste one from the AssemblyAI dashboard in Settings.")
        }
        let streamingModel = try AssemblyAISTTConfig.streamingModel(forBatchModel: config.model)
        var components = URLComponents(url: Self.baseLiveURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "speech_model", value: streamingModel),
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "encoding", value: "pcm_s16le"),
        ]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = config.timeoutInterval
        request.setValue(key, forHTTPHeaderField: "Authorization")
        return request
    }

    /// Parses one pushed AssemblyAI message into the bridge's event
    /// model: a `Turn` with `end_of_turn` false replaces pending
    /// (partial) and is never committed; a `Turn` with `end_of_turn`
    /// true commits verbatim as one delta. Empty Turns are ignored in
    /// both modes. Both the current `type` discriminator and the older
    /// v3 `message_type` dialect are accepted. `Begin`/`SessionBegins`,
    /// `SpeechStarted`, `Termination`, heartbeat, and unknown messages
    /// are ignored; `Error` messages throw a stream error and malformed
    /// JSON throws `decodingError`.
    public static func parseLiveEvent(_ message: WebSocketMessage) throws -> PushTranscriptEvent {
        let data = message.data
        struct LiveMessage: Decodable {
            let type: String?
            let message_type: String?
            let transcript: String?
            let end_of_turn: Bool?
            let language_code: String?
            let error: String?
            let error_code: Int?
            let code: String?
            let message: String?
        }
        let decoded: LiveMessage
        do {
            decoded = try JSONDecoder().decode(LiveMessage.self, from: data)
        } catch {
            throw STTError.decodingError("Malformed AssemblyAI live event: \(error.localizedDescription)")
        }
        switch decoded.type ?? decoded.message_type {
        case "Turn":
            let text = (decoded.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return .ignored }
            if decoded.end_of_turn == true {
                return .final(text, language: decoded.language_code)
            }
            return .interim(text, language: decoded.language_code)
        case "Error", "error":
            let detail = decoded.error ?? decoded.message ?? "unknown stream error"
            let codeText = decoded.error_code.map { " (code \($0))" }
                ?? decoded.code.map { " (code \($0))" }
                ?? ""
            throw STTError.networkError("AssemblyAI live stream error\(codeText): \(detail)")
        default:
            return .ignored
        }
    }
}
