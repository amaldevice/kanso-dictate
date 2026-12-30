import Foundation
import KansoCore

/// Decodes audio to a description of it, so tests see exactly what was sent:
/// every sample carries its own marker value.
private final class FakePeelRuntime: PeelListenRuntime, @unchecked Sendable {
    let segments: [Range<Int>]
    let calls = LockedBox<[(first: Float, count: Int, hotwords: String)]>([])
    private let active = LockedBox(0)

    init(segments: [Range<Int>] = []) { self.segments = segments }

    func decode(_ samples: [Float], hotwords: String) throws -> String {
        assert(active.withLock { $0 += 1; return $0 } == 1, "Native decodes must never overlap")
        defer { active.withLock { $0 -= 1 } }
        calls.withLock { $0.append((samples.first ?? -1, samples.count, hotwords)) }
        Thread.sleep(forTimeInterval: 0.001)
        return "from<cap> \(Int(samples.first ?? -1))<.>"
    }

    func makeVoiceDetector() throws -> any PeelVoiceDetector { FakeDetector(segments: segments) }
}

/// Reports scripted utterances: speech while inside one, finished at its end.
private final class FakeDetector: PeelVoiceDetector, @unchecked Sendable {
    private var upcoming: [Range<Int>]
    private var position = 0
    private var flushed = false

    init(segments: [Range<Int>]) { upcoming = segments }

    var isSpeech: Bool { !flushed && upcoming.first.map { $0.lowerBound < position } ?? false }
    func accept(_ samples: [Float]) { position += samples.count }
    func flush() { flushed = true }
    func nextSegment() -> Range<Int>? {
        guard let first = upcoming.first, first.lowerBound < position,
              flushed || first.upperBound <= position else { return nil }
        upcoming.removeFirst()
        return first.lowerBound..<min(first.upperBound, position)
    }
}

private let second = PeelListenAudio.sampleRate

private func ramp(_ range: Range<Int>) -> [Float] { range.map(Float.init) }

func runPeelListenTests() async throws {
    testTidy()
    testPieces()
    testHotwordsAndVariants()
    try await testDownloader()
    try await testBatch()
    try await testActorSharesAndReplacesModels()
    try await testLiveSession()
    try await testNativeSmoke()
}

private func testTidy() {
    for (raw, want) in [
        ("how<cap> many liters are there in fifty three tablespoons<?>", "How many liters are there in fifty three tablespoons?"),
        ("hey <cap> peel <cap> <,>", "Hey Peel,"),
        ("nasa<upp> isn't<cap> here<.>", "NASA Isn't here."),
        ("<cap> <.> a <unk> b", "a b"),
        ("'tis<cap>", "'Tis"),
        ("", ""),
    ] {
        assert(PeelListenAudio.tidy(raw) == want, "tidy(\(raw)) = \(PeelListenAudio.tidy(raw))")
    }
    print("✔ Peel Listen marks become punctuation and capitals")
}

private func testPieces() {
    assert(PeelListenAudio.pieces([]).isEmpty)
    let short = [Float](repeating: 1, count: 25 * second)
    assert(PeelListenAudio.pieces(short).count == 1, "25 seconds fit in one piece")

    var long = [Float](repeating: 1, count: 70 * second)
    for i in (18 * second)..<(19 * second) { long[i] = 0 }
    let pieces = PeelListenAudio.pieces(long)
    assert(Array(pieces.joined()) == long, "Cutting must not lose or repeat samples")
    assert(pieces.allSatisfy { $0.count <= 25 * second }, "No piece may exceed 25 seconds")
    assert((18 * second...19 * second).contains(pieces[0].count), "The cut must land in the silence")
    print("✔ Peel Listen cuts long audio in silence without losing samples")
}

