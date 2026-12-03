import Foundation

/// Outgoing JSON value tree for OpenAI-Realtime wire messages (requirements A3).
///
/// A tiny `Sendable` value enum instead of `JSONSerialization` `Any`-juggling, so
/// every frame the provider sends is built from checked values and encodes with
/// correct escaping. Server-bound frames only; inbound frames are parsed by
/// `RealtimeDialect.parseEvent`.
public indirect enum RealtimeJSON: Sendable, Equatable {
    case object([String: RealtimeJSON])
    case array([RealtimeJSON])
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null

    /// Encodes the value tree as one JSON text frame.
    public var encoded: String {
        switch self {
        case .object(let pairs):
            "{" + pairs.map { "\"\(Self.escape($0.key))\":\($0.value.encoded)" }.joined(separator: ",") + "}"
        case .array(let items):
            "[" + items.map(\.encoded).joined(separator: ",") + "]"
        case .string(let value):
            "\"\(Self.escape(value))\""
        case .int(let value):
            String(value)
        case .double(let value):
            String(value)
        case .bool(let value):
            value ? "true" : "false"
        case .null:
            "null"
        }
    }

    static func escape(_ value: String) -> String {
        var out = ""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }
}

// MARK: - Transport errors

/// Transport-level failures surfaced to the provider (requirements A3).
public enum RealtimeTransportError: Error, Equatable {
    /// `connect`/`send`/`receive` was called in the wrong connection state.
    case invalidState(String)
    /// The connection ended — locally closed or closed by the remote side.
    /// The provider treats this as a disconnect, not a crash.
    case closed(reason: String)
    /// The transport failed (socket error, protocol violation).
    case failed(reason: String)
}

// MARK: - Transport seam

/// Injectable WebSocket transport seam for the F1 OpenAI-Realtime dialect
/// (requirements A3; issue #15).
///
/// One transport instance represents one connection lifetime: `connect` once,
/// then `send`/`receive` any number of times from a single consumer
/// (`receive` is strictly serial — the provider owns the only pump task),
/// then `close` once. Reconnects and rollover create a fresh transport via the
/// provider's transport factory.
public protocol RealtimeTransport: Sendable {
    /// Opens the connection. Throws if already open or if opening fails.
    func connect() async throws

    /// Sends one text frame.
    func send(text: String) async throws

    /// Suspends until the next inbound text frame is available. Throws
    /// `RealtimeTransportError.closed` once the connection has ended.
    func receive() async throws -> String

    /// Closes the connection gracefully. Safe to call more than once.
    func close() async
}

// MARK: - Production transport (URLSessionWebSocketTask)

/// Production transport over `URLSessionWebSocketTask` (requirements A3, A6).
///
/// Configuration is entirely caller-supplied: the endpoint URL and bearer token
/// come from user configuration at runtime (keys live in the macOS Keychain in
/// the app; nothing is hardcoded in this package).
///
/// `maximumMessageSize` is raised well above the 1 MiB `URLSession` default so
/// multi-MiB dialect frames (audio-heavy deltas) still arrive and parse — Spike
/// S2 observed no wire-level limit below several MiB.
public final class URLSessionRealtimeTransport: RealtimeTransport, @unchecked Sendable {
    /// WebSocket receive limit: 16 MiB, comfortably above the >= 8 MiB floor the
    /// dialect needs for > 1 MiB audio frames with headroom.
    public static let maximumMessageSize = 16 * 1024 * 1024

    private let lock = NSLock()
    private let socket: URLSessionWebSocketTask
    private let session: URLSession
    private var state: State = .idle
    /// Guards a single resume of the pending receive continuation: `close` may
    /// race the socket's own receive callback.
    private var pendingReceive: ResumeGuard<String>? = nil

    private enum State {
        case idle
        case open
        case closed(reason: String)
    }

