import SwiftUI
import KansoCore
import AVFoundation
import AppKit

@MainActor
public final class SettingsViewModel: ObservableObject {
    @Published public var providerMode: STTProviderMode
    @Published public var baseURL: String
    @Published public var apiKey: String
    @Published public var modelName: String
    @Published public var mistralRealtimeEnabled: Bool
    @Published public var mistralRealtimeModel: String
    @Published public var modelVariant: String
    @Published public var cacheDirectory: String
    @Published public var geminiApiKey: String
    @Published public var geminiModel: String
    @Published public var geminiLiveModel: String
    @Published public var deepgramApiKey: String
    @Published public var deepgramModel: String
    @Published public var cloudflareAccountID: String
    @Published public var cloudflareApiToken: String
    @Published public var cloudflareLiveModel: String
    @Published public var assemblyaiApiKey: String
    @Published public var assemblyaiModel: String
    @Published public var speechmaticsApiKey: String
    @Published public var speechmaticsModel: String
    @Published public var revaiApiKey: String
    @Published public var revaiModel: String
    @Published public var elevenlabsApiKey: String
    @Published public var elevenlabsModel: String
    @Published public var whistleModelVariant: String
    @Published public var whistleLanguage: String
    @Published public var whistleKeywords: String
    @Published public var peelModelVariant: String
    @Published public var peelKeywords: String
    @Published public var tinyASRModelVariant: String
    @Published public var tinyASRLanguage: String
    @Published public var tinyASRKeywords: String
    @Published public var liveInsertionEnabled: Bool
    @Published public var pttTrigger: PTTTriggerKey
    @Published public var triggerMode: PTTTriggerMode
    /// Shown at the top of Settings when the Keychain could not load or save a key.
    @Published public var secretStoreError: String?
    public let permissionCoordinator: PermissionPollingCoordinator
    private let secrets: SecretStore
    public var onSettingsChanged: (@MainActor () -> Void)?
    public var onHotkeyChanged: (@MainActor (PTTTriggerKey) -> Void)?
    public var onTriggerModeChanged: (@MainActor (PTTTriggerMode) -> Void)?
    public init(
        secrets: SecretStore,
        onSettingsChanged: (@MainActor () -> Void)? = nil,
        permissionCoordinator: PermissionPollingCoordinator? = nil
    ) {
        self.secrets = secrets
        self.onSettingsChanged = onSettingsChanged
        self.permissionCoordinator = permissionCoordinator ?? PermissionPollingCoordinator()
        self.pttTrigger = PTTTriggerKey.load()
        self.triggerMode = PTTTriggerMode.load()
        var loadErrors: [Error] = []
        // Keychain value first; a failed read keeps the UserDefaults copy in use.
        func secret(_ account: String) -> String {
            do {
                if let stored = try secrets.read(account: account) { return stored }
            } catch {
                loadErrors.append(error)
            }
            return UserDefaults.standard.string(forKey: account) ?? ""
        }
        let rawMode = UserDefaults.standard.string(forKey: "stt_provider_mode") ?? STTProviderMode.remote.rawValue
        self.providerMode = STTProviderMode(rawValue: rawMode) ?? .remote
        self.baseURL = UserDefaults.standard.string(forKey: "stt_base_url") ?? "https://api.groq.com/openai/v1"
        self.apiKey = secret("stt_api_key")
        self.modelName = UserDefaults.standard.string(forKey: "stt_model") ?? "whisper-large-v3-turbo"
        self.mistralRealtimeEnabled = UserDefaults.standard.bool(forKey: DictationCoordinator.mistralRealtimeEnabledDefaultsKey)
        self.mistralRealtimeModel = UserDefaults.standard.string(forKey: DictationCoordinator.mistralRealtimeModelDefaultsKey) ?? MistralRealtimeSTTEngine.defaultRealtimeModel
        self.modelVariant = UserDefaults.standard.string(forKey: "whisperkit_model_variant") ?? "openai_whisper-base"
        self.cacheDirectory = UserDefaults.standard.string(forKey: "whisperkit_cache_directory") ?? WhisperKitConfig.defaultDownloadBase.path
        self.geminiApiKey = secret("gemini_api_key")
        self.geminiModel = UserDefaults.standard.string(forKey: "gemini_model") ?? GeminiSTTConfig.defaultModel
        self.geminiLiveModel = UserDefaults.standard.string(forKey: DictationCoordinator.geminiLiveModelDefaultsKey) ?? GeminiSTTConfig.defaultLiveModel
        self.deepgramApiKey = secret("deepgram_api_key")
        self.deepgramModel = UserDefaults.standard.string(forKey: "deepgram_model") ?? DeepgramSTTConfig.defaultModel
        self.cloudflareAccountID = UserDefaults.standard.string(forKey: "cloudflare_account_id") ?? ""
        self.cloudflareApiToken = secret("cloudflare_api_token")
        self.cloudflareLiveModel = UserDefaults.standard.string(forKey: DictationCoordinator.cloudflareLiveModelDefaultsKey) ?? CloudflareSTTConfig.defaultLiveModel
        self.assemblyaiApiKey = secret("assemblyai_api_key")
        self.assemblyaiModel = UserDefaults.standard.string(forKey: "assemblyai_model") ?? AssemblyAISTTConfig.defaultModel
        self.speechmaticsApiKey = secret("speechmatics_api_key")
        self.speechmaticsModel = UserDefaults.standard.string(forKey: "speechmatics_model") ?? SpeechmaticsSTTConfig.defaultModel
        self.revaiApiKey = secret("revai_api_key")
        self.revaiModel = UserDefaults.standard.string(forKey: "revai_model") ?? RevAISTTConfig.defaultModel
        self.elevenlabsApiKey = secret("elevenlabs_api_key")
        self.elevenlabsModel = UserDefaults.standard.string(forKey: "elevenlabs_model") ?? ElevenLabsSTTConfig.defaultModel
        self.whistleModelVariant = WhistleModelVariant.variant(
            forID: UserDefaults.standard.string(forKey: DictationCoordinator.whistleModelVariantDefaultsKey)
        ).id
        self.whistleLanguage = UserDefaults.standard.string(forKey: "whistle_language") ?? ""
        self.whistleKeywords = UserDefaults.standard.string(forKey: "whistle_keywords") ?? ""
        self.peelModelVariant = PeelListenVariant.variant(
            forID: UserDefaults.standard.string(forKey: DictationCoordinator.peelModelVariantDefaultsKey)
        ).id
        self.peelKeywords = UserDefaults.standard.string(forKey: DictationCoordinator.peelKeywordsDefaultsKey) ?? ""
        self.tinyASRModelVariant = TinyASRVariant.variant(
            forID: UserDefaults.standard.string(forKey: DictationCoordinator.tinyASRModelVariantDefaultsKey)
        ).id
        self.tinyASRLanguage = UserDefaults.standard.string(forKey: DictationCoordinator.tinyASRLanguageDefaultsKey) ?? ""
        self.tinyASRKeywords = UserDefaults.standard.string(forKey: DictationCoordinator.tinyASRKeywordsDefaultsKey) ?? ""
        self.liveInsertionEnabled = DictationCoordinator.resolvedLiveInsertionEnabled()
        self.secretStoreError = loadErrors.first.map { Self.keychainMessage(for: $0, action: "read") }
    }

