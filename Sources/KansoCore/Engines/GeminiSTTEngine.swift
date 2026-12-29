import Foundation

/// Configuration for the Google Gemini Developer API Remote STT Engine.
public struct GeminiSTTConfig: Sendable, Equatable {
    public static let defaultModel = "gemini-3.5-transcribe"
    /// Default model for the Gemini Live transcription route (#58). The
    /// Live API uses a different model family than batch `generateContent`,
    /// so this is stored separately from `model`: an existing custom batch
    /// model choice is never overwritten by (or leaked into) the live path.
    public static let defaultLiveModel = "gemini-transcribe-live-1"

    public let apiKey: String?
    public let model: String
    /// Live (`BidiGenerateContent`) model selection, e.g.
    /// `gemini-transcribe-live-1`. Only used by live sessions; the batch
    /// `model` above never changes.
    public let liveModel: String
    public let timeoutInterval: TimeInterval

    public init(
        apiKey: String? = nil,
        model: String = defaultModel,
        liveModel: String = defaultLiveModel,
        timeoutInterval: TimeInterval = 30.0
    ) {
        self.apiKey = apiKey
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = trimmed.isEmpty ? Self.defaultModel : trimmed
        let trimmedLive = liveModel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.liveModel = trimmedLive.isEmpty ? Self.defaultLiveModel : trimmedLive
        self.timeoutInterval = timeoutInterval
    }
}

/// Remote STT engine backed by the Google Gemini Developer API (AI Studio).
/// Batch uses official `v1beta/models/gemini-3.5-transcribe:generateContent` with
/// base64 `inline_data` plus `generationConfig.audioTranscriptionConfig`.
/// Also conforms to `LiveStreamingEngine` (#58): live sessions stream
/// interim/finalized transcripts over the Gemini Live API while recording
/// (preview in the HUD, or inserted live with the generalized
/// live-insertion preference on); with that preference off the unchanged
/// batch path above produces the pasted text on release.
/// Docs: https://ai.google.dev/gemini-api/docs/generate-content/transcribe
public final class GeminiSTTEngine: SpeechToTextEngine, @unchecked Sendable {
    public let identifier: String
    public let displayName: String
    public let isLocal: Bool = false
    public let config: GeminiSTTConfig

    private let session: URLSession
    private let transportFactory: any WebSocketTransportFactory

    public init(
        config: GeminiSTTConfig,
        session: URLSession = .shared,
        transportFactory: any WebSocketTransportFactory = URLSessionWebSocketTransportFactory()
    ) {
        self.config = config
        self.identifier = "gemini.\(config.model)"
        self.displayName = "Gemini (\(config.model))"
        self.session = session
        self.transportFactory = transportFactory
    }

