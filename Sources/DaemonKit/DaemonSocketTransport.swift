import Foundation
import Darwin

/// Transport for one connection to the daemon's Unix stream socket (issue #11).
///
/// All blocking I/O stays on a private serial dispatch queue; reads arrive through a
/// `DispatchSource` so the Swift cooperative thread pool is never blocked, and every
/// byte chunk is handed to the actor as `Data` (Sendable) for JSONL parsing there.
/// The queue confines all mutable state, which is why the class is (carefully)
/// `@unchecked Sendable`.
final class DaemonSocketTransport: @unchecked Sendable {
    private let queue: DispatchQueue
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    /// No further I/O once true (queue-confined).
    private var closed = false
    /// `onClosed` is delivered exactly once (queue-confined).
    private var reportedClose = false
    private var userShutdown = false

    /// Called on the transport queue with every raw byte chunk, in order.
    private let onBytes: @Sendable (Data) -> Void
    /// Called exactly once, on the transport queue, when the socket ended. The reason
    /// is nil for a clean daemon-side EOF or a user-initiated shutdown.
    private let onClosed: @Sendable (Error?) -> Void

    private init(fd: Int32, onBytes: @escaping @Sendable (Data) -> Void, onClosed: @escaping @Sendable (Error?) -> Void) {
        self.fd = fd
        self.onBytes = onBytes
        self.onClosed = onClosed
        self.queue = DispatchQueue(label: "prime-call.daemon-transport.\(fd)")
    }

    deinit {
        // Never leave a socket dangling; onClosed may fire with nil reason.
        queue.async { [weak self] in
            guard let self else { return }
            self.userShutdown = true
            self.teardown()
        }
    }

    /// Connects a fresh stream socket to `socketPath`. AF_UNIX connects are local and
    /// effectively instantaneous, so this brief synchronous connect does not need an
    /// async state machine.
    static func connect(
        socketPath: String,
        onBytes: @escaping @Sendable (Data) -> Void,
        onClosed: @escaping @Sendable (Error?) -> Void
    ) throws -> DaemonSocketTransport {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DaemonError.socketCreateFailed(errno) }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            Darwin.close(fd)
            throw DaemonError.connectFailed(socketPath, 0)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: pathBytes) }

        let status = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard status == 0 else {
            let code = errno
            Darwin.close(fd)
            throw DaemonError.connectFailed(socketPath, code)
        }

        // Non-blocking explicitly: the read-source handler drains until EAGAIN, and
        // the write path polls for writability instead of blocking the queue.
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        let transport = DaemonSocketTransport(fd: fd, onBytes: onBytes, onClosed: onClosed)
        transport.startReading()
        return transport
    }

    private func startReading() {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.drainSocket() }
        source.setCancelHandler { [weak self] in self?.teardown() }
        self.source = source
        source.resume()
    }

    private func drainSocket() {
        var scratch = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let n = Darwin.recv(fd, &scratch, scratch.count, 0)
            if n > 0 {
                onBytes(Data(scratch[0..<n]))
                continue
            }
            if n == 0 {
                // Clean EOF from the daemon side.
                teardown()
                return
            }
            if errno == EAGAIN || errno == EINTR { return }
            // Hard error: tear down (and report) exactly once.
            teardown()
            return
        }
    }

    /// Closes the socket and reports the closure once. Runs only on the queue.
    private func teardown() {
        if !closed {
            closed = true
            Darwin.shutdown(fd, SHUT_RDWR)
            source?.cancel()
            source = nil
            Darwin.close(fd)
        }
        if !reportedClose {
            reportedClose = true
            onClosed(userShutdown ? nil : DaemonError.connectionClosed)
        }
    }

    /// Writes bytes, in order, from the transport queue. Suspends the caller until the
    /// bytes are in the socket buffer.
    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [weak self] in
                guard let self, !self.closed else {
                    continuation.resume(throwing: DaemonError.connectionClosed)
                    return
                }
                var sent = 0
                do {
                    try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                        while sent < data.count {
                            let n = Darwin.send(self.fd, raw.baseAddress!.advanced(by: sent), data.count - sent, 0)
                            if n > 0 {
                                sent += n
                                continue
                            }
                            let code = errno
                            if code == EINTR { continue }
                            if code == EAGAIN {
                                // Socket buffer full: wait for writability, bounded.
                                var descriptor = pollfd(fd: self.fd, events: Int16(POLLOUT), revents: 0)
                                if Darwin.poll(&descriptor, 1, 200) > 0 { continue }
                                throw DaemonError.writeFailed(code)
                            }
                            throw DaemonError.writeFailed(code)
                        }
                    }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Shuts the socket down. The actor learns of it through `onClosed(nil)`.
    func shutdown() {
        queue.async { [weak self] in
            guard let self else { return }
            self.userShutdown = true
            self.teardown()
        }
    }
}
