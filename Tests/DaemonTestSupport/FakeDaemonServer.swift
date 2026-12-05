import Foundation
import Darwin

import DaemonKit

/// A scriptable fake `prime-agent.daemon` server on a real local Unix socket
/// (requirements A7, issue #11 integration tests).
///
/// Binds a throwaway socket in the temp directory, accepts any number of sequential
/// client connections, records every command envelope it receives, and lets each test
/// script responses and events (including slow `daemon_hello`, chunked/large frames,
/// and abrupt connection drops for the reconnect path). Commands the script does not
/// handle get a plain success response, so unscripted verbs never hang a test.
public final class FakeDaemonServer: @unchecked Sendable {
    // All mutable state is confined to `stateQueue` or per-client queues.
    private let stateQueue = DispatchQueue(label: "fake-daemon-server.state")
    private var listenFD: Int32 = -1
    private var acceptThread: Thread?
    private var clients: [Client] = []
    private var acceptRunning = false
    private let socketPath: String
    private let helloDelay: TimeInterval

    /// Every command envelope received, in arrival order.
    private var receivedCommands: [ReceivedCommand] = []
    /// Optional per-command script; unhandled commands answer a plain success.
    /// Lock-protected so tests can install it while the server is running.
    private let handlerLock = NSLock()
    private var _onCommand: (@Sendable (ReceivedCommand, Client) -> Void)?
    public var onCommand: (@Sendable (ReceivedCommand, Client) -> Void)? {
        get {
            handlerLock.lock()
            defer { handlerLock.unlock() }
            return _onCommand
        }
        set {
            handlerLock.lock()
            defer { handlerLock.unlock() }
            _onCommand = newValue
        }
    }

    // MARK: - Test-facing value types

    /// One received command envelope (raw JSON dictionary, hence unchecked Sendable —
    /// the server hands it out only through copies taken on the state queue).
    public struct ReceivedCommand: @unchecked Sendable {
        public let clientId: String
        public let id: String
        public let command: JSONDictionary

        public var type: String { command["type"] as? String ?? "" }
    }

    /// Per-client JSONL buffer, lock-protected so read handlers can be @Sendable.
    final class SplitterBox: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = JSONLineBuffer()