    private var trimmedKey: String? {
        guard let key = config.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            return nil
        }
        return key
    }

    public func endpointURL(for model: String) throws -> URL {
        let clean = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = clean.isEmpty ? GeminiSTTConfig.defaultModel : clean
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(effective):generateContent") else {
            throw STTError.invalidEndpoint("Could not construct Gemini API URL for model '\(effective)'")
        }
        return url
    }

    /// Maps a short language tag ("id", "en") to BCP-47 for Gemini.
    public static func bcp47Code(for language: String?) -> String? {
        guard let lang = language?.trimmingCharacters(in: .whitespacesAndNewlines), !lang.isEmpty else {
            return nil
        }
        let lower = lang.lowercased()
        if lower.contains("-") { return lang } // already BCP-47
        switch lower {
        case "id": return "id-ID"
        case "en": return "en-US"
        default: return lang
        }
    }

    /// Builds the `generateContent` URLRequest with base64 audio and transcription config.
    public func buildRequest(audioData: Data, language: String?, prompt: String?) throws -> URLRequest {
        guard !audioData.isEmpty else {
            throw STTError.emptyAudioData
        }
        guard let key = trimmedKey else {
            throw STTError.httpError(statusCode: 401, message: "Missing Gemini API key. Paste one from Google AI Studio in Settings.")
        }

        var components = URLComponents(url: try endpointURL(for: config.model), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "key", value: key)]
        guard let fullURL = components.url else {
            throw STTError.invalidEndpoint("Could not construct Gemini API URL")
        }

        var request = URLRequest(url: fullURL)
        request.httpMethod = "POST"
        request.timeoutInterval = config.timeoutInterval
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")

        let base64Audio = audioData.base64EncodedString()
        var transcriptionConfig: [String: Any] = ["mode": "SMART"]
        if let code = Self.bcp47Code(for: language) {
            transcriptionConfig["languageCodes"] = [code]
        }
        if let userPrompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !userPrompt.isEmpty {
            let terms = userPrompt.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !terms.isEmpty {
                transcriptionConfig["customVocabulary"] = terms
            }
        }

        let body: [String: Any] = [
            "contents": [
                [
                    "parts": [
                        ["inline_data": ["mime_type": "audio/wav", "data": base64Audio]]
                    ]
                ]
            ],
            "generationConfig": ["audioTranscriptionConfig": transcriptionConfig]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    public func transcribe(
        audioData: Data,
        language: String?,
        prompt: String?
    ) async throws -> TranscriptionResult {
        let startTime = CFAbsoluteTimeGetCurrent()
        let request = try buildRequest(audioData: audioData, language: language, prompt: prompt)
        // ponytail: fixed 2-retry backoff for transient 503 overload; exponential schedule if spikes persist
        var lastError: STTError?
        for attempt in 0..<3 {
            if attempt > 0 {
                try await Task.sleep(nanoseconds: UInt64(attempt) * 1_500_000_000)
            }
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw STTError.networkError("Invalid non-HTTP response received.")
                }
                guard (200...299).contains(http.statusCode) else {
                    let mapped = mapHTTPError(statusCode: http.statusCode, serverMessage: parseErrorMessage(from: data, statusCode: http.statusCode))
                    if http.statusCode == 503, attempt < 2 {
                        lastError = mapped
                        continue
                    }
                    throw mapped
                }
                return try parseSuccessResponse(from: data, fallbackDuration: CFAbsoluteTimeGetCurrent() - startTime, language: language)
            } catch let err as STTError {
                throw err
            } catch {
                throw STTError.networkError(error.localizedDescription)
            }
        }
        throw lastError ?? STTError.networkError("Gemini service unavailable after retries.")
    }

    private func mapHTTPError(statusCode: Int, serverMessage: String) -> STTError {
        switch statusCode {
        case 400:
            return .httpError(statusCode: statusCode, message: "Invalid Gemini request (check model/audio): \(serverMessage)")
        case 401, 403:
            return .httpError(statusCode: statusCode, message: "Invalid Gemini API key: \(serverMessage)")
        case 404:
            return .httpError(statusCode: statusCode, message: "Gemini model not found (check model name): \(serverMessage)")
        case 429:
            return .httpError(statusCode: statusCode, message: "Gemini quota exceeded: \(serverMessage)")
        case 503:
            return .httpError(statusCode: statusCode, message: "Gemini sedang sibuk (overload sementara). Coba lagi beberapa detik. Detail: \(serverMessage)")
        case 500...599:
            return .httpError(statusCode: statusCode, message: "Gemini service unavailable (HTTP \(statusCode)): \(serverMessage)")
        default:
            return .httpError(statusCode: statusCode, message: serverMessage)
        }
    }

    private func parseErrorMessage(from data: Data, statusCode: Int) -> String {
        struct Wrapper: Decodable {
            struct Inner: Decodable {
                let message: String?
            }
            let error: Inner?
            let message: String?
        }
        if let decoded = try? JSONDecoder().decode(Wrapper.self, from: data) {
            if let msg = decoded.error?.message, !msg.isEmpty { return msg }
            if let msg = decoded.message, !msg.isEmpty { return msg }
        }
        if let text = String(data: data, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        return "Unknown error (HTTP \(statusCode))"
    }

    private func parseSuccessResponse(from data: Data, fallbackDuration: Double, language: String?) throws -> TranscriptionResult {
        struct Part: Decodable {
            let text: String?
        }
        struct Content: Decodable {
            let parts: [Part]?
        }
        struct Candidate: Decodable {
            let content: Content?
            let text: String?
        }
        struct GenerateContentResponse: Decodable {
            let candidates: [Candidate]?
            let text: String?
        }

        do {
            let decoded = try JSONDecoder().decode(GenerateContentResponse.self, from: data)
            let raw = decoded.candidates?.first?.content?.parts?.compactMap(\.text).joined(separator: " ")
                ?? decoded.candidates?.first?.text
                ?? decoded.text

            guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return TranscriptionResult(
                    text: "",
                    durationSeconds: fallbackDuration,
                    engineIdentifier: identifier,
                    language: language,
                    timestamp: Date()
                )
            }

            return TranscriptionResult(
                text: raw.trimmingCharacters(in: .whitespacesAndNewlines),
                durationSeconds: fallbackDuration,
                engineIdentifier: identifier,
                language: language,
                timestamp: Date()
            )
        } catch {
            throw STTError.decodingError(error.localizedDescription)
        }
    }
}

