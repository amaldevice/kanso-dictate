import Foundation

/// One message on a WebSocket connection.
public enum WebSocketMessage: Sendable, Equatable {
    case string(String)
    case data(Data)

    /// The message's bytes as JSON parsers consume them: the raw
    /// frame for `.data`, the UTF-8 encoding for `.string`.
    public var data: Data {
        switch self {
        case .string(let text): return Data(text.utf8)
        case .data(let bytes): return bytes
        }
    }
}

/// Injectable WebSocket transport seam (#52).
///
/// `connect()` suspends until the transport reports open (or fails).
/// `receive()` suspends until the next message arrives. `cancel()` is
/// idempotent and unblocks any pending connect/receive with an error.
/// Transport failures are surfaced as `STTError.networkError` by the
/// production implementation; the push bridge additionally maps any
/// non-`STTError` thrown by an arbitrary implementation.
public protocol WebSocketTransport: Sendable {
    func connect() async throws
    func send(_ message: WebSocketMessage) async throws
    func receive() async throws -> WebSocketMessage
    func cancel()
}

/// The socket closed abnormally (not a normal/going-away close):
/// carries the WebSocket close code's raw value (e.g. 1006 for an
/// abrupt drop with no close frame). Thrown by the production
/// transport's `receive()` when the recorded close is abnormal, so
/// the push bridge can force-latch it even after a terminal event —
/// trailing finals may have been lost in the drop. Clean closes are
/// surfaced as `CancellationError` instead (see
/// `URLSessionWebSocketTransport.receive()`).
public struct WebSocketAbnormalCloseError: Error, Sendable, Equatable {
    /// `URLSessionWebSocketTask.CloseCode.rawValue` of the close.
    public let closeCode: Int

    public init(closeCode: Int) {
        self.closeCode = closeCode
    }
}

/// Creates transports for a fully-built WebSocket request (URL + headers).
public protocol WebSocketTransportFactory: Sendable {
    func makeTransport(request: URLRequest) throws -> any WebSocketTransport
}

/// Production factory backed by Foundation's `URLSessionWebSocketTask`
/// (zero new dependencies, per #52's locked decision).
///
/// Each transport gets its own `URLSession` with a delegate so the bridge
/// can observe the socket actually opening before audio is sent; a shared
/// session cannot carry a per-task delegate.
public final class URLSessionWebSocketTransportFactory: WebSocketTransportFactory, @unchecked Sendable {
    // Treated as immutable after init; copied per transport before use.
    private let configuration: URLSessionConfiguration

    public init(configuration: URLSessionConfiguration = .default) {
        self.configuration = configuration
    }

    public func makeTransport(request: URLRequest) throws -> any WebSocketTransport {
        URLSessionWebSocketTransport(request: request, configuration: configuration)
    }
}

/// `URLSessionWebSocketTask`-backed transport.
///
/// `connect()` resumes the task and suspends until the delegate reports
/// the socket opened, the socket closes first, or the transport is
/// cancelled. Thread-safe; all mutable state is lock-guarded and pending
/// continuations are collected under the lock and resumed outside it.
public final class URLSessionWebSocketTransport: WebSocketTransport, @unchecked Sendable {

    // @unchecked Sendable: `owner` is assigned once at init, before
    // `task.resume()`, and delegate callbacks only read it thereafter.
    private final class OpenDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
        weak var owner: URLSessionWebSocketTransport?

        func urlSession(
            _ session: URLSession,
            webSocketTask: URLSessionWebSocketTask,
            didOpenWithProtocol protocol: String?
        ) {
            owner?.notifyOpen()
        }

        func urlSession(
            _ session: URLSession,
            webSocketTask: URLSessionWebSocketTask,
            didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
            reason: Data?
        ) {
            owner?.notifyClose(closeCode: closeCode)
        }

