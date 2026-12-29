import Foundation

/// Configuration for the Rev.ai async Remote STT Engine.
public struct RevAISTTConfig: Sendable, Equatable {
    public static let defaultModel = "reverb"
    public static let baseJobsURL = URL(string: "https://api.rev.ai/speechtotext/v1/jobs")!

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

/// Remote STT engine backed by Rev.ai async jobs (`POST /speechtotext/v1/jobs`
/// multipart, poll `GET /jobs/{id}`, fetch `GET /jobs/{id}/transcript`).
/// Also conforms to `LiveStreamingEngine` (#61): live sessions stream
/// Rev.ai partial/final hypotheses over a WebSocket while recording;
/// whether finals preview-only in the HUD or insert live into the
/// target app is the coordinator's generalized live-insertion
/// preference. With that preference off, the unchanged batch path
/// above produces the pasted text on release.
public final class RevAISTTEngine: SpeechToTextEngine, @unchecked Sendable {
    public let identifier: String
    public let displayName: String
    public let isLocal: Bool = false
    public let config: RevAISTTConfig

    private let session: URLSession
    private let transportFactory: any WebSocketTransportFactory

    public init(
        config: RevAISTTConfig,
        session: URLSession = .shared,
        transportFactory: any WebSocketTransportFactory = URLSessionWebSocketTransportFactory()
    ) {
        self.config = config
        self.identifier = "revai.\(config.model)"
        self.displayName = "Rev.ai (\(config.model))"
        self.session = session
        self.transportFactory = transportFactory
    }

    private var trimmedKey: String? {
        guard let key = config.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { return nil }
        return key
    }

