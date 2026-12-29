import Foundation

/// Configuration for the Deepgram pre-recorded Remote STT Engine.
public struct DeepgramSTTConfig: Sendable, Equatable {
    public static let defaultModel = "nova-3"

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

/// Remote STT engine backed by Deepgram pre-recorded REST (`POST /v1/listen`).
/// Also conforms to `LiveStreamingEngine` (#53/#54): live sessions
/// stream interim/final results to the HUD while recording (and, with
/// the generalized live-insertion preference on, insert finals into
/// the target app); with that preference off the unchanged batch path
/// produces the pasted text on release.
public final class DeepgramSTTEngine: SpeechToTextEngine, @unchecked Sendable {
    public let identifier: String
    public let displayName: String
    public let isLocal: Bool = false
    public let config: DeepgramSTTConfig

    private let session: URLSession
    private let transportFactory: any WebSocketTransportFactory

    public static let baseListenURL = URL(string: "https://api.deepgram.com/v1/listen")!
    public static let baseLiveURL = URL(string: "wss://api.deepgram.com/v1/listen")!

    public init(
        config: DeepgramSTTConfig,
        session: URLSession = .shared,
        transportFactory: any WebSocketTransportFactory = URLSessionWebSocketTransportFactory()
    ) {
        self.config = config
        self.identifier = "deepgram.\(config.model)"
        self.displayName = "Deepgram (\(config.model))"
        self.session = session
        self.transportFactory = transportFactory
    }

    private var trimmedKey: String? {
        guard let key = config.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            return nil
        }
        return key
    }

