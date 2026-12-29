import Foundation
@preconcurrency import WhisperKit

/// Configuration for WhisperKit speech-to-text engine.
public struct WhisperKitConfig: Sendable, Equatable {
    /// Explicit local directory containing pre-downloaded or bundled model files (.mlmodelc).
    public var modelFolder: URL?

    /// Model variant identifier (e.g. "openai_whisper-base", "openai_whisper-small").
    public var modelVariant: String

    /// Base directory for caching downloaded models. Default: ~/Library/Application Support/KansoDictate/models.
    public var downloadBase: URL

    /// Standard Kanso Dictate model cache directory in ~/Library/Application Support/KansoDictate/models.
    public static var defaultDownloadBase: URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? URL(fileURLWithPath: ("~/Library/Application Support" as NSString).expandingTildeInPath)
        return appSupport.appendingPathComponent("KansoDictate/models", isDirectory: true).standardizedFileURL
    }

    /// Normalizes file URLs by expanding tilde prefixes and resolving relative paths.
    public static func normalizePathURL(_ url: URL) -> URL {
        let path = url.path
        if path.hasPrefix("~") {
            let expanded = (path as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        }
        return url.standardizedFileURL
    }

    public init(
        modelFolder: URL? = nil,
        modelVariant: String = "openai_whisper-base",
        downloadBase: URL = WhisperKitConfig.defaultDownloadBase
    ) {
        self.modelFolder = modelFolder.map { Self.normalizePathURL($0) }
        self.modelVariant = modelVariant
        self.downloadBase = Self.normalizePathURL(downloadBase)
    }

    /// Resolved model directory: explicit `modelFolder` if provided, otherwise the canonical Hub cache path under `downloadBase`.
    public var effectiveModelFolder: URL {
        if let folder = modelFolder {
            return folder
        }
        return downloadBase
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("argmaxinc", isDirectory: true)
            .appendingPathComponent("whisperkit-coreml", isDirectory: true)
            .appendingPathComponent(modelVariant, isDirectory: true)
            .standardizedFileURL
    }
}

/// Errors specific to WhisperKit transcription execution.
public enum WhisperTranscriberError: LocalizedError, Sendable, Equatable {
    case notInitialized
    case modelNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .notInitialized:
            return "WhisperKit has not been initialized. Call initialize() first."
        case .modelNotFound(let path):
            return "WhisperKit model directory not found at path: \(path)"
        }
    }
}

/// Helper for extracting 16kHz mono normalized Float audio samples from WAV or raw PCM bytes.
public enum AudioDataParser {
    /// Extracts normalized 16kHz Float samples in [-1.0, 1.0] from WAV or linear 16-bit PCM.
    public static func extractFloatSamples(from data: Data) throws -> [Float] {
        guard !data.isEmpty else {
            throw STTError.emptyAudioData
        }

        // Detect RIFF/WAVE container
        if data.count >= 12, data.starts(with: Array("RIFF".utf8)), data[8..<12].elementsEqual(Array("WAVE".utf8)) {
            if let pcmData = riffDataChunkPayload(data) {
                return convertInt16ToFloatNormalized(pcmData: pcmData)
            }
            // Fallback to standard 44-byte RIFF header
            if data.count > 44 {
                let pcmData = data.subdata(in: 44..<data.count)
                return convertInt16ToFloatNormalized(pcmData: pcmData)
            }
            return []
        }

        // Raw 16-bit PCM bytes
        return convertInt16ToFloatNormalized(pcmData: data)
    }

