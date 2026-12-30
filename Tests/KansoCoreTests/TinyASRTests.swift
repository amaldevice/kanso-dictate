import Foundation
import KansoCore

/// Replays JSON recorded from the real library and notes what it was asked.
private final class FakeTinyASRRuntime: TinyASRRuntime, @unchecked Sendable {
    let pieces: [String]
    let requests = LockedBox<[(samples: Int, language: String, keywords: String)]>([])
    private let active = LockedBox(0)

    let stream: FakeTinyASRStream

    init(pieces: [String] = [], stream: FakeTinyASRStream = FakeTinyASRStream()) {
        self.pieces = pieces
        self.stream = stream
    }

    func makeSession(language: String, keywords: String) throws -> any TinyASRStream {
        requests.withLock { $0.append((0, language, keywords)) }
        return stream
    }

    func transcribe(_ samples: [Float], language: String, keywords: String) throws -> [String] {
        assert(active.withLock { $0 += 1; return $0 } == 1, "Native calls must never overlap")
        defer { active.withLock { $0 -= 1 } }
        requests.withLock { $0.append((samples.count, language, keywords)) }
        Thread.sleep(forTimeInterval: 0.001)
        return pieces
    }
}

private final class FakeTinyASRStream: TinyASRStream, @unchecked Sendable {
    private var pushes: [String]
    private let last: String
    let calls = LockedBox<[Int]>([])
    let finishes = LockedBox(0)

    init(pushes: [String] = [], finish: String = "[]") {
        self.pushes = pushes
        last = finish
    }

    func push(_ samples: [Float]) throws -> String {
        calls.withLock { $0.append(samples.count) }
        return pushes.isEmpty ? "[]" : pushes.removeFirst()
    }

    func finish() throws -> String {
        finishes.withLock { $0 += 1 }
        return last
    }
}

