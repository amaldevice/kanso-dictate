import CryptoKit
import Foundation
import CCactus

/// Errors raised by the local Whistle transcription engine.
public enum WhistleTranscriberError: LocalizedError, Sendable, Equatable {
    case notInitialized
    case modelNotFound(String)
    case downloadFailed(String)
    case checksumMismatch(expected: String, actual: String)
    case nativeError(String)
    case invalidOutput(String)

    public var errorDescription: String? {
        switch self {
        case .notInitialized:
            return "Whistle model has not been initialized. Call initialize() first."
        case .modelNotFound(let path):
            return "Whistle model file not found at path: \(path)"
        case .downloadFailed(let reason):
            return "Failed to download the Whistle model: \(reason)"
        case .checksumMismatch(let expected, let actual):
            return "Whistle model checksum mismatch (expected \(expected), got \(actual))."
        case .nativeError(let message):
            return "Whistle native engine error: \(message)"
        case .invalidOutput(let detail):
            return "Whistle returned invalid output: \(detail)"
        }
    }
}

/// Describes a pinned Whistle model weights file and its capabilities.
public struct WhistleModelVariant: Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String
    public let downloadURL: URL
    public let sha256: String
    /// Path relative to `<downloadBase>` (e.g. `"whistle/whistle.cact"`).
    public let relativePath: String
    public let approximateSize: String
    public let supportedLanguages: [String]

    /// Filename component (e.g. `"whistle.cact"`), used when an explicit
    /// `modelFolder` is supplied.
    public var filename: String {
        (relativePath as NSString).lastPathComponent
    }

    /// Stable engine identifier used by `DictationCoordinator` and `HistoryStore`.
    /// The default original Whistle variant preserves `"whistle.cactus"` so
    /// existing history records remain consistent.
    public var engineIdentifier: String {
        id == Self.whistle.id ? "whistle.cactus" : "whistle.cactus.\(id)"
    }

    public func isSupportedLanguage(_ code: String) -> Bool {
        supportedLanguages.contains(code)
    }

    func resolvedLanguage(_ code: String?) -> String? {
        let trimmed = code?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.flatMap { isSupportedLanguage($0) ? $0 : nil }
    }

    public init(
        id: String,
        displayName: String,
        downloadURL: URL,
        sha256: String,
        relativePath: String,
        approximateSize: String,
        supportedLanguages: [String]
    ) {
        self.id = id
        self.displayName = displayName
        self.downloadURL = downloadURL
        self.sha256 = sha256
        self.relativePath = relativePath
        self.approximateSize = approximateSize
        self.supportedLanguages = supportedLanguages
    }

    /// Original Whistle model (Cactus Compute, 16.9 MB, 7 languages).
    /// The `.cact` format is tied to the engine version, so this must move
    /// together with the CCactus XCFramework produced by `scripts/fetch-cactus.sh`.
    public static let whistle = WhistleModelVariant(
        id: "whistle",
        displayName: "Whistle",
        downloadURL: URL(
            string: "https://huggingface.co/Cactus-Compute/whistle/resolve/88cb00eeb8928ddbcd410b491584f938ba030b07/whistle.cact"
        )!,
        sha256: "b6e02f048568ac5d01a2042556c658061e699acbc0aa2a1439f52f3d461dffeb",
        relativePath: "whistle/whistle.cact",
        approximateSize: "16.9 MB",
        supportedLanguages: ["en", "de", "fr", "es", "it", "nl", "pl"]
    )

    /// ARBO Indonesian Whistle variant (29.35 MB, Indonesian + English).
    /// Temporary pin until the benchmark ticket selects the final checkpoint.
    public static let whistleID = WhistleModelVariant(
        id: "whistle-id",
        displayName: "Whistle Indonesian (ARBO)",
        downloadURL: URL(
            string: "https://huggingface.co/arbo-team/arbo-asr-id/resolve/9a16f5191f1bcbb44bccbd46dfb08fb392a612ee/whistle-id-v7-soup50.cact"
        )!,
        sha256: "e8fdecde0e743b9867989fb1aa81b7d6e31985dcca95991f6927535ea670b009",
        relativePath: "whistle-id/whistle-id-v7-soup50.cact",
        approximateSize: "29.35 MB",
        supportedLanguages: ["id", "en"]
    )

    public static let allCases: [WhistleModelVariant] = [.whistle, .whistleID]

    /// Resolves a persisted variant ID, falling back to `.whistle` for nil or unknown IDs.
    public static func variant(forID id: String?) -> WhistleModelVariant {
        guard let id else { return .whistle }
        return allCases.first(where: { $0.id == id }) ?? .whistle
    }
}