    private static func keychainMessage(for error: Error, action: String) -> String {
        "Could not \(action) API keys in the Keychain. \(error)"
    }

    @Published public var whistleModelStatusText: String = "Checking model…"
    @Published public var whistleModelStatus: WhistleModelDownloader.ModelStatus?
    @Published private(set) var whistleDownloadingVariantID: String?

    public var selectedWhistleVariant: WhistleModelVariant {
        WhistleModelVariant.variant(forID: whistleModelVariant)
    }

    public var isDownloadingSelectedWhistleVariant: Bool {
        whistleDownloadingVariantID == selectedWhistleVariant.id
    }

    public var whistleDownloadButtonTitle: String {
        if isDownloadingSelectedWhistleVariant { return "Downloading…" }
        return whistleModelStatus == .ready ? "Model Downloaded" : "Download Model Now"
    }

    @Published public var peelModelStatusText: String = "Checking model…"
    @Published public var peelModelStatus: PeelListenModelDownloader.ModelStatus?
    @Published private(set) var peelDownloadingVariantID: String?

    public var selectedPeelVariant: PeelListenVariant { .variant(forID: peelModelVariant) }

    public var peelDownloadButtonTitle: String {
        if peelDownloadingVariantID == peelModelVariant { return "Downloading…" }
        return peelModelStatus == .ready ? "Model Downloaded" : "Download Model Now"
    }

    /// Verifies the selected variant's files by hash; an answer for a variant
    /// that is no longer selected is dropped.
    public func refreshPeelModelStatus() async {
        let variant = selectedPeelVariant
        peelModelStatus = nil
        peelModelStatusText = "Checking model…"
        let status = await Task.detached {
            PeelListenModelDownloader.modelStatus(config: PeelListenConfig(variant: variant))
        }.value
        guard selectedPeelVariant == variant else { return }
        peelModelStatus = status
        switch status {
        case .ready:
            peelModelStatusText = "Model downloaded and verified (\(variant.approximateSize), on this Mac)."
        case .missing:
            peelModelStatusText = "Model not downloaded yet — it downloads once (\(variant.approximateSize)) on your first Peel Listen dictation, or use the button below."
        case .invalid:
            peelModelStatusText = "A model file is corrupt — download again to repair it."
        }
    }

    public func downloadPeelModel() async {
        guard peelDownloadingVariantID == nil else { return }
        let variant = selectedPeelVariant
        peelDownloadingVariantID = variant.id
        peelModelStatusText = "Downloading \(variant.displayName) (\(variant.approximateSize))…"
        defer { peelDownloadingVariantID = nil }
        do {
            try await PeelListenModelDownloader.ensureModelDownloaded(config: PeelListenConfig(variant: variant))
            guard selectedPeelVariant == variant else { return }
            await refreshPeelModelStatus()
        } catch {
            guard selectedPeelVariant == variant else { return }
            peelModelStatusText = "\(error.localizedDescription) Use the button to retry."
        }
    }

    @Published public var tinyASRModelStatusText: String = "Checking model…"
    @Published public var tinyASRModelStatus: TinyASRModelDownloader.ModelStatus?
    @Published private(set) var tinyASRDownloadingVariantID: String?

    public var selectedTinyASRVariant: TinyASRVariant { .variant(forID: tinyASRModelVariant) }

    public var tinyASRDownloadButtonTitle: String {
        if tinyASRDownloadingVariantID == tinyASRModelVariant { return "Downloading…" }
        return tinyASRModelStatus == .ready ? "Model Downloaded" : "Download Model Now"
    }