private func commit(_ json: String) -> String { #"{"type":"commit","words":\#(json)}"# }

private func partial(_ open: String = "[]", tail: String = "[]") -> String {
    #"{"type":"partial","open":\#(open),"tail":\#(tail)}"#
}

private func words(_ texts: String...) -> String {
    "[" + texts.map { #"{"text":"\#($0)","start":0.04,"end":0.24}"# }.joined(separator: ",") + "]"
}

func runTinyASRTests() async throws {
    testTinyASRPreferences()
    try testTinyASRGunzip()
    try await testTinyASRDownloader()
    try await testTinyASRBatch()
    try await testTinyASRActorSharesAndReplacesModels()
    try await testTinyASRLiveSession()
    try await testTinyASRNativeSmoke()
}

private func testTinyASRPreferences() {
    let suite = "test.tinyasr.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    func engine() -> TinyASREngine {
        DictationCoordinator.makeEngineFromPreferences(defaults: defaults, secrets: InMemorySecretStore()) as! TinyASREngine
    }

    defaults.set("tinyasr", forKey: "stt_provider_mode")
    assert(engine().identifier == "tinyasr.id-ms", "Indonesian is the default variant")
    assert(engine().config.language == "id" && engine().isLocal)

    defaults.set("ms", forKey: DictationCoordinator.tinyASRLanguageDefaultsKey)
    defaults.set("Kanso\n\n Amal ", forKey: DictationCoordinator.tinyASRKeywordsDefaultsKey)
    assert(engine().config.language == "ms")
    assert(engine().config.keywords == ["Kanso", "Amal"])

    // TinyASR cannot auto-detect: an unsupported override means the variant's first language.
    defaults.set("en-es-it-pt", forKey: DictationCoordinator.tinyASRModelVariantDefaultsKey)
    assert(engine().identifier == "tinyasr.en-es-it-pt")
    assert(engine().config.language == "en", engine().config.language)
    assert(DictationCoordinator.isLiveCapable(engine()), "Live insertion applies to TinyASR")
    print("✔ TinyASR preferences, variants and language fallback verified")
}

private func hex(_ string: String) -> Data {
    Data(stride(from: 0, to: string.count, by: 2).map {
        UInt8(string.dropFirst($0).prefix(2), radix: 16)!
    })
}

private func testTinyASRGunzip() throws {
    // `printf abc | gzip -n`, and `gzip` of a file named named.txt (stores the name).
    let plain = hex("1f8b08000000000000034b4c4a0600c241243503000000")
    let named = hex("1f8b08084c7b346b00036e616d65642e747874004b4c4a0600c241243503000000")
    for archive in [plain, named] {
        let text = try TinyASRModelDownloader.gunzip(archive)
        assert(text == Data("abc".utf8), "\(Array(text))")
    }
    for damaged in [Data(), Data("abc".utf8), plain.prefix(12), named.prefix(14)] {
        assert((try? TinyASRModelDownloader.gunzip(Data(damaged))) == nil, "\(damaged.count) bytes are not gzip")
    }
    print("✔ TinyASR gzipped models unpack")
}

private func testTinyASRDownloader() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tinyasr-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    // SHA-256 of "abc" and of "".
    let files = [
        TinyASRModelFile(name: "a", sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
        TinyASRModelFile(name: "b", sha256: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
    ]
    let config = TinyASRConfig(
        variant: TinyASRVariant(id: "v", displayName: "", approximateSize: "", supportedLanguages: ["id"], files: files),
        modelDirectory: directory
    )
    let requested = LockedBox<[String]>([])
    let fetch: TinyASRModelDownloader.Fetcher = { url in
        requested.withLock { $0.append(url.lastPathComponent) }
        return url.lastPathComponent == "a" ? Data("abc".utf8) : Data()
    }
    assert(TinyASRModelDownloader.modelStatus(config: config) == .missing)
    try await TinyASRModelDownloader.ensureModelDownloaded(config: config, fetcher: fetch)
    assert(TinyASRModelDownloader.modelStatus(config: config) == .ready)
    try await TinyASRModelDownloader.ensureModelDownloaded(config: config, fetcher: fetch)
    assert(requested.value == ["a", "b"], "Verified files must not download again")

    try Data("bad".utf8).write(to: directory.appendingPathComponent("a"))
    assert(TinyASRModelDownloader.modelStatus(config: config) == .invalid)
    do {
        try await TinyASRModelDownloader.ensureModelDownloaded(config: config) { _ in Data("evil".utf8) }
        assertionFailure("A wrong checksum must fail")
    } catch let error as TinyASRError {
        assert(error == .checksumMismatch(file: "a"))
    }
    try await TinyASRModelDownloader.ensureModelDownloaded(config: config, fetcher: fetch)
    assert(requested.value == ["a", "b", "a"], "Only the damaged file is repaired")
    print("✔ TinyASR model files are verified and repaired")
}

private func testTinyASRBatch() async throws {
    let runtime = FakeTinyASRRuntime(pieces: [words("Selamat", "pagi", "semuanya,"), words("hari", "ini...")])
    let engine = TinyASREngine(
        config: TinyASRConfig(keywords: ["Kanso", "Amal"]), actor: TinyASRActor { _ in runtime }
    )
    let result = try await engine.transcribe(audioData: Data(repeating: 0, count: 200), language: "en", prompt: "x")
    // The "..." TinyASR puts on a recording cut off mid-sentence is dropped.
    assert(result.text == "Selamat pagi semuanya, hari ini", result.text)
    assert(result.engineIdentifier == "tinyasr.id-ms" && result.language == "id")
    _ = try await engine.transcribe(audioData: Data(repeating: 0, count: 200), language: "MS", prompt: nil)
    let asked = runtime.requests.value
    assert(asked.map(\.language) == ["id", "ms"], "An unsupported language keeps the configured one")
    assert(asked[0].keywords == "Kanso, Amal" && asked[0].samples == 100)
    do {
        _ = try await engine.transcribe(audioData: Data(), language: nil, prompt: nil)
        assertionFailure("Empty audio must fail")
    } catch let error as STTError {
        assert(error == .emptyAudioData)
    }
    let silent = TinyASREngine(actor: TinyASRActor { _ in FakeTinyASRRuntime() })
    let nothing = try await silent.transcribe(audioData: Data(repeating: 0, count: 200), language: nil, prompt: nil)
    assert(nothing.text.isEmpty)
    print("✔ TinyASR batch transcription verified")
}

private func testTinyASRActorSharesAndReplacesModels() async throws {
    let loads = LockedBox<[String]>([])
    let failNext = LockedBox(true)
    let runtime = FakeTinyASRRuntime()
    let actor = TinyASRActor { config in
        loads.withLock { $0.append(config.variant.id) }
        try await Task.sleep(nanoseconds: 5_000_000)
        if failNext.withLock({ let fail = $0; $0 = false; return fail }) { throw TinyASRError.nativeError("once") }
        return runtime
    }
    let audio = Data(repeating: 0, count: 64)
    func transcribe(_ variant: TinyASRVariant, _ language: String? = nil, _ keywords: [String] = []) async throws {
        let config = TinyASRConfig(variant: variant, language: language, keywords: keywords)
        _ = try await TinyASREngine(config: config, actor: actor).transcribe(audioData: audio, language: nil, prompt: nil)
    }
    do {
        try await transcribe(.indonesian)
        assertionFailure("A failed load must surface")
    } catch let error as TinyASRError {
        assert(error == .nativeError("once"))
    }
    loads.withLock { $0 = [] }
    try await withThrowingTaskGroup(of: Void.self) { group in
        for i in 0..<8 { group.addTask { try await transcribe(.indonesian, i.isMultiple(of: 2) ? "ms" : "id", ["k\(i)"]) } }
        try await group.waitForAll()
    }
    assert(loads.value == ["id-ms"], "Concurrent callers share one load; language and keywords never reload: \(loads.value)")
    try await withThrowingTaskGroup(of: Void.self) { group in
        for variant in [TinyASRVariant.english, .indonesian, .english, .indonesian] {
            group.addTask { try await transcribe(variant) }
        }
        try await group.waitForAll()
    }
    assert(loads.value.count <= 5, "Competing variants must not keep reloading: \(loads.value)")
    print("✔ TinyASR shares loads, retries failures and switches variants")
}

private func testTinyASRLiveSession() async throws {
    let stream = FakeTinyASRStream(
        pushes: [
            "[\(partial()),\(partial(words("Selamat"), tail: words("malam.")))]",
            "[]",
            "[\(commit(words("Selamat", "pagi."))),\(partial()),\(partial(words("Saya.")))]",
            #"[{"type":"eou","at":3.1,"p":0.2},\#(commit(words("Saya", "akan"))),\#(commit(words("datang.")))]"#,
        ],
        finish: "[\(commit(words("besok", "sore..."))),\(partial())]"
    )
    let runtime = FakeTinyASRRuntime(stream: stream)
    let engine = TinyASREngine(config: TinyASRConfig(keywords: ["Kanso"]), actor: TinyASRActor { _ in runtime })
    let session = try await engine.makeLiveStreamSession(language: "ms")
    assert(runtime.requests.value.map(\.language) == ["ms"] && runtime.requests.value[0].keywords == "Kanso")

    var steps: [LiveStreamStep] = []
    for _ in 0..<4 { steps.append(try await session.process(chunk: [Float](repeating: 0, count: 16_000))) }
    assert(stream.calls.value == [16_000, 16_000, 16_000, 16_000])
    assert(steps.map(\.committedDelta) == ["", "", "Selamat pagi.", "Saya akan datang."], "\(steps)")
    assert(
        steps.map(\.pendingText) == ["Selamat malam.", "Selamat malam.", "Saya.", ""],
        "A push without news keeps the pending text; a commit replaces it: \(steps.map(\.pendingText))"
    )
    let final = try await session.stop()
    assert(final == LiveStreamStep(committedDelta: "besok sore", pendingText: "", language: "ms"), "\(final)")
    let again = try await session.stop()
    let after = try await session.process(chunk: [0])
    assert(again == .empty && after == .empty && stream.finishes.value == 1, "Stop is idempotent")

    let broken = TinyASREngine(actor: TinyASRActor { _ in
        FakeTinyASRRuntime(stream: FakeTinyASRStream(pushes: ["not json"]))
    })
    let brokenSession = try await broken.makeLiveStreamSession(language: nil)
    do {
        _ = try await brokenSession.process(chunk: [0])
        assertionFailure("Unreadable output must surface")
    } catch let error as TinyASRError {
        assert(error == .nativeError("unreadable output"))
    }
    print("✔ TinyASR live session commits sentences once")
}

/// Real library and models; opt in with KANSO_TINYASR_SMOKE_WAV (docs/providers.md).
private func testTinyASRNativeSmoke() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let path = environment["KANSO_TINYASR_SMOKE_WAV"] else { return }
    let audio = try Data(contentsOf: URL(fileURLWithPath: path))
    let samples = try AudioDataParser.extractFloatSamples(from: audio)
    var config = TinyASRConfig(
        variant: .variant(forID: environment["KANSO_TINYASR_VARIANT"]), keywords: ["Kanso"]
    )
    if let directory = environment["KANSO_TINYASR_MODEL_DIR"] { config.modelDirectory = URL(fileURLWithPath: directory) }
    let engine = TinyASREngine(config: config)
    let batch = try await engine.transcribe(audioData: audio, language: nil, prompt: nil)
    assert(!batch.text.isEmpty, "The recording must contain speech")
    let session = try await engine.makeLiveStreamSession(language: nil)
    var live = "", sawPending = false
    for start in stride(from: 0, to: samples.count, by: 16_000) {
        let step = try await session.process(chunk: Array(samples[start..<min(start + 16_000, samples.count)]))
        live = DictationCoordinator.joinedTranscript(live, step.committedDelta)
        sawPending = sawPending || !step.pendingText.isEmpty
    }
    live = DictationCoordinator.joinedTranscript(live, try await session.stop().committedDelta)
    assert(!live.isEmpty && sawPending, "Live must preview and commit")
    print("✔ TinyASR \(config.variant.id) native, batch \(String(format: "%.2f", batch.durationSeconds))s: \(batch.text) | live: \(live)")
}