/// Configuration for the local Whistle (Cactus Compute) speech model.
///
/// Whistle runs on a self-contained C++ engine (pinned Cactus release 4.2.2).
/// Model metadata, checksum, download URL, and supported languages come from
/// the selected `WhistleModelVariant`.
public struct WhistleConfig: Sendable, Equatable {
    /// Selected Whistle model variant (defaults to original Whistle).
    public var variant: WhistleModelVariant

    /// Explicit local directory containing the variant's weights file, if pre-placed.
    public var modelFolder: URL?

    /// Base directory for the downloaded model. Default matches the shared
    /// local models directory used by WhisperKit.
    public var downloadBase: URL

    /// Forced language code (one of `variant.supportedLanguages`), or nil to auto-detect.
    public var language: String?

    /// Vocabulary biasing terms forwarded to the decoder as keywords.
    public var keywords: [String]

    public static var defaultDownloadBase: URL {
        WhisperKitConfig.defaultDownloadBase
    }

    public init(
        variant: WhistleModelVariant = .whistle,
        modelFolder: URL? = nil,
        downloadBase: URL = WhisperKitConfig.defaultDownloadBase,
        language: String? = nil,
        keywords: [String] = []
    ) {
        self.variant = variant
        self.modelFolder = modelFolder.map(WhisperKitConfig.normalizePathURL)
        self.downloadBase = WhisperKitConfig.normalizePathURL(downloadBase)
        // Unsupported codes (e.g. "id" on default Whistle) degrade to auto-detect
        // rather than being forwarded to a model that cannot honour them.
        self.language = variant.resolvedLanguage(language)
        self.keywords = Self.normalizedKeywords(keywords)
    }

    /// Resolved path of the weights file: explicit folder wins, otherwise
    /// `<downloadBase>/<variant.relativePath>`.
    public var effectiveModelURL: URL {
        if let modelFolder {
            return modelFolder.appendingPathComponent(variant.filename)
        }
        return downloadBase.appendingPathComponent(variant.relativePath)
    }

    public func isSupportedLanguage(_ code: String) -> Bool {
        variant.isSupportedLanguage(code)
    }

    /// Parses a newline-separated keyword list (as stored in preferences)
    /// into trimmed, non-empty biasing terms.
    public static func parseKeywords(_ raw: String) -> [String] {
        normalizedKeywords(raw.components(separatedBy: .newlines))
    }

    private static func normalizedKeywords(_ keywords: [String]) -> [String] {
        keywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

/// Shared NUL-terminated native-buffer decoding for batch and stream output.
/// An empty/whitespace buffer surfaces the engine's last-error message.
enum WhistleNativeBufferDecoder {
    static func string(from buffer: [CChar], lastErrorMessage: String) throws -> String {
        let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        let json = String(decoding: bytes, as: UTF8.self)
        guard !json.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WhistleTranscriberError.nativeError(lastErrorMessage)
        }
        return json
    }
}

/// Parsed JSON output of one Whistle transcription pass.
public struct WhistleTranscriptionOutput: Decodable, Sendable, Equatable {
    public struct WordTimestamp: Decodable, Sendable, Equatable {
        public let word: String
        public let start: Double
        public let end: Double
        public let probability: Double
    }

    public let text: String
    public let language: String?
    public let words: [WordTimestamp]?
    public let ttftMs: Double?
    public let decodeTps: Double?

    private enum CodingKeys: String, CodingKey {
        case text
        case language
        case words
        case ttftMs = "ttft_ms"
        case decodeTps = "decode_tps"
    }

    /// Parses one native JSON payload. Malformed output (or a missing `text`
    /// field) throws instead of fabricating an empty transcript — note the
    /// engine's return code is a token/word count, not a success flag, so a
    /// parseable payload is the ground truth (see WhistleKitRuntime).
    public static func parse(_ json: String) throws -> WhistleTranscriptionOutput {
        do {
            return try JSONDecoder().decode(WhistleTranscriptionOutput.self, from: Data(json.utf8))
        } catch {
            throw WhistleTranscriberError.invalidOutput(String(describing: error))
        }
    }