    /// Resolves the Deepgram language param: id|en passthrough, everything else falls back to multi.
    public static func resolvedLanguage(_ language: String?) -> String {
        guard let language else { return "multi" }
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "multi" }
        if trimmed.hasPrefix("id") { return "id" }
        if trimmed.hasPrefix("en") { return "en" }
        return "multi"
    }

    /// Splits a vocabulary prompt into keyword terms (cap ~100).
    public static func keywords(from prompt: String?) -> [String]? {
        guard let prompt else { return nil }
        let terms = prompt
            .components(separatedBy: CharacterSet(charactersIn: ",\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !terms.isEmpty else { return nil }
        return Array(terms.prefix(100))
    }

    /// Builds the `POST /v1/listen` request carrying raw WAV bytes.
    public func buildRequest(audioData: Data, language: String?, prompt: String?) throws -> URLRequest {
        guard !audioData.isEmpty else {
            throw STTError.emptyAudioData
        }
        guard let key = trimmedKey else {
            throw STTError.httpError(statusCode: 401, message: "Missing Deepgram API key. Paste one from Deepgram Console in Settings.")
        }
        var components = URLComponents(url: Self.baseListenURL, resolvingAgainstBaseURL: false)!
        var items: [URLQueryItem] = [
            URLQueryItem(name: "model", value: config.model),
            URLQueryItem(name: "language", value: Self.resolvedLanguage(language)),
            URLQueryItem(name: "smart_format", value: "true"),
        ]
        if let terms = Self.keywords(from: prompt) {
            items += terms.map { URLQueryItem(name: "keywords", value: $0) }
            items.append(URLQueryItem(name: "topics", value: "true"))
            items.append(URLQueryItem(name: "custom_topic_mode", value: "extended"))
            items += terms.map { URLQueryItem(name: "custom_topic", value: $0) }
        }
        components.queryItems = items
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.timeoutInterval = config.timeoutInterval
        request.setValue("Token \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        request.httpBody = audioData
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
            return .httpError(statusCode: statusCode, message: "Invalid Deepgram request (check audio/model): \(serverMessage)")
        case 401, 403:
            return .httpError(statusCode: statusCode, message: "Invalid Deepgram API key: \(serverMessage)")
        case 429:
            return .httpError(statusCode: statusCode, message: "Deepgram quota exceeded: \(serverMessage)")
        case 500...599:
            return .httpError(statusCode: statusCode, message: "Deepgram service unavailable (HTTP \(statusCode)): \(serverMessage)")
        default:
            return .httpError(statusCode: statusCode, message: serverMessage)
        }
    }

    private func parseErrorMessage(from data: Data, statusCode: Int) -> String {
        struct Wrapper: Decodable {
            let err_msg: String?
            let error: String?
            let message: String?
        }
        if let decoded = try? JSONDecoder().decode(Wrapper.self, from: data) {
            for msg in [decoded.err_msg, decoded.error, decoded.message] {
                if let msg, !msg.isEmpty { return msg }
            }
        }
        if let text = String(data: data, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        return "Unknown error (HTTP \(statusCode))"
    }

    private func parseSuccessResponse(from data: Data, fallbackDuration: Double, language: String?) throws -> TranscriptionResult {
        struct Alternative: Decodable {
            let transcript: String?
            let languages: [String]?
        }
        struct Channel: Decodable {
            let alternatives: [Alternative]?
        }
        struct Results: Decodable {
            let channels: [Channel]?
        }
        struct Metadata: Decodable {
            let duration: Double?
        }
        struct ListenResponse: Decodable {
            let results: Results?
            let metadata: Metadata?
        }
        do {
            let decoded = try JSONDecoder().decode(ListenResponse.self, from: data)
            guard let raw = decoded.results?.channels?.first?.alternatives?.first?.transcript else {
                throw STTError.decodingError("Listen response missing results.channels[0].alternatives[0].transcript.")
            }
            return TranscriptionResult(
                text: raw.trimmingCharacters(in: .whitespacesAndNewlines),
                durationSeconds: decoded.metadata?.duration ?? fallbackDuration,
                engineIdentifier: identifier,
                language: decoded.results?.channels?.first?.alternatives?.first?.languages?.first ?? language,
                timestamp: Date()
            )
        } catch let err as STTError {
            throw err
        } catch {
            throw STTError.decodingError(error.localizedDescription)
        }
    }
}

/// Live streaming (#53/#54): the same engine streams Deepgram
/// interim/final results over a WebSocket while recording. Whether
/// finals preview-only in the HUD or insert live into the target app
/// is the coordinator's generalized live-insertion preference, not
/// this engine's concern.
extension DeepgramSTTEngine: LiveStreamingEngine {
    /// Deepgram's graceful end-of-audio signal (per Deepgram docs,
    /// `{"type":"CloseStream"}`): the server flushes remaining finals,
    /// sends a summary `Metadata` message, then terminates the socket.
    public static let closeStreamMessage = "{\"type\":\"CloseStream\"}"

    public func makeLiveStreamSession(language: String?) async throws -> any LiveStreamSession {
        let request = try buildLiveRequest(language: language)
        return try Self.makeLiveSession(request: request, transportFactory: transportFactory)
    }

    /// Shared live-session construction (#62): builds the push-event
    /// bridge wired to Deepgram event parsing (`parseLiveEvent`) and the
    /// Deepgram `CloseStream` close hook for any already-built live
    /// request. Providers reaching Deepgram models over another route
    /// (Cloudflare Workers AI) reuse this instead of copying the
    /// interim→pending / final→committed mapping or stop-flush wiring.
    /// No terminal-event predicate: after CloseStream the server
    /// terminates the socket, so the bridge drain completes on
    /// receive-end. `Metadata` must not be terminal — it is also sent
    /// at connect time, before any finals.
    public static func makeLiveSession(
        request: URLRequest,
        transportFactory: any WebSocketTransportFactory
    ) throws -> any LiveStreamSession {
        let transport = try transportFactory.makeTransport(request: request)
        let config = PushEventLiveSessionConfig(
            frameSizeSamples: 16_000,
            parseEvent: Self.parseLiveEvent,
            audioMessages: { [.data($0)] },
            closeMessages: { [.string(Self.closeStreamMessage)] },
            // Server socket-close after CloseStream is the documented
            // drain-complete signal (no terminal event exists, #73).
            socketCloseCompletesDrain: true
        )
        return PushEventLiveSession(transport: transport, config: config)
    }

    /// Builds the streaming `GET wss://api.deepgram.com/v1/listen` upgrade
    /// request: Token auth with the stored key, linear16 16 kHz audio,
    /// interim results enabled, language resolved exactly like batch
    /// (detection/`multi` by default, `id`/`en` pass through). A missing
    /// key throws the same 401 as `buildRequest`, before connecting, so
    /// the coordinator's live-error path falls back to batch.
    public func buildLiveRequest(language: String?) throws -> URLRequest {
        guard let key = trimmedKey else {
            throw STTError.httpError(statusCode: 401, message: "Missing Deepgram API key. Paste one from Deepgram Console in Settings.")
        }
        return Self.buildLiveRequest(
            baseURL: Self.baseLiveURL,
            model: config.model,
            language: language,
            authorizationHeader: "Token \(key)",
            timeoutInterval: config.timeoutInterval
        )
    }

    /// Parameterized live-request builder shared with the Cloudflare
    /// Deepgram route (#62): same Deepgram streaming query contract
    /// (resolved language, smart_format, interim_results, linear16
    /// 16 kHz), differing only in endpoint, auth header value, and
    /// model placement — direct Deepgram carries `?model=`, while
    /// Cloudflare's Workers AI route carries the model in the URL path
    /// (pass `model: nil` there).
    public static func buildLiveRequest(
        baseURL: URL,
        model: String?,
        language: String?,
        authorizationHeader: String,
        timeoutInterval: TimeInterval
    ) -> URLRequest {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        var items: [URLQueryItem] = []
        if let model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(URLQueryItem(name: "model", value: model))
        }
        items += [
            URLQueryItem(name: "language", value: Self.resolvedLanguage(language)),
            URLQueryItem(name: "smart_format", value: "true"),
            URLQueryItem(name: "interim_results", value: "true"),
            URLQueryItem(name: "encoding", value: "linear16"),
            URLQueryItem(name: "sample_rate", value: "16000"),
        ]
        components.queryItems = items
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = timeoutInterval
        request.setValue(authorizationHeader, forHTTPHeaderField: "Authorization")
        return request
    }

    /// Parses one pushed Deepgram message into the bridge's event model:
    /// `Results` with `is_final` false replaces pending (interim) and is
    /// never committed; `is_final` true appends to committed (final).
    /// `speech_final`/endpointing markers never truncate committed text.
    /// `Metadata`, `UtteranceEnd`, and unknown message types are ignored;
    /// `Error`-type messages and malformed JSON throw stream errors.
    public static func parseLiveEvent(_ message: WebSocketMessage) throws -> PushTranscriptEvent {
        let data = message.data
        struct Alternative: Decodable {
            let transcript: String?
        }
        struct Channel: Decodable {
            let alternatives: [Alternative]?
        }
        struct LiveMessage: Decodable {
            let type: String?
            let is_final: Bool?
            let channel: Channel?
            let err_msg: String?
            let message: String?
            let error: String?
        }
        let decoded: LiveMessage
        do {
            decoded = try JSONDecoder().decode(LiveMessage.self, from: data)
        } catch {
            throw STTError.decodingError("Malformed Deepgram live event: \(error.localizedDescription)")
        }
        let type = decoded.type ?? (decoded.channel != nil ? "Results" : nil)
        switch type {
        case "Results":
            guard let transcript = decoded.channel?.alternatives?.first?.transcript else {
                throw STTError.decodingError("Deepgram live Results message missing channel.alternatives[0].transcript.")
            }
            let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            if decoded.is_final == true {
                return .final(text)
            }
            return .interim(text)
        case "Error":
            let detail = decoded.err_msg ?? decoded.message ?? decoded.error ?? "unknown stream error"
            throw STTError.networkError("Deepgram live stream error: \(detail)")
        default:
            return .ignored
        }
    }
}