    /// Hash-verifies the selected variant's files off the main actor; a stale
    /// answer for a previously selected variant is dropped.
    public func refreshTinyASRModelStatus() async {
        let variant = selectedTinyASRVariant
        tinyASRModelStatus = nil
        tinyASRModelStatusText = "Checking model…"
        let status = await Task.detached {
            TinyASRModelDownloader.modelStatus(config: TinyASRConfig(variant: variant))
        }.value
        guard selectedTinyASRVariant == variant else { return }
        tinyASRModelStatus = status
        switch status {
        case .ready:
            tinyASRModelStatusText = "Model downloaded and verified (\(variant.approximateSize), on this Mac)."
        case .missing:
            tinyASRModelStatusText = "Model not downloaded yet — it downloads once (\(variant.approximateSize)) on your first TinyASR dictation, or use the button below."
        case .invalid:
            tinyASRModelStatusText = "A model file is corrupt — download again to repair it."
        }
    }

    public func downloadTinyASRModel() async {
        guard tinyASRDownloadingVariantID == nil else { return }
        let variant = selectedTinyASRVariant
        tinyASRDownloadingVariantID = variant.id
        tinyASRModelStatusText = "Downloading \(variant.displayName) (\(variant.approximateSize))…"
        defer { tinyASRDownloadingVariantID = nil }
        do {
            try await TinyASRModelDownloader.ensureModelDownloaded(config: TinyASRConfig(variant: variant))
            guard selectedTinyASRVariant == variant else { return }
            await refreshTinyASRModelStatus()
        } catch {
            guard selectedTinyASRVariant == variant else { return }
            tinyASRModelStatusText = "\(error.localizedDescription) Use the button to retry."
        }
    }

    /// Whether the selected provider can stream live (its factory-built
    /// engine conforms to `LiveStreamingEngine`): Whistle, Deepgram,
    /// Cloudflare, AssemblyAI, Speechmatics and Gemini conform today.
    /// The generalized live-insertion toggle is shown exactly then —
    /// availability derives from engine capability, not from a provider
    /// list maintained in this view. For Remote this is conditional:
    /// the factory builds a live engine only for an explicit realtime
    /// selection on the Mistral endpoint (see `mistralRealtimeModeText`)
    /// or a qualifying OpenAI Realtime config (OpenAI endpoint plus a
    /// realtime-capable transcription model).
    public var isLiveInsertionAvailable: Bool {
        DictationCoordinator.isLiveCapable(providerMode: providerMode, secrets: secrets)
    }

    /// Whether the Remote base URL is Mistral's — the only endpoint the
    /// Voxtral Realtime selection applies to.
    public var isMistralBaseURL: Bool {
        MistralRealtimeSTTEngine.isMistralBaseURLString(baseURL)
    }

    /// States which mode the selected model behaves in (#57): realtime
    /// selections stream live; the batch preset model — and every
    /// non-Mistral endpoint — keep today's batch behaviour exactly.
    public var mistralRealtimeModeText: String {
        let realtimeModelName = MistralRealtimeSTTEngine.normalizedRealtimeModel(mistralRealtimeModel)
        if mistralRealtimeEnabled && MistralRealtimeSTTEngine.isRealtimeModel(realtimeModelName) {
            return "Mode: Realtime — \(realtimeModelName) streams live over WebSocket for live preview (and live insertion if enabled below). Audio leaves the device to Mistral, and realtime sessions are billed per session in addition to batch pricing. In preview mode the batch (\(modelName)) text is still pasted on release. The default streaming delay is 480 ms (Mistral's recommended balance of latency and accuracy)."
        }
        if mistralRealtimeEnabled {
            return "Mode: Batch — Voxtral Realtime is on, but \"\(realtimeModelName)\" is not a voxtral-mini-transcribe-realtime-* model, so dictation uses batch \(modelName) with no live preview."
        }
        return "Mode: Batch — \(modelName) via the transcriptions endpoint, exactly as before; no live preview. Turn on Voxtral Realtime to stream live with \(MistralRealtimeSTTEngine.defaultRealtimeModel) instead."
    }

    /// Refreshes Whistle model status for the currently selected variant by
    /// verifying the on-disk file's hash — a merely present-but-corrupt file
    /// reports as invalid, not ready. Stale responses from an earlier variant
    /// are ignored so switching variants never shows the wrong status.
    public func refreshWhistleModelStatus() async {
        let variant = selectedWhistleVariant
        whistleModelStatus = nil
        whistleModelStatusText = "Checking \(variant.displayName)…"
        let status = await Task.detached {
            WhistleModelDownloader.modelStatus(config: WhistleConfig(variant: variant))
        }.value
        guard selectedWhistleVariant.id == variant.id else { return }
        whistleModelStatus = status
        switch status {
        case .ready:
            whistleModelStatusText = "Model downloaded and verified (\(variant.approximateSize), on this Mac)."
        case .missing:
            whistleModelStatusText = "Model not downloaded yet — it downloads once (\(variant.approximateSize)) on your first Whistle dictation, or use the button below."
        case .invalid:
            whistleModelStatusText = "Model file is corrupt — download again to repair it."
        }
    }

