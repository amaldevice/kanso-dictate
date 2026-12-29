import Foundation

public enum PeelListenError: LocalizedError, Sendable, Equatable {
    case runtimeUnavailable(String)
    case downloadFailed(String)
    case checksumMismatch(file: String)
    case nativeError(String)

    public var errorDescription: String? {
        switch self {
        case .runtimeUnavailable(let reason):
            return "The sherpa-onnx runtime for Peel Listen could not be loaded: \(reason)"
        case .downloadFailed(let reason):
            return "Failed to download the Peel Listen model: \(reason)"
        case .checksumMismatch(let file):
            return "Peel Listen model checksum mismatch for \(file)."
        case .nativeError(let reason):
            return "Peel Listen engine error: \(reason)"
        }
    }
}

/// One file of the model repository, pinned by hash.
public struct PeelListenModelFile: Sendable, Equatable {
    /// Path in the repository, and below the local model directory.
    public let path: String
    public let sha256: String

    public init(path: String, sha256: String) {
        self.path = path
        self.sha256 = sha256
    }
}

public struct PeelListenVariant: Sendable, Equatable, Identifiable {
    /// Also the variant's folder in the model repository.
    public let id: String
    public let displayName: String
    public let approximateSize: String
    public let files: [PeelListenModelFile]

    public init(id: String, displayName: String, approximateSize: String, files: [PeelListenModelFile]) {
        self.id = id
        self.displayName = displayName
        self.approximateSize = approximateSize
        self.files = files
    }

    /// Needed by both variants and stored once.
    private static let sharedFiles = [
        PeelListenModelFile(path: "bpe.vocab", sha256: "61b1d1041920f2c48a351a62775aa03170a90dc1ba1ccbc5da600a8ea94863b1"),
        PeelListenModelFile(path: "low-memory.cfg", sha256: "bb0501c263af84372a9f859cea1e24ce53ed53961c05002de341c54c8b2520bd"),
        PeelListenModelFile(path: "silero_vad.onnx", sha256: "a35ebf52fd3ce5f1469b2a36158dba761bc47b973ea3382b3186ca15b1f5af28"),
    ]

    /// 8-bit weights: the model card recommends it unless size matters most.
    public static let accurate = PeelListenVariant(
        id: "71mb",
        displayName: "Accurate",
        approximateSize: "73 MB",
        files: [
            PeelListenModelFile(path: "71mb/encoder.int8.onnx", sha256: "1d4aebf88769c32a29b0c57a27b66cb6e857b2816a42543f44715a92bb903299"),
            PeelListenModelFile(path: "71mb/decoder.int8.onnx", sha256: "f563130651337cc46c051b1610feca10c546efe0831d4a9e4add25b896543baa"),
            PeelListenModelFile(path: "71mb/joiner.int8.onnx", sha256: "7aa80a0f34fc9892ced0786ca352e479462386dba265788535a198fa718b2cb7"),
            PeelListenModelFile(path: "71mb/tokens.txt", sha256: "a238b7a0fa67aa6be998ca13dd129d69c50639970583e32232dd149e5448210a"),
        ] + sharedFiles
    )

    /// 4-bit weights.
    public static let compact = PeelListenVariant(
        id: "46mb",
        displayName: "Compact",
        approximateSize: "48 MB",
        files: [
            PeelListenModelFile(path: "46mb/encoder.int8.onnx", sha256: "94665f39ec3bd5b4d25e01e2054250539d0ec85cf265872dc2a5ae8f68b8c9cd"),
            PeelListenModelFile(path: "46mb/decoder.int8.onnx", sha256: "f53683efaa6e639af378234700859c0d3066d7ed769ca6fab170282b6ed5215d"),
            PeelListenModelFile(path: "46mb/joiner.int8.onnx", sha256: "da05c1ba57f9959ff00f2460be7afda188c166d40380ffa6e7901536310c46ae"),
            PeelListenModelFile(path: "46mb/tokens.txt", sha256: "a238b7a0fa67aa6be998ca13dd129d69c50639970583e32232dd149e5448210a"),
        ] + sharedFiles
    )

    public static let allCases = [accurate, compact]

    /// Resolves a stored variant ID, falling back to the default.
    public static func variant(forID id: String?) -> PeelListenVariant {
        allCases.first { $0.id == id } ?? .accurate
    }
}

/// Configuration for the local, English-only Peel Listen 1 model.
public struct PeelListenConfig: Sendable, Equatable {
    public var variant: PeelListenVariant
    /// Names and terms to favour while decoding.
    public var keywords: [String]
    public var modelDirectory: URL

