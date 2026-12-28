import CSherpaOnnx
import Foundation

/// The sherpa-onnx C API, opened with `dlopen` on first use. Only Peel Listen
/// needs it, so other providers never pay for loading ONNX Runtime and the
/// package builds without the library present.
final class SherpaOnnxLibrary: @unchecked Sendable {
    typealias Recognizer = OpaquePointer
    typealias Stream = OpaquePointer
    typealias Detector = OpaquePointer

    let createRecognizer: @convention(c) (UnsafePointer<SherpaOnnxOfflineRecognizerConfig>) -> Recognizer?
    let destroyRecognizer: @convention(c) (Recognizer) -> Void
    let createStream: @convention(c) (Recognizer) -> Stream?
    let createStreamWithHotwords: @convention(c) (Recognizer, UnsafePointer<CChar>) -> Stream?
    let destroyStream: @convention(c) (Stream) -> Void
    let acceptWaveform: @convention(c) (Stream, Int32, UnsafePointer<Float>?, Int32) -> Void
    let decode: @convention(c) (Recognizer, Stream) -> Void
    let getResult: @convention(c) (Stream) -> UnsafePointer<SherpaOnnxOfflineRecognizerResult>?
    let destroyResult: @convention(c) (UnsafePointer<SherpaOnnxOfflineRecognizerResult>) -> Void

    let createDetector: @convention(c) (UnsafePointer<SherpaOnnxVadModelConfig>, Float) -> Detector?
    let destroyDetector: @convention(c) (Detector) -> Void
    let detectorAccept: @convention(c) (Detector, UnsafePointer<Float>?, Int32) -> Void
    let detectorIsEmpty: @convention(c) (Detector) -> Int32
    let detectorIsSpeech: @convention(c) (Detector) -> Int32
    let detectorFront: @convention(c) (Detector) -> UnsafePointer<SherpaOnnxSpeechSegment>?
    let destroySegment: @convention(c) (UnsafePointer<SherpaOnnxSpeechSegment>) -> Void
    let detectorPop: @convention(c) (Detector) -> Void
    let detectorFlush: @convention(c) (Detector) -> Void

    private static let lock = NSLock()
    nonisolated(unsafe) private static var loaded: SherpaOnnxLibrary?

    /// The process-wide library; a failed load is retried on the next call.
    static func shared() throws -> SherpaOnnxLibrary {
        try lock.withLock {
            if let loaded { return loaded }
            let library = try SherpaOnnxLibrary(directory: libraryDirectory())
            loaded = library
            return library
        }
    }

    /// `Contents/Frameworks` in the app. Command-line builds have no bundle and
    /// use `.build/sherpa-onnx/lib` (scripts/fetch-sherpa-onnx.sh) instead; an
    /// installed app never searches outside itself.
    private static func libraryDirectory() throws -> URL {
        if Bundle.main.bundleURL.pathExtension == "app" {
            return Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks", isDirectory: true)
        }
        var directory = (Bundle.main.executableURL ?? Bundle.main.bundleURL).resolvingSymlinksInPath()
        while directory.path != "/" {
            directory.deleteLastPathComponent()
            if directory.lastPathComponent == ".build" {
                return directory.appendingPathComponent("sherpa-onnx/lib", isDirectory: true)
            }
        }
        throw PeelListenError.runtimeUnavailable("no app bundle or .build directory")
    }

    private init(directory: URL) throws {
        let path = directory.appendingPathComponent("libsherpa-onnx-c-api.dylib").path
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            throw PeelListenError.runtimeUnavailable(Self.lastError())
        }
        func symbol<T>(_ name: String, as type: T.Type = T.self) throws -> T {
            guard let address = dlsym(handle, name) else {
                throw PeelListenError.runtimeUnavailable(Self.lastError())
            }
            return unsafeBitCast(address, to: type)
        }
        createRecognizer = try symbol("SherpaOnnxCreateOfflineRecognizer")
        destroyRecognizer = try symbol("SherpaOnnxDestroyOfflineRecognizer")
        createStream = try symbol("SherpaOnnxCreateOfflineStream")
        createStreamWithHotwords = try symbol("SherpaOnnxCreateOfflineStreamWithHotwords")
        destroyStream = try symbol("SherpaOnnxDestroyOfflineStream")
        acceptWaveform = try symbol("SherpaOnnxAcceptWaveformOffline")
        decode = try symbol("SherpaOnnxDecodeOfflineStream")
        getResult = try symbol("SherpaOnnxGetOfflineStreamResult")
        destroyResult = try symbol("SherpaOnnxDestroyOfflineRecognizerResult")
        createDetector = try symbol("SherpaOnnxCreateVoiceActivityDetector")
        destroyDetector = try symbol("SherpaOnnxDestroyVoiceActivityDetector")
        detectorAccept = try symbol("SherpaOnnxVoiceActivityDetectorAcceptWaveform")
        detectorIsEmpty = try symbol("SherpaOnnxVoiceActivityDetectorEmpty")
        detectorIsSpeech = try symbol("SherpaOnnxVoiceActivityDetectorDetected")
        detectorFront = try symbol("SherpaOnnxVoiceActivityDetectorFront")
        destroySegment = try symbol("SherpaOnnxDestroySpeechSegment")
        detectorPop = try symbol("SherpaOnnxVoiceActivityDetectorPop")
        detectorFlush = try symbol("SherpaOnnxVoiceActivityDetectorFlush")
    }

    private static func lastError() -> String {
        dlerror().map { String(cString: $0) } ?? "unknown loader error"
    }
}

