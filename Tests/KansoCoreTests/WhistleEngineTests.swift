import AppKit
import Foundation
import KansoCore

func runWhistleEngineTests() async throws {
    testWhistleConfigModelResolution()
    testWhistleSupportedLanguages()
    testWhistleVariantIsolationAndLanguageValidation()
    testWhistleKeywordParsing()
    try testWhistleOutputParsing()
    print("✔ Whistle config, languages, keywords, and output parsing verified")
    try await testWhistleActorBasicLifecycle()
    try await testWhistleEngineCoalescesConcurrentLoads()
    try await testWhistleEngineForwardingAndAudioData()
    print("✔ Whistle actor lifecycle, coalescing, and engine forwarding verified")
    try await testWhistleModelDownloader()
    try await testWhistleVariantDownloaderIsolation()
    print("✔ Whistle model downloader verification verified")
    try testWhistleStreamOutputParsing()
    try await testWhistleStreamSessionLifecycle()
    print("✔ Whistle stream output parsing and session lifecycle verified")
    try await testWhistleVariantEngineIdentifiers()
    try await testWhistleVariantSwitchingAndNoReloadForSameVariant()
    try await testWhistleConcurrentDifferentVariantsUseOwnModel()
    try await testWhistleLoadSerializedWithTranscribeAndStreamCalls()
    try await testWhistleUnloadDuringInFlightLoadWaitsBeforeNextLoad()
    try await testWhistleFailedVariantLoadRetriesCleanly()
    try await testWhistleVariantSwitchDeferredMidLiveInsertion()
    print("✔ Whistle variant switching, serialization, retry, and live deferral verified")
    try await testWhistleARBOIndonesianVariant()
    try await testWhistleDirectLanguageValidation()
    try await testWhistleARBOLivePreviewInsertionAndBatchPaste()
    try await testWhistleARBOOfflineAndRetryDownload()
    print("✔ Whistle ARBO Indonesian variant metadata, keywords, offline, and retry verified")
}

private final class MockWhistleStreamSession: LiveStreamSession, @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [LiveStreamStep]
    private let finalStep: LiveStreamStep
    private var _processCount = 0
    private var _stopCount = 0

    init(steps: [LiveStreamStep], finalStep: LiveStreamStep) {
        self.steps = steps
        self.finalStep = finalStep
    }

    var processCount: Int { lock.withLock { _processCount } }
    var stopCount: Int { lock.withLock { _stopCount } }

    func process(chunk: [Float]) async throws -> LiveStreamStep {
        lock.withLock {
            _processCount += 1
            if steps.isEmpty { return LiveStreamStep(committedDelta: "", pendingText: "", language: "en") }
            return steps.removeFirst()
        }
    }

    func stop() async throws -> LiveStreamStep {
        lock.withLock { _stopCount += 1 }
        return finalStep
    }
}

