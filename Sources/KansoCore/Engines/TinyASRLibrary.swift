import Foundation

/// The TinyASR C API (include/tinyasr.h at the commit pinned in
/// scripts/fetch-tinyasr.sh), opened with `dlopen` on first use so the package
/// builds without Rust. Every parameter is a pointer or a number, so no header
/// is needed.
final class TinyASRLibrary: @unchecked Sendable {
    typealias Handle = OpaquePointer
    typealias Errors = UnsafeMutablePointer<CChar>

    let load: @convention(c) (UnsafePointer<UInt8>, Int, UnsafePointer<UInt8>, Int, Errors, Int) -> Handle?
    let free: @convention(c) (Handle) -> Void

    let fileNew: @convention(c) (Handle, UnsafePointer<CChar>, UInt32, Errors, Int) -> Handle?
    let fileSetContext: @convention(c) (
        Handle, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, Float
    ) -> Void
    let filePush: @convention(c) (Handle, UnsafePointer<Float>?, Int) -> Void
    let fileFinish: @convention(c) (Handle) -> Void
    let fileNext: @convention(c) (Handle) -> UnsafePointer<CChar>?
    let fileFree: @convention(c) (Handle) -> Void

    let sessionNew: @convention(c) (
        Handle, UnsafePointer<CChar>, UnsafeRawPointer?, UInt32, Int32, Errors, Int
    ) -> Handle?
    let sessionSetContext: @convention(c) (
        Handle, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, Float
    ) -> Void
    let sessionPush: @convention(c) (Handle, UnsafePointer<Float>?, Int) -> UnsafePointer<CChar>?
    let sessionFinish: @convention(c) (Handle) -> UnsafePointer<CChar>?
    let sessionFree: @convention(c) (Handle) -> Void

    private static let lock = NSLock()
    nonisolated(unsafe) private static var loaded: TinyASRLibrary?

    /// The process-wide library; a failed load is retried on the next call.
    static func shared() throws -> TinyASRLibrary {
        try lock.withLock {
            if let loaded { return loaded }
            let library = try TinyASRLibrary(directory: libraryDirectory())
            loaded = library
            return library
        }
    }

    /// `Contents/Frameworks` in the app. Command-line builds have no bundle and
    /// use `.build/tinyasr/lib` (scripts/fetch-tinyasr.sh) instead; an
    /// installed app never searches outside itself.
    private static func libraryDirectory() throws -> URL {
        if Bundle.main.bundleURL.pathExtension == "app" {
            return Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks", isDirectory: true)
        }
        var directory = (Bundle.main.executableURL ?? Bundle.main.bundleURL).resolvingSymlinksInPath()
        while directory.path != "/" {
            directory.deleteLastPathComponent()
            if directory.lastPathComponent == ".build" {
                return directory.appendingPathComponent("tinyasr/lib", isDirectory: true)
            }
        }
        throw TinyASRError.runtimeUnavailable("no app bundle or .build directory")
    }

    private init(directory: URL) throws {
        let path = directory.appendingPathComponent("libtinyasr.dylib").path
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            throw TinyASRError.runtimeUnavailable(Self.lastError())
        }
        func symbol<T>(_ name: String, as type: T.Type = T.self) throws -> T {
            guard let address = dlsym(handle, name) else {
                throw TinyASRError.runtimeUnavailable(Self.lastError())
            }
            return unsafeBitCast(address, to: type)
        }
        load = try symbol("tinyasr_load")
        free = try symbol("tinyasr_free")
        fileNew = try symbol("tinyasr_file_new")
        fileSetContext = try symbol("tinyasr_file_set_context")
        filePush = try symbol("tinyasr_file_push")
        fileFinish = try symbol("tinyasr_file_finish")
        fileNext = try symbol("tinyasr_file_next")
        fileFree = try symbol("tinyasr_file_free")
        sessionNew = try symbol("tinyasr_session_new")
        sessionSetContext = try symbol("tinyasr_session_set_context")
        sessionPush = try symbol("tinyasr_session_push")
        sessionFinish = try symbol("tinyasr_session_finish")
        sessionFree = try symbol("tinyasr_session_free")
    }

    private static func lastError() -> String {
        dlerror().map { String(cString: $0) } ?? "unknown loader error"
    }
}