/// Live streaming (#58): the same engine streams Gemini Live interim and
/// finalized transcripts over `BidiGenerateContent` while recording.
/// Whether finals preview-only in the HUD or insert live into the target
/// app is the coordinator's generalized live-insertion preference, not
/// this engine's concern; in preview mode the batch `transcribe` above
/// still produces the pasted text on release.
///
/// Manual VAD mapping onto the #52 bridge hooks (push-to-talk):
/// - Session start (`onOpenMessages`, sent by the bridge as soon as the
///   socket opens, before any buffered audio is flushed): the session
///   setup message, then `activityStart` — dictation start is exactly
///   when the coordinator creates the live session.
/// - Audio (`audioMessages`): each PCM16 frame as a `realtimeInput.audio`
///   blob (`audio/pcm;rate=16000`), subdivided to ~100 ms frames.
/// - Release (`closeMessages`, sent by the bridge's `stop()` before it
///   drains): `activityEnd`, then `audioStreamEnd`.
///
/// Audio arriving before the socket opens is buffered by the bridge and
/// only sent after the setup + activityStart messages are on the wire.
extension GeminiSTTEngine: LiveStreamingEngine {
    /// Gemini Live bidirectional endpoint (v1beta documented route).
    public static let baseLiveURL = URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!
    /// Wire MIME type for raw 16 kHz mono PCM16 audio.
    public static let audioMimeType = "audio/pcm;rate=16000"
    /// ~100 ms frames at 16 kHz, per the Gemini Live chunk guidance.
    public static let liveFrameSizeSamples = 1_600

    /// Manual-VAD markers (only valid because setup disables automatic
    /// activity detection).
    public static let activityStartMessage = "{\"realtimeInput\":{\"activityStart\":{}}}"
    public static let activityEndMessage = "{\"realtimeInput\":{\"activityEnd\":{}}}"
    public static let audioStreamEndMessage = "{\"realtimeInput\":{\"audioStreamEnd\":true}}"

    public func makeLiveStreamSession(language: String?) async throws -> any LiveStreamSession {
        let request = try buildLiveRequest(language: language)
        let transport = try transportFactory.makeTransport(request: request)
        let setupMessage = try buildSessionSetupMessage(language: language)
        let config = PushEventLiveSessionConfig(
            frameSizeSamples: Self.liveFrameSizeSamples,
            parseEvent: Self.parseLiveEvent,
            audioMessages: { [Self.audioMessage(forPCMFrame: $0)] },
            onOpenMessages: { [setupMessage, .string(Self.activityStartMessage)] },
            closeMessages: { [.string(Self.activityEndMessage), .string(Self.audioStreamEndMessage)] },
            isTerminalEvent: Self.isTerminalLiveEvent,
            // Audio waits for `setupComplete`: the server must have
            // applied the setup (model/VAD) before any audio.
            requiresSetupComplete: true,
            // A delayed inputTranscription can follow turnComplete in
            // a separate message; settle briefly so it lands before
            // stop completes (#76).
            terminalSettleInterval: 1.5
        )
        return PushEventLiveSession(transport: transport, config: config)
    }

    /// Builds the streaming `GET wss://.../BidiGenerateContent` upgrade
    /// request: the stored key as `?key=` and `x-goog-api-key`, like
    /// batch. A missing key throws the same 401 as `buildRequest`, before
    /// connecting, so the coordinator's live-error path falls back to
    /// the batch transcription in preview mode.
    public func buildLiveRequest(language: String?) throws -> URLRequest {
        guard let key = trimmedKey else {
            throw STTError.httpError(statusCode: 401, message: "Missing Gemini API key. Paste one from Google AI Studio in Settings.")
        }
        var components = URLComponents(url: Self.baseLiveURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "key", value: key)]
        guard let url = components.url else {
            throw STTError.invalidEndpoint("Could not construct Gemini Live API URL")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = config.timeoutInterval
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        return request
    }

    /// The `setup` message sent on open for this engine's live model.
    public func buildSessionSetupMessage(language: String?) throws -> WebSocketMessage {
        try Self.sessionSetupMessage(liveModel: config.liveModel, language: language)
    }