    /// Walks the RIFF chunks after the WAVE tag and returns the `data` payload.
    /// A declared length that is 0, 0xFFFFFFFF or past the end of the input (streaming writers,
    /// truncated files) reads to the end of the input instead.
    private static func riffDataChunkPayload(_ data: Data) -> Data? {
        let bytes = Array(data)
        func littleEndianUInt32(at offset: Int) -> Int {
            Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2]) << 16 | Int(bytes[offset + 3]) << 24
        }

        var offset = 12
        while offset + 8 <= bytes.count {
            let isDataChunk = bytes[offset..<offset + 4].elementsEqual(Array("data".utf8))
            let declaredLength = littleEndianUInt32(at: offset + 4)
            let payloadStart = offset + 8
            if isDataChunk {
                let available = bytes.count - payloadStart
                let length = (declaredLength == 0 || declaredLength == 0xFFFF_FFFF || declaredLength > available)
                    ? available
                    : declaredLength
                return Data(bytes[payloadStart..<payloadStart + length])
            }
            // RIFF chunks are word-aligned: odd-sized chunks carry one padding byte.
            offset = payloadStart + declaredLength + (declaredLength & 1)
        }
        return nil
    }

    /// Converts 16-bit signed integer linear PCM bytes into normalized [-1.0, 1.0] Float samples.
    public static func convertInt16ToFloatNormalized(pcmData: Data) -> [Float] {
        let sampleCount = pcmData.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return [] }
        var floatSamples = [Float](repeating: 0, count: sampleCount)
        pcmData.withUnsafeBytes { rawBuffer in
            guard let int16Buffer = rawBuffer.bindMemory(to: Int16.self).baseAddress else { return }
            for i in 0..<sampleCount {
                floatSamples[i] = Float(int16Buffer[i]) / 32768.0
            }
        }
        return floatSamples
    }
}

/// Text of one WhisperKit run and the language it was decoded in.
public struct WhisperTranscript: Sendable, Equatable {
    public let text: String
    public let language: String?

    public init(text: String, language: String? = nil) {
        self.text = text
        self.language = language
    }
}

/// Minimal runtime seam representing a loaded WhisperKit instance for transcription and unloading.
public protocol WhisperRuntime: Sendable {
    func transcribe(
        audioSamples: [Float],
        language: String?,
        prompt: String?
    ) async throws -> WhisperTranscript

    func unloadModels() async
}

package func whisperDecodingOptions(language: String?) -> DecodingOptions {
    var options = DecodingOptions()
    options.task = .transcribe
    options.temperature = 0.0
    options.skipSpecialTokens = true
    options.withoutTimestamps = true
    options.language = language
    // Without this WhisperKit assumes English when no language is given.
    options.detectLanguage = language == nil
    // This check stops at an uncertain first word and retries with random
    // sampling; when every retry fails too, clear speech comes back empty.
    options.firstTokenLogProbThreshold = nil
    return options
}

private final class WhisperKitRuntime: WhisperRuntime, @unchecked Sendable {
    private let kit: WhisperKit

    init(kit: WhisperKit) {
        self.kit = kit
    }

    func transcribe(
        audioSamples: [Float],
        language: String?,
        prompt: String?
    ) async throws -> WhisperTranscript {
        var decodeOptions = whisperDecodingOptions(language: language)
        if let prompt = prompt, let tokenizer = kit.tokenizer {
            decodeOptions.promptTokens = tokenizer.encode(text: prompt)
        }

        let results = try await kit.transcribe(
            audioArray: audioSamples,
            decodeOptions: decodeOptions
        )

        let text = results
            .map { $0.text }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return WhisperTranscript(text: text, language: results.first?.language)
    }

    func unloadModels() async {
        await kit.unloadModels()
    }
}