/// Peel Listen on sherpa-onnx. Used only from `PeelListenActor`.
final class SherpaPeelRuntime: PeelListenRuntime, @unchecked Sendable {
    private let library: SherpaOnnxLibrary
    private let recognizer: SherpaOnnxLibrary.Recognizer
    private let detectorModelPath: String

    init(config: PeelListenConfig) throws {
        let library = try SherpaOnnxLibrary.shared()
        let strings = CStrings()
        func path(_ name: String) -> UnsafePointer<CChar> {
            strings.add(config.modelDirectory.appendingPathComponent(name).path)
        }
        let folder = config.variant.id
        // Settings from the model's reference script (peel_listen.py).
        var native = SherpaOnnxOfflineRecognizerConfig()
        native.feat_config.sample_rate = Int32(PeelListenAudio.sampleRate)
        native.feat_config.feature_dim = 80
        native.model_config.transducer.encoder = path("\(folder)/encoder.int8.onnx")
        native.model_config.transducer.decoder = path("\(folder)/decoder.int8.onnx")
        native.model_config.transducer.joiner = path("\(folder)/joiner.int8.onnx")
        native.model_config.tokens = path("\(folder)/tokens.txt")
        native.model_config.num_threads = 3
        native.model_config.provider = strings.add(
            "cpu:" + config.modelDirectory.appendingPathComponent("low-memory.cfg").path
        )
        native.model_config.model_type = strings.add("transducer")
        native.model_config.modeling_unit = strings.add("bpe")
        native.model_config.bpe_vocab = path("bpe.vocab")
        native.decoding_method = strings.add("modified_beam_search")
        native.max_active_paths = 4
        native.hotwords_score = 1
        guard let recognizer = withExtendedLifetime(strings, { library.createRecognizer(&native) }) else {
            throw PeelListenError.nativeError("the model could not be loaded")
        }
        self.library = library
        self.recognizer = recognizer
        detectorModelPath = config.modelDirectory.appendingPathComponent("silero_vad.onnx").path
    }

    deinit { library.destroyRecognizer(recognizer) }

    func decode(_ samples: [Float], hotwords: String) throws -> String {
        let created = hotwords.isEmpty
            ? library.createStream(recognizer)
            : library.createStreamWithHotwords(recognizer, hotwords)
        guard let stream = created else { throw PeelListenError.nativeError("no decoding stream") }
        defer { library.destroyStream(stream) }
        library.acceptWaveform(stream, Int32(PeelListenAudio.sampleRate), samples, Int32(samples.count))
        library.decode(recognizer, stream)
        guard let result = library.getResult(stream) else { throw PeelListenError.nativeError("no result") }
        defer { library.destroyResult(result) }
        return result.pointee.text.map { String(cString: $0) } ?? ""
    }

    func makeVoiceDetector() throws -> any PeelVoiceDetector {
        try SileroVoiceDetector(library: library, modelPath: detectorModelPath)
    }
}

private final class SileroVoiceDetector: PeelVoiceDetector, @unchecked Sendable {
    private let library: SherpaOnnxLibrary
    private let detector: SherpaOnnxLibrary.Detector

    init(library: SherpaOnnxLibrary, modelPath: String) throws {
        self.library = library
        let strings = CStrings()
        var native = SherpaOnnxVadModelConfig()
        native.silero_vad.model = strings.add(modelPath)
        native.silero_vad.threshold = 0.4
        native.silero_vad.min_silence_duration = 0.8
        native.silero_vad.min_speech_duration = 0.25
        native.silero_vad.window_size = Int32(PeelListenAudio.detectorWindow)
        native.silero_vad.max_speech_duration = 20
        native.sample_rate = Int32(PeelListenAudio.sampleRate)
        native.num_threads = 1
        native.provider = strings.add("cpu")
        guard let detector = withExtendedLifetime(strings, { library.createDetector(&native, 60) }) else {
            throw PeelListenError.nativeError("the voice detector could not be loaded")
        }
        self.detector = detector
    }

    deinit { library.destroyDetector(detector) }

    var isSpeech: Bool { library.detectorIsSpeech(detector) != 0 }

    func accept(_ samples: [Float]) { library.detectorAccept(detector, samples, Int32(samples.count)) }

    func flush() { library.detectorFlush(detector) }

    func nextSegment() -> Range<Int>? {
        guard library.detectorIsEmpty(detector) == 0, let front = library.detectorFront(detector) else { return nil }
        defer {
            library.destroySegment(front)
            library.detectorPop(detector)
        }
        let start = Int(front.pointee.start)
        return start..<(start + Int(front.pointee.n))
    }
}

/// Keeps C strings alive while a native config points at them.
private final class CStrings {
    private var pointers: [UnsafeMutablePointer<CChar>] = []

    func add(_ string: String) -> UnsafePointer<CChar> {
        let pointer = strdup(string)!
        pointers.append(pointer)
        return UnsafePointer(pointer)
    }

    deinit { pointers.forEach { free($0) } }
}
