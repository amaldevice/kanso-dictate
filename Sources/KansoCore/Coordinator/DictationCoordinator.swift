import Foundation
import AppKit

/// Observable state of the dictation pipeline.
public enum DictationState: Sendable, Equatable {
    case idle
    case recording
    case transcribing
    case inserting
    case error(String)
}

/// Central coordinator driving audio recording, transcription, text injection, and persistence.
@MainActor
public final class DictationCoordinator: ObservableObject {
    @Published public private(set) var state: DictationState = .idle {
        didSet {
            if case .error(let message) = state {
                onErrorNotification?(message)
            }
        }
    }
    @Published public private(set) var lastTranscribedText: String = ""

    public var onErrorNotification: (@MainActor (String) -> Void)?
    public let recorder: any AudioRecordingService
    public let injector: TextInjector
    public let historyStore: HistoryStore
    @Published public var activeEngine: any SpeechToTextEngine
    private var pipelineGeneration: UInt64 = 0
    private var pipelineTask: Task<Void, Never>?

    public init(
        recorder: any AudioRecordingService = AudioRecorder(),
        injector: TextInjector = TextInjector(),
        historyStore: HistoryStore = HistoryStore()
    ) {
        self.recorder = recorder
        self.injector = injector
        self.historyStore = historyStore
        self.activeEngine = Self.makeEngineFromPreferences()
    }

    public init(
        recorder: any AudioRecordingService = AudioRecorder(),
        injector: TextInjector = TextInjector(),
        historyStore: HistoryStore = HistoryStore(),
        activeEngine: any SpeechToTextEngine
    ) {
        self.recorder = recorder
        self.injector = injector
        self.historyStore = historyStore
        self.activeEngine = activeEngine
    }

    /// Sets or switches the active speech-to-text engine dynamically.
    public func setEngine(_ newEngine: any SpeechToTextEngine) {
        self.activeEngine = newEngine
    }