    /// Decodes a NUL-terminated native output buffer. An empty/whitespace
    /// buffer surfaces the engine's last-error message as a native error —
    /// this is the testable seam for the native runtime's failure path.
    public static func decodeNativeBuffer(
        _ buffer: [CChar],
        lastErrorMessage: String
    ) throws -> WhistleTranscriptionOutput {
        try parse(WhistleNativeBufferDecoder.string(from: buffer, lastErrorMessage: lastErrorMessage))
    }

    public init(
        text: String,
        language: String? = nil,
        words: [WordTimestamp]? = nil,
        ttftMs: Double? = nil,
        decodeTps: Double? = nil
    ) {
        self.text = text
        self.language = language
        self.words = words
        self.ttftMs = ttftMs
        self.decodeTps = decodeTps
    }
}

/// One streaming pass result: newly **committed** words (append-only, never
/// revised), the not-yet-confirmed tail, and the detected language.
public struct LiveStreamStep: Sendable, Equatable {
    public let committedDelta: String
    public let pendingText: String
    public let language: String?

    public init(committedDelta: String, pendingText: String, language: String? = nil) {
        self.committedDelta = committedDelta
        self.pendingText = pendingText
        self.language = language
    }

    public static let empty = LiveStreamStep(committedDelta: "", pendingText: "", language: nil)
}

/// A live transcription session: feed ~1 s chunks, get committed deltas.
/// `stop()` flushes the pending tail and ends the session (idempotent).
public protocol LiveStreamSession: Sendable {
    func process(chunk: [Float]) async throws -> LiveStreamStep
    func stop() async throws -> LiveStreamStep
}

/// Capability protocol for engines that can stream during recording.
/// Kept separate from `SpeechToTextEngine` so batch engines are untouched.
public protocol LiveStreamingEngine: SpeechToTextEngine {
    func makeLiveStreamSession(language: String?) async throws -> any LiveStreamSession
}

/// Parsed JSON output of one Whistle streaming pass.
public struct WhistleStreamOutput: Decodable, Sendable, Equatable {
    public let text: String
    public let pending: String?
    public let language: String?
    public let words: [WhistleTranscriptionOutput.WordTimestamp]?

    public var step: LiveStreamStep {
        LiveStreamStep(committedDelta: text, pendingText: pending ?? "", language: language)
    }

    public static func parse(_ json: String) throws -> WhistleStreamOutput {
        do {
            return try JSONDecoder().decode(WhistleStreamOutput.self, from: Data(json.utf8))
        } catch {
            throw WhistleTranscriberError.invalidOutput(String(describing: error))
        }
    }

    public static func decodeNativeStreamBuffer(
        _ buffer: [CChar],
        lastErrorMessage: String
    ) throws -> WhistleStreamOutput {
        try parse(WhistleNativeBufferDecoder.string(from: buffer, lastErrorMessage: lastErrorMessage))
    }
}

/// Minimal runtime seam representing a loaded Whistle model.
public protocol WhistleRuntime: Sendable {
    func transcribe(
        audioSamples: [Float],
        language: String?,
        keywords: [String]
    ) async throws -> WhistleTranscriptionOutput

    func makeStreamSession(language: String?, keywords: [String]) async throws -> any LiveStreamSession

