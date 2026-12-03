import Foundation
import Darwin

public enum DaemonError: Error, Equatable, CustomStringConvertible {
    case socketCreateFailed(Int32)
    case connectFailed(String, Int32)
    case writeFailed(Int32)
    case encodingFailed
    case connectionClosed
    case responseTimeout(String, TimeInterval)
    case eventTimeout(String)
    case helloTimeout
    case refused(String, String)
    case notAttached
    case handshakeIncomplete
    case protocolMismatch(String)
    case discoveryFailed(String)
    case sideQuestionCancelled(String)

    public var description: String {
        switch self {
        case .socketCreateFailed(let errno): return "unix socket create failed (errno \(errno))"
        case .connectFailed(let path, let errno): return "connect to \(path) failed (errno \(errno))"
        case .writeFailed(let errno): return "socket write failed (errno \(errno))"
        case .encodingFailed: return "command could not be encoded as JSON"
        case .connectionClosed: return "daemon connection closed"
        case .responseTimeout(let command, let seconds): return "no response to '\(command)' within \(seconds)s"
        case .eventTimeout(let what): return "timed out waiting for \(what)"
        case .helloTimeout: return "daemon did not send daemon_hello"
        case .refused(let command, let error): return "daemon refused '\(command)': \(error)"
        case .notAttached: return "no session is attached"
        case .handshakeIncomplete: return "daemon_hello has not arrived yet"
        case .protocolMismatch(let found): return "unexpected daemon protocol: \(found)"
        case .discoveryFailed(let why): return "daemon socket discovery failed: \(why)"
        case .sideQuestionCancelled(let id): return "side question \(id) was cancelled"
        }
    }
}

/// A blocking client for one connection to the `prime-agent.daemon` v7 Unix socket.
///
/// A reader thread parses JSONL frames into `FrameRecord`s (events, greetings, bare
/// broadcasts) and completes in-flight commands by envelope `id`. This is spike-grade
/// plumbing: the production client (M2) will add reconnection and cursor resume on
/// top of the same wire contract.
public final class DaemonConnection: @unchecked Sendable {
    public let socketPath: String
    public let clientId: String

    /// Called on the reader thread for every non-response frame, in arrival order.
    public var onRecord: ((FrameRecord) -> Void)?

    private let fd: Int32
    private let cond = NSCondition()
    private var records: [FrameRecord] = []
    private var pendingIDs: Set<String> = []
    private var responses: [String: DaemonResponse] = [:]
    private var nextID = 0
    private var closedFlag = false

    /// The first `daemon_hello` the daemon sent on connect (nil before it arrives).
    public private(set) var hello: DaemonHello?

    public init(socketPath: String, clientId: String) throws {
        self.socketPath = socketPath
        self.clientId = clientId

        fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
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

        let reader = Thread { [self] in readerMain() }
        reader.name = "daemon-reader-\(clientId)"
        reader.start()
    }

    deinit {
        closeSocket()
    }

    // MARK: Sending

    /// Sends a command and waits for its response. Refusals (`success: false`) are
    /// returned, not thrown: they are protocol data.
    @discardableResult
    public func send(
        _ commandType: String,
        _ fields: JSONDictionary = [:],
        timeout: TimeInterval = 30
    ) throws -> DaemonResponse {
        var command = fields
        command["type"] = commandType

        cond.lock()
        nextID += 1
        let id = "cmd_\(nextID)"
        cond.unlock()

        let line = try CommandEnvelope.line(id: id, clientId: clientId, command: command)

        cond.lock()
        pendingIDs.insert(id)
        cond.unlock()
        defer {
            cond.lock()
            pendingIDs.remove(id)
            responses.removeValue(forKey: id)
            cond.unlock()
        }

        try writeLine(line)

        let deadline = Date().addingTimeInterval(timeout)
        while true {
            cond.lock()
            if let response = responses[id] {
                cond.unlock()
                return response
            }
            let closed = closedFlag
            cond.unlock()
            if closed { throw DaemonError.connectionClosed }
            if Date() >= deadline { throw DaemonError.responseTimeout(commandType, timeout) }
            cond.lock()
            if responses[id] == nil && !closedFlag {
                _ = cond.wait(until: deadline.addingTimeInterval(0.05))
            }
            cond.unlock()
        }
    }

    /// Convenience wrapper that throws on `success: false`.
    @discardableResult
    public func sendExpectingSuccess(
        _ commandType: String,
        _ fields: JSONDictionary = [:],
        timeout: TimeInterval = 30
    ) throws -> DaemonResponse {
        let response = try send(commandType, fields, timeout: timeout)
        guard response.success else {
            throw DaemonError.refused(commandType, response.error ?? "unknown error")
        }
        return response
    }

