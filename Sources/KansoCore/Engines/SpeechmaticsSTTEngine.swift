import Foundation

/// Configuration for the Speechmatics batch Remote STT Engine.
public struct SpeechmaticsSTTConfig: Sendable, Equatable {
    public static let defaultModel = "enhanced"
    /// Single source for the live default language (#74): used only
    /// where a language is required (the enhanced operating point);
    /// `init` normalizes `defaultLanguage` against it.
    public static let defaultLiveLanguage = "en"
    public static let baseJobsURL = URL(string: "https://asr.api.speechmatics.com/v2/jobs")!

    public let apiKey: String?
    public let model: String
    public let defaultLanguage: String
    public let timeoutInterval: TimeInterval
    public let pollInterval: TimeInterval
    public let maxPollAttempts: Int

    public init(
        apiKey: String? = nil,
        model: String = defaultModel,
        defaultLanguage: String = defaultLiveLanguage,
        timeoutInterval: TimeInterval = 30.0,
        pollInterval: TimeInterval = 1.0,
        maxPollAttempts: Int = 60
    ) {
        self.apiKey = apiKey
        self.model = model
        let trimmedDefault = defaultLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        self.defaultLanguage = trimmedDefault.isEmpty ? Self.defaultLiveLanguage : trimmedDefault
        self.timeoutInterval = timeoutInterval
        self.pollInterval = pollInterval
        self.maxPollAttempts = maxPollAttempts
    }
}

/// Remote STT engine backed by Speechmatics batch (`POST /v2/jobs` multipart,
/// poll `GET /v2/jobs/{id}`, fetch `GET /v2/jobs/{id}/transcript`).
/// Also conforms to `LiveStreamingEngine` (#56): live sessions stream
/// Speechmatics realtime results to the HUD while recording (and, with
/// the generalized live-insertion preference on, insert finals into the
/// target app); with that preference off the unchanged batch path
/// produces the pasted text on release.
public final class SpeechmaticsSTTEngine: SpeechToTextEngine, @unchecked Sendable {
    public let identifier: String
    public let displayName: String
    public let isLocal: Bool = false
    public let config: SpeechmaticsSTTConfig

    private let session: URLSession
    private let transportFactory: any WebSocketTransportFactory

    public init(
        config: SpeechmaticsSTTConfig,
        session: URLSession = .shared,
        transportFactory: any WebSocketTransportFactory = URLSessionWebSocketTransportFactory()
    ) {
        self.config = config
        self.identifier = "speechmatics.\(config.model)"
        self.displayName = "Speechmatics (\(config.model))"
        self.session = session
        self.transportFactory = transportFactory
    }

    private var trimmedKey: String? {
        guard let key = config.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { return nil }
        return key
    }