        /// A failed handshake (refused, DNS, 401) completes the task without
        /// ever reporting a close.
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            owner?.failOpenWaiters(error?.localizedDescription ?? "WebSocket ended before opening")
        }
    }

    private let lock = NSLock()
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private var openWaiters: [CheckedContinuation<Void, Error>] = []
    private var isOpen = false
    private var openFailure: STTError?
    private var cancelled = false
    /// First recorded close code (delegate `didClose`); classifies a
    /// later `receive()` failure as clean vs abnormal.
    private var recordedCloseCode: URLSessionWebSocketTask.CloseCode?

    public init(request: URLRequest, configuration: URLSessionConfiguration = .default) {
        let delegate = OpenDelegate()
        let config = (configuration.copy() as? URLSessionConfiguration) ?? .default
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = session.webSocketTask(with: request)
        self.session = session
        self.task = task
        delegate.owner = self
        task.resume()
    }

    public func connect() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var immediateError: Error?
            var resumeNow = false
            lock.withLock {
                if cancelled {
                    immediateError = CancellationError()
                } else if isOpen {
                    resumeNow = true
                } else if let openFailure {
                    immediateError = openFailure
                } else {
                    openWaiters.append(continuation)
                }
            }
            if resumeNow {
                continuation.resume()
            } else if let immediateError {
                continuation.resume(throwing: immediateError)
            }
        }
    }

    public func send(_ message: WebSocketMessage) async throws {
        do {
            switch message {
            case .string(let string):
                try await task.send(.string(string))
            case .data(let data):
                try await task.send(.data(data))
            }
        } catch let error as STTError {
            throw error
        } catch {
            throw STTError.networkError(error.localizedDescription)
        }
    }

    public func receive() async throws -> WebSocketMessage {
        do {
            switch try await task.receive() {
            case .string(let string):
                return .string(string)
            case .data(let data):
                return .data(data)
            @unknown default:
                throw STTError.networkError("Unknown WebSocket message type")
            }
        } catch let error as STTError {
            throw error
        } catch {
            // Local `cancel()` always maps to `CancellationError`
            // (so `task.cancel(with: .normalClosure)` is not
            // confused with a server-initiated close). Otherwise
            // classify by the recorded close outcome when there is
            // one: a normal/going-away close is the clean
            // end-of-stream signal (`CancellationError`); any
            // other recorded code — including `.invalidConnection`
            // (no handshake/close frame) — is abnormal and carries
            // its raw value. No recorded close (failure without a
            // delegate callback) keeps the plain network mapping.
            let (isCancelled, recorded): (Bool, URLSessionWebSocketTask.CloseCode?) = lock.withLock {
                (cancelled, recordedCloseCode)
            }
            if isCancelled {
                throw CancellationError()
            }
            if let recorded {
                if recorded == .normalClosure || recorded == .goingAway {
                    throw CancellationError()
                }
                throw WebSocketAbnormalCloseError(closeCode: recorded.rawValue)
            }
            // Never `String(describing:)`: a URL error prints the failing
            // URL, whose query carries the API key for some providers, and
            // this text reaches the HUD and the system log.
            throw STTError.networkError(error.localizedDescription)
        }
    }

    public func cancel() {
        let waiters: [CheckedContinuation<Void, Error>] = lock.withLock {
            if cancelled { return [] }
            cancelled = true
            let pending = openWaiters
            openWaiters = []
            return pending
        }
        waiters.forEach { $0.resume(throwing: CancellationError()) }
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }

    private func notifyOpen() {
        let waiters: [CheckedContinuation<Void, Error>] = lock.withLock {
            isOpen = true
            let pending = openWaiters
            openWaiters = []
            return pending
        }
        waiters.forEach { $0.resume() }
    }

    private func notifyClose(closeCode: URLSessionWebSocketTask.CloseCode) {
        lock.withLock {
            // Record the outcome always (first close wins) so a
            // pending/future `receive()` failure can be classified
            // clean vs abnormal even after a successful open.
            if recordedCloseCode == nil {
                recordedCloseCode = closeCode
            }
        }
        failOpenWaiters("WebSocket closed before opening (code \(closeCode.rawValue))")
    }

    /// Fails current and future `connect()` calls unless the socket opened
    /// (then nobody is waiting). The first reason wins.
    private func failOpenWaiters(_ reason: String) {
        let (waiters, failure): ([CheckedContinuation<Void, Error>], STTError) = lock.withLock {
            let failure = openFailure ?? .networkError(reason)
            if !isOpen { openFailure = failure }
            defer { openWaiters = [] }
            return (openWaiters, failure)
        }
        waiters.forEach { $0.resume(throwing: failure) }
    }
}