    func unloadModels() async
}

/// Background actor strictly serializing access to the Whistle native engine.
/// The Cactus C API keeps global engine state, so every native call runs
/// inside `exclusively`: actor isolation alone is not enough, because the
/// actor is reentrant while it awaits a native call.
public actor WhistleTranscriptionActor {
    public typealias RuntimeLoader = @Sendable (WhistleConfig) async throws -> any WhistleRuntime

    private enum LoadingState {
        case uninitialized
        case initializing(id: UUID, variant: WhistleModelVariant, task: Task<Void, Error>)
        case unloading(id: UUID, task: Task<Void, Never>)
        case ready(variant: WhistleModelVariant, runtime: any WhistleRuntime)
    }

    private var state: LoadingState = .uninitialized
    private let runtimeLoader: RuntimeLoader
    private var activeStreamSession: (any LiveStreamSession)?
    private var activeStreamID: UUID?
    private var pendingStreamCreationID: UUID?
    private var nativeBusy = false
    private var nativeWaiters: [CheckedContinuation<Void, Never>] = []
    private var switchingVariant = false
    private var variantWaiters: [CheckedContinuation<Void, Never>] = []

    public init(runtimeLoader: RuntimeLoader? = nil) {
        self.runtimeLoader = runtimeLoader ?? Self.defaultRuntimeLoader
    }

    private static func defaultRuntimeLoader(config: WhistleConfig) async throws -> any WhistleRuntime {
        let modelURL = try await WhistleModelDownloader.ensureModelDownloaded(config: config)
        let modelData = try Data(contentsOf: modelURL)
        return try CactusWhistleRuntime(modelData: modelData)
    }

    public var isReady: Bool {
        if case .ready = state { return true }
        return false
    }

    public var loadedVariant: WhistleModelVariant? {
        if case .ready(let variant, _) = state { return variant }
        return nil
    }

    public func initialize(config: WhistleConfig) async throws {
        while true {
            switch state {
            case .ready(let loadedVariant, _):
                if loadedVariant == config.variant {
                    return
                }
                let task = beginLoad(config: config, replacing: previousRuntime())
                try await task.value
                return
            case .initializing(_, let loadingVariant, let task):
                if loadingVariant == config.variant {
                    try await task.value
                    return
                }
                _ = try? await task.value
                continue
            case .unloading(_, let drainTask):
                await drainTask.value
                continue
            case .uninitialized:
                let task = beginLoad(config: config, replacing: nil)
                try await task.value
                return
            }
        }
    }

    private func previousRuntime() -> (any WhistleRuntime)? {
        if case .ready(_, let runtime) = state { return runtime }
        return nil
    }

    /// Synchronously transitions `state` to `.initializing` and detaches any
    /// active stream, so no new call can reach the previous runtime. The swap
    /// itself is one exclusive section: calls already queued finish first, and
    /// none overlaps `unloadModels()` or `loader(config)`.
    private func beginLoad(
        config: WhistleConfig,
        replacing previousRuntime: (any WhistleRuntime)?
    ) -> Task<Void, Error> {
        let loadID = UUID()
        let loader = runtimeLoader
        let variant = config.variant
        pendingStreamCreationID = nil
        let streamToStop = activeStreamSession
        activeStreamSession = nil
        activeStreamID = nil

        let task = Task<Void, Error> {
            do {
                try await self.exclusively {
                    // Released even if this load was cancelled while queued:
                    // nothing else still refers to the previous runtime.
                    if let streamToStop {
                        _ = try? await streamToStop.stop()
                    }
                    if let previousRuntime {
                        await previousRuntime.unloadModels()
                    }
                    guard self.isLoading(loadID) else { throw CancellationError() }
                    let runtime = try await loader(config)
                    guard self.isLoading(loadID) else {
                        await runtime.unloadModels()
                        throw CancellationError()
                    }
                    self.state = .ready(variant: variant, runtime: runtime)
                }
            } catch {
                if self.isLoading(loadID) {
                    self.state = .uninitialized
                }
                throw error
            }
        }
        state = .initializing(id: loadID, variant: variant, task: task)
        return task
    }

    private func isLoading(_ loadID: UUID) -> Bool {
        if case .initializing(let currentID, _, _) = state { return currentID == loadID }
        return false
    }

    private func resolvedRuntime() async throws -> any WhistleRuntime {
        switch state {
        case .uninitialized:
            throw WhistleTranscriberError.notInitialized
        case .initializing(_, _, let task):
            try await task.value
            guard case .ready(_, let loadedRuntime) = state else {
                throw WhistleTranscriberError.notInitialized
            }
            return loadedRuntime
        case .unloading(_, let drainTask):
            await drainTask.value
            throw WhistleTranscriberError.notInitialized
        case .ready(_, let loadedRuntime):
            return loadedRuntime
        }
    }

    /// Ensures the loaded runtime matches `config.variant` before returning.
    /// Callers must enter `exclusively` right after this returns (with no other
    /// `await` in between): their place in the queue is then ahead of any later
    /// variant switch, which cannot swap the runtime underneath them.
    ///
    /// Callers that need a load take turns. Without that, two callers wanting
    /// different variants keep replacing each other's model before either one
    /// gets to use it.
    private func ensureRuntime(for config: WhistleConfig) async throws -> any WhistleRuntime {
        if case .ready(let loadedVariant, let runtime) = state, loadedVariant == config.variant {
            return runtime
        }
        if switchingVariant {
            // The finishing caller hands over directly, so the flag stays true.
            await withCheckedContinuation { variantWaiters.append($0) }
        } else {
            switchingVariant = true
        }
        // The next caller only resumes once this one has suspended, which is
        // after it has entered `exclusively` with the runtime returned here.
        defer {
            if variantWaiters.isEmpty {
                switchingVariant = false
            } else {
                variantWaiters.removeFirst().resume()
            }
        }
        while true {
            if case .ready(let loadedVariant, let runtime) = state, loadedVariant == config.variant {
                return runtime
            }
            try await initialize(config: config)
        }
    }

    private func runtime(for config: WhistleConfig?) async throws -> any WhistleRuntime {
        if let config {
            return try await ensureRuntime(for: config)
        }
        return try await resolvedRuntime()
    }

    public func transcribe(
        audioSamples: [Float],
        language: String?,
        keywords: [String],
        config: WhistleConfig? = nil
    ) async throws -> WhistleTranscriptionOutput {
        let runtime = try await runtime(for: config)

        guard !audioSamples.isEmpty else {
            throw STTError.emptyAudioData
        }

        return try await exclusively {
            try await runtime.transcribe(
                audioSamples: audioSamples,
                language: language,
                keywords: keywords
            )
        }
    }

    /// Begins a streaming session. Any previous active session is stopped
    /// first (superseded sessions can never corrupt the new one — their
    /// handles fail the id check in `processStreamChunk`/`stopStreamSession`).
    public func makeStreamSession(
        language: String?,
        keywords: [String],
        config: WhistleConfig? = nil
    ) async throws -> any LiveStreamSession {
        let runtime = try await runtime(for: config)
        // Creation token: a concurrent make/unload/variant-switch supersedes
        // this call at either await point, and the loser stops its session and
        // throws instead of orphaning the winner's handle.
        let creationID = UUID()
        pendingStreamCreationID = creationID
        if let existing = activeStreamSession {
            activeStreamSession = nil
            activeStreamID = nil
            _ = try? await exclusively { try await existing.stop() }
        }
        guard pendingStreamCreationID == creationID else { throw CancellationError() }
        let id = UUID()
        try await exclusively {
            let rawSession = try await runtime.makeStreamSession(language: language, keywords: keywords)
            guard self.pendingStreamCreationID == creationID else {
                // Stopped in the same section: queued separately, this could
                // run after the unload that superseded us.
                _ = try? await rawSession.stop()
                throw CancellationError()
            }
            self.pendingStreamCreationID = nil
            self.activeStreamSession = rawSession
            self.activeStreamID = id
        }
        return WhistleActorStreamSession(actor: self, id: id)
    }

    /// Runs `body` with no other native call in flight, first come first
    /// served. Never nest it: the inner call would wait for the outer one.
    private func exclusively<T: Sendable>(_ body: () async throws -> T) async rethrows -> T {
        if nativeBusy {
            // The finishing call hands over directly, so `nativeBusy` stays true.
            await withCheckedContinuation { nativeWaiters.append($0) }
        } else {
            nativeBusy = true
        }
        defer {
            if nativeWaiters.isEmpty {
                nativeBusy = false
            } else {
                nativeWaiters.removeFirst().resume()
            }
        }
        return try await body()
    }

    func processStreamChunk(id: UUID, chunk: [Float]) async throws -> LiveStreamStep {
        guard let session = activeStreamSession, activeStreamID == id else {
            throw WhistleTranscriberError.notInitialized
        }
        guard !chunk.isEmpty else {
            throw STTError.emptyAudioData
        }
        return try await exclusively {
            // Superseded or unloaded while queued: the native stream is gone.
            guard self.activeStreamID == id else { throw WhistleTranscriberError.notInitialized }
            return try await session.process(chunk: chunk)
        }
    }

    func stopStreamSession(id: UUID) async throws -> LiveStreamStep {
        guard let session = activeStreamSession, activeStreamID == id else {
            return .empty
        }
        activeStreamSession = nil
        activeStreamID = nil
        return try await exclusively { try await session.stop() }
    }

    private func finishUnload(id: UUID) {
        if case .unloading(let currentID, _) = state, currentID == id {
            state = .uninitialized
        }
    }

    public func unload() async {
        switch state {
        case .uninitialized:
            return
        case .initializing(_, _, let task):
            pendingStreamCreationID = nil
            task.cancel()
            let drainID = UUID()
            let drainTask = Task<Void, Never> {
                _ = try? await task.value
                self.finishUnload(id: drainID)
            }
            state = .unloading(id: drainID, task: drainTask)
            await drainTask.value
        case .unloading(_, let drainTask):
            await drainTask.value
        case .ready(_, let runtime):
            state = .uninitialized
            pendingStreamCreationID = nil
            let streamToStop = activeStreamSession
            activeStreamSession = nil
            activeStreamID = nil
            // One exclusive section: in-flight native calls finish first and
            // nothing runs between stopping the stream and unloading.
            await exclusively {
                if let streamToStop {
                    _ = try? await streamToStop.stop()
                }
                await runtime.unloadModels()
            }
        }
    }
}

/// Session handle vended by `WhistleTranscriptionActor`; every native stream
/// call funnels back through the actor so global engine state stays serialized.
private struct WhistleActorStreamSession: LiveStreamSession, Sendable {
    let actor: WhistleTranscriptionActor
    let id: UUID