    private var trimmedModel: String {
        config.model.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Splits a vocabulary prompt into additional-vocab entries (cap ~100).
    public static func additionalVocab(from prompt: String?) -> [[String: String]]? {
        guard let prompt else { return nil }
        let terms = prompt.components(separatedBy: CharacterSet(charactersIn: ",\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !terms.isEmpty else { return nil }
        return Array(terms.prefix(100)).map { ["content": $0] }
    }

    /// Builds the batch job-create request carrying multipart config + WAV bytes.
    public func buildCreateRequest(audioData: Data, language: String?, prompt: String?, boundary: String = "Boundary-\(UUID().uuidString)") throws -> URLRequest {
        guard !audioData.isEmpty else { throw STTError.emptyAudioData }
        guard let key = trimmedKey else {
            throw STTError.httpError(statusCode: 401, message: "Missing Speechmatics API key. Paste one from the Speechmatics portal in Settings.")
        }
        var request = URLRequest(url: SpeechmaticsSTTConfig.baseJobsURL)
        request.httpMethod = "POST"
        request.timeoutInterval = config.timeoutInterval
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var transcription: [String: Any] = ["operating_point": config.model]
        if let language, !language.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { transcription["language"] = language }
        if let vocab = Self.additionalVocab(from: prompt) { transcription["additional_vocab"] = vocab }
        let configJSON = try JSONSerialization.data(withJSONObject: ["type": "transcription", "transcription_config": transcription])
        var body = Data()
        body.append(contentsOf: "--\(boundary)\r\n".utf8)
        body.append(contentsOf: "Content-Disposition: form-data; name=\"config\"\r\nContent-Type: application/json\r\n\r\n".utf8)
        body.append(configJSON)
        body.append(contentsOf: "\r\n".utf8)
        body.append(contentsOf: "--\(boundary)\r\n".utf8)
        body.append(contentsOf: "Content-Disposition: form-data; name=\"data_file\"; filename=\"audio.wav\"\r\n".utf8)
        body.append(contentsOf: "Content-Type: audio/wav\r\n\r\n".utf8)
        body.append(audioData)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
        request.httpBody = body
        return request
    }

    /// Builds the job-status poll request (`GET /v2/jobs/{id}`).
    public func buildPollRequest(jobID: String) throws -> URLRequest {
        guard let key = trimmedKey else {
            throw STTError.httpError(statusCode: 401, message: "Missing Speechmatics API key. Paste one from the Speechmatics portal in Settings.")
        }
        var request = URLRequest(url: SpeechmaticsSTTConfig.baseJobsURL.appendingPathComponent(jobID))
        request.httpMethod = "GET"
        request.timeoutInterval = config.timeoutInterval
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Builds the transcript-fetch request (`GET /v2/jobs/{id}/transcript`).
    public func buildTranscriptRequest(jobID: String) throws -> URLRequest {
        guard let key = trimmedKey else {
            throw STTError.httpError(statusCode: 401, message: "Missing Speechmatics API key. Paste one from the Speechmatics portal in Settings.")
        }
        var request = URLRequest(url: SpeechmaticsSTTConfig.baseJobsURL.appendingPathComponent("\(jobID)/transcript"))
        request.httpMethod = "GET"
        request.timeoutInterval = config.timeoutInterval
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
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
                let createData = try await send(try self.buildCreateRequest(audioData: audioData, language: language, prompt: prompt))
                return try self.parseJobID(from: createData)
            },
            poll: { jobID -> BatchJobPollOutcome<Bool> in
                let pollData = try await send(try self.buildPollRequest(jobID: jobID))
                return try self.parseJobDone(from: pollData) ? .ready(true) : .pending
            },
            fetch: { jobID, _ in
                let transcriptData = try await send(try self.buildTranscriptRequest(jobID: jobID))
                return try self.parseTranscript(from: transcriptData, fallbackDuration: CFAbsoluteTimeGetCurrent() - startTime, language: language)
            },
            timeoutError: { attempts in
                STTError.networkError("Speechmatics transcription timed out after \(attempts) polls.")
            }
        )
    }

    private func mapHTTPError(statusCode: Int, serverMessage: String) -> STTError {
        switch statusCode {
        case 400: return .httpError(statusCode: statusCode, message: "Invalid Speechmatics request (check audio/config): \(serverMessage)")
        case 401, 403: return .httpError(statusCode: statusCode, message: "Invalid Speechmatics API key: \(serverMessage)")
        case 429: return .httpError(statusCode: statusCode, message: "Speechmatics quota exceeded: \(serverMessage)")
        case 500...599: return .httpError(statusCode: statusCode, message: "Speechmatics service unavailable (HTTP \(statusCode)): \(serverMessage)")
        default: return .httpError(statusCode: statusCode, message: serverMessage)
        }
    }

    private func parseErrorMessage(from data: Data, statusCode: Int) -> String {
        struct Wrapper: Decodable { let error: String?; let message: String?; let detail: String? }
        if let decoded = try? JSONDecoder().decode(Wrapper.self, from: data) {
            for msg in [decoded.error, decoded.message, decoded.detail] { if let msg, !msg.isEmpty { return msg } }
        }
        if let text = String(data: data, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        return "Unknown error (HTTP \(statusCode))"
    }

    private func parseJobID(from data: Data) throws -> String {
        struct CreateResponse: Decodable { struct Job: Decodable { let id: String? }; let id: String?; let job: Job? }
        do {
            let decoded = try JSONDecoder().decode(CreateResponse.self, from: data)
            if let id = decoded.id ?? decoded.job?.id, !id.isEmpty { return id }
            throw STTError.decodingError("Job create response missing id.")
        } catch let err as STTError { throw err } catch { throw STTError.decodingError(error.localizedDescription) }
    }

    /// True when the job reached a terminal done state; throws on rejected/failed.
    private func parseJobDone(from data: Data) throws -> Bool {
        struct PollResponse: Decodable { struct Job: Decodable { let status: String?; let errors: String? }; let status: String?; let job: Job? }
        do {
            let decoded = try JSONDecoder().decode(PollResponse.self, from: data)
            let status = decoded.job?.status ?? decoded.status ?? ""
            switch status {
            case "done": return true
            case "rejected", "failed", "error":
                throw STTError.httpError(statusCode: 500, message: "Speechmatics job failed: \(decoded.job?.errors ?? "unknown error")")
            default: return false
            }
        } catch let err as STTError { throw err } catch { throw STTError.decodingError(error.localizedDescription) }
    }

    private func parseTranscript(from data: Data, fallbackDuration: Double, language: String?) throws -> TranscriptionResult {
        struct TranscriptResponse: Decodable { let content: String?; let transcript: String?; let text: String?; let duration: Double? }
        do {
            if let decoded = try? JSONDecoder().decode(TranscriptResponse.self, from: data),
               let raw = decoded.content ?? decoded.transcript ?? decoded.text {
                return TranscriptionResult(text: raw.trimmingCharacters(in: .whitespacesAndNewlines), durationSeconds: decoded.duration ?? fallbackDuration, engineIdentifier: identifier, language: language, timestamp: Date())
            }
            guard let raw = String(data: data, encoding: .utf8), !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw STTError.decodingError("Transcript response missing content.")
            }
            return TranscriptionResult(text: raw.trimmingCharacters(in: .whitespacesAndNewlines), durationSeconds: fallbackDuration, engineIdentifier: identifier, language: language, timestamp: Date())
        } catch let err as STTError { throw err } catch { throw STTError.decodingError(error.localizedDescription) }
    }
}

/// Live streaming (#56): the same engine streams Speechmatics realtime
/// results over a WebSocket while recording. Whether finals preview
/// only in the HUD or insert live into the target app is the
/// coordinator's generalized live-insertion preference, not this
/// engine's concern. The batch jobs path above is unchanged and stays
/// the preview-mode paste/fallback.
extension SpeechmaticsSTTEngine: LiveStreamingEngine {
    /// Realtime WebSocket endpoint (Speechmatics routes each connection
    /// to the nearest region).
    public static let baseLiveURL = URL(string: "wss://global.rt.speechmatics.com/v2")!

    /// Legacy static form of the graceful end-of-audio signal, without
    /// a sequence number. Retained as public API (#74); the live path
    /// uses `makeEndOfStreamMessage(lastSeqNo:)` below.
    public static let endOfStreamMessage = "{\"message\":\"EndOfStream\"}"

    /// Speechmatics' graceful end-of-audio signal: sent on release; the
    /// server flushes remaining finals and answers `EndOfTranscript`,
    /// which (`isTerminalLiveEvent`) completes the bridge drain. Carries
    /// `last_seq_no` = count of transmitted binary AddAudio frames so
    /// the server can flush the trailing transcript (#74).
    public static func makeEndOfStreamMessage(lastSeqNo: Int) -> String {
        let data = try! JSONSerialization.data(
            withJSONObject: ["message": "EndOfStream", "last_seq_no": max(0, lastSeqNo)],
            options: [.sortedKeys]
        )
        return String(decoding: data, as: UTF8.self)
    }

    public func makeLiveStreamSession(language: String?) async throws -> any LiveStreamSession {
        let request = try buildLiveRequest(language: language)
        let startMessage = try buildStartRecognitionMessage(language: language)
        let transport = try transportFactory.makeTransport(request: request)
        let frameCounter = SpeechmaticsAudioFrameCounter()
        let config = PushEventLiveSessionConfig(
            frameSizeSamples: 16_000,
            parseEvent: Self.parseLiveEvent,
            audioMessages: { [.data($0)] },
            // Count only successfully transmitted frames (#74), so
            // last_seq_no never includes a failed send.
            didSendFrame: { frameCounter.increment() },
            onOpenMessages: { [.string(startMessage)] },
            closeMessages: { [.string(Self.makeEndOfStreamMessage(lastSeqNo: frameCounter.current))] },
            isTerminalEvent: Self.isTerminalLiveEvent
        )
        return PushEventLiveSession(transport: transport, config: config)
    }

    /// Builds the realtime WebSocket upgrade request: Bearer auth with
    /// the stored key, like batch. A missing key throws the same 401
    /// as `buildCreateRequest`, and a blank model throws 400 — both
    /// before connecting, so the coordinator's live-error path falls
    /// back to batch and the batch path is unaffected.
    public func buildLiveRequest(language: String?) throws -> URLRequest {
        guard let key = trimmedKey else {
            throw STTError.httpError(statusCode: 401, message: "Missing Speechmatics API key. Paste one from the Speechmatics portal in Settings.")
        }
        guard !trimmedModel.isEmpty else {
            throw STTError.httpError(statusCode: 400, message: "Missing Speechmatics model. Set one in Settings (live streaming needs a model such as 'enhanced').")
        }
        var request = URLRequest(url: Self.baseLiveURL)
        request.timeoutInterval = config.timeoutInterval
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Builds the `StartRecognition` configuration message sent once
    /// the socket opens, before any binary audio: raw PCM s16le
    /// 16 kHz audio format, and a transcription config built from the
    /// existing settings exactly like batch (`operating_point` = the
    /// configured model; `language` = the trimmed supplied language
    /// when present, else `config.defaultLanguage` only for the
    /// enhanced operating point — which requires a valid realtime
    /// language — and omitted otherwise, preserving auto-detect
    /// (#74)). `enable_partials` turns on the
    /// `AddPartialTranscript` stream the live preview renders.
    public func buildStartRecognitionMessage(language: String?) throws -> String {
        guard !trimmedModel.isEmpty else {
            throw STTError.httpError(statusCode: 400, message: "Missing Speechmatics model. Set one in Settings (live streaming needs a model such as 'enhanced').")
        }
        var transcription: [String: Any] = [
            "operating_point": trimmedModel,
            "enable_partials": true,
        ]
        let supplied = language?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let supplied, !supplied.isEmpty {
            transcription["language"] = supplied
        } else if trimmedModel.caseInsensitiveCompare(SpeechmaticsSTTConfig.defaultModel) == .orderedSame {
            // Enhanced requires a language; the config already
            // normalized its default (single-source
            // `defaultLiveLanguage`) in init.
            transcription["language"] = config.defaultLanguage
        }
        let object: [String: Any] = [
            "message": "StartRecognition",
            "audio_format": [
                "type": "raw",
                "encoding": "pcm_s16le",
                "sample_rate": 16_000,
            ],
            "transcription_config": transcription,
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    /// True only for the server's `EndOfTranscript` message: after
    /// `EndOfStream` the server flushes any remaining finals, then
    /// sends it, so the bridge drain completes then (the bounded
    /// `stopTimeout` still bounds the wait if it never arrives).
    /// Decoded properly (not substring-matched) so dictated text
    /// mentioning EndOfTranscript can never end a drain early.
    public static func isTerminalLiveEvent(_ message: WebSocketMessage) -> Bool {
        struct Discriminator: Decodable { let message: String? }
        let data = message.data
        return (try? JSONDecoder().decode(Discriminator.self, from: data))?.message == "EndOfTranscript"
    }

    /// Parses one pushed Speechmatics message into the bridge's event
    /// model. `AddPartialTranscript` carries the entire segment so far
    /// (cumulative), so it replaces pending; `AddTranscript` is the
    /// segment's final and appends to committed, never revised.
    /// Acknowledgements (`RecognitionStarted`, `AudioAdded`), `Info` /
    /// `Warning` messages, and unknown types are ignored — they never
    /// surface as dictation errors. `Error` messages throw a stream
    /// error through the standard live-error path; malformed JSON
    /// throws a decoding error.
    public static func parseLiveEvent(_ message: WebSocketMessage) throws -> PushTranscriptEvent {
        let data = message.data
        struct Metadata: Decodable {
            let transcript: String?
        }
        struct LiveMessage: Decodable {
            let message: String?
            let metadata: Metadata?
            let type: String?
            let reason: String?
            let error: String?
            let error_message: String?
        }
        let decoded: LiveMessage
        do {
            decoded = try JSONDecoder().decode(LiveMessage.self, from: data)
        } catch {
            throw STTError.decodingError("Malformed Speechmatics live event: \(error.localizedDescription)")
        }
        switch decoded.message {
        case "AddTranscript":
            guard let transcript = decoded.metadata?.transcript else {
                throw STTError.decodingError("Speechmatics live AddTranscript message missing metadata.transcript.")
            }
            return .final(transcript.trimmingCharacters(in: .whitespacesAndNewlines))
        case "AddPartialTranscript":
            guard let transcript = decoded.metadata?.transcript else {
                throw STTError.decodingError("Speechmatics live AddPartialTranscript message missing metadata.transcript.")
            }
            return .interim(transcript.trimmingCharacters(in: .whitespacesAndNewlines))
        case "Error":
            let detail = decoded.reason ?? decoded.error_message ?? decoded.error ?? decoded.type ?? "unknown stream error"
            throw STTError.networkError("Speechmatics live stream error: \(detail)")
        default:
            return .ignored
        }
    }
}

/// Per-session count of transmitted binary AddAudio frames, read at
/// close to build `EndOfStream.last_seq_no` (#74). Lock-guarded since
/// the bridge invokes the audio/close closures from its send path.
private final class SpeechmaticsAudioFrameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.withLock { count += 1 }
    }

    var current: Int {
        lock.withLock { count }
    }
}
