import Foundation

public enum TinyASRError: LocalizedError, Sendable, Equatable {
    case runtimeUnavailable(String)
    case downloadFailed(String)
    case checksumMismatch(file: String)
    case nativeError(String)

    public var errorDescription: String? {
        switch self {
        case .runtimeUnavailable(let reason): return "The TinyASR library could not be loaded: \(reason)"
        case .downloadFailed(let reason): return "Failed to download the TinyASR model: \(reason)"
        case .checksumMismatch(let file): return "TinyASR model checksum mismatch for \(file)."
        case .nativeError(let reason): return "TinyASR engine error: \(reason)"
        }
    }
}

/// One gzipped file of the model repository, pinned by hash.
public struct TinyASRModelFile: Sendable, Equatable {
    public let name: String
    public let sha256: String

    public init(name: String, sha256: String) {
        self.name = name
        self.sha256 = sha256
    }
}

/// A TinyASR language pack. One model serves several languages, but each
/// recognition takes exactly one: TinyASR never guesses it.
public struct TinyASRVariant: Sendable, Equatable, Identifiable {
    /// Also the model's file name in the repository.
    public let id: String
    public let displayName: String
    public let approximateSize: String
    /// The first is used when no supported language is chosen.
    public let supportedLanguages: [String]
    /// The recognizer, then the voice detector.
    public let files: [TinyASRModelFile]

    public init(
        id: String, displayName: String, approximateSize: String,
        supportedLanguages: [String], files: [TinyASRModelFile]
    ) {
        self.id = id
        self.displayName = displayName
        self.approximateSize = approximateSize
        self.supportedLanguages = supportedLanguages
        self.files = files
    }

    /// Needed by every variant and stored once.
    private static let voiceDetector = TinyASRModelFile(
        name: "silero_vad.onnx.gz", sha256: "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13"
    )

    public static let indonesian = TinyASRVariant(
        id: "id-ms",
        displayName: "Indonesian / Malay",
        approximateSize: "33 MB",
        supportedLanguages: ["id", "ms"],
        files: [
            TinyASRModelFile(name: "id-ms.tzf.gz", sha256: "5f4dc3a9a59b4ffbac3dfcef3cbd487c1859cb3967f38c1400e7a85230ae7eac"),
            voiceDetector,
        ]
    )

    public static let english = TinyASRVariant(
        id: "en-es-it-pt",
        displayName: "English / Spanish / Italian / Portuguese",
        approximateSize: "34 MB",
        supportedLanguages: ["en", "es", "it", "pt"],
        files: [
            TinyASRModelFile(name: "en-es-it-pt.tzf.gz", sha256: "7f2dcfcf16abd076769291aff538afa48ae08697c1ec69b90c7b9896f28b2e20"),
            voiceDetector,
        ]
    )

    public static let allCases = [indonesian, english]

    /// Resolves a stored variant ID, falling back to the default.
    public static func variant(forID id: String?) -> TinyASRVariant {
        allCases.first { $0.id == id } ?? .indonesian
    }
}

/// Configuration for the local TinyASR model.
public struct TinyASRConfig: Sendable, Equatable {
    public var variant: TinyASRVariant
    /// Always one of `variant.supportedLanguages`.
    public var language: String
    /// Names and terms to favour while decoding.
    public var keywords: [String]
    public var modelDirectory: URL

    public init(
        variant: TinyASRVariant = .indonesian,
        language: String? = nil,
        keywords: [String] = [],
        modelDirectory: URL = WhisperKitConfig.defaultDownloadBase
            .appendingPathComponent("tinyasr", isDirectory: true)
    ) {
        self.variant = variant
        self.language = variant.supportedLanguages[0]
        self.keywords = keywords
        self.modelDirectory = modelDirectory
        self.language = resolvedLanguage(language)
    }

    /// `code` if this model has it, otherwise the configured language.
    func resolvedLanguage(_ code: String?) -> String {
        let code = code?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return code.flatMap { variant.supportedLanguages.contains($0) ? $0 : nil } ?? language
    }
}

/// Downloads the pinned model files on first use. They stay gzipped on disk.
public enum TinyASRModelDownloader {
    public typealias Fetcher = @Sendable (URL) async throws -> Data

    public enum ModelStatus: Sendable, Equatable {
        case ready, missing, invalid
    }

    private static let baseURL = URL(
        string: "https://huggingface.co/TelegramMessenger/TinyASR/resolve/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239/models"
    )!