private func testHotwordsAndVariants() {
    let config = PeelListenConfig(keywords: ["Bob Seger", "  K8s/é ", "O'Brien", "123"])
    assert(config.hotwords == "bob seger/k s/o'brien", config.hotwords)
    assert(PeelListenVariant.variant(forID: nil) == .accurate)
    assert(PeelListenVariant.variant(forID: "gone") == .accurate)
    assert(PeelListenVariant.variant(forID: "46mb") == .compact)
    let weights = PeelListenVariant.allCases.map { Set($0.files.map(\.path).filter { $0.contains("/") }) }
    assert(weights[0].isDisjoint(with: weights[1]), "Variants must not share weight files")

    let suite = "test.peel.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let secrets = InMemorySecretStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("peel", forKey: "stt_provider_mode")
    defaults.set("46mb", forKey: DictationCoordinator.peelModelVariantDefaultsKey)
    defaults.set("Kanso\n\n Amal ", forKey: DictationCoordinator.peelKeywordsDefaultsKey)
    let engine = DictationCoordinator.makeEngineFromPreferences(defaults: defaults, secrets: secrets) as? PeelListenEngine
    assert(engine?.config.variant == .compact && engine?.config.keywords == ["Kanso", "Amal"])
    assert(engine?.isLocal == true)
    print("✔ Peel Listen keywords, variants and preferences verified")
}