    /// Splits a vocabulary prompt into custom-vocabulary phrases (cap ~100).
    public static func customPhrases(from prompt: String?) -> [String]? {
        guard let prompt else { return nil }
        let terms = prompt.components(separatedBy: CharacterSet(charactersIn: ",\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !terms.isEmpty else { return nil }
        return Array(terms.prefix(100))
    }

    /// Builds the async job-submit request carrying multipart media bytes + options.
    public func buildSubmitRequest(audioData: Data, language: String?, prompt: String?, boundary: String = "Boundary-\(UUID().uuidString)") throws -> URLRequest {
        guard !audioData.isEmpty else { throw STTError.emptyAudioData }
        guard let key = trimmedKey else {
            throw STTError.httpError(statusCode: 401, message: "Missing Rev.ai access token. Paste one from the Rev.ai dashboard in Settings.")
        }
        var request = URLRequest(url: RevAISTTConfig.baseJobsURL)
        request.httpMethod = "POST"
        request.timeoutInterval = config.timeoutInterval
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var options: [String: Any] = ["model": config.model]
        if let language, !language.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { options["language"] = language }
        if let phrases = Self.customPhrases(from: prompt) { options["custom_vocabularies"] = [["phrases": phrases]] }
        let optionsJSON = try JSONSerialization.data(withJSONObject: options)
        var body = Data()
        body.append(contentsOf: "--\(boundary)\r\n".utf8)
        body.append(contentsOf: "Content-Disposition: form-data; name=\"options\"\r\nContent-Type: application/json\r\n\r\n".utf8)
        body.append(optionsJSON)
        body.append(contentsOf: "\r\n".utf8)
        body.append(contentsOf: "--\(boundary)\r\n".utf8)
        body.append(contentsOf: "Content-Disposition: form-data; name=\"media\"; filename=\"audio.wav\"\r\n".utf8)
        body.append(contentsOf: "Content-Type: audio/wav\r\n\r\n".utf8)
        body.append(audioData)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
        request.httpBody = body
        return request
    }

    /// Builds the job-status poll request (`GET /jobs/{id}`).
    public func buildPollRequest(jobID: String) throws -> URLRequest {
        guard let key = trimmedKey else {
            throw STTError.httpError(statusCode: 401, message: "Missing Rev.ai access token. Paste one from the Rev.ai dashboard in Settings.")
        }
        var request = URLRequest(url: RevAISTTConfig.baseJobsURL.appendingPathComponent(jobID))
        request.httpMethod = "GET"
        request.timeoutInterval = config.timeoutInterval
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Builds the transcript-fetch request (`GET /jobs/{id}/transcript`).
    public func buildTranscriptRequest(jobID: String) throws -> URLRequest {
        guard let key = trimmedKey else {
            throw STTError.httpError(statusCode: 401, message: "Missing Rev.ai access token. Paste one from the Rev.ai dashboard in Settings.")
        }
        var request = URLRequest(url: RevAISTTConfig.baseJobsURL.appendingPathComponent("\(jobID)/transcript"))
        request.httpMethod = "GET"
        request.timeoutInterval = config.timeoutInterval
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("text/plain", forHTTPHeaderField: "Accept")
        return request
    }

    public func transcribe(audioData: Data, language: String?, prompt: String?) async throws -> TranscriptionResult {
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
                let submitData = try await send(try self.buildSubmitRequest(audioData: audioData, language: language, prompt: prompt))
                return try self.parseJobID(from: submitData)
            },
            poll: { jobID -> BatchJobPollOutcome<Bool> in
                let pollData = try await send(try self.buildPollRequest(jobID: jobID))
                return try self.parseJobDone(from: pollData) ? .ready(true) : .pending
            },
            fetch: { jobID, _ in
                let transcriptData = try await send(try self.buildTranscriptRequest(jobID: jobID))
                return try self.parseTranscript(from: transcriptData, fallbackDuration: CFAbsoluteTimeGetCurrent() - startTime, language: Self.resolvedStreamLanguage(language) ?? "en") // Rev.ai's documented default
            },
            timeoutError: { attempts in
                STTError.networkError("Rev.ai transcription timed out after \(attempts) polls.")
            }
        )
    }

    private func mapHTTPError(statusCode: Int, serverMessage: String) -> STTError {
        switch statusCode {
        case 400: return .httpError(statusCode: statusCode, message: "Invalid Rev.ai request (check audio/options): \(serverMessage)")
        case 401, 403: return .httpError(statusCode: statusCode, message: "Invalid Rev.ai access token: \(serverMessage)")
        case 429: return .httpError(statusCode: statusCode, message: "Rev.ai quota exceeded: \(serverMessage)")
        case 500...599: return .httpError(statusCode: statusCode, message: "Rev.ai service unavailable (HTTP \(statusCode)): \(serverMessage)")
        default: return .httpError(statusCode: statusCode, message: serverMessage)
        }
    }

    private func parseErrorMessage(from data: Data, statusCode: Int) -> String {
        struct Detail: Decodable { let message: String? }
        struct Wrapper: Decodable { let title: String?; let detail: Detail?; let message: String? }
        if let decoded = try? JSONDecoder().decode(Wrapper.self, from: data) {
            for msg in [decoded.detail?.message, decoded.title, decoded.message] { if let msg, !msg.isEmpty { return msg } }
        }
        if let text = String(data: data, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        return "Unknown error (HTTP \(statusCode))"
    }

    private func parseJobID(from data: Data) throws -> String {
        struct SubmitResponse: Decodable { let id: String? }
        do {
            guard let id = try JSONDecoder().decode(SubmitResponse.self, from: data).id, !id.isEmpty else {
                throw STTError.decodingError("Job submit response missing id.")
            }
            return id
        } catch let err as STTError { throw err } catch { throw STTError.decodingError(error.localizedDescription) }
    }

    /// True when the job reached transcribed state; throws on failed.
    private func parseJobDone(from data: Data) throws -> Bool {
        struct PollResponse: Decodable { let status: String?; let failure_detail: String? }
        do {
            let decoded = try JSONDecoder().decode(PollResponse.self, from: data)
            switch decoded.status {
            case "transcribed": return true
            case "failed": throw STTError.httpError(statusCode: 500, message: "Rev.ai job failed: \(decoded.failure_detail ?? "unknown error")")
            default: return false
            }
        } catch let err as STTError { throw err } catch { throw STTError.decodingError(error.localizedDescription) }
    }

    private func parseTranscript(from data: Data, fallbackDuration: Double, language: String?) throws -> TranscriptionResult {
        struct TranscriptResponse: Decodable { let text: String? }
        do {
            if let decoded = try? JSONDecoder().decode(TranscriptResponse.self, from: data), let raw = decoded.text {
                return TranscriptionResult(text: raw.trimmingCharacters(in: .whitespacesAndNewlines), durationSeconds: fallbackDuration, engineIdentifier: identifier, language: language, timestamp: Date())
            }
            guard let raw = String(data: data, encoding: .utf8), !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw STTError.decodingError("Transcript response missing text.")
            }
            return TranscriptionResult(text: raw.trimmingCharacters(in: .whitespacesAndNewlines), durationSeconds: fallbackDuration, engineIdentifier: identifier, language: language, timestamp: Date())
        } catch let err as STTError { throw err } catch { throw STTError.decodingError(error.localizedDescription) }
    }
}

/// Live streaming (#61): the same engine streams Rev.ai
/// partial/final hypotheses over `wss://api.rev.ai/speechtotext/v1/stream`
/// while recording, beside the unchanged batch path.
extension RevAISTTEngine: LiveStreamingEngine {
    public static let baseStreamURL = URL(string: "wss://api.rev.ai/speechtotext/v1/stream")!

    /// Raw-audio content type Rev's streaming endpoint expects for
    /// 16 kHz mono S16LE PCM (the bridge's PCM16 frames).
    public static let streamContentType = "audio/x-raw;layout=interleaved;rate=16000;format=S16LE;channels=1"

    /// Rev's graceful end-of-audio signal: the text message `EOS`.
    /// Per Rev's streaming docs the server answers it with the
    /// trailing final hypothesis and then closes the socket; a
    /// WebSocket close frame instead aborts with no final.
    public static let endOfStreamMessage = "EOS"