    /// Fetches whatever is missing or damaged; verified files are kept.
    public static func ensureModelDownloaded(config: TinyASRConfig, fetcher: Fetcher? = nil) async throws {
        let fetch = fetcher ?? defaultFetcher
        for file in config.variant.files where status(of: file, in: config) != .ready {
            do {
                let data = try await fetch(baseURL.appendingPathComponent(file.name))
                guard WhistleModelDownloader.sha256Hex(data) == file.sha256 else {
                    throw TinyASRError.checksumMismatch(file: file.name)
                }
                try FileManager.default.createDirectory(at: config.modelDirectory, withIntermediateDirectories: true)
                try data.write(to: config.modelDirectory.appendingPathComponent(file.name), options: .atomic)
            } catch let error as TinyASRError {
                throw error
            } catch {
                throw TinyASRError.downloadFailed(error.localizedDescription)
            }
        }
    }

    public static func modelStatus(config: TinyASRConfig) -> ModelStatus {
        let statuses = config.variant.files.map { status(of: $0, in: config) }
        if statuses.contains(.invalid) { return .invalid }
        return statuses.contains(.missing) ? .missing : .ready
    }

    /// Foundation only inflates raw DEFLATE, so the gzip header and trailer are
    /// stepped over here (RFC 1952). Integrity is checked by the SHA-256.
    public static func gunzip(_ data: Data) throws -> Data {
        let bytes = [UInt8](data.prefix(1024))
        let damaged = TinyASRError.nativeError("A model file is not valid gzip.")
        guard bytes.count >= 10, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else { throw damaged }
        let flags = bytes[3]
        var start = 10
        if flags & 0x04 != 0 { // extra field
            guard start + 2 <= bytes.count else { throw damaged }
            start += 2 + Int(bytes[start]) + Int(bytes[start + 1]) << 8
        }
        for flag: UInt8 in [0x08, 0x10] where flags & flag != 0 { // name, comment
            guard start < bytes.count, let end = bytes[start...].firstIndex(of: 0) else { throw damaged }
            start = end + 1
        }
        if flags & 0x02 != 0 { start += 2 } // header checksum
        guard data.count > start + 8 else { throw damaged }
        let deflated = data.dropFirst(start).dropLast(8)
        return try (Data(deflated) as NSData).decompressed(using: .zlib) as Data
    }

    private static func status(of file: TinyASRModelFile, in config: TinyASRConfig) -> ModelStatus {
        let url = config.modelDirectory.appendingPathComponent(file.name)
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return .invalid }
        return WhistleModelDownloader.sha256Hex(data) == file.sha256 ? .ready : .invalid
    }

    private static let defaultFetcher: Fetcher = { url in
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw TinyASRError.downloadFailed("HTTP \(http.statusCode)")
        }
        return data
    }
}

/// A loaded model. Results are TinyASR's JSON. Calls are synchronous and made
/// by one owner at a time.
public protocol TinyASRRuntime: Sendable {
    /// One array of words per piece of a finished recording.
    func transcribe(_ samples: [Float], language: String, keywords: String) throws -> [String]
    func makeSession(language: String, keywords: String) throws -> any TinyASRStream
}

/// One live recognition. Both calls return a JSON array of events.
public protocol TinyASRStream: Sendable {
    func push(_ samples: [Float]) throws -> String
    /// Commits what is left. Nothing may be pushed afterwards.
    func finish() throws -> String
}

/// Reads TinyASR's JSON.
enum TinyASROutput {
    struct Word: Decodable { let text: String }
    /// "commit" carries `words`, "partial" carries `open` and `tail`.
    struct Event: Decodable {
        let type: String
        let words: [Word]?
        let open: [Word]?
        let tail: [Word]?
    }

    static func decode<T: Decodable>(_ type: T.Type, from json: String) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: Data(json.utf8))
        } catch {
            throw TinyASRError.nativeError("unreadable output")
        }
    }

    static func text(_ words: [Word]) -> String {
        words.map(\.text).joined(separator: " ")
    }

    /// TinyASR ends a recording that stops mid-sentence with "...", which
    /// releasing the trigger would otherwise paste.
    static func closed(_ text: String) -> String {
        text.hasSuffix("...") ? String(text.dropLast(3)) : text
    }
}