    public init(
        variant: PeelListenVariant = .accurate,
        keywords: [String] = [],
        modelDirectory: URL = WhisperKitConfig.defaultDownloadBase
            .appendingPathComponent("peel-listen-1", isDirectory: true)
    ) {
        self.variant = variant
        self.keywords = keywords
        self.modelDirectory = modelDirectory
    }

    /// Keywords as sherpa-onnx expects them: "/"-separated, and only the
    /// lowercase letters and apostrophes the model can spell.
    public var hotwords: String {
        keywords.map { keyword in
            String(keyword.lowercased().map { $0.isASCII && $0.isLetter || $0 == "'" ? $0 : " " })
                .split(separator: " ").joined(separator: " ")
        }
        .filter { !$0.isEmpty }
        .joined(separator: "/")
    }
}

/// Downloads the pinned model files on first use.
public enum PeelListenModelDownloader {
    public typealias Fetcher = @Sendable (URL) async throws -> Data

    public enum ModelStatus: Sendable, Equatable {
        case ready, missing, invalid
    }

    private static let baseURL = URL(
        string: "https://huggingface.co/BananaPeelLabs/peel-listen-1/resolve/53107e98fa259856a11193e615781767f2d0a968"
    )!

    /// Fetches whatever is missing or damaged; verified files are kept.
    public static func ensureModelDownloaded(config: PeelListenConfig, fetcher: Fetcher? = nil) async throws {
        let fetch = fetcher ?? defaultFetcher
        for file in config.variant.files where status(of: file, in: config) != .ready {
            do {
                let data = try await fetch(baseURL.appendingPathComponent(file.path))
                guard WhistleModelDownloader.sha256Hex(data) == file.sha256 else {
                    throw PeelListenError.checksumMismatch(file: file.path)
                }
                let target = config.modelDirectory.appendingPathComponent(file.path)
                try FileManager.default.createDirectory(
                    at: target.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try data.write(to: target, options: .atomic)
            } catch let error as PeelListenError {
                throw error
            } catch {
                throw PeelListenError.downloadFailed(error.localizedDescription)
            }
        }
    }

    public static func modelStatus(config: PeelListenConfig) -> ModelStatus {
        let statuses = config.variant.files.map { status(of: $0, in: config) }
        if statuses.contains(.invalid) { return .invalid }
        return statuses.contains(.missing) ? .missing : .ready
    }

    private static func status(of file: PeelListenModelFile, in config: PeelListenConfig) -> ModelStatus {
        let url = config.modelDirectory.appendingPathComponent(file.path)
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return .invalid }
        return WhistleModelDownloader.sha256Hex(data) == file.sha256 ? .ready : .invalid
    }

    private static let defaultFetcher: Fetcher = { url in
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw PeelListenError.downloadFailed("HTTP \(http.statusCode)")
        }
        return data
    }
}

public enum PeelListenAudio {
    public static let sampleRate = 16_000
    /// The voice detector misses the start of speech in longer pieces.
    static let detectorWindow = 512

    /// The model skips words past 30 seconds, so longer audio is cut at the
    /// quietest moment between 15 and 25 seconds. No sample is dropped.
    public static func pieces(_ samples: [Float]) -> [ArraySlice<Float>] {
        let shortest = 15 * sampleRate, longest = 25 * sampleRate, step = sampleRate / 5
        var rest = samples[...]
        var pieces: [ArraySlice<Float>] = []
        while rest.count > longest {
            let candidates = stride(from: rest.startIndex + shortest, to: rest.startIndex + longest - step, by: step / 2)
            let quietest = candidates.min { energy(rest[$0..<($0 + step)]) < energy(rest[$1..<($1 + step)]) }!
            let cut = quietest + step / 2
            pieces.append(rest[..<cut])
            rest = rest[cut...]
        }
        if !rest.isEmpty { pieces.append(rest) }
        return pieces
    }

    private static func energy(_ samples: ArraySlice<Float>) -> Float {
        samples.reduce(0) { $0 + $1 * $1 }
    }