    public init(endpoint: URL, bearerToken: String) {
        var request = URLRequest(url: endpoint)
        if !bearerToken.isEmpty {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        session = URLSession(configuration: .ephemeral)
        socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = Self.maximumMessageSize
    }

    public func connect() async throws {
        if let error = beginConnect() { throw error }
        socket.resume()
    }

    public func send(text: String) async throws {
        if let error = checkSendable() { throw error }
        do {
            try await socket.send(.string(text))
        } catch {
            throw RealtimeTransportError.failed(reason: "\(error)")
        }
    }

    public func receive() async throws -> String {
        let receiveGuard: ResumeGuard<String>
        switch beginReceive() {
        case .failed(let error):
            throw error
        case .started(let guard_):
            receiveGuard = guard_
        }
        return try await withCheckedThrowingContinuation { continuation in
            receiveGuard.install(continuation)
            socket.receive { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let message):
                    switch message {
                    case .string(let text):
                        self.completeReceive(receiveGuard, value: text)
                    case .data(let data):
                        if let text = String(data: data, encoding: .utf8) {
                            self.completeReceive(receiveGuard, value: text)
                        } else {
                            self.completeReceive(
                                receiveGuard,
                                error: RealtimeTransportError.failed(reason: "binary frame is not UTF-8 text")
                            )
                        }
                    @unknown default:
                        self.completeReceive(
                            receiveGuard,
                            error: RealtimeTransportError.failed(reason: "unknown frame kind")
                        )
                    }
                case .failure(let error):
                    self.completeReceive(receiveGuard, error: RealtimeTransportError.failed(reason: "\(error)"))
                }
            }
        }
    }

    public func close() async {
        let (wasOpen, pending) = beginClose()
        pending?.resume(throwing: RealtimeTransportError.closed(reason: "closed locally"))
        if wasOpen {
            socket.cancel(with: .normalClosure, reason: nil)
        }
    }

    deinit {
        socket.cancel(with: .normalClosure, reason: nil)
    }

    // MARK: State transitions (synchronous, lock-scoped; never called while suspended)

    private func beginConnect() -> RealtimeTransportError? {
        lock.lock()
        defer { lock.unlock() }
        switch state {
        case .idle:
            state = .open
            return nil
        case .open:
            return .invalidState("already connected")
        case .closed:
            return .invalidState("transport already closed; create a new one")
        }
    }

    private func checkSendable() -> RealtimeTransportError? {
        lock.lock()
        defer { lock.unlock() }
        switch state {
        case .idle:
            return .closed(reason: "not connected")
        case .open:
            return nil
        case .closed(let reason):
            return .closed(reason: reason)
        }
    }

    private enum ReceiveStart {
        case started(ResumeGuard<String>)
        case failed(RealtimeTransportError)
    }

    private func beginReceive() -> ReceiveStart {
        lock.lock()
        defer { lock.unlock() }
        switch state {
        case .idle:
            return .failed(.invalidState("receive before connect"))
        case .closed(let reason):
            return .failed(.closed(reason: reason))
        case .open:
            break
        }
        if pendingReceive != nil {
            return .failed(.invalidState("concurrent receive; transport is single-consumer"))
        }
        let receiveGuard = ResumeGuard<String>()
        pendingReceive = receiveGuard
        return .started(receiveGuard)
    }

    private func beginClose() -> (wasOpen: Bool, pending: ResumeGuard<String>?) {
        lock.lock()
        defer { lock.unlock() }
        let wasOpen = {
            if case .open = state { return true }
            return false
        }()
        state = .closed(reason: "closed locally")
        let pending = pendingReceive
        pendingReceive = nil
        return (wasOpen, pending)
    }

    private func completeReceive(_ receiveGuard: ResumeGuard<String>, value: String) {
        lock.lock()
        if pendingReceive === receiveGuard {
            pendingReceive = nil
        }
        lock.unlock()
        receiveGuard.resume(returning: value)
    }

    private func completeReceive(_ receiveGuard: ResumeGuard<String>, error: RealtimeTransportError) {
        lock.lock()
        if pendingReceive === receiveGuard {
            pendingReceive = nil
            if case .open = state {
                state = .closed(reason: "\(error)")
            }
        }
        lock.unlock()
        receiveGuard.resume(throwing: error)
    }
}

/// Exactly-once resume wrapper for a checked continuation, so `close` and the
/// socket's own callback can never double-resume the same receive. A resume that
/// lands before `install` is buffered and delivered the moment a continuation
/// arrives, so the receive can never hang.
final class ResumeGuard<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    private var outcome: Outcome?
    private var resumed = false

    private enum Outcome {
        case value(T)
        case error(any Error)
    }

    func install(_ continuation: CheckedContinuation<T, any Error>) {
        lock.lock()
        defer { lock.unlock() }
        if let outcome {
            switch outcome {
            case .value(let value): continuation.resume(returning: value)
            case .error(let error): continuation.resume(throwing: error)
            }
            return
        }
        guard !resumed else { return }
        self.continuation = continuation
    }

    func resume(returning value: T) {
        deliver(.value(value))
    }

    func resume(throwing error: any Error) {
        deliver(.error(error))
    }

    private func deliver(_ outcome: Outcome) {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed else { return }
        resumed = true
        if let continuation {
            self.continuation = nil
            switch outcome {
            case .value(let value): continuation.resume(returning: value)
            case .error(let error): continuation.resume(throwing: error)
            }
        } else {
            self.outcome = outcome
        }
    }
}