    public func downloadWhistleModel() async {
        guard whistleDownloadingVariantID == nil else { return }
        let variant = selectedWhistleVariant
        whistleDownloadingVariantID = variant.id
        whistleModelStatusText = "Downloading \(variant.displayName) (\(variant.approximateSize))…"
        defer {
            whistleDownloadingVariantID = nil
        }
        do {
            _ = try await WhistleModelDownloader.ensureModelDownloaded(config: WhistleConfig(variant: variant))
            guard selectedWhistleVariant.id == variant.id else { return }
            await refreshWhistleModelStatus()
        } catch {
            guard selectedWhistleVariant.id == variant.id else { return }
            whistleModelStatusText = "Download failed: \(error.localizedDescription) Tap Download to retry."
        }
    }

    public func save() {
        UserDefaults.standard.set(providerMode.rawValue, forKey: "stt_provider_mode")
        UserDefaults.standard.set(baseURL, forKey: "stt_base_url")
        var saveErrors: [Error] = []
        // The store skips unchanged values, so saving on every keystroke
        // does not touch the Keychain.
        func saveSecret(_ value: String, account: String) {
            do {
                try secrets.write(value, account: account)
                // The Keychain now holds the value, so drop any legacy copy.
                UserDefaults.standard.removeObject(forKey: account)
            } catch {
                saveErrors.append(error)
            }
        }
        saveSecret(apiKey, account: "stt_api_key")
        UserDefaults.standard.set(modelName, forKey: "stt_model")
        UserDefaults.standard.set(mistralRealtimeEnabled, forKey: DictationCoordinator.mistralRealtimeEnabledDefaultsKey)
        UserDefaults.standard.set(mistralRealtimeModel, forKey: DictationCoordinator.mistralRealtimeModelDefaultsKey)
        UserDefaults.standard.set(modelVariant, forKey: "whisperkit_model_variant")
        UserDefaults.standard.set(cacheDirectory, forKey: "whisperkit_cache_directory")
        saveSecret(geminiApiKey, account: "gemini_api_key")
        UserDefaults.standard.set(geminiModel, forKey: "gemini_model")
        UserDefaults.standard.set(geminiLiveModel, forKey: DictationCoordinator.geminiLiveModelDefaultsKey)
        saveSecret(deepgramApiKey, account: "deepgram_api_key")
        UserDefaults.standard.set(deepgramModel, forKey: "deepgram_model")
        UserDefaults.standard.set(cloudflareAccountID, forKey: "cloudflare_account_id")
        saveSecret(cloudflareApiToken, account: "cloudflare_api_token")
        UserDefaults.standard.set(cloudflareLiveModel, forKey: DictationCoordinator.cloudflareLiveModelDefaultsKey)
        saveSecret(assemblyaiApiKey, account: "assemblyai_api_key")
        UserDefaults.standard.set(assemblyaiModel, forKey: "assemblyai_model")
        saveSecret(speechmaticsApiKey, account: "speechmatics_api_key")
        UserDefaults.standard.set(speechmaticsModel, forKey: "speechmatics_model")
        saveSecret(revaiApiKey, account: "revai_api_key")
        UserDefaults.standard.set(revaiModel, forKey: "revai_model")
        saveSecret(elevenlabsApiKey, account: "elevenlabs_api_key")
        UserDefaults.standard.set(elevenlabsModel, forKey: "elevenlabs_model")
        secretStoreError = saveErrors.first.map { Self.keychainMessage(for: $0, action: "save") }
        UserDefaults.standard.set(whistleModelVariant, forKey: DictationCoordinator.whistleModelVariantDefaultsKey)
        UserDefaults.standard.set(whistleLanguage, forKey: "whistle_language")
        UserDefaults.standard.set(whistleKeywords, forKey: "whistle_keywords")
        UserDefaults.standard.set(peelModelVariant, forKey: DictationCoordinator.peelModelVariantDefaultsKey)
        UserDefaults.standard.set(peelKeywords, forKey: DictationCoordinator.peelKeywordsDefaultsKey)
        UserDefaults.standard.set(tinyASRModelVariant, forKey: DictationCoordinator.tinyASRModelVariantDefaultsKey)
        UserDefaults.standard.set(tinyASRLanguage, forKey: DictationCoordinator.tinyASRLanguageDefaultsKey)
        UserDefaults.standard.set(tinyASRKeywords, forKey: DictationCoordinator.tinyASRKeywordsDefaultsKey)
        UserDefaults.standard.set(liveInsertionEnabled, forKey: DictationCoordinator.liveInsertionEnabledDefaultsKey)
        // Complete the #54 migration: the generalized key now carries the
        // choice, so the Whistle-era key is no longer consulted.
        UserDefaults.standard.removeObject(forKey: DictationCoordinator.legacyWhistleLiveInsertionEnabledDefaultsKey)
        pttTrigger.save()
        triggerMode.save()
        onSettingsChanged?()
    }

    public func applyPreset(_ preset: STTRemotePreset) {
        baseURL = preset.baseURL.absoluteString
        modelName = preset.model
        save()
    }

    public func openInputMonitoringSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    public func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

}

public struct SettingsView: View {
    @ObservedObject var viewModel: SettingsViewModel
    @ObservedObject private var permissionCoordinator: PermissionPollingCoordinator

