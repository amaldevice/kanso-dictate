import Foundation
import KansoCore

// #54: generalized live-insertion preference. The preference key is no
// longer Whistle-specific; the Whistle-era value migrates by read
// fallback (new key wins when present, legacy key otherwise, absent
// means off), and whether live insertion can apply derives from the
// active engine conforming to `LiveStreamingEngine` — never from a
// hardcoded provider check. Key strings below are literals on purpose:
// they pin the stored format independently of the constants under test.

func runLiveInsertionPreferenceTests() async {
    testLiveInsertionPreferenceMigration()
    print("✔ Live insertion preference migration (absent/legacy/new) verified")
    testLiveCapableGatingByEngine()
    print("✔ Live insertion gating by engine capability verified")
    testLiveCapableGatingByProviderMode()
    print("✔ Live insertion gating by provider mode verified")
    await testCoordinatorConfigureReadsMigratedPreference()
    print("✔ DictationCoordinator configure reads migrated live-insertion preference verified")
}

private let generalizedLiveInsertionKey = "live_insertion_enabled"
private let legacyWhistleLiveInsertionKey = "whistle_live_insertion_enabled"

private func makeSuiteDefaults() -> (defaults: UserDefaults, suiteName: String) {
    let suiteName = "test.liveinsertion.\(UUID().uuidString)"
    return (UserDefaults(suiteName: suiteName)!, suiteName)
}

private func testLiveInsertionPreferenceMigration() {
    // Absent in every form: default remains off.
    do {
        let (defaults, suite) = makeSuiteDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        assert(
            DictationCoordinator.resolvedLiveInsertionEnabled(defaults: defaults) == false,
            "Absent preference must resolve to off (default)"
        )
    }
    // Legacy Whistle-era only, on: the user's previous choice is preserved.
    do {
        let (defaults, suite) = makeSuiteDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: legacyWhistleLiveInsertionKey)
        assert(
            DictationCoordinator.resolvedLiveInsertionEnabled(defaults: defaults) == true,
            "Legacy whistle_live_insertion_enabled=true must migrate to on"
        )
    }
    // Legacy Whistle-era only, off: preserved as off.
    do {
        let (defaults, suite) = makeSuiteDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: legacyWhistleLiveInsertionKey)
        assert(
            DictationCoordinator.resolvedLiveInsertionEnabled(defaults: defaults) == false,
            "Legacy whistle_live_insertion_enabled=false must migrate to off"
        )
    }
    // Generalized key present: it wins over the legacy key in both directions.
    do {
        let (defaults, suite) = makeSuiteDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: generalizedLiveInsertionKey)
        defaults.set(false, forKey: legacyWhistleLiveInsertionKey)
        assert(
            DictationCoordinator.resolvedLiveInsertionEnabled(defaults: defaults) == true,
            "Generalized true must win over legacy false"
        )
    }
    do {
        let (defaults, suite) = makeSuiteDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: generalizedLiveInsertionKey)
        defaults.set(true, forKey: legacyWhistleLiveInsertionKey)
        assert(
            DictationCoordinator.resolvedLiveInsertionEnabled(defaults: defaults) == false,
            "Generalized false (explicit off) must win over legacy true"
        )
    }
}

// MARK: - Gating doubles

private final class BatchOnlyPreferenceEngine: SpeechToTextEngine, @unchecked Sendable {
    let identifier = "mock.preference.batch"
    let displayName = "Mock Batch-Only Preference Engine"
    let isLocal = true

    func transcribe(
        audioData: Data,
        language: String?,
        prompt: String?
    ) async throws -> TranscriptionResult {
        TranscriptionResult(
            text: "batch only",
            durationSeconds: 1.0,
            engineIdentifier: identifier,
            timestamp: Date()
        )
    }
}

private final class EmptyLiveSession: LiveStreamSession, @unchecked Sendable {
    func process(chunk: [Float]) async throws -> LiveStreamStep { .empty }
    func stop() async throws -> LiveStreamStep { .empty }
}

private final class LivePreferenceEngine: LiveStreamingEngine, @unchecked Sendable {
    let identifier = "mock.preference.live"
    let displayName = "Mock Live Preference Engine"
    let isLocal = false

    func transcribe(
        audioData: Data,
        language: String?,
        prompt: String?
    ) async throws -> TranscriptionResult {
        TranscriptionResult(
            text: "live batch",
            durationSeconds: 1.0,
            engineIdentifier: identifier,
            timestamp: Date()
        )
    }

    func makeLiveStreamSession(language: String?) async throws -> any LiveStreamSession {
        EmptyLiveSession()
    }
}

private final class PreferenceMockRecorder: AudioRecordingService, @unchecked Sendable {
    var isRecording = false

    func startRecording() throws { isRecording = true }

    func stopRecording() throws -> AudioRecording {
        isRecording = false
        return AudioRecording(wavData: Data([0x52, 0x49, 0x46, 0x46]), samples: [0.0], durationSeconds: 1.0)
    }
}