    // MARK: Waiting

    /// Waits (scanning from the first record) for a frame matching the predicate.
    public func waitForRecord(timeout: TimeInterval, where predicate: (FrameRecord) -> Bool) throws -> FrameRecord {
        let deadline = Date().addingTimeInterval(timeout)
        cond.lock()
        defer { cond.unlock() }
        while true {
            if let record = records.first(where: predicate) { return record }
            if closedFlag { throw DaemonError.connectionClosed }
            if !cond.wait(until: deadline) {
                if let record = records.first(where: predicate) { return record }
                throw DaemonError.eventTimeout("matching frame")
            }
        }
    }

    /// Waits for a frame whose effective type is `eventType` — either a
    /// `session_event` payload (`event.type`) or a bare frame (`type`, e.g.
    /// `session_snapshot_end`, `heartbeats_changed`). The predicate receives the
    /// event payload for wrapped frames, or the whole frame for bare ones.
    public func waitForSessionEvent(
        _ eventType: String,
        timeout: TimeInterval,
        where predicate: (JSONDictionary) -> Bool = { _ in true }
    ) throws -> FrameRecord {
        try waitForRecord(timeout: timeout) { record in
            guard record.frameType == eventType else { return false }
            return predicate(record.sessionEvent ?? record.raw)
        }
    }

    /// Snapshot of every received non-response frame, in arrival order.
    public func snapshotRecords() -> [FrameRecord] {
        cond.lock()
        defer { cond.unlock() }
        return records
    }

    public var isClosed: Bool {
        cond.lock()
        defer { cond.unlock() }
        return closedFlag
    }

    /// Closes the socket (detaches from any session; the worker keeps running).
    public func close() {
        closeSocket()
    }

    // MARK: Internals

    private func closeSocket() {
        guard fd >= 0 else { return }
        Darwin.shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }

    private func writeLine(_ line: String) throws {
        guard let data = line.data(using: .utf8) else { throw DaemonError.encodingFailed }
        var sent = 0
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            while sent < data.count {
                let n = Darwin.send(fd, raw.baseAddress!.advanced(by: sent), data.count - sent, 0)
                if n <= 0 { throw DaemonError.writeFailed(errno) }
                sent += n
            }
        }
    }

    private func readerMain() {
        var splitter = JSONLineBuffer()
        var scratch = [UInt8](repeating: 0, count: 1 << 16)

        while true {
            let n = Darwin.recv(fd, &scratch, scratch.count, 0)
            if n <= 0 { break }
            let lines = splitter.feed(Data(scratch[0..<n]))
            for line in lines {
                guard let json = JSONText.parseObject(line) else { continue }
                route(json, rawLine: String(decoding: line, as: UTF8.self))
            }
        }

        cond.lock()
        closedFlag = true
        cond.broadcast()
        cond.unlock()
    }

    private func route(_ json: JSONDictionary, rawLine: String) {
        if json["type"] as? String == "response",
           let response = DaemonResponse.decode(json) {
            cond.lock()
            if pendingIDs.contains(response.id) {
                responses[response.id] = response
                cond.broadcast()
                cond.unlock()
            } else {
                cond.unlock()
            }
            return
        }

        if let hello = DaemonHello.decode(json) {
            cond.lock()
            self.hello = hello
            cond.unlock()
        }

        let record = FrameRecord(receivedAt: Date(), raw: json, rawLine: rawLine)
        cond.lock()
        records.append(record)
        cond.broadcast()
        cond.unlock()
        onRecord?(record)
    }

    // MARK: Socket discovery

    /// Discovers the default daemon socket at runtime: `prime-agent status --json`
    /// exposes `socketPath` per daemon; prefer the entry with `isDefault: true`.
    public static func discoverSocketPath(
        cliPath: String = "prime-agent",
        timeout: TimeInterval = 15
    ) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [cliPath, "status", "--json"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            process.terminate()
            throw DaemonError.responseTimeout("prime-agent status --json", timeout)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let entries = (try? JSONSerialization.jsonObject(with: data)) as? [JSONDictionary] else {
            throw DaemonError.connectFailed("prime-agent status --json", 0)
        }
        let entry = entries.first { $0["isDefault"] as? Bool == true } ?? entries.first
        guard let path = entry?["socketPath"] as? String, !path.isEmpty else {
            throw DaemonError.connectFailed("prime-agent status --json", 0)
        }
        return path
    }
}