private func testWhistleStreamOutputParsing() throws {
    let json = """
    {"text":"Turn off the","words":[{"word":"Turn","start":0.0,"end":0.24,"probability":0.881}], \
    "pending":"kitchen lights","language":"en","received":2.00,"pass_ms":28.2}
    """
    let output = try WhistleStreamOutput.parse(json)
    assert(output.text == "Turn off the", "Got \(output.text)")
    assert(output.pending == "kitchen lights", "Got \(String(describing: output.pending))")
    assert(output.language == "en")
    let step = output.step
    assert(step.committedDelta == "Turn off the")
    assert(step.pendingText == "kitchen lights")
    assert(step.language == "en")

    // Missing pending (final stop payload shape) maps to empty pending text.
    let stopped = try WhistleStreamOutput.parse(#"{"text":"cancer.","pending":"","language":"en"}"#)
    assert(stopped.step.pendingText.isEmpty)
    assert(stopped.step.committedDelta == "cancer.")

    // Empty native buffer surfaces the engine's last-error message.
    do {
        _ = try WhistleStreamOutput.decodeNativeStreamBuffer([0], lastErrorMessage: "stream exploded")
        assertionFailure("Expected nativeError for empty stream buffer")
    } catch WhistleTranscriberError.nativeError(let message) {
        assert(message == "stream exploded", "Got \(message)")
    }
}

private func testWhistleStreamSessionLifecycle() async throws {
    let scripted: [LiveStreamStep] = [
        LiveStreamStep(committedDelta: "", pendingText: "Turn off the kitchen.", language: "en"),
        LiveStreamStep(committedDelta: "Turn off the", pendingText: "kitchen lights", language: "en"),
        LiveStreamStep(committedDelta: "kitchen lights.", pendingText: "", language: "en"),
    ]
    let final = LiveStreamStep(committedDelta: " Please.", pendingText: "", language: "en")
    let runtime = MockWhistleRuntime(text: "unused batch")
    runtime.streamSteps = scripted
    runtime.streamFinalStep = final
    let actor = WhistleTranscriptionActor { _ in runtime }
    try await actor.initialize(config: WhistleConfig())

    // Session 1: scripted deltas, then final flush on stop.
    let session1 = try await actor.makeStreamSession(language: "en", keywords: ["Kanso"])
    var committed = ""
    for (index, expected) in scripted.enumerated() {
        let step = try await session1.process(chunk: [Float](repeating: 0.1, count: 16_000))
        committed += step.committedDelta
        assert(step == expected, "Step \(index) mismatch: \(step) != \(expected)")
        assert(runtime.sessionsCreated == 1)
    }
    assert(committed == "Turn off thekitchen lights.", "Deltas must concatenate append-only, got \(committed)")
    let flushed = try await session1.stop()
    assert(flushed == final, "Stop must flush the final delta, got \(flushed)")
    assert(runtime.sessions.first?.stopCount == 1)

    // Stopping again is idempotent (empty step, no second native stop), and
    // processing through the stopped handle throws instead of corrupting state.
    let again = try await session1.stop()
    assert(again.committedDelta.isEmpty, "Second stop must be an empty step, got \(again)")
    assert(runtime.sessions.first?.stopCount == 1, "Second stop must not reach the native session")
    do {
        _ = try await session1.process(chunk: [0.1])
        assertionFailure("Expected .notInitialized when processing a stopped session")
    } catch let error as WhistleTranscriberError {
        assert(error == .notInitialized, "Got \(error)")
    }

    // Session 2 is fully isolated: fresh scripted session replays from the start.
    let session2 = try await actor.makeStreamSession(language: nil, keywords: [])
    assert(runtime.sessionsCreated == 2, "Second session must create a fresh native session")
    let replayed = try await session2.process(chunk: [0.1])
    assert(replayed == scripted[0], "Session 2 must not inherit session 1 state: \(replayed)")
    _ = try await session2.stop()

    // Beginning a new session supersedes (stops) the previous active one.
    let session3 = try await actor.makeStreamSession(language: nil, keywords: [])
    let session4 = try await actor.makeStreamSession(language: nil, keywords: [])
    assert(runtime.sessions.count == 4 && runtime.sessions[2].stopCount == 1, "Superseded session must be stopped")
    do {
        _ = try await session3.process(chunk: [0.1])
        assertionFailure("Stale handle must throw instead of reaching the native session")
    } catch let error as WhistleTranscriberError {
        assert(error == .notInitialized, "Got \(error)")
    }
    _ = try await session4.stop()
}

private func testWhistleModelDownloader() async throws {
    // SHA-256 of "abc" (FIPS 180-4 example) — independent known-good value.
    let abcSHA = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    let abcData = Data("abc".utf8)

    func tempConfig(explicitFolder: Bool = false) -> (WhistleConfig, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("kanso-whistle-test-\(UUID().uuidString)", isDirectory: true)
        if explicitFolder {
            return (WhistleConfig(modelFolder: root), root)
        }
        return (WhistleConfig(downloadBase: root), root)
    }

    // 1. Missing file downloads, verifies, and lands at effectiveModelURL.
    do {
        let (config, _) = tempConfig()
        let fetchCount = LockedBox(0)
        let url = try await WhistleModelDownloader.ensureModelDownloaded(
            config: config, expectedSHA256: abcSHA,
            fetcher: { _ in fetchCount.withLock { $0 += 1 }; return abcData }
        )
        assert(url == config.effectiveModelURL, "Got \(url.path)")
        assert(fetchCount.value == 1)
        let downloaded = try Data(contentsOf: url)
        assert(downloaded == abcData, "Downloaded bytes must be written verbatim")

        // 2. Existing valid file is reused without fetching again.
        let url2 = try await WhistleModelDownloader.ensureModelDownloaded(
            config: config, expectedSHA256: abcSHA,
            fetcher: { _ in fetchCount.withLock { $0 += 1 }; return abcData }
        )
        assert(url2 == url)
        assert(fetchCount.value == 1, "Valid cached model must not be re-downloaded")
    }

    // 3. Checksum mismatch on download throws and leaves no loadable file.
    do {
        let (config, _) = tempConfig()
        do {
            _ = try await WhistleModelDownloader.ensureModelDownloaded(
                config: config, expectedSHA256: abcSHA,
                fetcher: { _ in Data("tampered".utf8) }
            )
            assertionFailure("Expected checksumMismatch")
        } catch let error as WhistleTranscriberError {
            guard case .checksumMismatch = error else {
                assertionFailure("Expected checksumMismatch, got \(error)")
                return
            }
        }
        assert(!FileManager.default.fileExists(atPath: config.effectiveModelURL.path),
               "Mismatched download must not leave a file at effectiveModelURL")
    }

    // 4. Corrupt cached file is replaced by a fresh verified download.
    do {
        let (config, _) = tempConfig()
        try FileManager.default.createDirectory(at: config.effectiveModelURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("corrupt".utf8).write(to: config.effectiveModelURL)
        let fetchCount = LockedBox(0)
        _ = try await WhistleModelDownloader.ensureModelDownloaded(
            config: config, expectedSHA256: abcSHA,
            fetcher: { _ in fetchCount.withLock { $0 += 1 }; return abcData }
        )
        assert(fetchCount.value == 1, "Corrupt cache must trigger re-download")
        let replaced = try Data(contentsOf: config.effectiveModelURL)
        assert(replaced == abcData)
    }

    // 5. Explicit model folder with no pre-placed file: error, no download.
    do {
        let (config, _) = tempConfig(explicitFolder: true)
        let fetchCount = LockedBox(0)
        do {
            _ = try await WhistleModelDownloader.ensureModelDownloaded(
                config: config, expectedSHA256: abcSHA,
                fetcher: { _ in fetchCount.withLock { $0 += 1 }; return abcData }
            )
            assertionFailure("Expected modelNotFound for explicit folder")
        } catch let error as WhistleTranscriberError {
            assert(error == .modelNotFound(config.effectiveModelURL.path), "Got \(error)")
        }
        assert(fetchCount.value == 0, "Explicit folder must never trigger a download")
    }

    // 6. Fetch failure surfaces as downloadFailed and leaves no file.
    do {
        let (config, _) = tempConfig()
        struct Boom: Error {}
        do {
            _ = try await WhistleModelDownloader.ensureModelDownloaded(
                config: config, expectedSHA256: abcSHA,
                fetcher: { _ in throw Boom() }
            )
            assertionFailure("Expected downloadFailed")
        } catch let error as WhistleTranscriberError {
            guard case .downloadFailed = error else {
                assertionFailure("Expected downloadFailed, got \(error)")
                return
            }
        }
        assert(!FileManager.default.fileExists(atPath: config.effectiveModelURL.path))
    }

    // 7. Model status distinguishes missing / ready / corrupt on disk.
    do {
        let (config, _) = tempConfig()
        assert(
            WhistleModelDownloader.modelStatus(config: config, expectedSHA256: abcSHA) == .missing,
            "Absent model file must report .missing"
        )
        try FileManager.default.createDirectory(at: config.effectiveModelURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("corrupt".utf8).write(to: config.effectiveModelURL)
        assert(
            WhistleModelDownloader.modelStatus(config: config, expectedSHA256: abcSHA) == .invalid,
            "Present-but-corrupt model file must report .invalid, not ready"
        )
        try abcData.write(to: config.effectiveModelURL)
        assert(
            WhistleModelDownloader.modelStatus(config: config, expectedSHA256: abcSHA) == .ready,
            "Hash-verified model file must report .ready"
        )
    }
}

private final class MockWhistleRuntime: WhistleRuntime, @unchecked Sendable {
    private let lock = NSLock()
    private var _unloadCount = 0
    private var _transcribeCount = 0
    private var _lastLanguage: String?
    private var _lastKeywords: [String] = []
    private var _lastStreamLanguage: String?
    private var _lastStreamKeywords: [String] = []
    let output: WhistleTranscriptionOutput

    init(text: String = "mock whistle transcript") {
        self.output = WhistleTranscriptionOutput(text: text, language: "en")
    }

    var unloadCount: Int { lock.withLock { _unloadCount } }
    var transcribeCount: Int { lock.withLock { _transcribeCount } }
    var lastLanguage: String? { lock.withLock { _lastLanguage } }
    var lastKeywords: [String] { lock.withLock { _lastKeywords } }
    var lastStreamLanguage: String? { lock.withLock { _lastStreamLanguage } }
    var lastStreamKeywords: [String] { lock.withLock { _lastStreamKeywords } }

    // Stream-session scripting for actor lifecycle tests.
    var streamSteps: [LiveStreamStep] = []
    var streamFinalStep = LiveStreamStep(committedDelta: "", pendingText: "", language: nil)
    private var _sessions: [MockWhistleStreamSession] = []
    var sessions: [MockWhistleStreamSession] { lock.withLock { _sessions } }
    var sessionsCreated: Int { sessions.count }

    func makeStreamSession(language: String?, keywords: [String]) async throws -> any LiveStreamSession {
        let session = MockWhistleStreamSession(steps: streamSteps, finalStep: streamFinalStep)
        lock.withLock {
            _lastStreamLanguage = language
            _lastStreamKeywords = keywords
            _sessions.append(session)
        }
        return session
    }

    func transcribe(
        audioSamples: [Float],
        language: String?,
        keywords: [String]
    ) async throws -> WhistleTranscriptionOutput {
        lock.withLock {
            _transcribeCount += 1
            _lastLanguage = language
            _lastKeywords = keywords
        }
        return output
    }

    func unloadModels() async {
        lock.withLock { _unloadCount += 1 }
    }
}

private actor WhistleLoadGate {
    private var loadCount = 0
    private var parked: CheckedContinuation<Result<any WhistleRuntime, Error>, Never>?

    func currentLoadCount() -> Int { loadCount }

    func waitUntilParked() async {
        while parked == nil {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    func loader(_ config: WhistleConfig) async throws -> any WhistleRuntime {
        loadCount += 1
        let result = await withCheckedContinuation { continuation in
            parked = continuation
        }
        return try result.get()
    }

    func release(with result: Result<any WhistleRuntime, Error>) {
        guard let continuation = parked else {
            preconditionFailure("No loader parked on gate")
        }
        parked = nil
        continuation.resume(returning: result)
    }
}

private func testWhistleActorBasicLifecycle() async throws {
    let runtime = MockWhistleRuntime(text: "hello whistle")
    let actor = WhistleTranscriptionActor { _ in runtime }

    let initiallyReady = await actor.isReady
    assert(!initiallyReady, "Whistle actor must start uninitialized")
    await actor.unload()
    let readyAfterIdleUnload = await actor.isReady
    assert(!readyAfterIdleUnload, "Idle unload must be a no-op")

    do {
        _ = try await actor.transcribe(audioSamples: [0.1, 0.2], language: nil, keywords: [])
        assertionFailure("Expected .notInitialized when uninitialized")
    } catch let error as WhistleTranscriberError {
        assert(error == .notInitialized, "Expected .notInitialized, got \(error)")
    }

    try await actor.initialize(config: WhistleConfig())
    let readyAfterInit = await actor.isReady
    assert(readyAfterInit, "Actor must be ready after initialize()")

    let output = try await actor.transcribe(audioSamples: [0.1, 0.2], language: "en", keywords: ["Kanso"])
    assert(output.text == "hello whistle", "Got \(output.text)")
    assert(output.language == "en")
    assert(runtime.transcribeCount == 1)
    assert(runtime.lastLanguage == "en")
    assert(runtime.lastKeywords == ["Kanso"])

    // Empty samples are rejected at the actor seam too, without touching the runtime.
    do {
        _ = try await actor.transcribe(audioSamples: [], language: nil, keywords: [])
        assertionFailure("Expected emptyAudioData from actor for empty samples")
    } catch let error as STTError {
        assert(error == .emptyAudioData, "Got \(error)")
    }
    assert(runtime.transcribeCount == 1, "Empty audio must not reach the runtime")

    await actor.unload()
    let readyAfterUnload = await actor.isReady
    assert(!readyAfterUnload, "Actor must not be ready after unload()")
    assert(runtime.unloadCount == 1)
}

private func testWhistleEngineCoalescesConcurrentLoads() async throws {
    let gate = WhistleLoadGate()
    let runtime = MockWhistleRuntime(text: "coalesced")
    let actor = WhistleTranscriptionActor { config in
        try await gate.loader(config)
    }
    let engine = WhistleEngine(config: WhistleConfig(), actor: actor)

    let t1 = Task { try await engine.transcribe(samples: [0.1, 0.2]) }
    await gate.waitUntilParked()
    let t2 = Task { try await engine.transcribe(samples: [0.3]) }
    let t3 = Task { try await engine.transcribe(samples: [0.4]) }
    try await Task.sleep(nanoseconds: 25_000_000)
    let loadsWhileParked = await gate.currentLoadCount()
    assert(loadsWhileParked == 1, "Concurrent transcribes must coalesce to one load")

    await gate.release(with: .success(runtime))
    let r1 = try await t1.value
    _ = try await t2.value
    _ = try await t3.value
    assert(r1.text == "coalesced")
    assert(r1.engineIdentifier == engine.identifier)
    let loadsAfterFinish = await gate.currentLoadCount()
    assert(loadsAfterFinish == 1, "Loader must run exactly once")
    assert(runtime.transcribeCount == 3)
}

private func testWhistleEngineForwardingAndAudioData() async throws {
    let runtime = MockWhistleRuntime(text: "forwarded")
    let config = WhistleConfig(language: "de", keywords: ["Kanso", "Acme"])
    let actor = WhistleTranscriptionActor { _ in runtime }
    let engine = WhistleEngine(config: config, actor: actor)

    assert(engine.isLocal, "Whistle engine must report as local")
    assert(engine.identifier.hasPrefix("whistle"), "Identifier should name the engine, got \(engine.identifier)")

    // Config language/keywords are forwarded when the call does not override.
    _ = try await engine.transcribe(samples: [0.1])
    assert(runtime.lastLanguage == "de", "Config language must be forwarded, got \(String(describing: runtime.lastLanguage))")
    assert(runtime.lastKeywords == ["Kanso", "Acme"], "Config keywords must be forwarded")

    // Explicit call language wins over config.
    _ = try await engine.transcribe(samples: [0.1], language: "fr")
    assert(runtime.lastLanguage == "fr", "Call-site language must win over config")

    // WAV audioData path parses samples and transcribes end to end.
    let wav = WAVWriter.createWAVData(from: [0.1, 0.2, 0.3], sampleRate: 16_000, channels: 1)
    let result = try await engine.transcribe(audioData: wav, language: nil, prompt: nil)
    assert(result.text == "forwarded")
    assert(result.engineIdentifier == engine.identifier)

    // Empty inputs are rejected like the WhisperKit engine.
    do {
        _ = try await engine.transcribe(samples: [])
        assertionFailure("Expected emptyAudioData for empty samples")
    } catch let error as STTError {
        assert(error == .emptyAudioData, "Got \(error)")
    }
    do {
        _ = try await engine.transcribe(audioData: Data(), language: nil, prompt: nil)
        assertionFailure("Expected emptyAudioData for empty audioData")
    } catch let error as STTError {
        assert(error == .emptyAudioData, "Got \(error)")
    }
}

private func testWhistleConfigModelResolution() {
    let base = URL(fileURLWithPath: "/tmp/kanso-test-models", isDirectory: true)
    let config = WhistleConfig(downloadBase: base)
    assert(
        config.effectiveModelURL.path == "/tmp/kanso-test-models/whistle/whistle.cact",
        "Default model URL must live under downloadBase/whistle/, got \(config.effectiveModelURL.path)"
    )

    let explicitFolder = URL(fileURLWithPath: "/tmp/custom-whistle", isDirectory: true)
    let explicit = WhistleConfig(modelFolder: explicitFolder, downloadBase: base)
    assert(
        explicit.effectiveModelURL.path == "/tmp/custom-whistle/whistle.cact",
        "Explicit model folder must win over downloadBase, got \(explicit.effectiveModelURL.path)"
    )

    let tilde = WhistleConfig(modelFolder: URL(fileURLWithPath: "~/whistle-models", isDirectory: true))
    assert(
        !tilde.effectiveModelURL.path.contains("~"),
        "Tilde in model folder must be expanded, got \(tilde.effectiveModelURL.path)"
    )

    // Default download base matches the shared local models directory.
    assert(
        WhistleConfig.defaultDownloadBase.path.hasSuffix("KansoDictate/models"),
        "Default download base must be the app models directory, got \(WhistleConfig.defaultDownloadBase.path)"
    )
    assert(
        WhistleModelVariant.whistle.sha256.count == 64,
        "Pinned model SHA-256 must be a 64-char hex digest"
    )
    assert(
        WhistleConfig().variant == .whistle,
        "Default WhistleConfig must use the original Whistle variant"
    )
    assert(
        WhistleModelVariant.whistle.downloadURL.absoluteString
            == "https://huggingface.co/Cactus-Compute/whistle/resolve/88cb00eeb8928ddbcd410b491584f938ba030b07/whistle.cact",
        "Default variant download URL must match original pinned URL"
    )
    assert(
        WhistleModelVariant.whistle.sha256
            == "b6e02f048568ac5d01a2042556c658061e699acbc0aa2a1439f52f3d461dffeb",
        "Default variant SHA-256 must match original pinned checksum"
    )
    assert(WhistleModelVariant.whistle.approximateSize == "16.9 MB")
    assert(WhistleModelVariant.whistle.relativePath == "whistle/whistle.cact")
}

private func testWhistleSupportedLanguages() {
    let defaultVariant = WhistleModelVariant.whistle
    assert(
        defaultVariant.supportedLanguages == ["en", "de", "fr", "es", "it", "nl", "pl"],
        "Supported languages must be exactly Whistle's seven, got \(defaultVariant.supportedLanguages)"
    )
    assert(defaultVariant.isSupportedLanguage("en"))
    assert(defaultVariant.isSupportedLanguage("de"))
    assert(defaultVariant.isSupportedLanguage("pl"))
    assert(!defaultVariant.isSupportedLanguage("id"), "Indonesian is not supported by Whistle")
    assert(!defaultVariant.isSupportedLanguage("ja"), "Japanese is not supported by Whistle")
    assert(!defaultVariant.isSupportedLanguage(""), "Empty language code must not be supported")
    assert(!defaultVariant.isSupportedLanguage("EN"), "Language matching is case-sensitive on lowercase codes")

    // Config construction drops unsupported codes to auto-detect instead of
    // forwarding a language the model cannot honour.
    assert(WhistleConfig(language: "id").language == nil, "Unsupported config language must degrade to auto-detect")
    assert(WhistleConfig(language: "de").language == "de")
    assert(WhistleConfig(language: " fr ").language == "fr", "Config language must be trimmed")
    assert(WhistleConfig(language: "  ").language == nil)
    assert(WhistleConfig(language: nil).language == nil)
}

private func testWhistleVariantIsolationAndLanguageValidation() {
    let otherVariant = WhistleModelVariant(
        id: "alt-test",
        displayName: "Alt Test",
        downloadURL: URL(string: "https://example.com/alt-test.cact")!,
        sha256: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        relativePath: "alt-test/alt-test.cact",
        approximateSize: "1.0 MB",
        supportedLanguages: ["id", "en"]
    )
    let base = URL(fileURLWithPath: "/tmp/kanso-variant-models", isDirectory: true)
    let defaultConfig = WhistleConfig(variant: .whistle, downloadBase: base, language: "id")
    let otherConfig = WhistleConfig(variant: otherVariant, downloadBase: base, language: "id")

    assert(
        defaultConfig.effectiveModelURL != otherConfig.effectiveModelURL,
        "Two variants must not share a model file path under downloadBase"
    )
    assert(
        defaultConfig.effectiveModelURL.path == "/tmp/kanso-variant-models/whistle/whistle.cact",
        "Default variant path must remain unchanged, got \(defaultConfig.effectiveModelURL.path)"
    )
    assert(
        otherConfig.effectiveModelURL.path == "/tmp/kanso-variant-models/alt-test/alt-test.cact",
        "Second variant must use its own relative path, got \(otherConfig.effectiveModelURL.path)"
    )

    let folder = URL(fileURLWithPath: "/tmp/kanso-explicit-folder", isDirectory: true)
    assert(
        WhistleConfig(variant: .whistle, modelFolder: folder).effectiveModelURL
            != WhistleConfig(variant: otherVariant, modelFolder: folder).effectiveModelURL,
        "Two variants must not share a model file path inside an explicit modelFolder"
    )

    assert(defaultConfig.language == nil, "Default variant must drop unsupported 'id' to auto-detect")
    assert(otherConfig.language == "id", "Variant supporting 'id' must preserve it")
    assert(WhistleConfig(variant: otherVariant, language: "de").language == nil,
           "Variant must drop languages outside its own supported list")
}

private func testWhistleVariantDownloaderIsolation() async throws {
    // FIPS 180-4 SHA-256 vectors — independent known-good values.
    let dataA = Data("abc".utf8)
    let shaA = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    let dataB = Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)
    let shaB = "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"

    let urlA = URL(string: "https://example.com/variant-a.cact")!
    let urlB = URL(string: "https://example.com/variant-b.cact")!

    let variantA = WhistleModelVariant(
        id: "variant-a",
        displayName: "Variant A",
        downloadURL: urlA,
        sha256: shaA,
        relativePath: "variant-a/model-a.cact",
        approximateSize: "1.0 MB",
        supportedLanguages: ["en"]
    )
    let variantB = WhistleModelVariant(
        id: "variant-b",
        displayName: "Variant B",
        downloadURL: urlB,
        sha256: shaB,
        relativePath: "variant-b/model-b.cact",
        approximateSize: "2.0 MB",
        supportedLanguages: ["id", "en"]
    )

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("kanso-whistle-variants-\(UUID().uuidString)", isDirectory: true)
    let configA = WhistleConfig(variant: variantA, downloadBase: root)
    let configB = WhistleConfig(variant: variantB, downloadBase: root)

    // Downloader fetches each variant's own URL and verifies its own SHA-256.
    let fetchedURLs = LockedBox<[URL]>([])
    let downloadedA = try await WhistleModelDownloader.ensureModelDownloaded(
        config: configA,
        fetcher: { url in
            fetchedURLs.withLock { $0.append(url) }
            return dataA
        }
    )
    assert(downloadedA == configA.effectiveModelURL)
    assert(fetchedURLs.value == [urlA], "Downloader must fetch variantA's URL, got \(fetchedURLs.value)")
    assert(WhistleModelDownloader.modelStatus(config: configA) == .ready)
    assert(WhistleModelDownloader.modelStatus(config: configB) == .missing,
           "Downloading variantA must not satisfy variantB")

    // VariantA's file copied into variantB's path must fail variantB's checksum.
    try FileManager.default.createDirectory(
        at: configB.effectiveModelURL.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try dataA.write(to: configB.effectiveModelURL)
    assert(WhistleModelDownloader.modelStatus(config: configB) == .invalid,
           "VariantA's bytes must not pass variantB's checksum verification")

    // VariantB's downloader must also reject variantA's bytes from the network.
    do {
        _ = try await WhistleModelDownloader.ensureModelDownloaded(
            config: configB,
            fetcher: { url in
                fetchedURLs.withLock { $0.append(url) }
                return dataA
            }
        )
        assertionFailure("Expected checksumMismatch when variantB receives variantA's bytes")
    } catch let error as WhistleTranscriberError {
        assert(error == .checksumMismatch(expected: shaB, actual: shaA), "Got \(error)")
    }

    // Fetching variantB's own bytes succeeds without disturbing variantA.
    let downloadedB = try await WhistleModelDownloader.ensureModelDownloaded(
        config: configB,
        fetcher: { _ in dataB }
    )
    assert(downloadedB == configB.effectiveModelURL)
    assert(downloadedB != downloadedA)
    assert(WhistleModelDownloader.modelStatus(config: configA) == .ready)
    assert(WhistleModelDownloader.modelStatus(config: configB) == .ready)
}

private func testWhistleKeywordParsing() {
    let parsed = WhistleConfig.parseKeywords("Kanso\n  Acme Corp  \n\n\nGPS\n")
    assert(
        parsed == ["Kanso", "Acme Corp", "GPS"],
        "Keywords must be newline-split, trimmed, and empties dropped, got \(parsed)"
    )
    assert(WhistleConfig.parseKeywords("").isEmpty)
    assert(WhistleConfig.parseKeywords("\n\n").isEmpty)
    assert(WhistleConfig.parseKeywords("single").first == "single")
}

private func testWhistleOutputParsing() throws {
    let json = """
    {"text":"Turn off the kitchen lights.","language":"en","words":[ \
    {"word":"Turn","start":0.00,"end":0.24,"probability":0.934}, \
    {"word":"lights.","start":0.96,"end":1.28,"probability":0.995}], \
    "ttft_ms":24.8,"decode_tps":566.2}
    """
    let output = try WhistleTranscriptionOutput.parse(json)
    assert(output.text == "Turn off the kitchen lights.", "Got \(output.text)")
    assert(output.language == "en", "Got \(String(describing: output.language))")
    assert(output.words?.count == 2, "Expected 2 word timestamps, got \(String(describing: output.words))")
    assert(output.words?.first?.word == "Turn")
    assert(output.words?.first?.start == 0.00)
    assert(output.words?.last?.probability == 0.995)

    // Silence: engine returns empty text/language and no words key.
    let silence = """
    {"text":"","language":"","ttft_ms":0.0,"decode_tps":0.0}
    """
    let silentOutput = try WhistleTranscriptionOutput.parse(silence)
    assert(silentOutput.text.isEmpty, "Silence must parse to empty text")
    assert(silentOutput.words == nil, "Silence output has no words key")

    // Malformed output must throw, never fabricate a transcript.
    do {
        _ = try WhistleTranscriptionOutput.parse("not json at all")
        assertionFailure("Expected parse failure for malformed output")
    } catch {
        // Expected: WhistleTranscriberError.invalidOutput
    }
    do {
        _ = try WhistleTranscriptionOutput.parse("{}")
        assertionFailure("Expected parse failure when text field is missing")
    } catch {
        // Expected: WhistleTranscriberError.invalidOutput
    }

    // Native-buffer seam: valid NUL-terminated JSON parses; an empty buffer
    // surfaces the engine's last-error message (the native failure path).
    let buffer = Array(#"{"text":"hi","language":"en"}"#.utf8.map { CChar(bitPattern: $0) }) + [0]
    let decoded = try WhistleTranscriptionOutput.decodeNativeBuffer(buffer, lastErrorMessage: "unused")
    assert(decoded.text == "hi")
    do {
        _ = try WhistleTranscriptionOutput.decodeNativeBuffer([0, 0], lastErrorMessage: "engine exploded")
        assertionFailure("Expected nativeError for empty native buffer")
    } catch WhistleTranscriberError.nativeError(let message) {
        assert(message == "engine exploded", "Got \(message)")
    }
}

private func makeTestVariant(id: String, languages: [String] = ["en", "id"]) -> WhistleModelVariant {
    WhistleModelVariant(
        id: id,
        displayName: "Variant \(id)",
        downloadURL: URL(string: "https://example.com/\(id).cact")!,
        sha256: String(repeating: id == "a" ? "a" : "b", count: 64),
        relativePath: "\(id)/\(id).cact",
        approximateSize: "1.0 MB",
        supportedLanguages: languages
    )
}

private func testWhistleVariantEngineIdentifiers() async throws {
    let defaultEngine = WhistleEngine(config: WhistleConfig(variant: .whistle))
    let altVariant = makeTestVariant(id: "alt-id")
    let altEngine = WhistleEngine(config: WhistleConfig(variant: altVariant))

    assert(defaultEngine.identifier == "whistle.cactus",
           "Default Whistle variant must preserve 'whistle.cactus', got \(defaultEngine.identifier)")
    assert(altEngine.identifier != defaultEngine.identifier,
           "Different Whistle variants must have distinct engine identifiers")
    assert(altEngine.identifier == "whistle.cactus.alt-id",
           "Non-default variant identifier should be namespaced, got \(altEngine.identifier)")
}

private func testWhistleVariantSwitchingAndNoReloadForSameVariant() async throws {
    let variantA = makeTestVariant(id: "a")
    let variantB = makeTestVariant(id: "b")
    let loadedIDs = LockedBox<[String]>([])
    let runtimeA = MockWhistleRuntime(text: "from-a")
    let runtimeB = MockWhistleRuntime(text: "from-b")

    let actor = WhistleTranscriptionActor { config in
        loadedIDs.withLock { $0.append(config.variant.id) }
        return config.variant.id == "a" ? runtimeA : runtimeB
    }
    let engineA = WhistleEngine(config: WhistleConfig(variant: variantA), actor: actor)
    let engineB = WhistleEngine(config: WhistleConfig(variant: variantB), actor: actor)

    let r1 = try await engineA.transcribe(samples: [0.1, 0.2])
    let r2 = try await engineA.transcribe(samples: [0.3, 0.4])
    assert(r1.text == "from-a" && r2.text == "from-a")
    assert(loadedIDs.value == ["a"], "Requesting the same variant must not reload, got \(loadedIDs.value)")
    assert(runtimeA.unloadCount == 0)

    let r3 = try await engineB.transcribe(samples: [0.5, 0.6])
    assert(r3.text == "from-b", "Switching variant must transcribe with the new model, got \(r3.text)")
    assert(r3.engineIdentifier == engineB.identifier)
    assert(loadedIDs.value == ["a", "b"], "Switching variant must load variant B, got \(loadedIDs.value)")
    assert(runtimeA.unloadCount == 1, "Previous runtime must be unloaded when switching variants")

    let r4 = try await engineB.transcribe(samples: [0.7])
    assert(r4.text == "from-b")
    assert(loadedIDs.value == ["a", "b"], "Staying on variant B must not reload, got \(loadedIDs.value)")
}

private func testWhistleConcurrentDifferentVariantsUseOwnModel() async throws {
    let variantA = makeTestVariant(id: "a")
    let variantB = makeTestVariant(id: "b")
    let runtimeA = MockWhistleRuntime(text: "model-a")
    let runtimeB = MockWhistleRuntime(text: "model-b")

    let actor = WhistleTranscriptionActor { config in
        try? await Task.sleep(nanoseconds: 5_000_000)
        return config.variant.id == "a" ? runtimeA : runtimeB
    }
    let engineA = WhistleEngine(config: WhistleConfig(variant: variantA), actor: actor)
    let engineB = WhistleEngine(config: WhistleConfig(variant: variantB), actor: actor)

    try await withThrowingTaskGroup(of: (String, String).self) { group in
        for i in 0..<12 {
            let useA = (i % 2 == 0)
            let expected = useA ? "model-a" : "model-b"
            let engine = useA ? engineA : engineB
            group.addTask {
                let result = try await engine.transcribe(samples: [0.1, 0.2])
                return (expected, result.text)
            }
        }
        for try await (expected, actual) in group {
            assert(actual == expected, "Concurrent call transcribed with wrong model: expected \(expected), got \(actual)")
        }
    }
}

private final class SignalGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var released = false

    func enterAndWait() async {
        lock.withLock {
            entered = true
            let waiters = enteredWaiters
            enteredWaiters.removeAll()
            for w in waiters { w.resume() }
        }
        await withCheckedContinuation { continuation in
            let alreadyReleased = lock.withLock {
                if released { return true }
                releaseWaiters.append(continuation)
                return false
            }
            if alreadyReleased { continuation.resume() }
        }
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { continuation in
            let alreadyEntered = lock.withLock {
                if entered { return true }
                enteredWaiters.append(continuation)
                return false
            }
            if alreadyEntered { continuation.resume() }
        }
    }

    func release() {
        let waiters = lock.withLock {
            released = true
            let w = releaseWaiters
            releaseWaiters.removeAll()
            return w
        }
        for w in waiters { w.resume() }
    }
}

private final class SerializationProbeRuntime: WhistleRuntime, @unchecked Sendable {
    let label: String
    let activeNativeCalls: LockedBox<Int>
    let activeLoads: LockedBox<Int>
    let overlapDetected: LockedBox<Bool>
    let transcribeGate: SignalGate?
    let processGate: SignalGate?
    let stopGate: SignalGate?

    init(
        label: String,
        activeNativeCalls: LockedBox<Int>,
        activeLoads: LockedBox<Int>,
        overlapDetected: LockedBox<Bool>,
        transcribeGate: SignalGate? = nil,
        processGate: SignalGate? = nil,
        stopGate: SignalGate? = nil
    ) {
        self.label = label
        self.activeNativeCalls = activeNativeCalls
        self.activeLoads = activeLoads
        self.overlapDetected = overlapDetected
        self.transcribeGate = transcribeGate
        self.processGate = processGate
        self.stopGate = stopGate
    }

    private func enterNative() {
        activeNativeCalls.withLock { $0 += 1 }
        if activeLoads.value > 0 { overlapDetected.withLock { $0 = true } }
    }

    private func exitNative() {
        activeNativeCalls.withLock { $0 -= 1 }
    }

    func transcribe(
        audioSamples: [Float],
        language: String?,
        keywords: [String]
    ) async throws -> WhistleTranscriptionOutput {
        enterNative()
        defer { exitNative() }
        if let transcribeGate { await transcribeGate.enterAndWait() }
        return WhistleTranscriptionOutput(text: label, language: "en")
    }

    func makeStreamSession(language: String?, keywords: [String]) async throws -> any LiveStreamSession {
        SerializationProbeStreamSession(
            activeNativeCalls: activeNativeCalls,
            activeLoads: activeLoads,
            overlapDetected: overlapDetected,
            processGate: processGate,
            stopGate: stopGate
        )
    }

    func unloadModels() async {}
}

private final class SerializationProbeStreamSession: LiveStreamSession, @unchecked Sendable {
    let activeNativeCalls: LockedBox<Int>
    let activeLoads: LockedBox<Int>
    let overlapDetected: LockedBox<Bool>
    let processGate: SignalGate?
    let stopGate: SignalGate?

    init(
        activeNativeCalls: LockedBox<Int>,
        activeLoads: LockedBox<Int>,
        overlapDetected: LockedBox<Bool>,
        processGate: SignalGate?,
        stopGate: SignalGate?
    ) {
        self.activeNativeCalls = activeNativeCalls
        self.activeLoads = activeLoads
        self.overlapDetected = overlapDetected
        self.processGate = processGate
        self.stopGate = stopGate
    }

    private func enterNative() {
        activeNativeCalls.withLock { $0 += 1 }
        if activeLoads.value > 0 { overlapDetected.withLock { $0 = true } }
    }

    private func exitNative() {
        activeNativeCalls.withLock { $0 -= 1 }
    }

    func process(chunk: [Float]) async throws -> LiveStreamStep {
        enterNative()
        defer { exitNative() }
        if let processGate { await processGate.enterAndWait() }
        return LiveStreamStep(committedDelta: "chunk", pendingText: "", language: "en")
    }

    func stop() async throws -> LiveStreamStep {
        enterNative()
        defer { exitNative() }
        if let stopGate { await stopGate.enterAndWait() }
        return LiveStreamStep(committedDelta: "stop", pendingText: "", language: "en")
    }
}

private func testWhistleLoadSerializedWithTranscribeAndStreamCalls() async throws {
    let variantA = makeTestVariant(id: "a")
    let variantB = makeTestVariant(id: "b")

    // Case 1: load waits for in-flight transcribe()
    do {
        let activeNative = LockedBox(0)
        let activeLoads = LockedBox(0)
        let overlap = LockedBox(false)
        let transcribeGate = SignalGate()
        let loadStarted = LockedBox(false)

        let actor = WhistleTranscriptionActor { config in
            if config.variant.id == "b" {
                loadStarted.withLock { $0 = true }
            }
            if activeNative.value > 0 { overlap.withLock { $0 = true } }
            activeLoads.withLock { $0 += 1 }
            defer { activeLoads.withLock { $0 -= 1 } }
            return SerializationProbeRuntime(
                label: config.variant.id,
                activeNativeCalls: activeNative,
                activeLoads: activeLoads,
                overlapDetected: overlap,
                transcribeGate: config.variant.id == "a" ? transcribeGate : nil
            )
        }
        let engineA = WhistleEngine(config: WhistleConfig(variant: variantA), actor: actor)
        let engineB = WhistleEngine(config: WhistleConfig(variant: variantB), actor: actor)

        let tTranscribe = Task { try await engineA.transcribe(samples: [0.1]) }
        await transcribeGate.waitUntilEntered()

        let tSwitch = Task { try await engineB.transcribe(samples: [0.2]) }
        try await Task.sleep(nanoseconds: 25_000_000)
        assert(!loadStarted.value, "Loader for variant B must wait for in-flight transcribe() on variant A")

        transcribeGate.release()
        let rA = try await tTranscribe.value
        let rB = try await tSwitch.value
        assert(rA.text == "a" && rB.text == "b")
        assert(!overlap.value, "Model load must never overlap with transcribe()")
    }

    // Case 2: load waits for in-flight processStreamChunk()
    do {
        let activeNative = LockedBox(0)
        let activeLoads = LockedBox(0)
        let overlap = LockedBox(false)
        let processGate = SignalGate()
        let loadStarted = LockedBox(false)

        let actor = WhistleTranscriptionActor { config in
            if config.variant.id == "b" { loadStarted.withLock { $0 = true } }
            if activeNative.value > 0 { overlap.withLock { $0 = true } }
            activeLoads.withLock { $0 += 1 }
            defer { activeLoads.withLock { $0 -= 1 } }
            return SerializationProbeRuntime(
                label: config.variant.id,
                activeNativeCalls: activeNative,
                activeLoads: activeLoads,
                overlapDetected: overlap,
                processGate: config.variant.id == "a" ? processGate : nil
            )
        }
        let engineA = WhistleEngine(config: WhistleConfig(variant: variantA), actor: actor)
        let engineB = WhistleEngine(config: WhistleConfig(variant: variantB), actor: actor)

        let session = try await engineA.makeLiveStreamSession(language: nil)
        let tChunk = Task { try await session.process(chunk: [0.1]) }
        await processGate.waitUntilEntered()

        let tSwitch = Task { try await engineB.transcribe(samples: [0.2]) }
        try await Task.sleep(nanoseconds: 25_000_000)
        assert(!loadStarted.value, "Loader for variant B must wait for in-flight processStreamChunk()")

        processGate.release()
        _ = try await tChunk.value
        let rB = try await tSwitch.value
        assert(rB.text == "b")
        assert(!overlap.value, "Model load must never overlap with processStreamChunk()")
    }

    // Case 3: load waits for in-flight stopStreamSession()
    do {
        let activeNative = LockedBox(0)
        let activeLoads = LockedBox(0)
        let overlap = LockedBox(false)
        let stopGate = SignalGate()
        let loadStarted = LockedBox(false)

        let actor = WhistleTranscriptionActor { config in
            if config.variant.id == "b" { loadStarted.withLock { $0 = true } }
            if activeNative.value > 0 { overlap.withLock { $0 = true } }
            activeLoads.withLock { $0 += 1 }
            defer { activeLoads.withLock { $0 -= 1 } }
            return SerializationProbeRuntime(
                label: config.variant.id,
                activeNativeCalls: activeNative,
                activeLoads: activeLoads,
                overlapDetected: overlap,
                stopGate: config.variant.id == "a" ? stopGate : nil
            )
        }
        let engineA = WhistleEngine(config: WhistleConfig(variant: variantA), actor: actor)
        let engineB = WhistleEngine(config: WhistleConfig(variant: variantB), actor: actor)

        let session = try await engineA.makeLiveStreamSession(language: nil)
        let tStop = Task { try await session.stop() }
        await stopGate.waitUntilEntered()

        let tSwitch = Task { try await engineB.transcribe(samples: [0.2]) }
        try await Task.sleep(nanoseconds: 25_000_000)
        assert(!loadStarted.value, "Loader for variant B must wait for in-flight stopStreamSession()")

        stopGate.release()
        _ = try await tStop.value
        let rB = try await tSwitch.value
        assert(rB.text == "b")
        assert(!overlap.value, "Model load must never overlap with stopStreamSession()")
    }
}

private func testWhistleFailedVariantLoadRetriesCleanly() async throws {
    let variantA = makeTestVariant(id: "a")
    let variantB = makeTestVariant(id: "b")
    let runtimeA = MockWhistleRuntime(text: "from-a")
    let runtimeB = MockWhistleRuntime(text: "from-b")
    let shouldFailB = LockedBox(true)
    let loadAttempts = LockedBox<[String]>([])

    let actor = WhistleTranscriptionActor { config in
        loadAttempts.withLock { $0.append(config.variant.id) }
        if config.variant.id == "b" && shouldFailB.value {
            throw WhistleTranscriberError.downloadFailed("network down")
        }
        return config.variant.id == "a" ? runtimeA : runtimeB
    }
    let engineA = WhistleEngine(config: WhistleConfig(variant: variantA), actor: actor)
    let engineB = WhistleEngine(config: WhistleConfig(variant: variantB), actor: actor)

    let first = try await engineA.transcribe(samples: [0.1])
    assert(first.text == "from-a")

    do {
        _ = try await engineB.transcribe(samples: [0.2])
        assertionFailure("Expected downloadFailed when variant B fails to load")
    } catch let error as WhistleTranscriberError {
        assert(error == .downloadFailed("network down"), "Got \(error)")
    }

    let readyAfterFail = await actor.isReady
    assert(!readyAfterFail, "Actor must return to uninitialized after failed variant load")

    shouldFailB.withLock { $0 = false }
    let retried = try await engineB.transcribe(samples: [0.3])
    assert(retried.text == "from-b", "Next dictation must retry and succeed")
    assert(loadAttempts.value == ["a", "b", "b"], "Got \(loadAttempts.value)")
}

private final class VariantSwitchMockRecorder: ChunkedAudioRecordingService, @unchecked Sendable {
    private let lock = NSLock()
    private var _isRecording = false
    private var _emittedChunkCount = 0
    private var continuation: AsyncStream<[Float]>.Continuation?

    var isRecording: Bool { lock.withLock { _isRecording } }
    var emittedChunkCount: Int { lock.withLock { _emittedChunkCount } }

    func startRecording() throws {
        lock.withLock { _isRecording = true }
    }

    func stopRecording() throws -> AudioRecording {
        let cont = lock.withLock { () -> AsyncStream<[Float]>.Continuation? in
            _isRecording = false
            let c = continuation
            continuation = nil
            return c
        }
        cont?.finish()
        let samples = [Float](repeating: 0.1, count: 16_000)
        let wav = WAVWriter.createWAVData(from: samples, sampleRate: 16_000, channels: 1)
        return AudioRecording(wavData: wav, samples: samples, durationSeconds: 1.0)
    }

    func makeChunkStream(chunkSize: Int) -> AsyncStream<[Float]> {
        AsyncStream { cont in
            lock.withLock { continuation = cont }
        }
    }

    func emitChunk(_ chunk: [Float]) {
        let cont = lock.withLock { () -> AsyncStream<[Float]>.Continuation? in
            _emittedChunkCount += 1
            return continuation
        }
        cont?.yield(chunk)
    }
}

private func testWhistleVariantSwitchDeferredMidLiveInsertion() async throws {
    let variantA = WhistleModelVariant.whistle
    let variantB = makeTestVariant(id: "whistle-id")
    let runtimeA = MockWhistleRuntime(text: "FULL BATCH A")
    runtimeA.streamSteps = [LiveStreamStep(committedDelta: "halo dunia", pendingText: "", language: "id")]
    runtimeA.streamFinalStep = LiveStreamStep(committedDelta: "", pendingText: "", language: "id")
    let runtimeB = MockWhistleRuntime(text: "FULL BATCH B")

    let sharedActor = WhistleTranscriptionActor { config in
        config.variant.id == variantA.id ? runtimeA : runtimeB
    }
    let engineA = WhistleEngine(config: WhistleConfig(variant: variantA), actor: sharedActor)
    let engineB = WhistleEngine(config: WhistleConfig(variant: variantB), actor: sharedActor)

    let recorder = VariantSwitchMockRecorder()
    let pasteboard = NSPasteboard.withUniqueName()
    let injector = TextInjector(
        restoreDelayMs: 50,
        pasteboard: pasteboard,
        frontmostPIDProvider: { 4242 }
    )
    let historyURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("kanso-whistle-switch-\(UUID().uuidString).json")
    let history = HistoryStore(fileURL: historyURL)
    let coordinator = await MainActor.run {
        let c = DictationCoordinator(
            recorder: recorder,
            injector: injector,
            historyStore: history,
            activeEngine: engineA
        )
        c.liveInsertionEnabled = true
        return c
    }

    await MainActor.run { coordinator.startDictation() }
    // Give the live loop a moment to attach its chunk stream.
    try await Task.sleep(nanoseconds: 25_000_000)
    recorder.emitChunk([Float](repeating: 0.2, count: 16_000))

    // Wait until live insertion has actually inserted the delta.
    for _ in 0..<100 {
        let text = await MainActor.run { coordinator.liveInsertedText }
        if text.contains("halo dunia") { break }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    let insertedBeforeSwitch = await MainActor.run { coordinator.liveInsertedText }
    assert(insertedBeforeSwitch.contains("halo dunia"), "Expected live delta inserted before switch, got '\(insertedBeforeSwitch)'")

    // Switch Whistle variant mid-live-insertion: must defer until finish.
    await MainActor.run {
        coordinator.setEngine(engineB)
        assert(coordinator.activeEngine.identifier == engineA.identifier,
               "Variant switch must be deferred mid-live-insertion")
    }

    await MainActor.run { coordinator.stopDictation() }
    for _ in 0..<100 {
        let isIdle = await MainActor.run { coordinator.state == .idle }
        if isIdle { break }
        try await Task.sleep(nanoseconds: 10_000_000)
    }

    let finalState = await MainActor.run { (coordinator.state, coordinator.activeEngine.identifier) }
    assert(finalState.0 == .idle, "Coordinator must return to idle")
    assert(finalState.1 == engineB.identifier,
           "Deferred Whistle variant switch must apply once live insertion finishes, got \(finalState.1)")
    assert(runtimeA.transcribeCount == 0 && runtimeB.transcribeCount == 0,
           "Batch path must NOT run on top of live insertion")
    let records = await MainActor.run { history.records }
    assert(records.count == 1, "Expected 1 history record, got \(records.count)")
    assert(records.first?.text == "halo dunia", "Expected live text without double-paste, got '\(records.first?.text ?? "")'")
    assert(records.first?.engineIdentifier == engineA.identifier,
           "History record must keep the engine that actually transcribed it")
    try? FileManager.default.removeItem(at: historyURL)
}

private func testWhistleARBOIndonesianVariant() async throws {
    let arbo = WhistleModelVariant.whistleID
    let original = WhistleModelVariant.whistle

    // Exact pinned metadata from Issue #84.
    assert(arbo.id == "whistle-id", "Expected id whistle-id, got \(arbo.id)")
    assert(
        arbo.downloadURL.absoluteString
            == "https://huggingface.co/arbo-team/arbo-asr-id/resolve/9a16f5191f1bcbb44bccbd46dfb08fb392a612ee/whistle-id-v7-soup50.cact",
        "Unexpected ARBO download URL: \(arbo.downloadURL.absoluteString)"
    )
    assert(
        arbo.sha256 == "e8fdecde0e743b9867989fb1aa81b7d6e31985dcca95991f6927535ea670b009",
        "Unexpected ARBO SHA-256: \(arbo.sha256)"
    )
    assert(arbo.approximateSize == "29.35 MB", "Expected size 29.35 MB, got \(arbo.approximateSize)")
    assert(arbo.supportedLanguages == ["id", "en"], "Expected [id, en], got \(arbo.supportedLanguages)")
    assert(arbo.id != original.id)
    assert(arbo.relativePath != original.relativePath)
    assert(arbo.filename != original.filename)
    assert(arbo.engineIdentifier == "whistle.cactus.whistle-id")
    assert(original.engineIdentifier == "whistle.cactus")

    // Registry and lookup helper with safe fallback to original Whistle.
    assert(WhistleModelVariant.allCases == [.whistle, .whistleID])
    assert(WhistleModelVariant.variant(forID: nil) == .whistle)
    assert(WhistleModelVariant.variant(forID: "") == .whistle)
    assert(WhistleModelVariant.variant(forID: "unknown-variant") == .whistle)
    assert(WhistleModelVariant.variant(forID: "whistle") == .whistle)
    assert(WhistleModelVariant.variant(forID: "whistle-id") == .whistleID)

    // Per-variant language validation & fallback to auto-detect.
    assert(WhistleConfig(variant: .whistle, language: "id").language == nil)
    assert(WhistleConfig(variant: .whistleID, language: "id").language == "id")
    assert(WhistleConfig(variant: .whistleID, language: " id ").language == "id")
    assert(WhistleConfig(variant: .whistleID, language: "en").language == "en")
    assert(WhistleConfig(variant: .whistleID, language: "de").language == nil)

    // Keywords are forwarded to the Indonesian variant in both batch and live stream paths.
    let runtime = MockWhistleRuntime(text: "halo dunia")
    runtime.streamSteps = [LiveStreamStep(committedDelta: "halo", pendingText: "dunia", language: "id")]
    runtime.streamFinalStep = LiveStreamStep(committedDelta: " dunia", pendingText: "", language: "id")
    let actor = WhistleTranscriptionActor { config in
        assert(config.variant == .whistleID)
        return runtime
    }
    let config = WhistleConfig(variant: .whistleID, language: "id", keywords: ["Kanso", "Bandung"])
    let engine = WhistleEngine(config: config, actor: actor)
    assert(engine.identifier == "whistle.cactus.whistle-id")
    assert(engine.displayName.contains("29.35 MB"))
    assert(!engine.displayName.contains("16.9 MB"))
    assert(engine.isLocal == true)

    let batch = try await engine.transcribe(samples: [Float](repeating: 0.1, count: 16_000))
    assert(batch.text == "halo dunia")
    assert(batch.engineIdentifier == "whistle.cactus.whistle-id")
    assert(runtime.lastLanguage == "id")
    assert(runtime.lastKeywords == ["Kanso", "Bandung"])

    let stream = try await engine.makeLiveStreamSession(language: nil)
    let step = try await stream.process(chunk: [Float](repeating: 0.1, count: 16_000))
    assert(step.committedDelta == "halo")
    let final = try await stream.stop()
    assert(final.committedDelta == " dunia")
    assert(runtime.lastStreamLanguage == "id")
    assert(runtime.lastStreamKeywords == ["Kanso", "Bandung"])
}

private func testWhistleUnloadDuringInFlightLoadWaitsBeforeNextLoad() async throws {
    let variantA = makeTestVariant(id: "unload-a")
    let variantB = makeTestVariant(id: "unload-b")
    let firstLoadGate = SignalGate()
    let firstLoadUnloaded = LockedBox(false)
    let secondLoadStarted = LockedBox(false)
    let overlap = LockedBox(false)
    let activeLoads = LockedBox(0)

    final class UnloadTrackingRuntime: WhistleRuntime, @unchecked Sendable {
        let onUnload: @Sendable () -> Void
        init(onUnload: @escaping @Sendable () -> Void) { self.onUnload = onUnload }
        func transcribe(audioSamples: [Float], language: String?, keywords: [String]) async throws -> WhistleTranscriptionOutput {
            WhistleTranscriptionOutput(text: "ok")
        }
        func makeStreamSession(language: String?, keywords: [String]) async throws -> any LiveStreamSession {
            MockWhistleStreamSession(steps: [], finalStep: .empty)
        }
        func unloadModels() async {
            onUnload()
        }
    }

    let actor = WhistleTranscriptionActor { config in
        let active = activeLoads.withLock { count -> Int in
            count += 1
            return count
        }
        if active > 1 { overlap.withLock { $0 = true } }
        defer { activeLoads.withLock { $0 -= 1 } }

        if config.variant.id == variantA.id {
            await firstLoadGate.enterAndWait()
            return UnloadTrackingRuntime {
                firstLoadUnloaded.withLock { $0 = true }
            }
        }
        secondLoadStarted.withLock { $0 = true }
        return UnloadTrackingRuntime {}
    }

    let tLoadA = Task { try await actor.initialize(config: WhistleConfig(variant: variantA)) }
    await firstLoadGate.waitUntilEntered()

    let unloadReturned = LockedBox(false)
    let tUnload = Task {
        await actor.unload()
        unloadReturned.withLock { $0 = true }
    }
    try await Task.sleep(nanoseconds: 25_000_000)
    assert(!unloadReturned.value, "unload() must wait for in-flight load to finish before returning")

    let tLoadB = Task { try await actor.initialize(config: WhistleConfig(variant: variantB)) }
    try await Task.sleep(nanoseconds: 25_000_000)
    assert(!secondLoadStarted.value, "Subsequent load must wait until cancelled load finishes")

    firstLoadGate.release()
    _ = try? await tLoadA.value
    await tUnload.value
    try await tLoadB.value

    assert(unloadReturned.value, "unload() must complete after in-flight load finishes")
    assert(firstLoadUnloaded.value, "Cancelled in-flight load must unload its newly returned runtime")
    assert(secondLoadStarted.value, "Subsequent load must proceed after unload finishes")
    assert(!overlap.value, "Model loads must never overlap when unload() interrupts an in-flight load")
}

private func testWhistleDirectLanguageValidation() async throws {
    let runtime = MockWhistleRuntime(text: "ok")
    runtime.streamSteps = [LiveStreamStep(committedDelta: "hi", pendingText: "", language: nil)]
    runtime.streamFinalStep = .empty

    let actor = WhistleTranscriptionActor { _ in runtime }
    let arbo = WhistleEngine(config: WhistleConfig(variant: .whistleID, language: "id"), actor: actor)

    // Explicit unsupported language passed directly to transcribe/makeLiveStreamSession degrades to nil.
    _ = try await arbo.transcribe(samples: [Float](repeating: 0.1, count: 16_000), language: "de")
    assert(runtime.lastLanguage == nil, "Expected unsupported 'de' on whistle-id to fall back to nil, got \(String(describing: runtime.lastLanguage))")

    _ = try await arbo.makeLiveStreamSession(language: "fr")
    assert(runtime.lastStreamLanguage == nil, "Expected unsupported 'fr' on whistle-id to fall back to nil, got \(String(describing: runtime.lastStreamLanguage))")

    // Supported explicit language passes through trimmed.
    _ = try await arbo.transcribe(samples: [Float](repeating: 0.1, count: 16_000), language: " en ")
    assert(runtime.lastLanguage == "en", "Expected ' en ' to normalize to 'en', got \(String(describing: runtime.lastLanguage))")

    _ = try await arbo.makeLiveStreamSession(language: " id ")
    assert(runtime.lastStreamLanguage == "id", "Expected ' id ' to normalize to 'id', got \(String(describing: runtime.lastStreamLanguage))")
}

private func testWhistleARBOLivePreviewInsertionAndBatchPaste() async throws {
    let runtime = MockWhistleRuntime(text: "batch halo indonesia")
    runtime.streamSteps = [LiveStreamStep(committedDelta: "live halo", pendingText: "indonesia", language: "id")]
    runtime.streamFinalStep = LiveStreamStep(committedDelta: " indonesia", pendingText: "", language: "id")
    let actor = WhistleTranscriptionActor { config in
        assert(config.variant == .whistleID)
        return runtime
    }
    let engine = WhistleEngine(config: WhistleConfig(variant: .whistleID, language: "id"), actor: actor)

    // Mode 1: Live Preview (HUD preview updates, final batch text is pasted on release).
    do {
        let recorder = VariantSwitchMockRecorder()
        let pasteboard = NSPasteboard.withUniqueName()
        let injector = TextInjector(restoreDelayMs: 50, pasteboard: pasteboard, frontmostPIDProvider: { 4242 })
        let historyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("kanso-whistle-arbo-preview-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: historyURL) }
        let history = HistoryStore(fileURL: historyURL)
        let coordinator = await MainActor.run {
            let c = DictationCoordinator(recorder: recorder, injector: injector, historyStore: history, activeEngine: engine)
            c.liveInsertionEnabled = false
            return c
        }

        await MainActor.run { coordinator.startDictation() }
        try await Task.sleep(nanoseconds: 25_000_000)
        recorder.emitChunk([Float](repeating: 0.2, count: 16_000))
        for _ in 0..<100 {
            let preview = await MainActor.run { coordinator.liveCommittedText }
            if preview.contains("live halo") { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let preview = await MainActor.run { coordinator.liveCommittedText }
        let pending = await MainActor.run { coordinator.livePendingText }
        assert(preview.contains("live halo"), "Expected live preview for whistle-id, got '\(preview)'")
        assert(pending == "indonesia", "Expected pending tail 'indonesia', got '\(pending)'")

        await MainActor.run { coordinator.stopDictation() }
        for _ in 0..<100 {
            if await MainActor.run(body: { coordinator.state == .idle }) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let records = await MainActor.run { history.records }
        assert(records.count == 1)
        assert(records.first?.text == "Batch halo indonesia", "Expected batch paste text in preview mode, got '\(records.first?.text ?? "")'")
        assert(records.first?.engineIdentifier == "whistle.cactus.whistle-id")
    }

    // Mode 2: Live Insertion (committed delta inserted live, batch paste skipped).
    runtime.streamSteps = [LiveStreamStep(committedDelta: "live halo", pendingText: "indonesia", language: "id")]
    let batchCountBeforeInsert = runtime.transcribeCount
    do {
        let recorder = VariantSwitchMockRecorder()
        let pasteboard = NSPasteboard.withUniqueName()
        let injector = TextInjector(restoreDelayMs: 50, pasteboard: pasteboard, frontmostPIDProvider: { 4242 })
        let historyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("kanso-whistle-arbo-insert-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: historyURL) }
        let history = HistoryStore(fileURL: historyURL)
        let coordinator = await MainActor.run {
            let c = DictationCoordinator(recorder: recorder, injector: injector, historyStore: history, activeEngine: engine)
            c.liveInsertionEnabled = true
            return c
        }

        await MainActor.run { coordinator.startDictation() }
        try await Task.sleep(nanoseconds: 25_000_000)
        recorder.emitChunk([Float](repeating: 0.2, count: 16_000))
        for _ in 0..<100 {
            let inserted = await MainActor.run { coordinator.liveInsertedText }
            if inserted.contains("live halo") { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await MainActor.run { coordinator.stopDictation() }
        for _ in 0..<100 {
            if await MainActor.run(body: { coordinator.state == .idle }) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let records = await MainActor.run { history.records }
        assert(records.count == 1)
        assert(records.first?.text == "live halo indonesia", "Expected live inserted text, got '\(records.first?.text ?? "")'")
        assert(records.first?.engineIdentifier == "whistle.cactus.whistle-id")
        assert(runtime.transcribeCount == batchCountBeforeInsert, "Batch path must not run on top of live insertion")
    }
}

private func testWhistleARBOOfflineAndRetryDownload() async throws {
    // FIPS 180-4 SHA-256 of "abc" — independent known-good digest.
    let payload = Data("abc".utf8)
    let payloadSHA = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    let variant = WhistleModelVariant(
        id: "whistle-id-offline-test",
        displayName: "Whistle Indonesian Test",
        downloadURL: URL(string: "https://example.invalid/whistle-id.cact")!,
        sha256: payloadSHA,
        relativePath: "whistle-id-offline-test/whistle-id.cact",
        approximateSize: "29.35 MB",
        supportedLanguages: ["id", "en"]
    )
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("kanso-whistle-arbo-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let config = WhistleConfig(variant: variant, downloadBase: root)

    // Initially missing.
    assert(WhistleModelDownloader.modelStatus(config: config) == .missing)

    // Failed download produces clear error and leaves model missing so retry works.
    let fetchCount = LockedBox<Int>(0)
    do {
        _ = try await WhistleModelDownloader.ensureModelDownloaded(config: config) { _ in
            fetchCount.withLock { $0 += 1 }
            throw URLError(.notConnectedToInternet)
        }
        assertionFailure("Expected downloadFailed error")
    } catch WhistleTranscriberError.downloadFailed(let reason) {
        assert(!reason.isEmpty)
    }
    assert(fetchCount.value == 1)
    assert(WhistleModelDownloader.modelStatus(config: config) == .missing)

    // Retry succeeds and verifies checksum.
    let downloadedURL = try await WhistleModelDownloader.ensureModelDownloaded(config: config) { _ in
        fetchCount.withLock { $0 += 1 }
        return payload
    }
    assert(fetchCount.value == 2)
    assert(downloadedURL == config.effectiveModelURL)
    assert(WhistleModelDownloader.modelStatus(config: config) == .ready)

    // Subsequent calls work completely offline (fetcher is never invoked).
    let cachedURL = try await WhistleModelDownloader.ensureModelDownloaded(config: config) { _ in
        fetchCount.withLock { $0 += 1 }
        throw URLError(.notConnectedToInternet)
    }
    assert(cachedURL == downloadedURL)
    assert(fetchCount.value == 2, "Cached verified model must not hit network again")

    // Corrupt file reports .invalid and can be repaired by retrying download.
    try Data("corrupted".utf8).write(to: downloadedURL)
    assert(WhistleModelDownloader.modelStatus(config: config) == .invalid)
    _ = try await WhistleModelDownloader.ensureModelDownloaded(config: config) { _ in
        fetchCount.withLock { $0 += 1 }
        return payload
    }
    assert(fetchCount.value == 3)
    assert(WhistleModelDownloader.modelStatus(config: config) == .ready)
}