    public init(
        viewModel: SettingsViewModel? = nil,
        coordinator: DictationCoordinator? = nil,
        secrets: SecretStore,
        onSettingsChanged: (@MainActor () -> Void)? = nil,
        onHotkeyChanged: (@MainActor (PTTTriggerKey) -> Void)? = nil,
        onTriggerModeChanged: (@MainActor (PTTTriggerMode) -> Void)? = nil
    ) {
        let vm = viewModel ?? SettingsViewModel(secrets: secrets)
        if let coordinator = coordinator {
            vm.onSettingsChanged = {
                onSettingsChanged?()
                coordinator.configureEngineFromPreferences()
            }
        } else if let onSettingsChanged = onSettingsChanged {
            vm.onSettingsChanged = onSettingsChanged
        }
        if let onHotkeyChanged {
            vm.onHotkeyChanged = onHotkeyChanged
        }
        if let onTriggerModeChanged {
            vm.onTriggerModeChanged = onTriggerModeChanged
        }
        self.viewModel = vm
        self.permissionCoordinator = vm.permissionCoordinator
    }

    public var body: some View {
        Form {
            if let secretStoreError = viewModel.secretStoreError {
                Section {
                    Text(secretStoreError)
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }
                Section("Speech-to-Text Provider") {
                    Picker("Provider:", selection: $viewModel.providerMode) {
                        Text("Remote (OpenAI-Compatible)").tag(STTProviderMode.remote)
                        Text("Local (WhisperKit CoreML)").tag(STTProviderMode.local)
                        Text("Whistle (Local)").tag(STTProviderMode.whistle)
                        Text("Peel Listen 1 (Local, English)").tag(STTProviderMode.peel)
                        Text("TinyASR (Local)").tag(STTProviderMode.tinyasr)
                        Divider()
                        Text("Gemini (Free Tier)").tag(STTProviderMode.gemini)
                        Text("Deepgram (Free Tier)").tag(STTProviderMode.deepgram)
                        Text("Cloudflare (Free Tier)").tag(STTProviderMode.cloudflare)
                        Text("AssemblyAI ($50 Credit)").tag(STTProviderMode.assemblyai)
                        Text("Speechmatics ($100 Grant)").tag(STTProviderMode.speechmatics)
                        Text("Rev.ai (5h Trial)").tag(STTProviderMode.revai)
                        Text("ElevenLabs").tag(STTProviderMode.elevenlabs)
                    }
                    .pickerStyle(.menu)
                    .onChange(of: viewModel.providerMode) { viewModel.save() }
                if viewModel.providerMode == .remote {
                    Picker("Preset:", selection: Binding(
                        get: { "custom" },
                        set: { tag in
                            if let preset = STTRemotePreset(rawValue: tag) {
                                viewModel.applyPreset(preset)
                            }
                        }
                    )) {
                        Text("Custom").tag("custom")
                        ForEach(STTRemotePreset.allCases, id: \.self) { preset in
                            Text(preset.displayName).tag(preset.rawValue)
                        }
                    }

                    TextField("Base URL:", text: $viewModel.baseURL)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.baseURL) { viewModel.save() }

                    SecureField("API Key (Groq / OpenAI):", text: $viewModel.apiKey)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.apiKey) { viewModel.save() }

                    TextField("Model Name:", text: $viewModel.modelName)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.modelName) { viewModel.save() }

                    if viewModel.isMistralBaseURL {
                        Toggle("Use Voxtral Realtime (live preview)", isOn: $viewModel.mistralRealtimeEnabled)
                            .onChange(of: viewModel.mistralRealtimeEnabled) { viewModel.save() }

                        if viewModel.mistralRealtimeEnabled {
                            TextField("Realtime Model Name:", text: $viewModel.mistralRealtimeModel)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: viewModel.mistralRealtimeModel) { viewModel.save() }
                        }

                        Text(viewModel.mistralRealtimeModeText)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    Text("Supports Groq, OpenAI, Ollama, and self-hosted vLLM endpoints.")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Text("Live preview/insertion is available only with OpenAI's own endpoint (https://api.openai.com/v1) and a realtime transcription model (gpt-live-transcribe, gpt-transcribe, gpt-4o-transcribe, or gpt-4o-mini-transcribe). Every other OpenAI-compatible endpoint (Groq, Fireworks, Together, Mistral, self-hosted) — and OpenAI with a batch model such as whisper-1 — is batch-only; dictation works exactly as before. There is no live toggle to enable for those: the live-insertion toggle below appears only when the configuration above qualifies.")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Text("With a qualifying OpenAI configuration, live streaming sends your audio to OpenAI over a WebSocket (audio leaves the device) and is billed per realtime audio session, separately from batch transcription. Turn detection is off: transcript deltas preview as unconfirmed text while you speak, and on release the audio buffer is committed and OpenAI's completed transcript is the authoritative inserted text (in preview mode the pasted text still comes from the batch transcription for the same provider).")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if viewModel.providerMode == .gemini {
                    SecureField("API Key (Gemini AI Studio):", text: $viewModel.geminiApiKey)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.geminiApiKey) { viewModel.save() }

                    TextField("Batch Model Name:", text: $viewModel.geminiModel)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.geminiModel) { viewModel.save() }

                    TextField("Live Model Name:", text: $viewModel.geminiLiveModel)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.geminiLiveModel) { viewModel.save() }

                    Text("Cloud transcription via Gemini Developer API free tier (rate-limited daily requests). Audio leaves the device, unlike Local mode. Live preview/insertion uses the separate Gemini Live API with its own model (default gemini-transcribe-live-1, recorded above — changing it never changes your batch model): audio streams to Google for the whole dictation and is billed per realtime session, manual voice activity follows your trigger (activity starts on press, ends on release), and there is no speaker diarization in live sessions. In preview mode the pasted text on release still comes from the batch model above. Google lists Indonesian (id-ID) among the supported live languages; Kanso has not yet verified it with a live key during manual dogfooding, so treat Indonesian live quality as unverified for now.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if viewModel.providerMode == .deepgram {
                    SecureField("API Key (Deepgram Console):", text: $viewModel.deepgramApiKey)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.deepgramApiKey) { viewModel.save() }