/// Owns the loaded model. Native calls never suspend, so the actor alone keeps
/// them from overlapping.
public actor TinyASRActor {
    public typealias RuntimeLoader = @Sendable (TinyASRConfig) async throws -> any TinyASRRuntime

    private struct Loading {
        let id = UUID()
        let key: TinyASRConfig
        let task: Task<any TinyASRRuntime, Error>
    }

    private let loader: RuntimeLoader
    private var loaded: (key: TinyASRConfig, runtime: any TinyASRRuntime)?
    private var loading: Loading?

    public init(loader: RuntimeLoader? = nil) {
        self.loader = loader ?? { config in
            try await TinyASRModelDownloader.ensureModelDownloaded(config: config)
            return try NativeTinyASRRuntime(config: config)
        }
    }

    /// The model for `config`, loading it if another variant (or none) is
    /// loaded. Concurrent callers share one load.
    func runtime(for config: TinyASRConfig) async throws -> any TinyASRRuntime {
        // Language and keywords are passed per call, so they never force a reload.
        let key = TinyASRConfig(variant: config.variant, modelDirectory: config.modelDirectory)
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

    private func finish(_ load: Loading, _ result: Result<any TinyASRRuntime, Error>) {
        guard loading?.id == load.id else { return }
        loading = nil
        if case .success(let runtime) = result { loaded = (load.key, runtime) }
    }

    func transcribe(_ samples: [Float], language: String, config: TinyASRConfig) async throws -> String {
        let runtime = try await runtime(for: config)
        let pieces = try runtime.transcribe(
            samples, language: language, keywords: config.keywords.joined(separator: ", ")
        )
        let words = try pieces.flatMap { try TinyASROutput.decode([TinyASROutput.Word].self, from: $0) }
        return TinyASROutput.closed(TinyASROutput.text(words))
    }

    func makeSession(language: String, config: TinyASRConfig) async throws -> any TinyASRStream {
        try await runtime(for: config).makeSession(
            language: language, keywords: config.keywords.joined(separator: ", ")
        )
    }

    func push(_ samples: [Float], to stream: any TinyASRStream) throws -> [TinyASROutput.Event] {
        try TinyASROutput.decode([TinyASROutput.Event].self, from: stream.push(samples))
    }

    func finish(_ stream: any TinyASRStream) throws -> [TinyASROutput.Event] {
        try TinyASROutput.decode([TinyASROutput.Event].self, from: stream.finish())
    }
}

/// Live dictation: a sentence is committed once TinyASR hears that it is over;
/// until then its words are pending and may still change.
actor TinyASRLiveSession: LiveStreamSession {
    private let owner: TinyASRActor
    private let stream: any TinyASRStream
    private let language: String
    private var pending = ""
    private var stopped = false

    init(owner: TinyASRActor, stream: any TinyASRStream, language: String) {
        self.owner = owner
        self.stream = stream
        self.language = language
    }

    func process(chunk: [Float]) async throws -> LiveStreamStep {
        guard !stopped else { return .empty }
        let committed = read(try await owner.push(chunk, to: stream))
        return LiveStreamStep(committedDelta: committed, pendingText: pending, language: language)
    }

    func stop() async throws -> LiveStreamStep {
        guard !stopped else { return .empty }
        stopped = true
        let committed = read(try await owner.finish(stream))
        return LiveStreamStep(committedDelta: TinyASROutput.closed(committed), pendingText: "", language: language)
    }

    /// The newly committed text; updates `pending` along the way.
    private func read(_ events: [TinyASROutput.Event]) -> String {
        var committed: [TinyASROutput.Word] = []
        for event in events {
            switch event.type {
            case "commit":
                committed += event.words ?? []
                pending = ""
            case "partial":
                pending = TinyASROutput.text((event.open ?? []) + (event.tail ?? []))
            default:
                break
            }
        }
        return TinyASROutput.text(committed)
    }
}

/// Local engine running TinyASR on the CPU. Audio never leaves the Mac; the
/// network is used only for the one-time model download.
public final class TinyASREngine: SpeechToTextEngine, LiveStreamingEngine, Sendable {
    public var identifier: String { "tinyasr.\(config.variant.id)" }
    public var displayName: String { "Local TinyASR (\(config.variant.displayName))" }
    public let isLocal = true
    public let config: TinyASRConfig
    private let actor: TinyASRActor

    /// Settings rebuilds the engine on every change; sharing the actor keeps
    /// the loaded model.
    private static let sharedActor = TinyASRActor()

    public init(config: TinyASRConfig = TinyASRConfig(), actor: TinyASRActor? = nil) {
        self.config = config
        self.actor = actor ?? Self.sharedActor
    }

    /// `prompt` is ignored: the model is biased by `config.keywords`.
    public func transcribe(audioData: Data, language: String?, prompt: String?) async throws -> TranscriptionResult {
        guard !audioData.isEmpty else { throw STTError.emptyAudioData }
        let samples = try AudioDataParser.extractFloatSamples(from: audioData)
        guard !samples.isEmpty else { throw STTError.emptyAudioData }
        let language = config.resolvedLanguage(language)
        let start = Date()
        let text = try await actor.transcribe(samples, language: language, config: config)
        return TranscriptionResult(
            text: text,
            durationSeconds: Date().timeIntervalSince(start),
            engineIdentifier: identifier,
            language: language,
            timestamp: Date()
        )
    }

    public func makeLiveStreamSession(language: String?) async throws -> any LiveStreamSession {
        let language = config.resolvedLanguage(language)
        let stream = try await actor.makeSession(language: language, config: config)
        return TinyASRLiveSession(owner: actor, stream: stream, language: language)
    }
}