        func feed(_ data: Data) -> [Data] {
            lock.lock()
            defer { lock.unlock() }
            return buffer.feed(data)
        }
    }

    /// One connected client the script can respond through.
    public final class Client: @unchecked Sendable {
        let fd: Int32
        private let writeQueue: DispatchQueue
        private weak var server: FakeDaemonServer?
        private(set) var closed = false

        init(fd: Int32, server: FakeDaemonServer) {
            self.fd = fd
            self.server = server
            self.writeQueue = DispatchQueue(label: "fake-daemon-client.\(fd)")
        }

        /// Sends one JSON frame as a single write.
        public func send(_ json: JSONDictionary) {
            sendRaw(JSONText.compact(json) + "\n")
        }

        /// Sends raw bytes (already framed or deliberately partial).
        public func sendRaw(_ text: String) {
            guard let data = text.data(using: .utf8) else { return }
            sendData(data)
        }

        /// Sends pre-encoded bytes.
        public func sendData(_ data: Data) {
            writeQueue.async { [weak self] in
                guard let self, !self.closed else { return }
                data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                    var sent = 0
                    while sent < data.count {
                        let n = Darwin.send(self.fd, raw.baseAddress!.advanced(by: sent), data.count - sent, 0)
                        if n > 0 {
                            sent += n
                            continue
                        }
                        if errno == EINTR { continue }
                        if errno == EAGAIN {
                            var descriptor = pollfd(fd: self.fd, events: Int16(POLLOUT), revents: 0)
                            if Darwin.poll(&descriptor, 1, 200) > 0 { continue }
                            return
                        }
                        return
                    }
                }
            }
        }

        /// Sends one JSON frame split into `chunkSize`-byte writes strictly in order on
        /// `writeQueue`, avoiding `asyncAfter` timer-coalescing reordering under CI load.
        public func sendChunked(_ json: JSONDictionary, chunkSize: Int, chunkPause: TimeInterval = 0.001) {
            let text = JSONText.compact(json) + "\n"
            let data = Data(text.utf8)
            let step = max(chunkSize, 1)
            let pauseMicros = useconds_t(max(0, Int(chunkPause * 1_000_000)))
            writeQueue.async { [weak self] in
                guard let self, !self.closed else { return }
                data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                    var offset = 0
                    while offset < data.count && !self.closed {
                        let end = min(offset + step, data.count)
                        var sent = offset
                        while sent < end && !self.closed {
                            let n = Darwin.send(self.fd, raw.baseAddress!.advanced(by: sent), end - sent, 0)
                            if n > 0 {
                                sent += n
                                continue
                            }
                            if errno == EINTR { continue }
                            if errno == EAGAIN {
                                var descriptor = pollfd(fd: self.fd, events: Int16(POLLOUT), revents: 0)
                                if Darwin.poll(&descriptor, 1, 2_000) > 0 { continue }
                                return
                            }
                            return
                        }
                        offset = end
                        if offset < data.count && pauseMicros > 0 {
                            usleep(pauseMicros)
                        }
                    }
                }
            }
        }

        /// Responds to a command envelope by id.
        public func respond(to command: ReceivedCommand, success: Bool, data: Any? = nil, error: String? = nil) {
            var json: JSONDictionary = [
                "type": "response",
                "id": command.id,
                "command": command.type,
                "success": success,
            ]
            if let data { json["data"] = data }
            if let error { json["error"] = error }
            send(json)
        }

        /// Abruptly drops this client (the listening socket stays up).
        public func close() {
            writeQueue.async { [weak self] in
                guard let self, !self.closed else { return }
                self.closed = true
                Darwin.shutdown(self.fd, SHUT_RDWR)
                Darwin.close(self.fd)
                self.server?.forget(self)
            }
        }
    }

    // MARK: - Lifecycle

    /// Starts listening on a fresh temp socket path. `helloDelay` delays the
    /// `daemon_hello` after accept (the slow-handshake scenario); `helloOverride`
    /// replaces the greeting frame (the protocol-mismatch scenario);
    /// `silentHello` accepts connections but never greets (the dead-daemon
    /// handshake-timeout scenario).
    public static func start(
        helloDelay: TimeInterval = 0,
        helloOverride: JSONDictionary? = nil,
        silentHello: Bool = false
    ) throws -> FakeDaemonServer {
        // Keep the path short: sockaddr_un.sun_path is 104 bytes on macOS and the
        // per-user temp directory prefix already eats into that budget.
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("pc-fake-\(UUID().uuidString.prefix(12))")
            .path
        let server = FakeDaemonServer(
            socketPath: path,
            helloDelay: helloDelay,
            helloOverride: helloOverride,
            silentHello: silentHello
        )
        try server.bindAndListen()
        server.startAccepting()
        return server
    }

    /// The greeting line, pre-encoded so delayed sends stay Sendable-clean.
    private let helloData: Data

    private let silentHello: Bool

    private init(
        socketPath: String,
        helloDelay: TimeInterval,
        helloOverride: JSONDictionary?,
        silentHello: Bool
    ) {
        self.socketPath = socketPath
        self.helloDelay = helloDelay
        self.silentHello = silentHello
        let hello: JSONDictionary = helloOverride ?? [
            "type": "daemon_hello",
            "protocol": ["name": "prime-agent.daemon", "version": 7],
            "appVersion": "fake-0.1",
            "serverCapabilities": [
                "attach_snapshot", "chunked_snapshot", "event_sequence",
                "abort_and_send_queued", "side_question_transcript",
            ],
        ]
        self.helloData = Data((JSONText.compact(hello) + "\n").utf8)
    }

    deinit {
        stop()
    }

    private func bindAndListen() throws {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DaemonError.socketCreateFailed(errno) }
        listenFD = fd
        // Non-blocking listener so the accept loop polls instead of blocking in
        // accept() forever (a blocked accept would survive stop()).
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        Darwin.unlink(socketPath)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        precondition(pathBytes.count < MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: pathBytes) }

        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw DaemonError.connectFailed(socketPath, errno)
        }
    }

    private func startAccepting() {
        acceptRunning = true
        let thread = Thread { [weak self] in
            while let self, self.acceptRunning {
                // Poll for a pending connection, then accept (non-blocking fd).
                var descriptor = pollfd(fd: self.listenFD, events: Int16(POLLIN), revents: 0)
                let ready = Darwin.poll(&descriptor, 1, 200)
                if ready <= 0 { continue }
                let clientFD = Darwin.accept(self.listenFD, nil, nil)
                if clientFD < 0 { continue }
                self.acceptClient(fd: clientFD)
            }
        }
        thread.name = "fake-daemon-accept"
        thread.start()
        acceptThread = thread
    }

    private func acceptClient(fd: Int32) {
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        let client = Client(fd: fd, server: self)
        stateQueue.async { [weak self] in
            self?.clients.append(client)
        }

        if silentHello {
            // Accept and stay silent: the client's handshake wait must time out.
        } else if helloDelay > 0 {
            let delayedHello = helloData
            stateQueue.asyncAfter(deadline: .now() + helloDelay) { [weak client] in
                client?.sendData(delayedHello)
            }
        } else {
            client.sendData(helloData)
        }

        startReading(client)
    }

    private func startReading(_ client: Client) {
        let source = DispatchSource.makeReadSource(fileDescriptor: client.fd, queue: stateQueue)
        let splitter = SplitterBox()
        let clientFD = client.fd
        source.setEventHandler { [weak self, weak client] in
            guard let self, let client else { return }
            var scratch = [UInt8](repeating: 0, count: 1 << 16)
            while true {
                let n = Darwin.recv(clientFD, &scratch, scratch.count, 0)
                if n > 0 {
                    for line in splitter.feed(Data(scratch[0..<n])) {
                        self.handleLine(line, from: client)
                    }
                    continue
                }
                if n == 0 || (errno != EAGAIN && errno != EINTR) {
                    source.cancel()
                    return
                }
                return
            }
        }
        source.setCancelHandler { [weak self, weak client] in
            self?.forget(client)
        }
        source.resume()
        // Keep the source alive alongside the client (confined to the state queue).
        let key = ObjectIdentifier(client)
        stateQueue.async { [weak self] in
            self?.clientReadSources[key] = source
        }
    }

    /// Mutated only on `stateQueue`.
    private var clientReadSources: [ObjectIdentifier: DispatchSourceRead] = [:]

    /// Runs on `stateQueue` (the read sources' queue).
    private func handleLine(_ line: Data, from client: Client) {
        guard let json = JSONText.parseObject(line),
              json["type"] as? String == "command",
              let id = json["id"] as? String,
              let command = json["command"] as? JSONDictionary else { return }
        let received = ReceivedCommand(
            clientId: json["clientId"] as? String ?? "",
            id: id,
            command: command
        )
        receivedCommands.append(received)
        let handler = onCommand
        if let handler {
            handler(received, client)
        } else {
            client.respond(to: received, success: true)
        }
    }

    private func forget(_ client: Client?) {
        guard let client else { return }
        stateQueue.async { [weak self] in
            self?.clients.removeAll { $0 === client }
            self?.clientReadSources.removeValue(forKey: ObjectIdentifier(client))
        }
    }

    // MARK: - Test helpers

    /// Snapshot of every received command, in arrival order.
    public func received() -> [ReceivedCommand] {
        stateQueue.sync { receivedCommands }
    }

    /// The most recently accepted client (reconnect scenarios produce a second one).
    public func latestClient() -> Client? {
        stateQueue.sync { clients.last }
    }

    public func clientCount() -> Int {
        stateQueue.sync { clients.count }
    }

    /// Drops every connected client; the listening socket stays up, so clients that
    /// reconnect find the server again.
    public func dropClients() {
        let current: [Client] = stateQueue.sync { clients }
        for client in current { client.close() }
    }

    /// The temp socket path this server listens on.
    public var path: String { socketPath }

    /// Shuts the server down completely and removes the socket file.
    public func stop() {
        stateQueue.sync {
            acceptRunning = false
            let current = clients
            clients.removeAll()
            clientReadSources.removeAll()
            for client in current {
                Darwin.shutdown(client.fd, SHUT_RDWR)
                Darwin.close(client.fd)
            }
            if listenFD >= 0 {
                Darwin.shutdown(listenFD, SHUT_RDWR)
                Darwin.close(listenFD)
                listenFD = -1
            }
        }
        try? FileManager.default.removeItem(atPath: socketPath)
    }

    // MARK: - Frame builders (S1-verified shapes, synthetic values)

    public static func sessionEvent(activeSessionId: String, sequence: Int, event: JSONDictionary) -> JSONDictionary {
        [
            "type": "session_event",
            "activeSessionId": activeSessionId,
            "event": event,
            "meta": ["sequence": sequence, "cursor": ["generation": "g1", "sequence": sequence]],
        ]
    }

    public static func messageEnd(message: JSONDictionary) -> JSONDictionary {
        ["type": "message_end", "message": message]
    }

    public static func userMessage(_ text: String) -> JSONDictionary {
        ["role": "user", "content": text, "timestamp": 1_797_000_000_000]
    }

    public static func assistantMessage(_ text: String, stopReason: String = "stop") -> JSONDictionary {
        [
            "role": "assistant",
            "content": [["type": "text", "text": text]],
            "stopReason": stopReason,
            "timestamp": 1_797_000_000_001,
        ]
    }

    public static func hiddenCustomMessage(customType: String, content: String) -> JSONDictionary {
        [
            "role": "custom",
            "customType": customType,
            "display": false,
            "content": content,
            "timestamp": 1_797_000_000_002,
        ]
    }

    public static func actionUpdate(queuedCount: Int, activeLabel: String? = nil) -> JSONDictionary {
        var actions: JSONDictionary = [
            "queuedCount": queuedCount,
            "steering": [] as [String],
            "followUps": [] as [String],
        ]
        if let activeLabel {
            actions["active"] = ["kind": "turn", "phase": "committing", "label": activeLabel]
        }
        return ["type": "session_action_update", "actions": actions]
    }

    public static func rlmChildUpdate(
        id: String,
        sessionName: String,
        status: String,
        answerPreview: String? = nil
    ) -> JSONDictionary {
        var child: JSONDictionary = [
            "id": id,
            "activeSessionId": "child-of-\(sessionName)",
            "sessionName": sessionName,
            "status": status,
            "durationMs": 42,
            "model": "example-provider/example-model",
        ]
        if let answerPreview { child["answerPreview"] = answerPreview }
        return ["type": "rlm_child_update", "child": child]
    }

    public static func sideQuestionEvent(id: String, question: String, answer: String, status: String) -> JSONDictionary {
        [
            "type": "side_question_event",
            "activeSessionId": "session-alpha",
            "event": ["id": id, "question": question, "answer": answer, "status": status],
        ]
    }
}