    func process(chunk: [Float]) async throws -> LiveStreamStep {
        try await actor.processStreamChunk(id: id, chunk: chunk)
    }

    func stop() async throws -> LiveStreamStep {
        try await actor.stopStreamSession(id: id)
    }
}

extension WhistleEngine: LiveStreamingEngine {
    /// Begins a live streaming session; initializes or reloads the variant
    /// atomically through the shared actor and routes every native stream call
    /// through the actor via the returned handle.
    public func makeLiveStreamSession(language: String?) async throws -> any LiveStreamSession {
        try await actor.makeStreamSession(
            language: config.variant.resolvedLanguage(language ?? config.language),
            keywords: config.keywords,
            config: config
        )
    }
}

/// Local on-device Speech-to-Text engine powered by the Whistle model
/// (Cactus Compute) on its bundled C++ engine. CPU-only; no network use
/// except the one-time model download.
public final class WhistleEngine: SpeechToTextEngine, Sendable {
    public var identifier: String {
        config.variant.engineIdentifier
    }
    public var displayName: String {
        "Local \(config.variant.displayName) (\(config.variant.approximateSize))"
    }
    public let isLocal: Bool = true
    public let config: WhistleConfig
    public let actor: WhistleTranscriptionActor

    /// All default-configured engines share one actor: the Cactus native
    /// engine keeps global state, so every instance must serialize through
    /// the same actor (and reuses the one loaded model) instead of racing
    /// separate `cactus_load` calls.
    private static let sharedActor = WhistleTranscriptionActor()

