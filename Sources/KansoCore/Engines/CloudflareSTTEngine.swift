import Foundation

/// Configuration for the Cloudflare Workers AI Remote STT Engine.
public struct CloudflareSTTConfig: Sendable, Equatable {
    public static let shortModel = "whisper-large-v3-turbo"
    public static let modelID = "@cf/openai/whisper-large-v3-turbo"
    /// Default Deepgram model for the live route (#62): Nova-3 is the
    /// decided model selection — the shared #53 adapter parses Nova
    /// `Results` events. Flux-class models use a different event model
    /// and are rejected at live-session creation (batch is unaffected).
    public static let defaultLiveModel = "nova-3"
    public static let liveModelID = "@cf/deepgram/nova-3"
    /// Deepgram model names the shared live adapter supports on this route.
    public static let supportedLiveModels: [String] = ["nova-3"]

    public let accountID: String?
    public let apiToken: String?
    /// Deepgram live model selection (short name, e.g. `nova-3`, or the
    /// full `@cf/deepgram/...` ID). Only used by the live route; the
    /// Whisper batch model above never changes.
    public let liveModel: String
    public let timeoutInterval: TimeInterval

    public init(
        accountID: String? = nil,
        apiToken: String? = nil,
        liveModel: String = defaultLiveModel,
        timeoutInterval: TimeInterval = 30.0
    ) {
        self.accountID = accountID
        self.apiToken = apiToken
        self.liveModel = liveModel
        self.timeoutInterval = timeoutInterval
    }

    /// Normalizes a stored live-model value to its short Deepgram name:
    /// trims whitespace, strips an `@cf/deepgram/` prefix, and falls
    /// back to `defaultLiveModel` when nothing usable is stored (the
    /// migration-safe default for accounts predating the setting).
    public static func normalizedLiveModel(_ raw: String?) -> String {
        guard let raw else { return defaultLiveModel }
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("@cf/deepgram/") {
            value = String(value.dropFirst("@cf/deepgram/".count))
        }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? defaultLiveModel : value
    }
}

/// Remote STT engine backed by Cloudflare Workers AI (`POST /client/v4/accounts/{id}/ai/run/...`).
/// Batch is a single Whisper run call per PTT release. Live streaming
/// (#62) additionally conforms to `LiveStreamingEngine`: Deepgram
/// Nova-3 over Cloudflare's realtime WebSocket route, reusing the
/// Deepgram live adapter parameterized by endpoint/auth/model.
/// Decided mismatch: in preview mode the HUD shows Deepgram text while
/// the release paste still comes from the Whisper batch `transcribe`
/// above, so final wording can differ from the preview (Whisper is
/// authoritative); live insertion pastes the Deepgram finals directly
/// and never runs the batch paste.
public final class CloudflareSTTEngine: SpeechToTextEngine, @unchecked Sendable {
    public let identifier: String
    public let displayName: String
    public let isLocal: Bool = false
    public let config: CloudflareSTTConfig

    private let session: URLSession
    private let transportFactory: any WebSocketTransportFactory

    public init(
        config: CloudflareSTTConfig,
        session: URLSession = .shared,
        transportFactory: any WebSocketTransportFactory = URLSessionWebSocketTransportFactory()
    ) {
        self.config = config
        self.identifier = "cloudflare.\(CloudflareSTTConfig.shortModel)"
        self.displayName = "Cloudflare (\(CloudflareSTTConfig.shortModel))"
        self.session = session
        self.transportFactory = transportFactory
    }