                    TextField("Model Name:", text: $viewModel.deepgramModel)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.deepgramModel) { viewModel.save() }

                    Text("Cloud transcription via Deepgram $200 credit (no card). Audio leaves the device, unlike Local mode.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if viewModel.providerMode == .cloudflare {
                    TextField("Account ID:", text: $viewModel.cloudflareAccountID)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.cloudflareAccountID) { viewModel.save() }

                    SecureField("API Token:", text: $viewModel.cloudflareApiToken)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.cloudflareApiToken) { viewModel.save() }

                    TextField("Live Model (Deepgram via Cloudflare):", text: $viewModel.cloudflareLiveModel)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.cloudflareLiveModel) { viewModel.save() }

                    Text("Cloud transcription via Cloudflare Workers AI (~$0.0005/min + daily free Neurons). Audio leaves the device, unlike Local mode. Live preview streams Deepgram Nova-3 (@cf/deepgram/nova-3) over Cloudflare's realtime WebSocket route using the Account ID/API Token above — audio leaves the device through Cloudflare's route and is billed per websocket audio minute (~$0.0092/min after the free Neurons pool), separately from batch Whisper pricing. Only nova-3 is supported for live today; another value fails the live session and falls back to the Whisper batch transcription.")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Text("Preview vs. paste (decided behaviour): the live preview shows Deepgram Nova-3 text, but on release in preview mode the pasted text comes from Cloudflare Whisper batch (@cf/openai/whisper-large-v3-turbo), so the final wording can differ from what you saw in the preview — the Whisper paste is authoritative. To paste the Deepgram finals directly as you speak instead (no batch paste), enable \"Insert text live into the target app\" below — it is the one global live-insertion toggle for every live-capable provider, shown here whenever the selected provider can stream live.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if viewModel.providerMode == .assemblyai {
                    SecureField("API Key (AssemblyAI):", text: $viewModel.assemblyaiApiKey)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.assemblyaiApiKey) { viewModel.save() }

                    TextField("Model Name:", text: $viewModel.assemblyaiModel)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.assemblyaiModel) { viewModel.save() }

                    Text("Cloud transcription via AssemblyAI $50 credit (no card). Audio leaves the device, unlike Local mode.")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Text("Live preview/insertion: while recording, audio also streams to AssemblyAI's v3 streaming endpoint (with the generalized live-insertion toggle on, finished turns paste live; off, the batch transcript pastes on release). The model above stays the batch model — live streaming uses a mapped streaming model (universal-2 → assemblyai-stt-3-7-realtime). Streaming is billed per session duration (how long the connection stays open, not just audio sent), so sessions end when you release the trigger.")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Text("Streaming language limitation: AssemblyAI's streaming languages are narrower than its batch set — Indonesian is not supported for streaming (other batch-only languages aren't either). Live preview/insertion therefore only works well for supported streaming languages; batch transcription on release (preview mode) still covers Indonesian and the other batch languages.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if viewModel.providerMode == .speechmatics {
                    SecureField("API Key (Speechmatics):", text: $viewModel.speechmaticsApiKey)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.speechmaticsApiKey) { viewModel.save() }

                    TextField("Model Name:", text: $viewModel.speechmaticsModel)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.speechmaticsModel) { viewModel.save() }

                    Text("Cloud transcription via Speechmatics $100 grant. Audio leaves the device, unlike Local mode. Live preview/insertion streams audio to Speechmatics over WebSocket while you speak, so streaming usage (billed per streamed minute, under your plan's session limits) applies in addition to batch; with live insertion off, the pasted text still comes from the batch job on release.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if viewModel.providerMode == .revai {
                    SecureField("Access Token (Rev.ai):", text: $viewModel.revaiApiKey)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.revaiApiKey) { viewModel.save() }

                    TextField("Model Name:", text: $viewModel.revaiModel)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.revaiModel) { viewModel.save() }

                    Text("Cloud transcription via Rev.ai 5 free hours. Audio leaves the device, unlike Local mode. Live streaming (preview + opt-in live insertion) also sends audio to Rev.ai as you speak and is billed per stream (15-second minimum; max 10 concurrent streams). Streaming language follows batch: the configured code if set, otherwise Rev.ai's English default — streaming has no auto-detection.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if viewModel.providerMode == .elevenlabs {
                    SecureField("API Key (ElevenLabs):", text: $viewModel.elevenlabsApiKey)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.elevenlabsApiKey) { viewModel.save() }

                    TextField("Model Name:", text: $viewModel.elevenlabsModel)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.elevenlabsModel) { viewModel.save() }

                    Text("Cloud transcription via ElevenLabs Scribe (~12 min/mo free). Audio leaves the device, unlike Local mode.")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Text("Live preview/insertion: live mode uses the Scribe realtime model scribe_v2_realtime (mapped from the batch model above; scribe_v3_live passes through if entered) with VAD commits — segments commit when you pause. Each live session first creates a single-use session token via REST (one extra round-trip before recording starts streaming), then streams audio to ElevenLabs billed per streamed minute. In preview mode the text pasted on release still comes from the batch Scribe transcription above, so final wording can differ slightly from the live preview.")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Text("Live limitations vs batch: live sessions send no prompt/keywords (no vocabulary biasing), request no diarization in either mode, and follow the batch language rule (auto-detection unless a language is configured, which passes through as language_code). Only committed segments are ever inserted live; partials show in the HUD only.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if viewModel.providerMode == .whistle {
                    let selectedVariant = viewModel.selectedWhistleVariant
                    Picker("Model Variant:", selection: $viewModel.whistleModelVariant) {
                        ForEach(WhistleModelVariant.allCases) { variant in
                            Text("\(variant.displayName) (\(variant.approximateSize))").tag(variant.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .onChange(of: viewModel.whistleModelVariant) { viewModel.save() }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(viewModel.whistleModelStatusText)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .task(id: viewModel.whistleModelVariant) {
                                await viewModel.refreshWhistleModelStatus()
                            }

                        Button(viewModel.whistleDownloadButtonTitle) {
                            Task { await viewModel.downloadWhistleModel() }
                        }
                        .disabled(viewModel.isDownloadingSelectedWhistleVariant || viewModel.whistleModelStatus == .ready)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    TextField("Language Override (blank = auto-detect):", text: $viewModel.whistleLanguage)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.whistleLanguage) { viewModel.save() }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Keywords to favour, one per line (names, places, jargon):")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextEditor(text: $viewModel.whistleKeywords)
                            .font(.body)
                            .frame(height: 64)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
                            .onChange(of: viewModel.whistleKeywords) { viewModel.save() }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Text("Runs 100% locally on-device using \(selectedVariant.displayName) (\(selectedVariant.approximateSize), CPU). Supported languages: \(selectedVariant.supportedLanguages.joined(separator: ", ")). Unsupported language overrides fall back to auto-detect.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if viewModel.providerMode == .peel {
                    Picker("Model Variant:", selection: $viewModel.peelModelVariant) {
                        ForEach(PeelListenVariant.allCases) { variant in
                            Text("\(variant.displayName) (\(variant.approximateSize))").tag(variant.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .onChange(of: viewModel.peelModelVariant) { viewModel.save() }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(viewModel.peelModelStatusText)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .task(id: viewModel.peelModelVariant) { await viewModel.refreshPeelModelStatus() }

                        Button(viewModel.peelDownloadButtonTitle) {
                            Task { await viewModel.downloadPeelModel() }
                        }
                        .disabled(viewModel.peelDownloadingVariantID != nil || viewModel.peelModelStatus == .ready)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Keywords to favour, one per line (names, places, jargon):")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextEditor(text: $viewModel.peelKeywords)
                            .font(.body)
                            .frame(height: 64)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
                            .onChange(of: viewModel.peelKeywords) { viewModel.save() }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Text("English only. Runs 100% locally on the CPU with Peel Listen 1. Live text is confirmed one sentence at a time, when you pause. Numbers are written as words.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if viewModel.providerMode == .tinyasr {
                    let selectedVariant = viewModel.selectedTinyASRVariant
                    Picker("Model Variant:", selection: $viewModel.tinyASRModelVariant) {
                        ForEach(TinyASRVariant.allCases) { variant in
                            Text("\(variant.displayName) (\(variant.approximateSize))").tag(variant.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .onChange(of: viewModel.tinyASRModelVariant) { viewModel.save() }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(viewModel.tinyASRModelStatusText)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .task(id: viewModel.tinyASRModelVariant) { await viewModel.refreshTinyASRModelStatus() }

                        Button(viewModel.tinyASRDownloadButtonTitle) {
                            Task { await viewModel.downloadTinyASRModel() }
                        }
                        .disabled(viewModel.tinyASRDownloadingVariantID != nil || viewModel.tinyASRModelStatus == .ready)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    TextField(
                        "Language Override (blank = \(selectedVariant.supportedLanguages[0])):",
                        text: $viewModel.tinyASRLanguage
                    )
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: viewModel.tinyASRLanguage) { viewModel.save() }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Keywords to favour, one per line (names, places, jargon):")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextEditor(text: $viewModel.tinyASRKeywords)
                            .font(.body)
                            .frame(height: 64)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
                            .onChange(of: viewModel.tinyASRKeywords) { viewModel.save() }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Text("Runs 100% locally on the CPU with TinyASR. Supported languages: \(selectedVariant.supportedLanguages.joined(separator: ", ")). There is no auto-detection. Live text is confirmed one sentence at a time, when you pause.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    TextField("Model Variant:", text: $viewModel.modelVariant)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.modelVariant) { viewModel.save() }

                    TextField("Model Cache Directory:", text: $viewModel.cacheDirectory)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: viewModel.cacheDirectory) { viewModel.save() }

                    Text("Runs 100% locally on-device using WhisperKit and Apple Neural Engine.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if viewModel.isLiveInsertionAvailable {
                    Toggle("Insert text live into the target app", isOn: $viewModel.liveInsertionEnabled)
                        .onChange(of: viewModel.liveInsertionEnabled) { viewModel.save() }

                    Text("Words appear in the frontmost app as you speak. Only confirmed (final) words are inserted — the unconfirmed tail waits, so inserted text never needs editing. Each chunk pastes as its own undo unit, and later chunks land at the current cursor if you move it mid-dictation. If you switch apps mid-dictation, insertion pauses for the rest of that dictation — returning to the original app does not resume or dump the backlog; the full text is saved to history instead. Secure fields (such as password fields) and apps that reject synthetic paste are not supported.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            if viewModel.providerMode == .remote {
                Section("Quick Presets") {
                    HStack {
                        Text("Popular Endpoints:")
                        Spacer()
                        Menu("Select Preset...") {
                            ForEach(STTRemotePreset.allCases, id: \.self) { preset in
                                Button(preset.displayName) { viewModel.applyPreset(preset) }
                            }
                        }
                    }
                    Text("Auto-fills Base URL and Model for Voxtral, Fireworks, Together, Groq, etc.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Section("Push-To-Talk Hotkey") {
                Picker("Trigger Key:", selection: $viewModel.pttTrigger) {
                    ForEach(PTTTriggerKey.allCases, id: \.self) { trigger in
                        Text(trigger.displayName).tag(trigger)
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: viewModel.pttTrigger) {
                    viewModel.save()
                    viewModel.onHotkeyChanged?(viewModel.pttTrigger)
                }
                Picker("Trigger Mode:", selection: $viewModel.triggerMode) {
                    ForEach(PTTTriggerMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: viewModel.triggerMode) {
                    viewModel.save()
                    viewModel.onTriggerModeChanged?(viewModel.triggerMode)
                }
                if viewModel.triggerMode == .hold {
                    Text("Hold the \(viewModel.pttTrigger.displayName) key to record, release to transcribe and paste.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Text("Tap the \(viewModel.pttTrigger.displayName) key once to start, again to stop.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Text("In Toggle mode you can click around while recording: live insertion appends at the current cursor and pauses for the rest of the dictation if you switch apps (no backlog is dumped on return; the full text goes to history). Hold mode remains the recommendation for short messages. Sessions auto-stop after 5 minutes (with a warning first).")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Permissions") {
                let permissions = permissionCoordinator.status
                VStack(alignment: .leading, spacing: 6) {
                    Label(
                        "Accessibility — \(permissions.isAccessibilityGranted ? "Granted" : "Not Granted")",
                        systemImage: permissions.isAccessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .foregroundColor(permissions.isAccessibilityGranted ? .green : .orange)

                    HStack(spacing: 8) {
                        Button("Refresh Status") {
                            permissionCoordinator.refreshPermissions()
                        }
                        if !permissions.isAccessibilityGranted {
                            Button("Grant Access") {
                                _ = EventTapManager.isAccessibilityTrusted(prompt: true)
                                permissionCoordinator.refreshPermissions()
                            }
                        }
                        Button("Open System Settings") {
                            viewModel.openSystemSettings()
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text("Required for controlling apps and synthetic paste. Global hotkey also requires Input Monitoring.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                VStack(alignment: .leading, spacing: 6) {
                    Label(
                        "Input Monitoring — \(permissions.isInputMonitoringGranted ? "Granted" : "Not Granted")",
                        systemImage: permissions.isInputMonitoringGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .foregroundColor(permissions.isInputMonitoringGranted ? .green : .orange)

                    HStack(spacing: 8) {
                        Button("Refresh Status") {
                            permissionCoordinator.refreshPermissions()
                        }
                        if !permissions.isInputMonitoringGranted {
                            Button("Request Access") {
                                _ = EventTapManager.requestInputMonitoring()
                                permissionCoordinator.refreshPermissions()
                            }
                        }
                        Button("Open System Settings") {
                            viewModel.openInputMonitoringSettings()
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(permissions.isInputMonitoringGranted ? "Granted — global Option key monitoring is authorized." : "Required to detect Option globally. Enable Kanso Dictate under System Settings → Privacy & Security → Input Monitoring.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                VStack(alignment: .leading, spacing: 6) {
                    Label(
                        "Microphone — \(permissions.isMicrophoneGranted ? "Granted" : "Not Granted")",
                        systemImage: permissions.isMicrophoneGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .foregroundColor(permissions.isMicrophoneGranted ? .green : .orange)

                    if !permissions.isMicrophoneGranted {
                        HStack(spacing: 8) {
                            Button("Grant Access") {
                                AVCaptureDevice.requestAccess(for: .audio) { _ in
                                    Task { @MainActor in permissionCoordinator.refreshPermissions() }
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(permissions.isMicrophoneGranted ? "Granted — audio capture ready." : "Required for audio capture. macOS prompts once; if denied, enable in System Settings → Privacy → Microphone.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                if !permissions.allGranted {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Already ON in System Settings but still Not Granted here?", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption.bold())
                            .foregroundColor(.orange)
                        Text("The stored grant belongs to a previous build of the app. In System Settings → Privacy & Security, select Kanso Dictate in the permission list, click the − button to remove it, click + to re-add it, then turn the toggle ON. Toggling off and on is not enough.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.08))
                    .cornerRadius(6)
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 520, maxWidth: .infinity, minHeight: 480, maxHeight: .infinity)
        .onAppear {
            permissionCoordinator.handleViewAppear()
        }
        .onDisappear {
            permissionCoordinator.handleViewDisappear()
        }
        .background(HostingWindowFinder { permissionCoordinator.attachWindow($0) })
    }
}

/// Reports the NSWindow hosting this view, so the permission poll can be
/// stopped exactly when that window closes.
private struct HostingWindowFinder: NSViewRepresentable {
    final class FinderView: NSView {
        var onWindowChanged: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            onWindowChanged?(window)
        }
    }

    let onWindowChanged: (NSWindow?) -> Void

    func makeNSView(context: Context) -> FinderView {
        let view = FinderView()
        view.onWindowChanged = onWindowChanged
        return view
    }

    func updateNSView(_ view: FinderView, context: Context) {
        view.onWindowChanged = onWindowChanged
    }
}