private func testDownloader() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("peel-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    // SHA-256 of "abc" and of "".
    let files = [
        PeelListenModelFile(path: "v/a", sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
        PeelListenModelFile(path: "b", sha256: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
    ]
    let config = PeelListenConfig(
        variant: PeelListenVariant(id: "v", displayName: "", approximateSize: "", files: files),
        modelDirectory: directory
    )
    let requested = LockedBox<[String]>([])
    let fetch: PeelListenModelDownloader.Fetcher = { url in
        requested.withLock { $0.append(url.lastPathComponent) }
        return url.lastPathComponent == "a" ? Data("abc".utf8) : Data()
    }
    assert(PeelListenModelDownloader.modelStatus(config: config) == .missing)
    try await PeelListenModelDownloader.ensureModelDownloaded(config: config, fetcher: fetch)
    assert(PeelListenModelDownloader.modelStatus(config: config) == .ready)
    try await PeelListenModelDownloader.ensureModelDownloaded(config: config, fetcher: fetch)
    assert(requested.value == ["a", "b"], "Verified files must not download again")

    try Data("bad".utf8).write(to: directory.appendingPathComponent("v/a"))
    assert(PeelListenModelDownloader.modelStatus(config: config) == .invalid)
    do {
        try await PeelListenModelDownloader.ensureModelDownloaded(config: config) { _ in Data("evil".utf8) }
        assertionFailure("A wrong checksum must fail")
    } catch let error as PeelListenError {
        assert(error == .checksumMismatch(file: "v/a"))
    }
    try await PeelListenModelDownloader.ensureModelDownloaded(config: config, fetcher: fetch)
    assert(requested.value == ["a", "b", "a"], "Only the damaged file is repaired")
    print("✔ Peel Listen model files are verified and repaired")
}

private func testBatch() async throws {
    let runtime = FakePeelRuntime()
    let engine = PeelListenEngine(config: PeelListenConfig(keywords: ["Kanso"]), actor: PeelListenActor { _ in runtime })
    let result = try await engine.transcribe(audioData: Data(repeating: 0, count: 200), language: "id", prompt: "x")
    assert(result.text == "From 0.", result.text)
    assert(result.engineIdentifier == "peel-listen-1.71mb")
    assert(runtime.calls.value.map(\.count) == [second], "Short audio is padded to one second")
    assert(runtime.calls.value[0].hotwords == "kanso")
    do {
        _ = try await engine.transcribe(audioData: Data(), language: nil, prompt: nil)
        assertionFailure("Empty audio must fail")
    } catch let error as STTError {
        assert(error == .emptyAudioData)
    }
    print("✔ Peel Listen batch transcription verified")
}

private func testActorSharesAndReplacesModels() async throws {
    let loads = LockedBox<[String]>([])
    let failNext = LockedBox(true)
    let runtime = FakePeelRuntime()
    let actor = PeelListenActor { config in
        loads.withLock { $0.append(config.variant.id) }
        try await Task.sleep(nanoseconds: 5_000_000)
        if failNext.withLock({ let fail = $0; $0 = false; return fail }) { throw PeelListenError.nativeError("once") }
        return runtime
    }
    let audio = Data(repeating: 0, count: 64)
    func engine(_ variant: PeelListenVariant, _ keywords: [String] = []) -> PeelListenEngine {
        PeelListenEngine(config: PeelListenConfig(variant: variant, keywords: keywords), actor: actor)
    }
    do {
        _ = try await engine(.accurate).transcribe(audioData: audio, language: nil, prompt: nil)
        assertionFailure("A failed load must surface")
    } catch let error as PeelListenError {
        assert(error == .nativeError("once"))
    }
    loads.withLock { $0 = [] }
    try await withThrowingTaskGroup(of: Void.self) { group in
        for i in 0..<8 {
            group.addTask { _ = try await engine(.accurate, ["k\(i)"]).transcribe(audioData: audio, language: nil, prompt: nil) }
        }
        try await group.waitForAll()
    }
    assert(loads.value == ["71mb"], "Concurrent callers share one load; keywords never reload: \(loads.value)")
    try await withThrowingTaskGroup(of: Void.self) { group in
        for variant in [PeelListenVariant.compact, .accurate, .compact, .accurate] {
            group.addTask { _ = try await engine(variant).transcribe(audioData: audio, language: nil, prompt: nil) }
        }
        try await group.waitForAll()
    }
    assert(loads.value.count <= 5, "Competing variants must not keep reloading: \(loads.value)")
    print("✔ Peel Listen shares loads, retries failures and switches variants")
}

private func testLiveSession() async throws {
    // Speech at 1–3 s and 5–6.5 s; the recording stops at 7 s mid-pause.
    let runtime = FakePeelRuntime(segments: [second..<(3 * second), (5 * second)..<(20 * second)])
    let engine = PeelListenEngine(actor: PeelListenActor { _ in runtime })
    let session = try await engine.makeLiveStreamSession(language: nil)
    var steps: [LiveStreamStep] = []
    for i in 0..<7 { steps.append(try await session.process(chunk: ramp((i * second)..<((i + 1) * second)))) }
    assert(steps[0] == LiveStreamStep(committedDelta: "", pendingText: "", language: "en"), "Silence yields nothing")
    assert(steps[1].committedDelta.isEmpty && !steps[1].pendingText.isEmpty, "Speech in progress is only pending")
    assert(steps.map(\.committedDelta).filter { !$0.isEmpty } == ["From \(second - 8 * second / 10)."],
           "The first sentence commits once, with 0.8 s of lead-in: \(steps.map(\.committedDelta))")
    let final = try await session.stop()
    assert(final.committedDelta == "From \(5 * second - 8 * second / 10).", "Stop commits the rest: \(final)")
    assert(final.pendingText.isEmpty)
    let again = try await session.stop()
    assert(again == .empty, "Stop is idempotent")

    // Back-to-back utterances: the second must not reach into the first.
    let tight = FakePeelRuntime(segments: [0..<second, (second + 100)..<(2 * second)])
    let tightSession = try await PeelListenEngine(actor: PeelListenActor { _ in tight }).makeLiveStreamSession(language: nil)
    _ = try await tightSession.process(chunk: ramp(0..<(3 * second)))
    _ = try await tightSession.stop()
    let starts = tight.calls.value.map { Int($0.first) }
    assert(starts.count == 2 && starts[1] >= second, "Committed audio must not be transcribed twice: \(starts)")
    print("✔ Peel Listen live session commits sentences once")
}

/// Real runtime and weights; opt in with KANSO_PEEL_SMOKE_WAV (docs/providers.md).
private func testNativeSmoke() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let path = environment["KANSO_PEEL_SMOKE_WAV"] else { return }
    let audio = try Data(contentsOf: URL(fileURLWithPath: path))
    let samples = try AudioDataParser.extractFloatSamples(from: audio)
    for variant in PeelListenVariant.allCases {
        var config = PeelListenConfig(variant: variant, keywords: ["Kanso"])
        if let directory = environment["KANSO_PEEL_MODEL_DIR"] { config.modelDirectory = URL(fileURLWithPath: directory) }
        let engine = PeelListenEngine(config: config)
        let batch = try await engine.transcribe(audioData: audio, language: nil, prompt: nil)
        assert(!batch.text.isEmpty, "The recording must contain speech")
        let session = try await engine.makeLiveStreamSession(language: nil)
        var live = "", sawPending = false
        for start in stride(from: 0, to: samples.count, by: second) {
            let step = try await session.process(chunk: Array(samples[start..<min(start + second, samples.count)]))
            live = DictationCoordinator.joinedTranscript(live, step.committedDelta)
            sawPending = sawPending || !step.pendingText.isEmpty
        }
        live = DictationCoordinator.joinedTranscript(live, try await session.stop().committedDelta)
        assert(!live.isEmpty && sawPending, "Live must preview and commit")
        print("✔ Peel Listen \(variant.id) native, batch \(String(format: "%.2f", batch.durationSeconds))s: \(batch.text) | live: \(live)")
    }
}