    public func makeLiveStreamSession(language: String?) async throws -> any LiveStreamSession {
        let request = try buildLiveRequest(language: language)
        return try Self.makeLiveSession(request: request, transportFactory: transportFactory)
    }

    /// Builds the push-event bridge for an already-built live
    /// request: PCM16 audio frames, `EOS` close hook, drain on
    /// server close after the trailing final (no terminal-event
    /// predicate — the server closes the socket after EOS).
    public static func makeLiveSession(
        request: URLRequest,
        transportFactory: any WebSocketTransportFactory
    ) throws -> any LiveStreamSession {
        let transport = try transportFactory.makeTransport(request: request)
        let config = PushEventLiveSessionConfig(
            frameSizeSamples: 16_000,
            parseEvent: Self.parseLiveEvent,
            audioMessages: { [.data($0)] },
            closeMessages: { [.string(Self.endOfStreamMessage)] },
            // Server socket-close after EOS completes the drain
            // (no terminal event exists, #73).
            socketCloseCompletesDrain: true
        )
        return PushEventLiveSession(transport: transport, config: config)
    }

    /// Streaming language (#61 recorded decision): mirror the batch
    /// engine — send the configured code (trimmed), or omit the
    /// parameter entirely when none is configured (the coordinator
    /// passes `nil` in prod today, exactly as batch omits
    /// `options.language`), so Rev applies its documented default
    /// (`en`). Rev streaming offers no auto-detect mode, only fixed
    /// codes, so nothing is invented here.
    public static func resolvedStreamLanguage(_ language: String?) -> String? {
        guard let language else { return nil }
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Builds the streaming upgrade request: Rev's docs require the
    /// stored access token as the `access_token` query parameter
    /// (an invalid/absent token closes the socket with code 4001)
    /// plus the raw-PCM `content_type`; the `Bearer` header the
    /// batch path uses is sent as well. The batch `reverb` model is
    /// an async-model name with no streaming counterpart, so no
    /// transcriber is selected — the server default applies. A
    /// missing token throws the same 401 as the batch builders,
    /// before connecting, so the coordinator's live-error path
    /// falls back to batch.
    public func buildLiveRequest(language: String?) throws -> URLRequest {
        guard let key = trimmedKey else {
            throw STTError.httpError(statusCode: 401, message: "Missing Rev.ai access token. Paste one from the Rev.ai dashboard in Settings.")
        }
        var components = URLComponents(url: Self.baseStreamURL, resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "access_token", value: key),
            URLQueryItem(name: "content_type", value: Self.streamContentType),
        ]
        if let language = Self.resolvedStreamLanguage(language) {
            items.append(URLQueryItem(name: "language", value: language))
        }
        components.queryItems = items
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = config.timeoutInterval
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Parses one pushed Rev.ai message into the bridge's event
    /// model: `partial` hypotheses replace pending text for the
    /// in-progress segment (a later partial supersedes — including
    /// shortening — and is never committed); `final` hypotheses
    /// append to committed text in order and are never revised.
    /// Hypothesis text is the concatenation of `elements[].value`
    /// verbatim (punct elements carry the spaces/periods), trimmed
    /// at the edges; when a hypothesis instead offers
    /// alternatives/hypotheses, the best (first) transcript wins.
    /// `connected` and unknown message types are ignored;
    /// error messages and malformed JSON throw stream errors.
    public static func parseLiveEvent(_ message: WebSocketMessage) throws -> PushTranscriptEvent {
        let data = message.data
        struct Element: Decodable {
            let value: String?
        }
        struct Alternative: Decodable {
            let transcript: String?
            let text: String?
        }
        struct LiveMessage: Decodable {
            let type: String?
            let elements: [Element]?
            let alternatives: [Alternative]?
            let hypotheses: [Alternative]?
            let message: String?
            let error: String?
        }
        let decoded: LiveMessage
        do {
            decoded = try JSONDecoder().decode(LiveMessage.self, from: data)
        } catch {
            throw STTError.decodingError("Malformed Rev.ai live event: \(error.localizedDescription)")
        }
        let errorDetail = decoded.message ?? decoded.error ?? "unknown stream error"
        switch decoded.type {
        case "partial", "final":
            let text: String
            if let elements = decoded.elements {
                text = elements.compactMap { $0.value }.joined()
            } else if let best = (decoded.alternatives ?? decoded.hypotheses)?.first,
                      let transcript = best.transcript ?? best.text {
                text = transcript
            } else {
                throw STTError.decodingError("Rev.ai live hypothesis missing elements/alternatives.")
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return decoded.type == "final" ? .final(trimmed) : .interim(trimmed)
        case "error":
            throw STTError.networkError("Rev.ai live stream error: \(errorDetail)")
        default:
            if let detail = decoded.error, !detail.isEmpty {
                throw STTError.networkError("Rev.ai live stream error: \(detail)")
            }
            return .ignored
        }
    }
}
