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
    /// UserDefaults key for the opt-in live-insertion setting. Generalized
    /// in #54: it applies to whichever provider conforms to
    /// `LiveStreamingEngine` (Whistle, Deepgram, Cloudflare,
    /// AssemblyAI, Speechmatics, Gemini today; Mistral Voxtral
    /// Realtime conditionally), never to a hardcoded provider.
    /// Default off.
    public nonisolated static let liveInsertionEnabledDefaultsKey = "live_insertion_enabled"
    /// Whistle-era key (`whistle_live_insertion_enabled`), read only as a
    /// migration fallback by `resolvedLiveInsertionEnabled(defaults:)`.
    public nonisolated static let legacyWhistleLiveInsertionEnabledDefaultsKey = "whistle_live_insertion_enabled"
    /// Defaults keys for the live-capable providers' model selections,
    /// shared by the factory below and `SettingsViewModel` load/save.
    public nonisolated static let mistralRealtimeEnabledDefaultsKey = "mistral_realtime_enabled"
    public nonisolated static let mistralRealtimeModelDefaultsKey = "mistral_realtime_model"
    public nonisolated static let geminiLiveModelDefaultsKey = "gemini_live_model"
    public nonisolated static let cloudflareLiveModelDefaultsKey = "cloudflare_live_model"
    public nonisolated static let whistleModelVariantDefaultsKey = "whistle_model_variant"
    public nonisolated static let peelModelVariantDefaultsKey = "peel_model_variant"
    public nonisolated static let peelKeywordsDefaultsKey = "peel_keywords"
    public nonisolated static let tinyASRModelVariantDefaultsKey = "tinyasr_model_variant"
    public nonisolated static let tinyASRLanguageDefaultsKey = "tinyasr_language"
    public nonisolated static let tinyASRKeywordsDefaultsKey = "tinyasr_keywords"

    /// Reads a provider secret from `secrets`. A value that is missing or
    /// unreadable falls back to the UserDefaults copy a failed migration
    /// left behind, so a key is never dropped because the Keychain failed.
    nonisolated static func secret(_ account: String, defaults: UserDefaults, secrets: SecretStore) -> String? {
        if let stored = try? secrets.read(account: account), !stored.isEmpty {
            return stored
        }
        return defaults.string(forKey: account)
    }

    /// Resolves the live-insertion preference: the generalized key wins
    /// when present, otherwise the legacy Whistle-era value is preserved,
    /// otherwise off. Pure read — Settings `save()` completes the
    /// migration by writing the new key and removing the legacy one.
    public nonisolated static func resolvedLiveInsertionEnabled(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: liveInsertionEnabledDefaultsKey) != nil {
            return defaults.bool(forKey: liveInsertionEnabledDefaultsKey)
        }
        return defaults.bool(forKey: legacyWhistleLiveInsertionEnabledDefaultsKey)
    }

    /// Whether live insertion can apply for `engine`: purely whether it
    /// conforms to `LiveStreamingEngine` (the capability seam), so every
    /// live-capable provider shares the one insertion path.
    public nonisolated static func isLiveCapable(_ engine: any SpeechToTextEngine) -> Bool {
        (engine as? any LiveStreamingEngine) != nil
    }
    @Published public private(set) var state: DictationState = .idle {
        didSet {
            if case .error(let message) = state {
                onErrorNotification?(message)
            }
        }
    }
    @Published public private(set) var lastTranscribedText: String = ""

    /// Live preview text while a streaming dictation is in flight.
    /// `liveCommittedText` only ever grows (append-only deltas);
    /// `livePendingText` is the unconfirmed tail and may be revised.
    @Published public private(set) var liveCommittedText: String = ""
    @Published public private(set) var livePendingText: String = ""

    /// Committed text already inserted into the target app by an active live
    /// insertion session (always a prefix of `liveCommittedText`).
    @Published public private(set) var liveInsertedText: String = ""

    /// True when live insertion stopped because another app came to the
    /// front mid-dictation. The preview continues; nothing more is inserted.
    @Published public private(set) var liveInsertionPaused: Bool = false

    /// Opt-in live insertion (default off), for whichever provider is
    /// live-capable. When on, committed deltas paste into the target app
    /// during recording instead of preview-only + batch paste on release.
    /// Driven by preferences; see `resolvedLiveInsertionEnabled(defaults:)`.
    public var liveInsertionEnabled: Bool = false

    /// Whether live insertion is available for the active engine — it
    /// conforms to `LiveStreamingEngine` (Whistle, Deepgram,
    /// Cloudflare, AssemblyAI, Speechmatics, Gemini today; Mistral
    /// Voxtral Realtime conditionally).
    public var isLiveInsertionAvailable: Bool {
        Self.isLiveCapable(activeEngine)
    }

    /// Maximum recording length before the session is force-stopped
    /// (5 minutes default). A near-limit warning publishes shortly before.
    public var maxRecordingDuration: TimeInterval = 300

    /// True during the final warning window before the duration cap ends
    /// the session (HUD shows a "max length approaching" hint).
    @Published public private(set) var liveSessionNearLimit: Bool = false

    /// Chunks emitted by the recorder but not yet transcribed.
    /// Zero when caught up; grows if transcription passes fall behind live
    /// audio (chunks queue unbounded, nothing is dropped, preview just lags).
    public var liveChunkLag: Int {
        guard liveEngine != nil, let chunked = recorder as? any ChunkedAudioRecordingService else { return 0 }
        return max(0, chunked.emittedChunkCount - liveProcessedChunkCount)
    }

    /// Start/stop feedback sounds. Off in tests that run many dictations.
    public var feedbackSoundsEnabled: Bool = true

    public var onErrorNotification: (@MainActor (String) -> Void)?
    public let recorder: any AudioRecordingService
    public let injector: TextInjector
    public let historyStore: HistoryStore
    /// Provider secrets for the engine factory. Settings writes through the
    /// same store, so a saved key is used by the next engine build.
    public let secrets: SecretStore
    @Published public var activeEngine: any SpeechToTextEngine
    private var pipelineGeneration: UInt64 = 0
    private var pipelineTask: Task<Void, Never>?
    private var liveLoopTask: Task<Void, Never>?
    private var liveLoopError: Error?
    private var liveFinalStep: LiveStreamStep?
    private var liveProcessedChunkCount: Int = 0
    private var liveEngine: (any LiveStreamingEngine)?
    private var liveInsertionSession: LiveTextInjectorSession?
    private var liveFocusLost: Bool = false
    /// First failed live paste. Insertion stops there; the stream keeps going.
    private var liveInsertionError: Error?
    private var recordingWatchdogTask: Task<Void, Never>?
    private var pendingEngine: (any SpeechToTextEngine)?
    /// Monotonic start of the current recording; the duration cap counts from here.
    private var recordingStartedAt: TimeInterval = 0
    private var lastRecordingDuration: Double = 0
    /// Something that went wrong without stopping the dictation, shown once
    /// it has finished.
    private var pendingNotice: String?

    public init(
        recorder: any AudioRecordingService = AudioRecorder(),
        injector: TextInjector = TextInjector(),
        historyStore: HistoryStore = HistoryStore(),
        secrets: SecretStore
    ) {
        self.recorder = recorder
        self.injector = injector
        self.historyStore = historyStore
        self.secrets = secrets
        self.activeEngine = Self.makeEngineFromPreferences(secrets: secrets)
        self.liveInsertionEnabled = Self.resolvedLiveInsertionEnabled()
        observeRecordingInterruptions()
    }

    public init(
        recorder: any AudioRecordingService = AudioRecorder(),
        injector: TextInjector = TextInjector(),
        historyStore: HistoryStore = HistoryStore(),
        secrets: SecretStore = InMemorySecretStore(),
        activeEngine: any SpeechToTextEngine
    ) {
        self.recorder = recorder
        self.injector = injector
        self.historyStore = historyStore
        self.secrets = secrets
        self.activeEngine = activeEngine
        self.liveInsertionEnabled = Self.resolvedLiveInsertionEnabled()
        observeRecordingInterruptions()
    }

    /// A recording whose input device changed captures nothing more, so it
    /// ends as if the trigger had been released.
    private func observeRecordingInterruptions() {
        (recorder as? any InterruptibleAudioRecordingService)?.setInterruptionHandler { [weak self] in
            let changedAt = ProcessInfo.processInfo.systemUptime
            Task { @MainActor in
                // A recording started since then is on the new device.
                guard let self, self.state == .recording, self.recordingStartedAt <= changedAt else { return }
                self.pendingNotice = "Microphone changed"
                self.stopDictation()
            }
        }
    }

    /// `.idle`, unless there is a notice the user should see.
    private func finishedState() -> DictationState {
        defer { pendingNotice = nil }
        return pendingNotice.map(DictationState.error) ?? .idle
    }

    /// Sets or switches the active speech-to-text engine dynamically.
    /// Switching to a *different* provider mid-live-dictation cancels the
    /// live loop (its session cleanup stops the native stream), discards the
    /// preview, and re-arms the duration watchdog under the new generation.
    /// Reconfiguration to the same provider (e.g. any Settings save) leaves
    /// the in-flight session untouched. Recording continues either way and
    /// finishes through the batch path on stop.
    public func setEngine(_ newEngine: any SpeechToTextEngine) {
        // Settings saves on every keystroke. An identical WhisperKit engine
        // would only throw away the loaded model (each owns its own).
        if let current = activeEngine as? WhisperKitEngine,
           let new = newEngine as? WhisperKitEngine,
           current.config == new.config {
            pendingEngine = nil
            return
        }
        let identifierChanged = newEngine.identifier != activeEngine.identifier
        // Defer the switch until this session finishes when either:
        // - live insertion already pasted text, so the batch path cannot
        //   re-paste the whole recording on top of it; or
        // - recording has stopped and the finish task is waiting on the loop:
        //   superseding it now would strand the state at `.transcribing`.
        if liveLoopTask != nil, identifierChanged,
           state != .recording || (liveInsertionSession != nil && !liveInsertedText.isEmpty) {
            pendingEngine = newEngine
            return
        }
        pendingEngine = nil
        activeEngine = newEngine
        if liveLoopTask != nil, identifierChanged {
            pipelineGeneration &+= 1
            liveLoopTask?.cancel()
            liveLoopTask = nil
            resetLivePreview()
            if state == .recording {
                startRecordingWatchdog(generation: pipelineGeneration)
            }
        }
    }

    private func applyPendingEngine() {
        if let pending = pendingEngine {
            pendingEngine = nil
            activeEngine = pending
        }
    }

    /// Factory method building an engine according to user preferences in `UserDefaults`
    /// and provider secrets in `secrets`.
    nonisolated public static func makeEngineFromPreferences(defaults: UserDefaults = .standard, secrets: SecretStore) -> any SpeechToTextEngine {
        let rawMode = defaults.string(forKey: "stt_provider_mode") ?? STTProviderMode.remote.rawValue
        let mode = STTProviderMode(rawValue: rawMode) ?? .remote
        return makeEngine(mode: mode, defaults: defaults, secrets: secrets)
    }

    /// Whether the engine the factory builds for `mode` conforms to
    /// `LiveStreamingEngine` — the capability question Settings asks to
    /// decide live-insertion availability without a provider allowlist.
    /// Conditional future providers extend this by making their factory
    /// engine conform only when configured for streaming.
    nonisolated public static func isLiveCapable(providerMode: STTProviderMode, defaults: UserDefaults = .standard, secrets: SecretStore) -> Bool {
        isLiveCapable(makeEngine(mode: providerMode, defaults: defaults, secrets: secrets))
    }

    nonisolated private static func makeEngine(mode: STTProviderMode, defaults: UserDefaults, secrets: SecretStore) -> any SpeechToTextEngine {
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
            let variant = WhistleModelVariant.variant(forID: defaults.string(forKey: whistleModelVariantDefaultsKey))
            // WhistleConfig drops unsupported language codes to auto-detect.
            let language = defaults.string(forKey: "whistle_language")
            let keywords = WhistleConfig.parseKeywords(defaults.string(forKey: "whistle_keywords") ?? "")
            return WhistleEngine(config: WhistleConfig(variant: variant, language: language, keywords: keywords))
        case .peel:
            return PeelListenEngine(config: PeelListenConfig(
                variant: .variant(forID: defaults.string(forKey: peelModelVariantDefaultsKey)),
                keywords: WhistleConfig.parseKeywords(defaults.string(forKey: peelKeywordsDefaultsKey) ?? "")
            ))
        case .tinyasr:
            return TinyASREngine(config: TinyASRConfig(
                variant: .variant(forID: defaults.string(forKey: tinyASRModelVariantDefaultsKey)),
                language: defaults.string(forKey: tinyASRLanguageDefaultsKey),
                keywords: WhistleConfig.parseKeywords(defaults.string(forKey: tinyASRKeywordsDefaultsKey) ?? "")
            ))
        case .remote:
            let baseURLStr = defaults.string(forKey: "stt_base_url") ?? "https://api.groq.com/openai/v1"
            let rawKey = Self.secret("stt_api_key", defaults: defaults, secrets: secrets)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawModel = defaults.string(forKey: "stt_model") ?? "whisper-large-v3-turbo"
            let trimmedModel = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let config = OpenAICompatibleConfig(
                baseURL: URL(string: baseURLStr) ?? URL(string: "https://api.groq.com/openai/v1")!,
                apiKey: (rawKey?.isEmpty == false) ? rawKey : nil,
                model: trimmedModel.isEmpty ? "whisper-large-v3-turbo" : trimmedModel
            )
            let batchEngine = OpenAICompatibleSTTEngine(config: config)
            // Mistral Voxtral Realtime (#57): capability is conditional
            // by construction — only an explicit realtime selection
            // (Settings toggle) on a Mistral endpoint naming a
            // realtime-family model builds the live-capable engine.
            // The batch preset model (voxtral-mini-latest) and every
            // other preset/endpoint return the plain batch engine
            // exactly as before, so live never silently attaches.
            let realtimeModel = MistralRealtimeSTTEngine.normalizedRealtimeModel(
                defaults.string(forKey: mistralRealtimeModelDefaultsKey)
            )
            if defaults.bool(forKey: mistralRealtimeEnabledDefaultsKey),
               MistralRealtimeSTTEngine.isMistralBaseURL(config.baseURL),
               MistralRealtimeSTTEngine.isRealtimeModel(realtimeModel) {
                return MistralRealtimeSTTEngine(config: config, realtimeModel: realtimeModel)
            }
            // #59: live exposes only for a qualifying OpenAI Realtime
            // configuration (OpenAI endpoint + realtime-capable
            // transcription model). The live wrapper conforms to
            // LiveStreamingEngine — the seam the coordinator and the
            // Settings toggle gate on — while every other remote
            // config keeps the plain batch-only engine unchanged.
            if OpenAIRealtimeTranscription.qualifies(baseURL: config.baseURL, model: config.model) {
                return OpenAIRealtimeSTTEngine(batchEngine: batchEngine)
            }
            return batchEngine
        case .gemini:
            let rawKey = Self.secret("gemini_api_key", defaults: defaults, secrets: secrets)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawModel = defaults.string(forKey: "gemini_model") ?? GeminiSTTConfig.defaultModel
            let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            // Distinct live-model key (#58): absent/blank falls back to the
            // `gemini-transcribe-live-1` default in the config init, and a
            // stored override never touches the batch `gemini_model` field.
            let rawLiveModel = defaults.string(forKey: geminiLiveModelDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let config = GeminiSTTConfig(
                apiKey: (rawKey?.isEmpty == false) ? rawKey : nil,
                model: trimmed.isEmpty ? GeminiSTTConfig.defaultModel : trimmed,
                liveModel: rawLiveModel ?? GeminiSTTConfig.defaultLiveModel
            )
            return GeminiSTTEngine(config: config)
        case .deepgram:
            let rawKey = Self.secret("deepgram_api_key", defaults: defaults, secrets: secrets)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawModel = defaults.string(forKey: "deepgram_model") ?? DeepgramSTTConfig.defaultModel
            let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let config = DeepgramSTTConfig(
                apiKey: (rawKey?.isEmpty == false) ? rawKey : nil,
                model: trimmed.isEmpty ? DeepgramSTTConfig.defaultModel : trimmed
            )
            return DeepgramSTTEngine(config: config)
        case .cloudflare:
            let rawAccountID = defaults.string(forKey: "cloudflare_account_id")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawToken = Self.secret("cloudflare_api_token", defaults: defaults, secrets: secrets)?.trimmingCharacters(in: .whitespacesAndNewlines)
            // Absent/blank live-model key (existing users): migration-safe default.
            let rawLiveModel = defaults.string(forKey: cloudflareLiveModelDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let config = CloudflareSTTConfig(
                accountID: (rawAccountID?.isEmpty == false) ? rawAccountID : nil,
                apiToken: (rawToken?.isEmpty == false) ? rawToken : nil,
                liveModel: CloudflareSTTConfig.normalizedLiveModel(rawLiveModel)
            )
            return CloudflareSTTEngine(config: config)
        case .assemblyai:
            let rawKey = Self.secret("assemblyai_api_key", defaults: defaults, secrets: secrets)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawModel = defaults.string(forKey: "assemblyai_model") ?? AssemblyAISTTConfig.defaultModel
            let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let config = AssemblyAISTTConfig(
                apiKey: (rawKey?.isEmpty == false) ? rawKey : nil,
                model: trimmed.isEmpty ? AssemblyAISTTConfig.defaultModel : trimmed
            )
            return AssemblyAISTTEngine(config: config)
        case .speechmatics:
            let rawKey = Self.secret("speechmatics_api_key", defaults: defaults, secrets: secrets)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawModel = defaults.string(forKey: "speechmatics_model") ?? SpeechmaticsSTTConfig.defaultModel
            let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let config = SpeechmaticsSTTConfig(
                apiKey: (rawKey?.isEmpty == false) ? rawKey : nil,
                model: trimmed.isEmpty ? SpeechmaticsSTTConfig.defaultModel : trimmed
            )
            return SpeechmaticsSTTEngine(config: config)
        case .revai:
            let rawKey = Self.secret("revai_api_key", defaults: defaults, secrets: secrets)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawModel = defaults.string(forKey: "revai_model") ?? RevAISTTConfig.defaultModel
            let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let config = RevAISTTConfig(
                apiKey: (rawKey?.isEmpty == false) ? rawKey : nil,
                model: trimmed.isEmpty ? RevAISTTConfig.defaultModel : trimmed
            )
            return RevAISTTEngine(config: config)
        case .elevenlabs:
            let rawKey = Self.secret("elevenlabs_api_key", defaults: defaults, secrets: secrets)?.trimmingCharacters(in: .whitespacesAndNewlines)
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
        liveInsertionEnabled = Self.resolvedLiveInsertionEnabled(defaults: defaults)
        setEngine(Self.makeEngineFromPreferences(defaults: defaults, secrets: secrets))
    }

    /// Starts audio recording for dictation. When the active engine streams
    /// live and the recorder can emit chunks, a live preview session starts
    /// alongside recording; otherwise behaviour is exactly the batch path.
    public func startDictation() {
        guard state != .recording else { return }
        pendingNotice = nil
        recordInterruptedInsertion(durationSeconds: lastRecordingDuration)
        let generation = invalidatePipeline()
        resetLivePreview()

        if recorder.isRecording {
            _ = try? recorder.stopRecording()
        }

        let liveEngine = activeEngine as? any LiveStreamingEngine
        let chunkRecorder = recorder as? any ChunkedAudioRecordingService
        let chunkStream = (liveEngine != nil && chunkRecorder != nil)
            ? chunkRecorder?.makeChunkStream(chunkSize: 16_000)
            : nil

        do {
            try recorder.startRecording()
            state = .recording
            recordingStartedAt = ProcessInfo.processInfo.systemUptime
            playFeedbackSound(named: "Tink")
            startRecordingWatchdog(generation: generation)
            if let liveEngine, let chunkStream {
                self.liveEngine = liveEngine
                startLiveLoop(engine: liveEngine, stream: chunkStream, generation: generation)
            }
        } catch {
            state = .error("Failed to start recording: \(error.localizedDescription)")
        }
    }

    /// Joins a committed delta onto accumulated committed text with a single
    /// separating space, unless either side already carries whitespace.
    public nonisolated static func joinedTranscript(_ existing: String, _ delta: String) -> String {
        guard !delta.isEmpty else { return existing }
        guard !existing.isEmpty else { return delta }
        let needsSpace = !(existing.last?.isWhitespace ?? false) && !(delta.first?.isWhitespace ?? false)
        return needsSpace ? existing + " " + delta : existing + delta
    }

    /// The part of `text` after `inserted` (always its prefix). Counted in
    /// Unicode scalars: appending a combining mark, or "\n" after "\r", merges
    /// into the last Character, so counting Characters would drop it.
    nonisolated static func remainder(of text: String, after inserted: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.dropFirst(inserted.unicodeScalars.count)))
    }

    /// Saves text already pasted by a live insertion that will never reach
    /// its normal finish, so nothing in the user's document is missing from
    /// history. `liveLoopTask` is nil once the finish path has recorded it.
    private func recordInterruptedInsertion(durationSeconds: Double) {
        guard liveLoopTask != nil, !liveInsertedText.isEmpty else { return }
        recordHistory(
            text: liveInsertedText,
            durationSeconds: durationSeconds,
            engineIdentifier: (liveEngine ?? activeEngine).identifier,
            isIncomplete: true
        )
    }

    /// Pastes whatever part of `text` is not in the document yet. A failed
    /// paste pauses insertion instead of throwing, so the rest of the
    /// dictation is still transcribed and can be saved to history.
    private func appendLiveText(upTo text: String, to insertion: LiveTextInjectorSession) {
        guard !liveFocusLost, liveInsertionError == nil else { return }
        let suffix = Self.remainder(of: text, after: liveInsertedText)
        guard !suffix.isEmpty else { return }
        do {
            applyInsertionResult(try insertion.append(suffix), insertedText: text)
        } catch {
            liveInsertionError = error
            liveInsertionPaused = true
        }
    }

    /// Applies one live-append outcome to insertion state. `.clipboardChanged`
    /// pauses insertion exactly like focus loss: the user's clipboard content
    /// is never staged over, and the remainder is preserved in history.
    private func applyInsertionResult(
        _ result: LiveTextInjectorSession.AppendResult,
        insertedText: String
    ) {
        switch result {
        case .inserted:
            liveInsertedText = insertedText
        case .focusLost, .clipboardChanged:
            liveFocusLost = true
            liveInsertionPaused = true
        case .empty:
            break
        }
    }

    private func recordHistory(
        text: String,
        durationSeconds: Double,
        engineIdentifier: String,
        isIncomplete: Bool
    ) {
        let failure = historyStore.addRecord(HistoryRecord(
            text: text,
            durationSeconds: durationSeconds,
            engineIdentifier: engineIdentifier,
            timestamp: Date(),
            isIncomplete: isIncomplete
        ))
        // Short, so the HUD shows all of it; the store logs the reason.
        if failure != nil { pendingNotice = "History not saved to disk" }
    }

    /// Arms the recording duration cap: publishes the near-limit warning
    /// `warningLead` before the cap, then force-stops like a release.
    /// Generation-guarded and cancelled on every stop/supersede path.
    private func startRecordingWatchdog(generation: UInt64) {
        recordingWatchdogTask?.cancel()
        let cap = maxRecordingDuration
        guard cap > 0 else { recordingWatchdogTask = nil; return }
        let warningLead = min(15, cap * 0.25)
        // From the start of the recording, not of this watchdog: an engine
        // switch re-arms it and must not extend the cap.
        let deadline = recordingStartedAt + cap
        func sleep(until instant: TimeInterval) async {
            let remaining = max(0, instant - ProcessInfo.processInfo.systemUptime)
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
        }
        recordingWatchdogTask = Task { [weak self] in
            guard let self else { return }
            await sleep(until: deadline - warningLead)
            guard !Task.isCancelled, self.pipelineGeneration == generation, self.state == .recording else { return }
            self.liveSessionNearLimit = true
            await sleep(until: deadline)
            guard !Task.isCancelled, self.pipelineGeneration == generation, self.state == .recording else { return }
            self.stopDictation(forceCommit: true)
        }
    }

    private func cancelRecordingWatchdog() {
        recordingWatchdogTask?.cancel()
        recordingWatchdogTask = nil
    }

    /// Ends the live session's state; an engine switch deferred for it lands now.
    private func resetLivePreview() {
        liveSessionNearLimit = false
        // Synchronously restore clipboard ownership before any new cycle
        // or one-shot injection can snapshot a still-staged delta as the
        // user's original clipboard. Restore is changeCount-guarded.
        liveInsertionSession?.finishImmediately()
        liveCommittedText = ""
        livePendingText = ""
        liveInsertedText = ""
        liveInsertionPaused = false
        liveFocusLost = false
        liveInsertionError = nil
        liveFinalStep = nil
        liveLoopError = nil
        liveProcessedChunkCount = 0
        liveEngine = nil
        liveInsertionSession = nil
        applyPendingEngine()
    }

    /// Consumes recorder chunks for the whole recording, publishing preview
    /// text as committed deltas arrive. Ends when the chunk stream finishes
    /// (recorder stopped) or the pipeline is superseded; always stops the
    /// native session exactly once so its state cannot leak into the next one.
    private func startLiveLoop(
        engine: any LiveStreamingEngine,
        stream: AsyncStream<[Float]>,
        generation: UInt64
    ) {
        liveLoopTask = Task { [weak self] in
            guard let self else { return }
            var session: (any LiveStreamSession)?
            var insertionSession: LiveTextInjectorSession?
            do {
                // No app-wide language preference exists yet: the
                // only stored language key is Whistle's own
                // `whistle_language`, read by the factory solely for
                // the Whistle engine (and `WhistleConfig` drops codes
                // Whistle doesn't support), so it is not an app-wide
                // preference other engines read. Remote engines keep
                // their auto-detection default here until Settings
                // grows a real one; engines already pass a configured
                // code through when they receive one.
                let started = try await engine.makeLiveStreamSession(language: nil)
                session = started
                // Capability-gated upstream: this loop only runs when the
                // active engine conforms to `LiveStreamingEngine`, so the
                // generalized toggle needs no provider check here (#54).
                // A loop superseded while its stream was opening must not
                // claim the clipboard: the newer cycle may already hold it.
                if self.liveInsertionEnabled, self.pipelineGeneration == generation {
                    let injectorSession = self.injector.beginLiveSession()
                    insertionSession = injectorSession
                    self.liveInsertionSession = injectorSession
                }
                for await chunk in stream {
                    if Task.isCancelled || self.pipelineGeneration != generation { break }
                    let step = try await started.process(chunk: chunk)
                    guard !Task.isCancelled, self.pipelineGeneration == generation else { break }
                    self.liveCommittedText = Self.joinedTranscript(self.liveCommittedText, step.committedDelta)
                    self.livePendingText = step.pendingText
                    self.liveProcessedChunkCount += 1
                    if let insertionSession {
                        self.appendLiveText(upTo: self.liveCommittedText, to: insertionSession)
                    }
                }
            } catch {
                if self.pipelineGeneration == generation {
                    self.liveLoopError = error
                }
            }
            if let session {
                do {
                    let flushed = try await session.stop()
                    if self.pipelineGeneration == generation {
                        self.liveFinalStep = flushed
                    }
                } catch {
                    if self.pipelineGeneration == generation, self.liveLoopError == nil {
                        self.liveLoopError = error
                    }
                }
            }
            // Superseded/micro-tap cleanup: the finish path owns insertion
            // teardown in the normal flow; here the generation moved on, so
            // restore the clipboard from the loop itself.
            if let insertionSession, self.pipelineGeneration != generation {
                insertionSession.finishImmediately()
                if self.liveInsertionSession === insertionSession {
                    self.liveInsertionSession = nil
                }
            }
        }
    }

    /// Stops audio recording, invokes STT engine, and injects transcribed text.
    public func stopDictation(forceCommit: Bool = false) {
        guard state == .recording else { return }

        do {
            let recording = try recorder.stopRecording()
            cancelRecordingWatchdog()
            lastRecordingDuration = recording.durationSeconds
            guard recording.durationSeconds >= 0.3 || forceCommit else {
                // Micro-tap guard: abort without error, alert, or STT invocation.
                // Cancelling the live loop (via invalidatePipeline) discards any
                // preview; its session cleanup stops the native stream session.
                invalidatePipeline()
                resetLivePreview()
                state = finishedState()
                return
            }

            playFeedbackSound(named: "Pop")
            state = .transcribing

            if liveLoopTask != nil {
                // Live path: the loop keeps the current generation (no
                // invalidate, which would cancel it before it drains) and the
                // finish task awaits its final flush.
                finishLiveDictation(recording: recording, generation: pipelineGeneration)
                return
            }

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

                    // Batch-only deterministic polish (never applied to
                    // already-inserted live text; see TranscriptPolish).
                    let polishedText = TranscriptPolish.polish(result.text, language: result.language)
                    self.lastTranscribedText = polishedText

                    let delivered = try await self.deliverTranscript(
                        polishedText,
                        engineIdentifier: result.engineIdentifier,
                        durationSeconds: recording.durationSeconds,
                        generation: generation
                    )
                    guard delivered, !Task.isCancelled, self.pipelineGeneration == generation else { return }

                    self.liveSessionNearLimit = false
                    self.pipelineTask = nil
                    self.state = self.finishedState()
                } catch {
                    guard !Task.isCancelled, self.pipelineGeneration == generation else { return }
                    self.liveSessionNearLimit = false
                    self.pipelineTask = nil
                    self.state = .error(Self.deliveryFailureMessage(error))
                }
            }
        } catch {
            recordInterruptedInsertion(
                durationSeconds: ProcessInfo.processInfo.systemUptime - recordingStartedAt
            )
            invalidatePipeline()
            resetLivePreview()
            state = .error("Failed to stop recording: \(error.localizedDescription)")
        }
    }

    private nonisolated static func deliveryFailureMessage(_ error: Error) -> String {
        guard let injection = error as? TextInjectorError, injection != .emptyText else {
            return "Transcription/Injection failed: \(error.localizedDescription)"
        }
        return "Could not insert the text: \(error.localizedDescription) It was saved to history."
    }

    /// Shared delivery tail for batch and live-finalized dictations: inject
    /// the text and record history, generation-guarded. A failed paste still
    /// records the text, flagged incomplete, before rethrowing. Returns false when
    /// superseded mid-delivery (the new cycle owns coordinator state then).
    private func deliverTranscript(
        _ text: String,
        engineIdentifier: String,
        durationSeconds: Double,
        generation: UInt64
    ) async throws -> Bool {
        guard !text.isEmpty else { return true }
        state = .inserting
        do {
            try await injector.inject(text: text)
        } catch {
            if error as? TextInjectorError != .emptyText {
                recordHistory(
                    text: text,
                    durationSeconds: durationSeconds,
                    engineIdentifier: engineIdentifier,
                    isIncomplete: true
                )
            }
            throw error
        }
        // Pasted, so it belongs in history even if superseded meanwhile.
        recordHistory(
            text: text,
            durationSeconds: durationSeconds,
            engineIdentifier: engineIdentifier,
            isIncomplete: false
        )
        return !Task.isCancelled && pipelineGeneration == generation
    }

    /// Finalizes a live-preview dictation after recording stops: waits for the
    /// consumption loop to drain and flush (preview freezes on the live-final
    /// text), then — per #42's locked scope — pastes the **batch** transcript
    /// of the same audio, never the live text directly. A failed stream
    /// session surfaces via `onErrorNotification` when batch delivery succeeds.
    private func finishLiveDictation(recording: AudioRecording, generation: UInt64) {
        let engine = activeEngine
        let loopTask = liveLoopTask
        pipelineTask = Task { [weak self] in
            guard let self else { return }
            await loopTask?.value
            guard !Task.isCancelled, self.pipelineGeneration == generation else { return }
            if let insertion = self.liveInsertionSession {
                await self.finishLiveInsertion(
                    recording: recording,
                    generation: generation,
                    insertion: insertion
                )
                return
            }
            // Preview freeze: fold the loop's stop-flush step (finals that
            // arrived after the last chunk, e.g. drained after Deepgram's
            // CloseStream) into the HUD text, so the preview freezes on
            // the live-final text while the batch transcript is computed;
            // the batch paste replaces it on delivery. Preview-only: the
            // insertion path above already folds `liveFinalStep` into its
            // full text, and folding here as well would double-append.
            if let finalStep = self.liveFinalStep {
                self.liveCommittedText = Self.joinedTranscript(
                    self.liveCommittedText,
                    finalStep.committedDelta
                )
                self.livePendingText = finalStep.pendingText
            }
            let liveError = self.liveLoopError
            do {
                let result = try await engine.transcribe(
                    audioData: recording.wavData,
                    language: nil,
                    prompt: nil
                )
                guard !Task.isCancelled, self.pipelineGeneration == generation else { return }
                let polishedText = TranscriptPolish.polish(result.text, language: result.language)
                self.lastTranscribedText = polishedText
                if let liveError {
                    self.onErrorNotification?(
                        "Live preview failed: \(liveError.localizedDescription). Full transcription was used instead."
                    )
                }
                let delivered = try await self.deliverTranscript(
                    polishedText,
                    engineIdentifier: result.engineIdentifier,
                    durationSeconds: recording.durationSeconds,
                    generation: generation
                )
                guard delivered, !Task.isCancelled, self.pipelineGeneration == generation else { return }
                self.liveLoopTask = nil
                self.resetLivePreview()
                self.pipelineTask = nil
                self.state = self.finishedState()
            } catch {
                guard !Task.isCancelled, self.pipelineGeneration == generation else { return }
                self.liveLoopTask = nil
                self.resetLivePreview()
                self.pipelineTask = nil
                let message: String
                if let liveError, !(error is TextInjectorError) {
                    message = "Live transcription failed: \(liveError.localizedDescription). "
                        + "Batch transcription also failed: \(error.localizedDescription)"
                } else {
                    message = Self.deliveryFailureMessage(error)
                }
                self.state = .error(message)
            }
        }
    }

    /// Finalizes a live-insertion dictation: appends the stream flush suffix,
    /// restores the clipboard exactly once, and records history.
    /// - Stream failed before anything was pasted: the batch transcript is
    ///   inserted instead, through the same focus and clipboard guards.
    /// - Stream failed later: only the inserted prefix is recorded (flagged
    ///   incomplete), as a batch paste would duplicate it.
    /// - Focus lost or a paste failed: the full transcript is saved to history
    ///   and nothing more is pasted.
    private func finishLiveInsertion(
        recording: AudioRecording,
        generation: UInt64,
        insertion: LiveTextInjectorSession
    ) async {
        guard pipelineGeneration == generation else {
            insertion.finish()
            return
        }
        var engineIdentifier = liveEngine?.identifier ?? activeEngine.identifier
        var fullText = liveFinalStep.map {
            Self.joinedTranscript(liveCommittedText, $0.committedDelta)
        } ?? liveCommittedText
        var failure = liveLoopError
        var failureMessage = failure.map { "Live transcription failed: \($0.localizedDescription)" }
        var notices: [String] = []
        let nothingPasted = liveInsertedText.isEmpty && !liveFocusLost && liveInsertionError == nil

        if let streamError = failure, nothingPasted {
            do {
                let result = try await (liveEngine ?? activeEngine).transcribe(
                    audioData: recording.wavData,
                    language: nil,
                    prompt: nil
                )
                // Superseding already tore the insertion session down.
                guard !Task.isCancelled, pipelineGeneration == generation else { return }
                fullText = TranscriptPolish.polish(result.text, language: result.language)
                engineIdentifier = result.engineIdentifier
                failure = nil
                notices.append("Live transcription failed: \(streamError.localizedDescription). Full transcription was used instead.")
            } catch {
                guard !Task.isCancelled, pipelineGeneration == generation else { return }
                failureMessage = "Live transcription failed: \(streamError.localizedDescription). "
                    + "Batch transcription also failed: \(error.localizedDescription)"
            }
        }

        if failure == nil {
            appendLiveText(upTo: fullText, to: insertion)
        }

        let savedText: String
        let endState: DictationState
        if failure != nil {
            // Stream died: record what landed in the document, or the full
            // known transcript when that was not (all) pasted.
            savedText = nothingPasted || liveInsertionPaused ? fullText : liveInsertedText
            endState = .error(failureMessage ?? "Live transcription failed")
        } else if let liveInsertionError {
            savedText = fullText
            endState = .error("Live insertion failed: \(liveInsertionError.localizedDescription) The full text was saved to history.")
        } else {
            savedText = fullText
            endState = .idle
            if liveFocusLost {
                notices.append("Live insertion paused: another app came to the front or the clipboard changed. The full text was saved to history.")
            }
        }
        // Recorded before the wait below, during which a new dictation may
        // supersede this one. Clearing `liveLoopTask` marks it as recorded.
        if !savedText.isEmpty {
            recordHistory(
                text: savedText,
                durationSeconds: recording.durationSeconds,
                engineIdentifier: engineIdentifier,
                isIncomplete: endState != .idle || liveFocusLost
            )
        }
        liveLoopTask = nil

        // Await the restore grace delay so the final paste is consumed first.
        await insertion.finishAndWait()
        if liveInsertionSession === insertion {
            liveInsertionSession = nil
        }
        guard !Task.isCancelled, pipelineGeneration == generation else { return }

        lastTranscribedText = savedText
        if !notices.isEmpty { onErrorNotification?(notices.joined(separator: " ")) }
        resetLivePreview()
        pipelineTask = nil
        state = endState == .idle ? finishedState() : endState
    }

    @discardableResult
    private func invalidatePipeline() -> UInt64 {
        pipelineGeneration &+= 1
        pipelineTask?.cancel()
        pipelineTask = nil
        liveLoopTask?.cancel()
        liveLoopTask = nil
        cancelRecordingWatchdog()
        return pipelineGeneration
    }

    private func playFeedbackSound(named name: String) {
        guard feedbackSoundsEnabled else { return }
        if let sound = NSSound(named: NSSound.Name(name)), sound.play() {
            return
        }
        NSSound.beep()
    }
}