    private var trimmedAccountID: String? {
        guard let id = config.accountID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
            return nil
        }
        return id
    }

    private var trimmedToken: String? {
        guard let token = config.apiToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
            return nil
        }
        return token
    }

    /// Account-scoped Workers AI run endpoint for Whisper.
    public static func runURL(accountID: String) throws -> URL {
        guard let url = URL(string: "https://api.cloudflare.com/client/v4/accounts/\(accountID)/ai/run/\(CloudflareSTTConfig.modelID)") else {
            throw STTError.invalidEndpoint("Could not construct Cloudflare Workers AI URL for account ID '\(accountID)'")
        }
        return url
    }

    /// Builds the Workers AI run request carrying base64 WAV audio as JSON.
    public func buildRequest(audioData: Data, language: String?, prompt: String?) throws -> URLRequest {
        guard !audioData.isEmpty else {
            throw STTError.emptyAudioData
        }
        guard let accountID = trimmedAccountID else {
            throw STTError.httpError(statusCode: 401, message: "Missing Cloudflare account ID. Paste one from the Cloudflare dashboard in Settings.")
        }
        guard let token = trimmedToken else {
            throw STTError.httpError(statusCode: 401, message: "Missing Cloudflare API token. Paste one from the Cloudflare dashboard in Settings.")
        }
        var request = URLRequest(url: try Self.runURL(accountID: accountID))
        request.httpMethod = "POST"
        request.timeoutInterval = config.timeoutInterval
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [
            "audio": audioData.base64EncodedString(),
            "task": "transcribe",
        ]
        if let language, !language.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body["language"] = language
        }
        if let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body["initial_prompt"] = prompt
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    public func transcribe(
        audioData: Data,
        language: String?,
        prompt: String?
    ) async throws -> TranscriptionResult {
        let request = try buildRequest(audioData: audioData, language: language, prompt: prompt)
        let startTime = CFAbsoluteTimeGetCurrent()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw STTError.networkError(error.localizedDescription)
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw STTError.networkError("Invalid non-HTTP response received.")
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            throw mapHTTPError(statusCode: httpResponse.statusCode, serverMessage: parseErrorMessage(from: data, statusCode: httpResponse.statusCode))
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - startTime
        return try parseSuccessResponse(from: data, fallbackDuration: elapsed, language: language)
    }

    private func mapHTTPError(statusCode: Int, serverMessage: String) -> STTError {
        switch statusCode {
        case 400:
            return .httpError(statusCode: statusCode, message: "Invalid Cloudflare request (check audio/account): \(serverMessage)")
        case 401, 403:
            return .httpError(statusCode: statusCode, message: "Invalid Cloudflare API token or account ID: \(serverMessage)")
        case 429:
            return .httpError(statusCode: statusCode, message: "Cloudflare Workers AI quota exceeded: \(serverMessage)")
        case 500...599:
            return .httpError(statusCode: statusCode, message: "Cloudflare service unavailable (HTTP \(statusCode)): \(serverMessage)")
        default:
            return .httpError(statusCode: statusCode, message: serverMessage)
        }
    }

    private func parseErrorMessage(from data: Data, statusCode: Int) -> String {
        struct CFError: Decodable {
            let message: String?
        }
        struct Wrapper: Decodable {
            let errors: [CFError]?
            let error: String?
            let message: String?
        }
        if let decoded = try? JSONDecoder().decode(Wrapper.self, from: data) {
            if let msg = decoded.errors?.compactMap(\.message).first, !msg.isEmpty { return msg }
            for msg in [decoded.error, decoded.message] {
                if let msg, !msg.isEmpty { return msg }
            }
        }
        if let text = String(data: data, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        return "Unknown error (HTTP \(statusCode))"
    }

    private func parseSuccessResponse(from data: Data, fallbackDuration: Double, language: String?) throws -> TranscriptionResult {
        struct Inner: Decodable {
            let text: String?
            let duration: Double?
        }
        struct RunResponse: Decodable {
            // `result` is an object for Whisper; tolerate a bare string or top-level text.
            struct ResultValue: Decodable {
                let text: String?
                let duration: Double?

                init(from decoder: Decoder) throws {
                    let container = try decoder.singleValueContainer()
                    if let str = try? container.decode(String.self) {
                        self.text = str
                        self.duration = nil
                        return
                    }
                    let obj = try container.decode(Inner.self)
                    self.text = obj.text
                    self.duration = obj.duration
                }
            }
            let result: ResultValue?
            let text: String?
            let output_text: String?
            let duration: Double?
        }
        do {
            let decoded = try JSONDecoder().decode(RunResponse.self, from: data)
            guard let raw = decoded.result?.text ?? decoded.text ?? decoded.output_text else {
                throw STTError.decodingError("Workers AI response missing result text.")
            }
            return TranscriptionResult(
                text: raw.trimmingCharacters(in: .whitespacesAndNewlines),
                durationSeconds: decoded.result?.duration ?? decoded.duration ?? fallbackDuration,
                engineIdentifier: identifier,
                language: language,
                timestamp: Date()
            )
        } catch let err as STTError {
            throw err
        } catch {
            throw STTError.decodingError(error.localizedDescription)
        }
    }
}

