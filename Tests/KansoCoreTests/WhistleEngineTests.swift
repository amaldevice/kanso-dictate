import Foundation
import KansoCore

func runWhistleEngineTests() async throws {
    testWhistleConfigModelResolution()
    testWhistleSupportedLanguages()
    testWhistleKeywordParsing()
    try testWhistleOutputParsing()
    print("✔ Whistle config, languages, keywords, and output parsing verified")
    try await testWhistleActorBasicLifecycle()
    try await testWhistleEngineCoalescesConcurrentLoads()
    try await testWhistleEngineForwardingAndAudioData()
    print("✔ Whistle actor lifecycle, coalescing, and engine forwarding verified")
    try await testWhistleModelDownloader()
    print("✔ Whistle model downloader verification verified")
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
    let output: WhistleTranscriptionOutput

    init(text: String = "mock whistle transcript") {
        self.output = WhistleTranscriptionOutput(text: text, language: "en")
    }

    var unloadCount: Int { lock.withLock { _unloadCount } }
    var transcribeCount: Int { lock.withLock { _transcribeCount } }
    var lastLanguage: String? { lock.withLock { _lastLanguage } }
    var lastKeywords: [String] { lock.withLock { _lastKeywords } }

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
        WhistleConfig.pinnedModelSHA256.count == 64,
        "Pinned model SHA-256 must be a 64-char hex digest"
    )
}

private func testWhistleSupportedLanguages() {
    assert(
        WhistleConfig.supportedLanguages == ["en", "de", "fr", "es", "it", "nl", "pl"],
        "Supported languages must be exactly Whistle's seven, got \(WhistleConfig.supportedLanguages)"
    )
    assert(WhistleConfig.isSupportedLanguage("en"))
    assert(WhistleConfig.isSupportedLanguage("de"))
    assert(WhistleConfig.isSupportedLanguage("pl"))
    assert(!WhistleConfig.isSupportedLanguage("id"), "Indonesian is not supported by Whistle")
    assert(!WhistleConfig.isSupportedLanguage("ja"), "Japanese is not supported by Whistle")
    assert(!WhistleConfig.isSupportedLanguage(""), "Empty language code must not be supported")
    assert(!WhistleConfig.isSupportedLanguage("EN"), "Language matching is case-sensitive on lowercase codes")

    // Config construction drops unsupported codes to auto-detect instead of
    // forwarding a language the model cannot honour.
    assert(WhistleConfig(language: "id").language == nil, "Unsupported config language must degrade to auto-detect")
    assert(WhistleConfig(language: "de").language == "de")
    assert(WhistleConfig(language: " fr ").language == "fr", "Config language must be trimmed")
    assert(WhistleConfig(language: "  ").language == nil)
    assert(WhistleConfig(language: nil).language == nil)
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