    public init(
        config: WhistleConfig = WhistleConfig(),
        actor: WhistleTranscriptionActor? = nil
    ) {
        self.config = config
        self.actor = actor ?? Self.sharedActor
    }

    public var effectiveModelURL: URL {
        config.effectiveModelURL
    }

    /// Transcribes raw audio bytes (16kHz mono WAV or 16-bit PCM).
    /// The `prompt` parameter is accepted for contract compatibility and
    /// ignored: Whistle biasing is driven by `config.keywords`, not a prompt.
    public func transcribe(
        audioData: Data,
        language: String? = nil,
        prompt: String? = nil
    ) async throws -> TranscriptionResult {
        guard !audioData.isEmpty else {
            throw STTError.emptyAudioData
        }
        let floatSamples = try AudioDataParser.extractFloatSamples(from: audioData)
        guard !floatSamples.isEmpty else {
            throw STTError.emptyAudioData
        }
        return try await transcribe(samples: floatSamples, language: language, prompt: prompt)
    }

    /// Transcribes normalized 16kHz mono Float samples directly.
    public func transcribe(
        samples: [Float],
        language: String? = nil,
        prompt: String? = nil
    ) async throws -> TranscriptionResult {
        guard !samples.isEmpty else {
            throw STTError.emptyAudioData
        }

        let start = Date()
        let requestedLanguage = config.variant.resolvedLanguage(language ?? config.language)
        let output = try await actor.transcribe(
            audioSamples: samples,
            language: requestedLanguage,
            keywords: config.keywords,
            config: config
        )
        let elapsed = Date().timeIntervalSince(start)

        return TranscriptionResult(
            text: output.text,
            durationSeconds: elapsed,
            engineIdentifier: identifier,
            language: output.language ?? requestedLanguage,
            timestamp: Date()
        )
    }
}

/// Downloads and verifies the pinned Whistle weights file on first use.
/// An explicitly configured model folder is never downloaded into — the file
/// must be pre-placed there (mirrors WhisperKit's explicit-folder contract).
public enum WhistleModelDownloader {
    public typealias Fetcher = @Sendable (URL) async throws -> Data