/// Live streaming via Cloudflare's realtime Deepgram route (#62):
/// `wss://api.cloudflare.com/client/v4/accounts/{accountID}/ai/run/@cf/deepgram/nova-3`
/// authenticated with the stored Bearer token (the direct Workers AI
/// route — no AI Gateway identifier is needed, so no new stored
/// identifier beyond the live-model selection). Event parsing, the
/// interim→pending / final→committed mapping, frame subdivision,
/// pre-open buffering, and CloseStream stop-flush are all the shared
/// Deepgram adapter (`DeepgramSTTEngine.makeLiveSession` /
/// `buildLiveRequest(baseURL:model:...)`), parameterized by endpoint,
/// auth, and model placement (model in the path, not `?model=`).
extension CloudflareSTTEngine: LiveStreamingEngine {
    /// Short Deepgram live model name resolved from config.
    public var resolvedLiveModel: String {
        CloudflareSTTConfig.normalizedLiveModel(config.liveModel)
    }

    /// Realtime Workers AI WebSocket route for a Deepgram model.
    public static func liveRunURL(accountID: String, model: String) throws -> URL {
        guard let url = URL(string: "wss://api.cloudflare.com/client/v4/accounts/\(accountID)/ai/run/@cf/deepgram/\(model)") else {
            throw STTError.invalidEndpoint("Could not construct Cloudflare live URL for account ID '\(accountID)' / model '\(model)'")
        }
        return url
    }

    public func makeLiveStreamSession(language: String?) async throws -> any LiveStreamSession {
        let request = try buildLiveRequest(language: language)
        return try DeepgramSTTEngine.makeLiveSession(request: request, transportFactory: transportFactory)
    }

    /// Builds the Cloudflare live upgrade request. Missing account ID /
    /// token throw the same 401s as the batch path, and an unsupported
    /// live model throws a 400 — all before connecting, matching
    /// Deepgram's missing-key semantics so the coordinator's live-error
    /// path preserves the Whisper batch fallback in preview mode.
    public func buildLiveRequest(language: String?) throws -> URLRequest {
        guard let accountID = trimmedAccountID else {
            throw STTError.httpError(statusCode: 401, message: "Missing Cloudflare account ID. Paste one from the Cloudflare dashboard in Settings.")
        }
        guard let token = trimmedToken else {
            throw STTError.httpError(statusCode: 401, message: "Missing Cloudflare API token. Paste one from the Cloudflare dashboard in Settings.")
        }
        let model = resolvedLiveModel
        guard CloudflareSTTConfig.supportedLiveModels.contains(model) else {
            throw STTError.httpError(
                statusCode: 400,
                message: "Unsupported Cloudflare live model '\(model)'. Live streaming via Cloudflare supports the Deepgram 'nova-3' model (@cf/deepgram/nova-3); Flux-class models are not supported on this route yet."
            )
        }
        return DeepgramSTTEngine.buildLiveRequest(
            baseURL: try Self.liveRunURL(accountID: accountID, model: model),
            model: nil,
            language: language,
            authorizationHeader: "Bearer \(token)",
            timeoutInterval: config.timeoutInterval
        )
    }
}