private func testLiveCapableGatingByEngine() {
    assert(
        DictationCoordinator.isLiveCapable(LivePreferenceEngine()),
        "A LiveStreamingEngine conformer must be live-capable"
    )
    assert(
        !DictationCoordinator.isLiveCapable(BatchOnlyPreferenceEngine()),
        "A batch-only engine must not be live-capable"
    )
    // Real engines: Whistle and Deepgram stream live through the same
    // capability; an OpenAI-compatible batch engine does not.
    assert(
        DictationCoordinator.isLiveCapable(WhistleEngine()),
        "Whistle must be live-capable"
    )
    assert(
        DictationCoordinator.isLiveCapable(DeepgramSTTEngine(config: DeepgramSTTConfig(apiKey: "dg-test-key"))),
        "Deepgram must be live-capable since #53"
    )
    assert(
        DictationCoordinator.isLiveCapable(SpeechmaticsSTTEngine(config: SpeechmaticsSTTConfig(apiKey: "sm-test-key"))),
        "Speechmatics must be live-capable since #56"
    )
    assert(
        DictationCoordinator.isLiveCapable(GeminiSTTEngine(config: GeminiSTTConfig(apiKey: "gemini-test-key"))),
        "Gemini must be live-capable since #58"
    )
    assert(
        DictationCoordinator.isLiveCapable(ElevenLabsSTTEngine(config: ElevenLabsSTTConfig(apiKey: "el-test-key"))),
        "ElevenLabs must be live-capable since #60"
    )
    assert(
        !DictationCoordinator.isLiveCapable(OpenAICompatibleSTTEngine(config: OpenAICompatibleConfig())),
        "An OpenAI-compatible batch engine must not be live-capable"
    )
}

private func testLiveCapableGatingByProviderMode() {
    // The factory-built engine for each mode decides capability: Whistle,
    // Peel Listen, TinyASR,
    // Deepgram (#53), Cloudflare (#62, Deepgram over the Workers AI
    // route), AssemblyAI (#55, v3 streaming), Speechmatics (#56,
    // realtime WebSocket), Gemini (#58, Gemini Live API), and
    // ElevenLabs (#60, Scribe realtime), and Rev.ai (#61, streaming
    // WebSocket) stream live; every batch-only mode (local WhisperKit
    // mode (local WhisperKit and the remaining remote providers) does not.
    let (defaults, suite) = makeSuiteDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let secrets = InMemorySecretStore()
    for mode in STTProviderMode.allCases {
        let expected = mode == .whistle || mode == .peel || mode == .tinyasr || mode == .deepgram || mode == .cloudflare || mode == .assemblyai || mode == .speechmatics || mode == .gemini || mode == .elevenlabs || mode == .revai
        let capable = DictationCoordinator.isLiveCapable(providerMode: mode, defaults: defaults, secrets: secrets)
        assert(
            capable == expected,
            "Provider mode \(mode.rawValue): live-capable must be \(expected), got \(capable)"
        )
    }
}

@MainActor
private func testCoordinatorConfigureReadsMigratedPreference() async {
    var historyURLs: [URL] = []
    func makeCoordinator(engine: any SpeechToTextEngine) -> DictationCoordinator {
        let historyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_preference_history_\(UUID().uuidString).json")
        historyURLs.append(historyURL)
        return DictationCoordinator(
            recorder: PreferenceMockRecorder(),
            injector: isolatedInjector(),
            historyStore: HistoryStore(fileURL: historyURL),
            activeEngine: engine
        )
    }
    defer { historyURLs.forEach { try? FileManager.default.removeItem(at: $0) } }

    // Availability follows the injected engine's capability, not its identity.
    let liveCoordinator = makeCoordinator(engine: LivePreferenceEngine())
    assert(liveCoordinator.isLiveInsertionAvailable, "Live-capable active engine must expose live insertion")
    let batchCoordinator = makeCoordinator(engine: BatchOnlyPreferenceEngine())
    assert(!batchCoordinator.isLiveInsertionAvailable, "Batch-only active engine must not expose live insertion")

    // configureEngineFromPreferences re-reads the generalized preference
    // (with legacy migration) on every Settings save.
    let (defaults, suite) = makeSuiteDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let coordinator = makeCoordinator(engine: BatchOnlyPreferenceEngine())

    defaults.set(true, forKey: legacyWhistleLiveInsertionKey)
    coordinator.configureEngineFromPreferences(defaults: defaults)
    assert(coordinator.liveInsertionEnabled, "Legacy true must configure live insertion on")

    defaults.set(false, forKey: generalizedLiveInsertionKey)
    coordinator.configureEngineFromPreferences(defaults: defaults)
    assert(!coordinator.liveInsertionEnabled, "Generalized false must win over legacy true on configure")

    defaults.removeObject(forKey: generalizedLiveInsertionKey)
    defaults.removeObject(forKey: legacyWhistleLiveInsertionKey)
    coordinator.configureEngineFromPreferences(defaults: defaults)
    assert(!coordinator.liveInsertionEnabled, "Absent preference must configure live insertion off (default)")
}