    public static func ensureModelDownloaded(
        config: WhistleConfig,
        expectedSHA256: String? = nil,
        fetcher: Fetcher? = nil
    ) async throws -> URL {
        let requiredSHA = expectedSHA256 ?? config.variant.sha256
        let targetURL = config.effectiveModelURL
        let fileManager = FileManager.default

        if fileManager.fileExists(atPath: targetURL.path) {
            let existing = try Data(contentsOf: targetURL)
            if sha256Hex(existing) == requiredSHA {
                return targetURL
            }
            // Corrupt/stale cache: fall through to a fresh verified download.
            try? fileManager.removeItem(at: targetURL)
        } else if config.modelFolder != nil {
            throw WhistleTranscriberError.modelNotFound(targetURL.path)
        }

        let fetch = fetcher ?? Self.defaultFetcher
        let data: Data
        do {
            data = try await fetch(config.variant.downloadURL)
        } catch let error as WhistleTranscriberError {
            throw error
        } catch {
            throw WhistleTranscriberError.downloadFailed(error.localizedDescription)
        }

        let actualSHA = sha256Hex(data)
        guard actualSHA == requiredSHA else {
            throw WhistleTranscriberError.checksumMismatch(expected: requiredSHA, actual: actualSHA)
        }

        do {
            try fileManager.createDirectory(
                at: targetURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            // Write beside the target, then atomically replace, so a crash
            // mid-write can never leave a loadable-looking partial file.
            let tempURL = targetURL.deletingLastPathComponent()
                .appendingPathComponent(".\(targetURL.lastPathComponent).tmp-\(UUID().uuidString)")
            try data.write(to: tempURL, options: [.atomic])
            try fileManager.moveItem(at: tempURL, to: targetURL)
        } catch {
            throw WhistleTranscriberError.downloadFailed(error.localizedDescription)
        }
        return targetURL
    }

    private static let defaultFetcher: Fetcher = { url in
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw WhistleTranscriberError.downloadFailed("HTTP \(http.statusCode)")
        }
        return data
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Presence/integrity of the weights file at the config's effective URL,
    /// distinguishing a verified file from a merely present-but-corrupt one.
    public enum ModelStatus: Sendable, Equatable {
        case ready
        case missing
        case invalid
    }

    public static func modelStatus(
        config: WhistleConfig,
        expectedSHA256: String? = nil
    ) -> ModelStatus {
        let requiredSHA = expectedSHA256 ?? config.variant.sha256
        let url = config.effectiveModelURL
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let data = try? Data(contentsOf: url) else { return .invalid }
        return sha256Hex(data) == requiredSHA ? .ready : .invalid
    }
}

/// Production runtime bridging the Cactus C API. Only ever called through
/// `WhistleTranscriptionActor`, which serializes access to the engine's
/// global state.
private final class CactusWhistleRuntime: WhistleRuntime, @unchecked Sendable {
    /// Output buffer must comfortably hold the JSON transcript; the engine
    /// caps transcripts at 320 tokens, and 256 KB matches upstream's default.
    static let outputCapacity = 262_144

