import CSherpaOnnx
import Foundation
import KansoCore

/// The spacewave streaming Zipformer2 candidate (#79). It has no engine in the
/// app, so the benchmark drives sherpa-onnx itself.
final class StreamingZipformer {
    private static let name = "iter-100000-avg-15-chunk-32-left-256.int8.onnx"
    private static let revision = "4e5a13cbe3e9cd4e3775447d86178ef51759096f"
    private static let files = [
        ("encoder-\(name)", "3a6f85f5d199ad0d495562988af017a75d4ae81b51126db240d959b065d6eaad"),
        ("decoder-\(name)", "6544848ca80b557ec3c8569169522dc6243b5bc9b296ea73791728510caacb4a"),
        ("joiner-\(name)", "4b89d96292460a92dedcb39e0b17904f10dbad335a8ab11015e567b4864102e0"),
        ("tokens.txt", "f0b6f5bf602d96f60d79bb17192c51eeffb6189250f132b1dfdf72b130d66968"),
    ]

    private typealias Create = @convention(c) (UnsafePointer<SherpaOnnxOnlineRecognizerConfig>) -> OpaquePointer?
    private typealias CreateStream = @convention(c) (OpaquePointer) -> OpaquePointer?
    private typealias Accept = @convention(c) (OpaquePointer, Int32, UnsafePointer<Float>, Int32) -> Void
    private typealias OnStream = @convention(c) (OpaquePointer) -> Void
    private typealias IsReady = @convention(c) (OpaquePointer, OpaquePointer) -> Int32
    private typealias Decode = @convention(c) (OpaquePointer, OpaquePointer) -> Void
    private typealias Result = @convention(c) (OpaquePointer, OpaquePointer) -> UnsafePointer<SherpaOnnxOnlineRecognizerResult>?
    private typealias DestroyResult = @convention(c) (UnsafePointer<SherpaOnnxOnlineRecognizerResult>) -> Void

    private let library: UnsafeMutableRawPointer
    private let recognizer: OpaquePointer

    static func download(to directory: URL) async throws {
        let variant = PeelListenVariant(
            id: "spacewave", displayName: "", approximateSize: "",
            files: files.map { PeelListenModelFile(path: $0.0, sha256: $0.1) }
        )
        // Same verified downloader as the app, pointed at this repository.
        try await PeelListenModelDownloader.ensureModelDownloaded(
            config: PeelListenConfig(variant: variant, modelDirectory: directory)
        ) { url in
            let source = URL(string: "https://huggingface.co/spacewave/sherpa-onnx-streaming-zipformer2-id/resolve/\(revision)/\(url.lastPathComponent)")!
            let (data, response) = try await URLSession.shared.data(from: source)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure("download failed: \(source)") }
            return data
        }
    }

    init(directory: URL) throws {
        guard let library = dlopen(".build/sherpa-onnx/lib/libsherpa-onnx-c-api.dylib", RTLD_NOW) else {
            throw Failure("run scripts/fetch-sherpa-onnx.sh first, and start the benchmark from the repo root")
        }
        self.library = library
        var strings: [UnsafeMutablePointer<CChar>] = []
        defer { strings.forEach { free($0) } }
        func string(_ value: String) -> UnsafePointer<CChar> {
            strings.append(strdup(value))
            return UnsafePointer(strings.last!)
        }
        func path(_ file: String) -> UnsafePointer<CChar> { string(directory.appendingPathComponent(file).path) }
        var config = SherpaOnnxOnlineRecognizerConfig()
        config.feat_config.sample_rate = 16_000
        config.feat_config.feature_dim = 80
        config.model_config.transducer.encoder = path("encoder-\(Self.name)")
        config.model_config.transducer.decoder = path("decoder-\(Self.name)")
        config.model_config.transducer.joiner = path("joiner-\(Self.name)")
        config.model_config.tokens = path("tokens.txt")
        config.model_config.num_threads = 3
        config.model_config.provider = string("cpu")
        config.decoding_method = string("greedy_search") // As on the model card.
        let create: Create = Self.symbol(library, "SherpaOnnxCreateOnlineRecognizer")
        guard let recognizer = create(&config) else { throw Failure("the spacewave model could not be loaded") }
        self.recognizer = recognizer
    }

    func transcribe(_ samples: [Float]) throws -> String {
        let createStream: CreateStream = Self.symbol(library, "SherpaOnnxCreateOnlineStream")
        let accept: Accept = Self.symbol(library, "SherpaOnnxOnlineStreamAcceptWaveform")
        let finish: OnStream = Self.symbol(library, "SherpaOnnxOnlineStreamInputFinished")
        let isReady: IsReady = Self.symbol(library, "SherpaOnnxIsOnlineStreamReady")
        let decode: Decode = Self.symbol(library, "SherpaOnnxDecodeOnlineStream")
        let getResult: Result = Self.symbol(library, "SherpaOnnxGetOnlineStreamResult")
        let destroyResult: DestroyResult = Self.symbol(library, "SherpaOnnxDestroyOnlineRecognizerResult")
        let destroyStream: OnStream = Self.symbol(library, "SherpaOnnxDestroyOnlineStream")

        guard let stream = createStream(recognizer) else { throw Failure("no spacewave stream") }
        defer { destroyStream(stream) }
        // Trailing silence pushes the last words out of the model's lookahead.
        let padded = samples + [Float](repeating: 0, count: 12_800)
        accept(stream, 16_000, padded, Int32(padded.count))
        finish(stream)
        while isReady(recognizer, stream) != 0 { decode(recognizer, stream) }
        guard let result = getResult(recognizer, stream) else { throw Failure("no spacewave result") }
        defer { destroyResult(result) }
        return result.pointee.text.map { String(cString: $0) } ?? ""
    }

    private static func symbol<T>(_ library: UnsafeMutableRawPointer, _ name: String) -> T {
        unsafeBitCast(dlsym(library, name)!, to: T.self)
    }
}