    /// Factory method building an engine according to user preferences in `UserDefaults`.
    nonisolated public static func makeEngineFromPreferences(defaults: UserDefaults = .standard) -> any SpeechToTextEngine {
        let rawMode = defaults.string(forKey: "stt_provider_mode") ?? STTProviderMode.remote.rawValue
        let mode = STTProviderMode(rawValue: rawMode) ?? .remote
        switch mode {
        case .local:
            let variant = defaults.string(forKey: "whisperkit_model_variant") ?? "openai_whisper-base"
            let cachePath = defaults.string(forKey: "whisperkit_cache_directory")
            let downloadBase: URL
            if let cachePath = cachePath, !cachePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                downloadBase = URL(fileURLWithPath: cachePath)
            } else {
                downloadBase = WhisperKitConfig.defaultDownloadBase
            }
            let config = WhisperKitConfig(
                modelVariant: variant,
                downloadBase: downloadBase
            )
            return WhisperKitEngine(config: config)
        case .whistle:
            // WhistleConfig drops unsupported language codes to auto-detect.
            let language = defaults.string(forKey: "whistle_language")
            let keywords = WhistleConfig.parseKeywords(defaults.string(forKey: "whistle_keywords") ?? "")
            return WhistleEngine(config: WhistleConfig(language: language, keywords: keywords))
        case .remote:
            let baseURLStr = defaults.string(forKey: "stt_base_url") ?? "https://api.groq.com/openai/v1"
            let rawKey = defaults.string(forKey: "stt_api_key")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawModel = defaults.string(forKey: "stt_model") ?? "whisper-large-v3-turbo"
            let trimmedModel = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let config = OpenAICompatibleConfig(
                baseURL: URL(string: baseURLStr) ?? URL(string: "https://api.groq.com/openai/v1")!,
                apiKey: (rawKey?.isEmpty == false) ? rawKey : nil,
                model: trimmedModel.isEmpty ? "whisper-large-v3-turbo" : trimmedModel
            )
            return OpenAICompatibleSTTEngine(config: config)
        case .gemini:
            let rawKey = defaults.string(forKey: "gemini_api_key")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawModel = defaults.string(forKey: "gemini_model") ?? GeminiSTTConfig.defaultModel
            let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let config = GeminiSTTConfig(
                apiKey: (rawKey?.isEmpty == false) ? rawKey : nil,
                model: trimmed.isEmpty ? GeminiSTTConfig.defaultModel : trimmed
            )
            return GeminiSTTEngine(config: config)
        case .deepgram:
            let rawKey = defaults.string(forKey: "deepgram_api_key")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawModel = defaults.string(forKey: "deepgram_model") ?? DeepgramSTTConfig.defaultModel
            let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let config = DeepgramSTTConfig(
                apiKey: (rawKey?.isEmpty == false) ? rawKey : nil,
                model: trimmed.isEmpty ? DeepgramSTTConfig.defaultModel : trimmed
            )
            return DeepgramSTTEngine(config: config)
        case .cloudflare:
            let rawAccountID = defaults.string(forKey: "cloudflare_account_id")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawToken = defaults.string(forKey: "cloudflare_api_token")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let config = CloudflareSTTConfig(
                accountID: (rawAccountID?.isEmpty == false) ? rawAccountID : nil,
                apiToken: (rawToken?.isEmpty == false) ? rawToken : nil
            )
            return CloudflareSTTEngine(config: config)
        case .assemblyai:
            let rawKey = defaults.string(forKey: "assemblyai_api_key")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawModel = defaults.string(forKey: "assemblyai_model") ?? AssemblyAISTTConfig.defaultModel
            let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let config = AssemblyAISTTConfig(
                apiKey: (rawKey?.isEmpty == false) ? rawKey : nil,
                model: trimmed.isEmpty ? AssemblyAISTTConfig.defaultModel : trimmed
            )
            return AssemblyAISTTEngine(config: config)
        case .speechmatics:
            let rawKey = defaults.string(forKey: "speechmatics_api_key")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawModel = defaults.string(forKey: "speechmatics_model") ?? SpeechmaticsSTTConfig.defaultModel
            let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let config = SpeechmaticsSTTConfig(
                apiKey: (rawKey?.isEmpty == false) ? rawKey : nil,
                model: trimmed.isEmpty ? SpeechmaticsSTTConfig.defaultModel : trimmed
            )
            return SpeechmaticsSTTEngine(config: config)
        case .revai:
            let rawKey = defaults.string(forKey: "revai_api_key")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawModel = defaults.string(forKey: "revai_model") ?? RevAISTTConfig.defaultModel
            let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let config = RevAISTTConfig(
                apiKey: (rawKey?.isEmpty == false) ? rawKey : nil,
                model: trimmed.isEmpty ? RevAISTTConfig.defaultModel : trimmed
            )
            return RevAISTTEngine(config: config)
        case .elevenlabs:
            let rawKey = defaults.string(forKey: "elevenlabs_api_key")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawModel = defaults.string(forKey: "elevenlabs_model") ?? ElevenLabsSTTConfig.defaultModel
            let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let config = ElevenLabsSTTConfig(
                apiKey: (rawKey?.isEmpty == false) ? rawKey : nil,
                model: trimmed.isEmpty ? ElevenLabsSTTConfig.defaultModel : trimmed
            )
            return ElevenLabsSTTEngine(config: config)
        }
    }

    /// Configures the active engine based on preferences in `UserDefaults`.
    public func configureEngineFromPreferences(defaults: UserDefaults = .standard) {
        setEngine(Self.makeEngineFromPreferences(defaults: defaults))
    }

    /// Starts audio recording for dictation.
    public func startDictation() {
        guard state != .recording else { return }
        invalidatePipeline()

        if recorder.isRecording {
            _ = try? recorder.stopRecording()
        }
        do {
            try recorder.startRecording()
            state = .recording
            playFeedbackSound(named: "Tink")
        } catch {
            state = .error("Failed to start recording: \(error.localizedDescription)")
        }
    }

    /// Stops audio recording, invokes STT engine, and injects transcribed text.
    public func stopDictation(forceCommit: Bool = false) {
        guard state == .recording else { return }

        do {
            let recording = try recorder.stopRecording()
            guard recording.durationSeconds >= 0.3 || forceCommit else {
                // Micro-tap guard: abort without error, alert, or STT invocation
                invalidatePipeline()
                state = .idle
                return
            }

            playFeedbackSound(named: "Pop")
            state = .transcribing
            let generation = invalidatePipeline()
            let engine = activeEngine

            pipelineTask = Task { [weak self] in
                guard let self else { return }
                do {
                    let result = try await engine.transcribe(
                        audioData: recording.wavData,
                        language: nil,
                        prompt: nil
                    )
                    guard !Task.isCancelled, self.pipelineGeneration == generation else { return }

                    self.lastTranscribedText = result.text

                    if !result.text.isEmpty {
                        self.state = .inserting
                        try await self.injector.inject(text: result.text)
                        guard !Task.isCancelled, self.pipelineGeneration == generation else { return }

                        let record = HistoryRecord(
                            text: result.text,
                            durationSeconds: recording.durationSeconds,
                            engineIdentifier: result.engineIdentifier,
                            timestamp: Date()
                        )
                        self.historyStore.addRecord(record)
                    }

                    self.pipelineTask = nil
                    self.state = .idle
                } catch {
                    guard !Task.isCancelled, self.pipelineGeneration == generation else { return }
                    self.pipelineTask = nil
                    self.state = .error("Transcription/Injection failed: \(error.localizedDescription)")
                }
            }
        } catch {
            invalidatePipeline()
            state = .error("Failed to stop recording: \(error.localizedDescription)")
        }
    }

    @discardableResult
    private func invalidatePipeline() -> UInt64 {
        pipelineGeneration &+= 1
        pipelineTask?.cancel()
        pipelineTask = nil
        return pipelineGeneration
    }

    private func playFeedbackSound(named name: String) {
        if let sound = NSSound(named: NSSound.Name(name)), sound.play() {
            return
        }
        NSSound.beep()
    }
}