    /// Turns the model's marks into text: "hey<cap> peel<cap><,>" → "Hey Peel,".
    public static func tidy(_ raw: String) -> String {
        var words: [String] = []
        let spaced = raw.replacingOccurrences(of: "<[^<> ]+>", with: " $0 ", options: .regularExpression)
        for token in spaced.split(whereSeparator: \.isWhitespace).map(String.init) {
            switch token {
            case "<unk>":
                continue
            case "<cap>", "<upp>", "<.>", "<,>", "<?>":
                guard var word = words.popLast() else { continue }
                if token == "<upp>" {
                    word = word.uppercased()
                } else if token != "<cap>" {
                    word.append(token.dropFirst().first!)
                } else if let letter = word.firstIndex(where: \.isLowercase) {
                    word.replaceSubrange(letter...letter, with: word[letter].uppercased())
                }
                words.append(word)
            default:
                words.append(token)
            }
        }
        return words.joined(separator: " ")
    }
}

/// A loaded model. Calls are synchronous and made by one owner at a time.
public protocol PeelListenRuntime: Sendable {
    /// Raw model output, marks included. `samples` hold 1 to 25 seconds.
    func decode(_ samples: [Float], hotwords: String) throws -> String
    func makeVoiceDetector() throws -> any PeelVoiceDetector
}

/// Finds speech in a stream. Positions count samples since the first `accept`.
public protocol PeelVoiceDetector: Sendable {
    var isSpeech: Bool { get }
    func accept(_ samples: [Float])
    /// Ends the utterance in progress, if any.
    func flush()
    /// Removes and returns the oldest finished utterance.
    func nextSegment() -> Range<Int>?
}

/// Owns the loaded model. Decoding never suspends, so the actor alone keeps
/// native calls from overlapping.
public actor PeelListenActor {
    public typealias RuntimeLoader = @Sendable (PeelListenConfig) async throws -> any PeelListenRuntime

    private struct Loading {
        let id = UUID()
        let key: PeelListenConfig
        let task: Task<any PeelListenRuntime, Error>
    }

    private let loader: RuntimeLoader
    private var loaded: (key: PeelListenConfig, runtime: any PeelListenRuntime)?
    private var loading: Loading?

    public init(loader: RuntimeLoader? = nil) {
        self.loader = loader ?? { config in
            try await PeelListenModelDownloader.ensureModelDownloaded(config: config)
            return try SherpaPeelRuntime(config: config)
        }
    }

    /// The model for `config`, loading it if another variant (or none) is
    /// loaded. Concurrent callers share one load.
    func runtime(for config: PeelListenConfig) async throws -> any PeelListenRuntime {
        var key = config
        key.keywords = [] // Passed per decode, so they never force a reload.
        while true {
            if let loaded, loaded.key == key { return loaded.runtime }
            guard let current = loading else { break }
            let result = await current.task.result
            finish(current, result)
            if current.key == key { return try result.get() }
        }
        loaded = nil // Freed before the next one loads.
        let loader = loader
        let load = Loading(key: key, task: Task { try await loader(key) })
        loading = load
        let result = await load.task.result
        finish(load, result)
        return try result.get()
    }

    private func finish(_ load: Loading, _ result: Result<any PeelListenRuntime, Error>) {
        guard loading?.id == load.id else { return }
        loading = nil
        if case .success(let runtime) = result { loaded = (load.key, runtime) }
    }

    func transcribe(_ samples: [Float], config: PeelListenConfig) async throws -> String {
        try transcribe(samples, hotwords: config.hotwords, runtime: await runtime(for: config))
    }

    func transcribe(_ samples: [Float], hotwords: String, runtime: any PeelListenRuntime) throws -> String {
        try PeelListenAudio.pieces(samples).map { piece in
            // The model needs at least one second of audio.
            let padding = max(0, PeelListenAudio.sampleRate - piece.count)
            let raw = try runtime.decode(Array(piece) + [Float](repeating: 0, count: padding), hotwords: hotwords)
            return PeelListenAudio.tidy(raw)
        }
        .filter { !$0.isEmpty }
        .joined(separator: " ")
    }
}

