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
    }

    private let lock = NSLock()
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private var openWaiters: [CheckedContinuation<Void, Error>] = []
    private var isOpen = false
    private var openFailure: STTError?
    private var cancelled = false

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
            throw STTError.networkError(String(describing: error))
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
            throw STTError.networkError(String(describing: error))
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
        let waiters: [CheckedContinuation<Void, Error>] = lock.withLock {
            if !isOpen && openFailure == nil {
                openFailure = STTError.networkError(
                    "WebSocket closed before opening (code \(closeCode.rawValue))"
                )
            }
            let pending = openWaiters
            openWaiters = []
            return pending
        }
        // Only waiters that were still waiting for open are failed; if the
        // socket had already opened there are none.
        for waiter in waiters {
            if let openFailure {
                waiter.resume(throwing: openFailure)
            } else {
                waiter.resume()
            }
        }
    }
}