/// Background actor strictly isolating WhisperKit and Core ML inference off the MainActor.
public actor WhisperTranscriptionActor {
    public typealias RuntimeLoader = @Sendable (WhisperKitConfig) async throws -> any WhisperRuntime

    private enum LoadingState {
        case uninitialized
        case initializing(id: UUID, task: Task<Void, Error>)
        case ready(any WhisperRuntime)
    }

    private var state: LoadingState = .uninitialized
    private let runtimeLoader: RuntimeLoader

    public init(runtimeLoader: RuntimeLoader? = nil) {
        self.runtimeLoader = runtimeLoader ?? Self.defaultRuntimeLoader
    }

    private static func defaultRuntimeLoader(config: WhisperKitConfig) async throws -> any WhisperRuntime {
        let computeOptions = ModelComputeOptions(
            melCompute: .cpuAndGPU,
            audioEncoderCompute: .cpuAndNeuralEngine,
            textDecoderCompute: .cpuAndNeuralEngine
        )

        let resolvedModelFolder: String? = {
            if let customFolder = config.modelFolder?.path {
                return customFolder
            }
            if FileManager.default.fileExists(atPath: config.effectiveModelFolder.path) {
                return config.effectiveModelFolder.path
            }
            return nil
        }()

        let kit = try await WhisperKit(
            model: config.modelVariant,
            downloadBase: config.downloadBase,
            modelFolder: resolvedModelFolder,
            computeOptions: computeOptions,
            verbose: false,
            prewarm: true,
            load: true,
            download: true
        )
        return WhisperKitRuntime(kit: kit)
    }

    /// True if WhisperKit is loaded and ready for transcription.
    public var isReady: Bool {
        if case .ready = state {
            return true
        }
        return false
    }

    /// Initializes WhisperKit with specified configuration off the MainActor,
    /// coalescing concurrent callers onto any in-flight initialization task.
    public func initialize(config: WhisperKitConfig) async throws {
        switch state {
        case .ready:
            return
        case .initializing(_, let task):
            try await task.value
        case .uninitialized:
            let loadID = UUID()
            let loader = runtimeLoader
            let task = Task<Void, Error> {
                do {
                    let runtime = try await loader(config)
                    guard case .initializing(let currentID, _) = self.state, currentID == loadID else {
                        await runtime.unloadModels()
                        throw CancellationError()
                    }
                    self.state = .ready(runtime)
                } catch {
                    if case .initializing(let currentID, _) = self.state, currentID == loadID {
                        self.state = .uninitialized
                    }
                    throw error
                }
            }
            state = .initializing(id: loadID, task: task)
            try await task.value
        }
    }

    /// Convenience initialization accepting config with labeled parameter `with`.
    public func initialize(with config: WhisperKitConfig) async throws {
        try await initialize(config: config)
    }

    /// Convenience initialization with model variant and download base directory.
    public func initialize(
        modelVariant: String = "openai_whisper-base",
        downloadBase: URL = WhisperKitConfig.defaultDownloadBase
    ) async throws {
        try await initialize(config: WhisperKitConfig(modelVariant: modelVariant, downloadBase: downloadBase))
    }

    /// Transcribes an array of 16kHz mono Float samples off the main thread.
    /// Awaits any in-flight initialization before transcribing.
    public func transcribe(
        audioSamples: [Float],
        language: String? = nil,
        prompt: String? = nil
    ) async throws -> WhisperTranscript {
        let runtime: any WhisperRuntime
        switch state {
        case .uninitialized:
            throw WhisperTranscriberError.notInitialized
        case .initializing(_, let task):
            try await task.value
            guard case .ready(let loadedRuntime) = state else {
                throw WhisperTranscriberError.notInitialized
            }
            runtime = loadedRuntime
        case .ready(let loadedRuntime):
            runtime = loadedRuntime
        }

        guard !audioSamples.isEmpty else { return WhisperTranscript(text: "") }

        return try await runtime.transcribe(
            audioSamples: audioSamples,
            language: language,
            prompt: prompt
        )
    }

    /// Unloads models to release Apple Neural Engine / GPU / unified memory resources.
    public func unload() async {
        switch state {
        case .uninitialized:
            return
        case .initializing(_, let task):
            state = .uninitialized
            task.cancel()
        case .ready(let runtime):
            state = .uninitialized
            await runtime.unloadModels()
        }
    }
}

/// Local on-device Speech-to-Text engine powered by WhisperKit and Apple Neural Engine.
public final class WhisperKitEngine: SpeechToTextEngine, Sendable {
    public let identifier: String
    public let displayName: String
    public let isLocal: Bool = true
    public let config: WhisperKitConfig
    public let actor: WhisperTranscriptionActor

    public init(
        config: WhisperKitConfig = WhisperKitConfig(),
        actor: WhisperTranscriptionActor? = nil
    ) {
        self.config = config
        self.identifier = "whisperkit.\(config.modelVariant)"
        self.displayName = "Local Whisper (\(config.modelVariant))"
        self.actor = actor ?? WhisperTranscriptionActor()
    }

    /// Normalized, resolved model folder URL.
    public var effectiveModelFolder: URL {
        config.effectiveModelFolder
    }

    /// Transcribes raw audio bytes (16kHz mono WAV or 16-bit PCM).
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

        let isReady = await actor.isReady
        if !isReady {
            try await actor.initialize(config: config)
        }

        let start = Date()
        let transcript = try await actor.transcribe(
            audioSamples: samples,
            language: language,
            prompt: prompt
        )
        let elapsed = Date().timeIntervalSince(start)

        return TranscriptionResult(
            text: transcript.text,
            durationSeconds: elapsed,
            engineIdentifier: identifier,
            language: language ?? transcript.language,
            timestamp: Date()
        )
    }
}