/// Live dictation with a model that cannot stream: the utterance in progress is
/// transcribed again on every chunk and shown as pending, then committed once
/// the speaker pauses. Follows `listen()` in the model's reference script.
actor PeelListenLiveSession: LiveStreamSession {
    /// Sound kept around an utterance; the detector notices a voice late.
    private static let before = 8 * PeelListenAudio.sampleRate / 10
    private static let after = 2 * PeelListenAudio.sampleRate / 10
    /// Longest time the detector needs to report a voice that has started.
    private static let detectionLag = 3 * PeelListenAudio.sampleRate / 10

    private let owner: PeelListenActor
    private let runtime: any PeelListenRuntime
    private let detector: any PeelVoiceDetector
    private let hotwords: String

    /// Audio not yet discarded; `recent[0]` is sample `recentStart`.
    private var recent: [Float] = []
    private var recentStart = 0
    private var committedEnd = 0
    private var speechStart: Int?
    private var stopped = false

    init(owner: PeelListenActor, runtime: any PeelListenRuntime, hotwords: String) throws {
        self.owner = owner
        self.runtime = runtime
        self.hotwords = hotwords
        detector = try runtime.makeVoiceDetector()
    }

    func process(chunk: [Float]) async throws -> LiveStreamStep {
        guard !stopped else { return .empty }
        var committed: [String] = []
        for start in stride(from: 0, to: chunk.count, by: PeelListenAudio.detectorWindow) {
            let window = Array(chunk[start..<min(start + PeelListenAudio.detectorWindow, chunk.count)])
            recent += window
            detector.accept(window)
            committed += try await finishedUtterances()
            if !detector.isSpeech {
                speechStart = nil
                discardSilence()
            } else if speechStart == nil {
                speechStart = max(0, position - Self.detectionLag)
            }
        }
        var pending = ""
        if let speechStart { pending = try await text(from: speechStart, to: position) }
        return LiveStreamStep(committedDelta: committed.joined(separator: " "), pendingText: pending, language: "en")
    }

    func stop() async throws -> LiveStreamStep {
        guard !stopped else { return .empty }
        stopped = true
        detector.flush()
        let committed = try await finishedUtterances()
        recent = []
        return LiveStreamStep(committedDelta: committed.joined(separator: " "), pendingText: "", language: "en")
    }

    private var position: Int { recentStart + recent.count }

    private func finishedUtterances() async throws -> [String] {
        var texts: [String] = []
        while let segment = detector.nextSegment() {
            let end = segment.upperBound + Self.after
            let text = try await text(from: segment.lowerBound, to: end)
            committedEnd = min(end, position)
            speechStart = nil
            if !text.isEmpty { texts.append(text) }
        }
        return texts
    }

    /// Never reaches back into audio that was already committed.
    private func text(from start: Int, to end: Int) async throws -> String {
        let lower = max(committedEnd, start - Self.before, recentStart) - recentStart
        let upper = min(end - recentStart, recent.count)
        guard lower < upper else { return "" }
        return try await owner.transcribe(Array(recent[lower..<upper]), hotwords: hotwords, runtime: runtime)
    }

    private func discardSilence() {
        let excess = recent.count - 2 * PeelListenAudio.sampleRate
        guard excess > 2 * PeelListenAudio.sampleRate else { return }
        recent.removeFirst(excess)
        recentStart += excess
    }
}

/// Local, English-only engine running Peel Listen 1 on the CPU. Audio never
/// leaves the Mac; the network is used only for the one-time model download.
public final class PeelListenEngine: SpeechToTextEngine, LiveStreamingEngine, Sendable {
    public var identifier: String { "peel-listen-1.\(config.variant.id)" }
    public var displayName: String { "Local Peel Listen 1 (\(config.variant.displayName))" }
    public let isLocal = true
    public let config: PeelListenConfig
    private let actor: PeelListenActor

    /// Settings rebuilds the engine on every change; sharing the actor keeps
    /// the loaded model.
    private static let sharedActor = PeelListenActor()

    public init(config: PeelListenConfig = PeelListenConfig(), actor: PeelListenActor? = nil) {
        self.config = config
        self.actor = actor ?? Self.sharedActor
    }

    /// `language` and `prompt` are ignored: the model only knows English and
    /// is biased by `config.keywords`.
    public func transcribe(audioData: Data, language: String?, prompt: String?) async throws -> TranscriptionResult {
        guard !audioData.isEmpty else { throw STTError.emptyAudioData }
        let samples = try AudioDataParser.extractFloatSamples(from: audioData)
        guard !samples.isEmpty else { throw STTError.emptyAudioData }
        let start = Date()
        let text = try await actor.transcribe(samples, config: config)
        return TranscriptionResult(
            text: text,
            durationSeconds: Date().timeIntervalSince(start),
            engineIdentifier: identifier,
            language: "en",
            timestamp: Date()
        )
    }

    public func makeLiveStreamSession(language: String?) async throws -> any LiveStreamSession {
        try PeelListenLiveSession(
            owner: actor, runtime: await actor.runtime(for: config), hotwords: config.hotwords
        )
    }
}