/// TinyASR itself. Used only from `TinyASRActor`.
final class NativeTinyASRRuntime: TinyASRRuntime, @unchecked Sendable {
    private let library: TinyASRLibrary
    private let models: TinyASRLibrary.Handle

    init(config: TinyASRConfig) throws {
        library = try TinyASRLibrary.shared()
        let files = try config.variant.files.map {
            try TinyASRModelDownloader.gunzip(Data(contentsOf: config.modelDirectory.appendingPathComponent($0.name)))
        }
        let load = library.load
        models = try Self.open { errors, size in
            files[0].withUnsafeBytes { model in
                files[1].withUnsafeBytes { detector in
                    load(
                        model.bindMemory(to: UInt8.self).baseAddress!, model.count,
                        detector.bindMemory(to: UInt8.self).baseAddress!, detector.count,
                        errors, size
                    )
                }
            }
        }
    }

    deinit {
        library.free(models)
    }

    func transcribe(_ samples: [Float], language: String, keywords: String) throws -> [String] {
        let file = try Self.open { errors, size in
            language.withCString { library.fileNew(models, $0, 0, errors, size) }
        }
        defer { library.fileFree(file) }
        if !keywords.isEmpty {
            keywords.withCString { library.fileSetContext(file, $0, nil, nil, 0) }
        }
        samples.withUnsafeBufferPointer { library.filePush(file, $0.baseAddress, $0.count) }
        library.fileFinish(file)
        var pieces: [String] = []
        while let piece = library.fileNext(file) {
            pieces.append(String(cString: piece))
        }
        return pieces
    }

    func makeSession(language: String, keywords: String) throws -> any TinyASRStream {
        let session = try Self.open { errors, size in
            // No clock, default beam width, full quality.
            language.withCString { library.sessionNew(models, $0, nil, 0, 0, errors, size) }
        }
        if !keywords.isEmpty {
            keywords.withCString { library.sessionSetContext(session, $0, nil, nil, 0) }
        }
        return NativeTinyASRStream(library: library, session: session, runtime: self)
    }

    /// Runs a TinyASR constructor, which explains a null result in a buffer.
    private static func open(
        _ make: (TinyASRLibrary.Errors, Int) -> TinyASRLibrary.Handle?
    ) throws -> TinyASRLibrary.Handle {
        var errors = [CChar](repeating: 0, count: 512)
        guard let handle = errors.withUnsafeMutableBufferPointer({ make($0.baseAddress!, $0.count) }) else {
            throw TinyASRError.nativeError(
                String(decoding: errors.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            )
        }
        return handle
    }
}

/// Used only from `TinyASRActor`.
private final class NativeTinyASRStream: TinyASRStream, @unchecked Sendable {
    private let library: TinyASRLibrary
    private let session: TinyASRLibrary.Handle
    /// Keeps the models alive as long as the session that reads them.
    private let runtime: NativeTinyASRRuntime

    init(library: TinyASRLibrary, session: TinyASRLibrary.Handle, runtime: NativeTinyASRRuntime) {
        self.library = library
        self.session = session
        self.runtime = runtime
    }

    deinit {
        library.sessionFree(session)
    }

    func push(_ samples: [Float]) throws -> String {
        let events = samples.withUnsafeBufferPointer {
            library.sessionPush(session, $0.baseAddress, $0.count)
        }
        return try Self.string(events)
    }

    func finish() throws -> String {
        try Self.string(library.sessionFinish(session))
    }

    private static func string(_ events: UnsafePointer<CChar>?) throws -> String {
        guard let events else { throw TinyASRError.nativeError("no output") }
        return String(cString: events)
    }
}