    /// Builds the Gemini Live session setup: TEXT response modality with
    /// input audio transcription enabled, automatic activity detection
    /// disabled (manual VAD owns turn boundaries for push-to-talk).
    /// `mode` is pinned to VERBATIM because VERBATIM finals are
    /// per-segment appendable transcripts, whereas SMART finals return
    /// the cumulative session text — appending those would duplicate
    /// earlier segments. A configured language maps through the same
    /// BCP-47 helper as batch; omitting it leaves auto-detection on.
    public static func sessionSetupMessage(liveModel: String, language: String?) throws -> WebSocketMessage {
        let trimmed = liveModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = trimmed.isEmpty ? GeminiSTTConfig.defaultLiveModel : trimmed
        let model = effective.hasPrefix("models/") ? effective : "models/\(effective)"

        var transcriptionConfig: [String: Any] = ["mode": "VERBATIM"]
        if let code = bcp47Code(for: language) {
            transcriptionConfig["languageCodes"] = [code]
        }

        let setup: [String: Any] = [
            "model": model,
            "generationConfig": ["responseModalities": ["TEXT"]],
            "inputAudioTranscription": transcriptionConfig,
            "realtimeInputConfig": [
                "automaticActivityDetection": ["disabled": true]
            ],
        ]
        return try jsonMessage(["setup": setup])
    }

    /// Encodes one PCM16 frame as a `realtimeInput.audio` JSON message.
    /// Base64 needs no JSON escaping and the MIME type is a fixed
    /// constant, so plain interpolation is safe here (unlike the
    /// setup message, whose model/language text goes through
    /// `JSONSerialization` in `jsonMessage`).
    public static func audioMessage(forPCMFrame frameData: Data) -> WebSocketMessage {
        .string("{\"realtimeInput\":{\"audio\":{\"data\":\"\(frameData.base64EncodedString())\",\"mimeType\":\"\(audioMimeType)\"}}}")
    }

    private static func jsonMessage(_ object: [String: Any]) throws -> WebSocketMessage {
        do {
            let data = try JSONSerialization.data(withJSONObject: object)
            return .string(String(decoding: data, as: UTF8.self))
        } catch {
            throw STTError.decodingError("Could not encode Gemini Live message: \(error.localizedDescription)")
        }
    }

    /// Parses one pushed Gemini Live message into the bridge's event
    /// model: `interimInputTranscription` replaces pending (interim);
    /// `inputTranscription` appends to committed (final) and wins when a
    /// message carries both. `modelTurn`/`outputTranscription` text is
    /// the model's reply channel and must never leak into dictation;
    /// `setupComplete` emits the bridge's setup-complete signal (no
    /// text effect), turn/generation-complete flags alone, and other
    /// unrelated message types are ignored. Top-level `error` messages
    /// throw stream errors; malformed JSON throws a decoding error.
    public static func parseLiveEvent(_ message: WebSocketMessage) throws -> PushTranscriptEvent {
        let data = message.data
        struct Transcription: Decodable {
            let text: String?
            let languageCode: String?
        }
        struct ServerContent: Decodable {
            let inputTranscription: Transcription?
            let interimInputTranscription: Transcription?
            let turnComplete: Bool?
            let generationComplete: Bool?
        }
        struct ErrorValue: Decodable {
            let message: String?

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let text = try? container.decode(String.self) {
                    message = text
                    return
                }
                struct ObjectValue: Decodable {
                    let message: String?
                }
                if let object = try? container.decode(ObjectValue.self) {
                    message = object.message
                } else {
                    message = nil
                }
            }
        }
        struct SetupComplete: Decodable {}
        struct LiveMessage: Decodable {
            let setupComplete: SetupComplete?
            let serverContent: ServerContent?
            let error: ErrorValue?
        }
        let decoded: LiveMessage
        do {
            decoded = try JSONDecoder().decode(LiveMessage.self, from: data)
        } catch {
            throw STTError.decodingError("Malformed Gemini Live event: \(error.localizedDescription)")
        }
        if let error = decoded.error {
            let detail = error.message ?? "unknown stream error"
            throw STTError.networkError("Gemini Live stream error: \(detail)")
        }
        if decoded.setupComplete != nil {
            return .setupComplete
        }
        let content = decoded.serverContent
        if let final = content?.inputTranscription {
            let text = (final.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return .final(text, language: final.languageCode)
        }
        if let interim = content?.interimInputTranscription {
            let text = (interim.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return .interim(text, language: interim.languageCode)
        }
        return .ignored
    }

    /// True for the server message that signals the turn is finished
    /// (`turnComplete`/`generationComplete`): after the release signals
    /// the bridge's stop drain can complete without waiting for the
    /// socket (which the server keeps open for the session) to close.
    /// A finalized transcript alone is not terminal — more finals may
    /// follow within the same drain window.
    public static func isTerminalLiveEvent(_ message: WebSocketMessage) -> Bool {
        let data = message.data
        struct Probe: Decodable {
            struct Content: Decodable {
                let turnComplete: Bool?
                let generationComplete: Bool?
            }
            let serverContent: Content?
        }
        guard let decoded = try? JSONDecoder().decode(Probe.self, from: data) else {
            return false
        }
        return decoded.serverContent?.turnComplete == true
            || decoded.serverContent?.generationComplete == true
    }
}