    init(modelData: Data) throws {
        let rc = modelData.withUnsafeBytes { rawBuffer -> Int32 in
            guard let base = rawBuffer.baseAddress else { return -1 }
            return cactus_load(base.assumingMemoryBound(to: UInt8.self), UInt64(modelData.count))
        }
        guard rc == 0 else {
            throw WhistleTranscriberError.nativeError(Self.lastErrorMessage())
        }
    }

    func transcribe(
        audioSamples: [Float],
        language: String?,
        keywords: [String]
    ) async throws -> WhistleTranscriptionOutput {
        let languagePtr = language.map { strdup($0) }
        defer { if let languagePtr { free(languagePtr) } }
        let keywordsString = keywords.isEmpty ? nil : keywords.joined(separator: "\n")
        let keywordsPtr = keywordsString.map { strdup($0) }
        defer { if let keywordsPtr { free(keywordsPtr) } }

        var buffer = [CChar](repeating: 0, count: Self.outputCapacity)
        let capacity = Int32(Self.outputCapacity)
        // NOTE: the return code is the emitted token/word count (0 for
        // silence), NOT a success flag — verified against the native engine.
        // A parseable JSON payload is the success criterion; on empty output
        // the engine's last-error string explains the failure.
        buffer.withUnsafeMutableBufferPointer { out in
            audioSamples.withUnsafeBufferPointer { samples in
                _ = cactus_transcribe(
                    samples.baseAddress,
                    Int32(samples.count),
                    languagePtr.flatMap { UnsafePointer($0) },
                    keywordsPtr.flatMap { UnsafePointer($0) },
                    1,
                    out.baseAddress,
                    capacity
                )
            }
        }

        return try WhistleTranscriptionOutput.decodeNativeBuffer(
            buffer,
            lastErrorMessage: Self.lastErrorMessage()
        )
    }

    func makeStreamSession(
        language: String?,
        keywords: [String]
    ) async throws -> any LiveStreamSession {
        CactusWhistleStreamSession(language: language, keywords: keywords)
    }

    func unloadModels() async {
        // The C API exposes no model unload; reset engine session state.
        // The weights stay resident for the process lifetime (varies by variant).
        cactus_reset()
    }

    static func lastErrorMessage() -> String {
        guard let ptr = cactus_last_error() else { return "unknown native error" }
        return String(cString: ptr)
    }
}

/// Native streaming session bridging `cactus_stream_transcribe_*`.
/// Only ever driven through `WhistleTranscriptionActor` handles.
private final class CactusWhistleStreamSession: LiveStreamSession, @unchecked Sendable {
    private let languagePtr: UnsafeMutablePointer<CChar>?
    private let keywordsPtr: UnsafeMutablePointer<CChar>?

    init(language: String?, keywords: [String]) {
        languagePtr = language.map { strdup($0) }
        keywordsPtr = keywords.isEmpty ? nil : strdup(keywords.joined(separator: "\n"))
    }

    deinit {
        if let languagePtr { free(languagePtr) }
        if let keywordsPtr { free(keywordsPtr) }
    }

    func process(chunk: [Float]) async throws -> LiveStreamStep {
        // Return code is the committed-word count for this pass, not a
        // success flag (verified against the native engine in #41 probes).
        try runCall { out, capacity in
            chunk.withUnsafeBufferPointer { samples in
                _ = cactus_stream_transcribe_process(
                    samples.baseAddress,
                    Int32(samples.count),
                    languagePtr.flatMap { UnsafePointer($0) },
                    keywordsPtr.flatMap { UnsafePointer($0) },
                    out,
                    capacity
                )
            }
        }
    }

    func stop() async throws -> LiveStreamStep {
        try runCall { out, capacity in
            _ = cactus_stream_transcribe_stop(out, capacity)
        }
    }

    private func runCall(
        _ call: (UnsafeMutablePointer<CChar>, Int32) -> Void
    ) throws -> LiveStreamStep {
        var buffer = [CChar](repeating: 0, count: CactusWhistleRuntime.outputCapacity)
        let capacity = Int32(CactusWhistleRuntime.outputCapacity)
        buffer.withUnsafeMutableBufferPointer { out in
            guard let base = out.baseAddress else { return }
            call(base, capacity)
        }
        return try WhistleStreamOutput.decodeNativeStreamBuffer(
            buffer,
            lastErrorMessage: CactusWhistleRuntime.lastErrorMessage()
        ).step
    }
}
