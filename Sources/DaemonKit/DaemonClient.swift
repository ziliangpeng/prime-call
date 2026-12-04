import Foundation

import CallCore

/// The production `prime-agent.daemon` v7 client (issue #11, requirements A1, A2).
///
/// An actor wrapping one Unix-socket connection with:
///
/// - **Framing**: JSONL through `JSONLineBuffer`, tolerating arbitrary chunk splits
///   and multi-megabyte frames (all parsing happens here, on the actor, from `Data`).
/// - **Handshake**: `connect()` waits for `daemon_hello` (however slowly it arrives)
///   and validates the protocol name and a `>= 7` version.
/// - **Session lifecycle**: `listSessions`, `createSession`, `attach`, `detach`.
/// - **Turn control**: `prompt` (optionally carrying a hidden `customMessage` with
///   `display: false` for Voice Mode context), `steer`, `stop`
///   (`abort_and_clear_queue` + `resume_queue` — verified S1: every abort suspends
///   queued input, and `resume_queue` restores admission even when it answers
///   `success: false`), `resumeQueue`, `appendCustomMessage`.
/// - **Side questions** (A3 `ask_about_result`): `askSideQuestion` sends
///   `start_side_question` and collects the terminal `side_question_event` frame.
/// - **Reconnect (I8)**: on connection loss while connected-on-purpose, the client
///   reconnects with exponential backoff, re-attaches, and drops every replayed
///   frame whose event sequence is at or below the high-water mark, so a replayed
///   prefix of daemon events can never surface twice.
///
/// Command verbs stay the daemon's raw vocabulary only inside this file; callers use
/// the typed surface or `DaemonCommand` through `DaemonClientProtocol`.
public actor DaemonClient: DaemonClientProtocol {
    // MARK: - Configuration and results

    /// Where the daemon socket comes from: an explicit path (tests, power users) or
    /// runtime discovery through `prime-agent status --json`.
    public struct Configuration: Sendable {
        public enum SocketSource: Sendable {
            case path(String)
            case discover(cliPath: String = "prime-agent")
        }

        public var socket: SocketSource
        /// How long to wait for `daemon_hello` after the socket connects (S1: it can
        /// arrive slowly relative to the connection).
        public var helloTimeout: TimeInterval = 15
        public var commandTimeout: TimeInterval = 30
        /// How long to wait for the attach snapshot end frame.
        public var snapshotTimeout: TimeInterval = 30
        public var discoveryTimeout: TimeInterval = 15
        /// Automatic reconnect with exponential backoff while `connect()`ed.
        public var reconnect = true
        public var reconnectInitialDelay: TimeInterval = 0.5
        public var reconnectMultiplier: Double = 2
        public var reconnectMaxDelay: TimeInterval = 30

        public init(socket: SocketSource) {
            self.socket = socket
        }
    }

    /// One row of the daemon's `list` response.
    public struct SessionSummary: Sendable, Equatable {
        public let activeSessionId: String
        public let sessionName: String?
        public let model: String?
        public let isDefault: Bool?
        public let attachedClients: Int?
        public let sessionFile: String?

        public init(
            activeSessionId: String,
            sessionName: String? = nil,
            model: String? = nil,
            isDefault: Bool? = nil,
            attachedClients: Int? = nil,
            sessionFile: String? = nil
        ) {
            self.activeSessionId = activeSessionId
            self.sessionName = sessionName
            self.model = model
            self.isDefault = isDefault
            self.attachedClients = attachedClients
            self.sessionFile = sessionFile
        }
    }

    /// The `create` response: the live short id (not the on-disk file id).
    public struct CreatedSession: Sendable, Equatable {
        public let activeSessionId: String
        public let sessionFile: String?

        public init(activeSessionId: String, sessionFile: String?) {
            self.activeSessionId = activeSessionId
            self.sessionFile = sessionFile
        }
    }

    /// The `attach` result, including the snapshot's high-water event sequence.
    public struct AttachResult: Sendable, Equatable {
        public let sessionID: String
        public let lastEventSequence: Int?

        public init(sessionID: String, lastEventSequence: Int?) {
            self.sessionID = sessionID
            self.lastEventSequence = lastEventSequence
        }
    }

    /// A hidden custom message (`display: false`): reaches the model's context, stays
    /// invisible in the transcript, persists across turns (verified S1). `timestamp`
    /// is a required u64 epoch-milliseconds number — a missing or string timestamp
    /// fails the whole turn.
    public struct HiddenCustomMessage: Sendable, Equatable {
        public let customType: String
        public let content: String

        public init(customType: String, content: String) {
            self.customType = customType
            self.content = content
        }

        /// The wire shape the daemon parses (S1-verified field set).
        public func wireDictionary(nowMilliseconds: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> JSONDictionary {
            [
                "role": "custom",
                "customType": customType,
                "display": false,
                "content": content,
                "timestamp": nowMilliseconds,
            ]
        }
    }

    /// The `daemon_hello` contents, as a Sendable summary for callers.
    public struct HelloInfo: Sendable, Equatable {
        public let protocolName: String
        public let protocolVersion: Int
        public let schemaId: String?
        public let appVersion: String?
        public let serverCapabilities: [String]

        public init(
            protocolName: String,
            protocolVersion: Int,
            schemaId: String?,
            appVersion: String?,
            serverCapabilities: [String]
        ) {
            self.protocolName = protocolName
            self.protocolVersion = protocolVersion
            self.schemaId = schemaId
            self.appVersion = appVersion
            self.serverCapabilities = serverCapabilities
        }
    }

    // MARK: - State

    /// The PR2 voice envelope as a hidden custom message (issue #36): the
    /// daemon's `steer` command has no `customMessage` field, so a voice-origin
    /// steer delivers its envelope as an appended hidden custom message
    /// immediately before the steer itself (S1: `append_custom_message` persists
    /// in model context without starting a turn).
    public static func envelopeMessage(_ envelope: String) -> HiddenCustomMessage {
        HiddenCustomMessage(customType: "prime_call_voice_envelope", content: envelope)
    }

    /// Sendable projection of a response envelope for in-actor waits: the raw JSON
    /// bytes cross the await; parsing back into `DaemonResponse` happens on the actor.
    struct WireResponse: Sendable {
        let id: String
        let commandType: String
        let success: Bool
        let errorMessage: String?
        let rawJSON: Data

        var decoded: DaemonResponse? {
            guard let json = JSONText.parseObject(rawJSON) else { return nil }
            return DaemonResponse.decode(json)
        }
    }

    public nonisolated let clientId: String
    public nonisolated let configuration: Configuration

    private var transport: DaemonSocketTransport?
    private var buffer = JSONLineBuffer()
    private var hello: DaemonHello?
    private var wantConnected = false
    private var nextCommandNumber = 0
    private var nextSideQuestionNumber = 0

    /// In-flight command waits, keyed by envelope id.
    private var pendingSlots: [String: AsyncSlot<WireResponse>] = [:]
    private var helloSlot: AsyncSlot<Void>?
    private var snapshotSlot: AsyncSlot<Int?>?
    private var sideQuestionSlots: [String: AsyncSlot<String>] = [:]

    /// Attached session; re-attached automatically after a reconnect.
    public private(set) var attachedSession: String?

    /// High-water daemon event sequence seen (I8 dedup cursor). Frames at or below it
    /// are replays and are dropped before mapping.
    private var lastEventSequence: Int?
    /// Synthetic, always-negative sequence numbers for snapshot messages (real daemon
    /// sequences are non-negative, so the two never collide). Reconciling snapshot
    /// content with live sequences is SessionCore's job in a later milestone.
    private var snapshotSequence = Int64(0)

    /// Event fan-out to subscribers.
    private var eventSinks: [UUID: AsyncStream<WorkerEvent>.Continuation] = [:]

    /// Turn-shape tracking for `turnStarted` / `turnEnded` mapping.
    private var currentTurn: (id: TurnID, assistantText: String)?
    /// The most recent `session_action_update` active label (wake classification).
    private var lastActiveLabel: String?
    /// Own prompts whose follow-up turn start is still unclassified (A4 user turns).
    private var ownPendingPrompts: Set<String> = []
    /// Children seen in `rlm_child_update` (id -> session name) and settled ids.
    private var childNames: [String: String] = [:]
    private var seenChildren: Set<String> = []
    private var settledChildren: Set<String> = []

    private var reconnectTask: Task<Void, Never>?
    private var ingestTask: Task<Void, Never>?
    private var reconnectAttempt = 0

    // MARK: - Lifecycle

    public init(clientId: String? = nil, configuration: Configuration) {
        self.clientId = clientId ?? "prime-call:\(UUID().uuidString)"
        self.configuration = configuration
    }

    public init(socketPath: String, clientId: String? = nil) {
        self.init(
            clientId: clientId,
            configuration: Configuration(socket: .path(socketPath))
        )
    }

    /// Connects and waits for `daemon_hello`. A failed initial connect throws and does
    /// not start the reconnect loop (the caller decides whether to retry); once a
    /// connection has been established, later losses reconnect automatically while
    /// `disconnect()` has not been called.
    public func connect() async throws {
        if transport != nil && hello != nil { return }
        if reconnectTask != nil { return }  // a reconnect is already in flight
        wantConnected = true
        reconnectAttempt = 0
        do {
            try await connectOnce()
        } catch {
            wantConnected = false
            failInFlightWaits(with: error)
            transport?.shutdown()
            transport = nil
            throw error
        }
    }

    public func disconnect() async {
        wantConnected = false
        reconnectTask?.cancel()
        reconnectTask = nil
        let transport = self.transport
        self.transport = nil
        // The transport's close callback reports back through handleTransportClosed,
        // which fails in-flight waits and emits `.disconnected`.
        transport?.shutdown()
    }

    private func connectOnce() async throws {
        let socketPath = try await resolveSocketPath()
        let slot = AsyncSlot<Void>()
        helloSlot = slot
        // Strictly FIFO stream: spawning one unstructured Task per read chunk allows
        // Swift's cooperative pool to reorder chunks mid-frame and corrupt large JSONL lines.
        let (chunkStream, chunkContinuation) = AsyncStream<Data>.makeStream()
        ingestTask?.cancel()
        ingestTask = Task { [weak self] in
            for await chunk in chunkStream {
                guard let self else { break }
                await self.ingest(chunk)
            }
        }
        let transport = try DaemonSocketTransport.connect(
            socketPath: socketPath,
            onBytes: { data in
                chunkContinuation.yield(data)
            },
            onClosed: { [weak self] reason in
                chunkContinuation.finish()
                guard let self else { return }
                Task { await self.handleTransportClosed(reason: reason) }
            }
        )
        self.transport = transport
        buffer = JSONLineBuffer()
        defer { helloSlot = nil }
        do {
            try await slot.wait(timeout: configuration.helloTimeout) { DaemonError.helloTimeout }
        } catch {
            transport.shutdown()
            if self.transport === transport { self.transport = nil }
            throw error
        }
    }

    private func resolveSocketPath() async throws -> String {
        switch configuration.socket {
        case .path(let path):
            return path
        case .discover(let cliPath):
            return try await Self.discoverSocketPath(
                cliPath: cliPath,
                timeout: configuration.discoveryTimeout
            )
        }
    }

    /// Async socket discovery: `prime-agent status --json` → the `isDefault: true`
    /// entry's `socketPath`. Never blocks the actor (the CLI runs out-of-band).
    public static func discoverSocketPath(
        cliPath: String = "prime-agent",
        timeout: TimeInterval = 15
    ) async throws -> String {
        final class OutputBox: @unchecked Sendable {
            private let lock = NSLock()
            private var data = Data()
            func append(_ chunk: Data) {
                lock.lock()
                data.append(chunk)
                lock.unlock()
            }
            func take() -> Data {
                lock.lock()
                defer { lock.unlock() }
                return data
            }
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [cliPath, "status", "--json"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        let box = OutputBox()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            box.append(chunk)
            if chunk.isEmpty { handle.readabilityHandler = nil }
        }

        let terminated = AsyncSlot<Bool>()
        process.terminationHandler = { _ in terminated.complete(.success(true)) }
        do {
            try process.run()
        } catch {
            throw DaemonError.discoveryFailed("\(error)")
        }

        _ = try await terminated.wait(timeout: timeout) {
            DaemonError.discoveryFailed("'\(cliPath) status --json' did not finish within \(timeout)s")
        }

        guard let entries = (try? JSONSerialization.jsonObject(with: box.take())) as? [JSONDictionary] else {
            throw DaemonError.discoveryFailed("'prime-agent status --json' did not return a session list")
        }
        let entry = entries.first { $0["isDefault"] as? Bool == true } ?? entries.first
        guard let path = entry?["socketPath"] as? String, !path.isEmpty else {
            throw DaemonError.discoveryFailed("no default daemon socket path in the status output")
        }
        return path
    }

    // MARK: - DaemonClientProtocol

    public func send(_ command: DaemonCommand) async throws {
        switch command {
        case .prompt(let text, let envelope):
            _ = try await prompt(text, hiddenContext: envelope.map(Self.envelopeMessage))
        case .followUp(let text, let envelope):
            _ = try await prompt(text, asFollowUp: true, hiddenContext: envelope.map(Self.envelopeMessage))
        case .steer(let text, let envelope):
            if let envelope {
                try await appendCustomMessage(Self.envelopeMessage(envelope))
            }
            _ = try await steer(text)
        case .abort:
            try await stop()
        }
    }

    // MARK: - Command plumbing

    /// Sends one raw daemon command and awaits its response envelope. A `success:
    /// false` response is returned, not thrown — refusals are protocol data.
    /// Convenience overload with no fields so callers outside the actor never send a non-Sendable default dictionary (Swift 6.0 CI compatibility).
    @discardableResult
    public func sendCommand(
        _ type: String,
        timeout: TimeInterval? = nil
    ) async throws -> DaemonResponse {
        try await sendCommand(type, [:], timeout: timeout)
    }

    @discardableResult
    public func sendCommand(
        _ type: String,
        _ fields: JSONDictionary,
        timeout: TimeInterval? = nil
    ) async throws -> DaemonResponse {
        guard let transport else { throw DaemonError.connectionClosed }
        guard hello != nil else { throw DaemonError.handshakeIncomplete }

        nextCommandNumber += 1
        let id = "cmd_\(nextCommandNumber)"
        var command = fields
        command["type"] = type
        let line = try CommandEnvelope.line(id: id, clientId: clientId, command: command)

        // Register the slot before writing so an instant response cannot be lost.
        let slot = AsyncSlot<WireResponse>()
        pendingSlots[id] = slot
        do {
            try await transport.write(Data(line.utf8))
        } catch {
            pendingSlots.removeValue(forKey: id)
            throw error
        }
        defer { pendingSlots.removeValue(forKey: id) }
        let effectiveTimeout = timeout ?? configuration.commandTimeout
        let wire = try await slot.wait(timeout: effectiveTimeout) {
            DaemonError.responseTimeout(type, effectiveTimeout)
        }
        guard let response = wire.decoded else { throw DaemonError.encodingFailed }
        return response
    }

    private func scoped(_ fields: JSONDictionary) throws -> JSONDictionary {
        guard let sessionID = attachedSession else { throw DaemonError.notAttached }
        var scoped = fields
        scoped["activeSessionId"] = sessionID
        return scoped
    }

    // MARK: - Session lifecycle

    @discardableResult
    public func listSessions(includeAll: Bool = true) async throws -> [SessionSummary] {
        let response = try await sendCommand("list", ["all": includeAll])
        guard response.success else {
            throw DaemonError.refused("list", response.error ?? "unknown error")
        }
        let rows = (response.dataDictionary?["sessions"] as? [Any]) ?? []
        return rows.compactMap { row in
            guard let row = row as? JSONDictionary,
                  let activeSessionId = row["activeSessionId"] as? String else { return nil }
            return SessionSummary(
                activeSessionId: activeSessionId,
                sessionName: row["sessionName"] as? String,
                model: row["model"] as? String,
                isDefault: row["isDefault"] as? Bool,
                attachedClients: row["attachedClients"] as? Int,
                sessionFile: row["sessionFile"] as? String
            )
        }
    }

    @discardableResult
    public func createSession(
        cwd: String? = nil,
        provider: String? = nil,
        model: String? = nil
    ) async throws -> CreatedSession {
        var config: JSONDictionary = [:]
        if let cwd { config["cwd"] = cwd }
        if let provider { config["provider"] = provider }
        if let model { config["model"] = model }
        let response = try await sendCommand("create", ["config": config])
        guard response.success, let data = response.dataDictionary,
              let activeSessionId = data["activeSessionId"] as? String else {
            throw DaemonError.refused("create", response.error ?? "unknown error")
        }
        return CreatedSession(
            activeSessionId: activeSessionId,
            sessionFile: data["sessionFile"] as? String
        )
    }

    /// Attaches to a session and waits for the (chunked) snapshot end frame, whose
    /// `lastEventSequence` seeds the I8 dedup cursor.
    @discardableResult
    public func attach(to sessionID: String) async throws -> AttachResult {
        let lastSequence = try await performAttach(sessionID: sessionID)
        attachedSession = sessionID
        return AttachResult(sessionID: sessionID, lastEventSequence: lastSequence)
    }

    public func detach() async throws {
        let response = try await sendCommand("detach", try scoped([:]))
        guard response.success else {
            throw DaemonError.refused("detach", response.error ?? "unknown error")
        }
        attachedSession = nil
    }

    private func performAttach(sessionID: String) async throws -> Int? {
        let slot = AsyncSlot<Int?>()
        snapshotSlot = slot
        defer {
            if snapshotSlot === slot { snapshotSlot = nil }
        }
        let response = try await sendCommand("attach", [
            "activeSessionId": sessionID,
            "capabilities": ["attach_snapshot", "event_sequence", "chunked_snapshot"],
        ])
        guard response.success else {
            throw DaemonError.refused("attach", response.error ?? "unknown error")
        }
        return try await slot.wait(timeout: configuration.snapshotTimeout) {
            DaemonError.eventTimeout("session snapshot end frame")
        }
    }

    // MARK: - Turn control

    /// Sends a visible prompt. `asFollowUp` queues it behind a running turn
    /// (`streamingBehavior: "followUp"` + `queueIfBusy`, verified S1).
    /// `hiddenContext` rides along as a `customMessage` with `display: false`
    /// (Voice Mode context the model reads but the transcript never shows).
    @discardableResult
    public func prompt(
        _ text: String,
        asFollowUp: Bool = false,
        hiddenContext: HiddenCustomMessage? = nil
    ) async throws -> DaemonResponse {
        var fields: JSONDictionary = ["message": text]
        if asFollowUp {
            fields["streamingBehavior"] = "followUp"
            fields["queueIfBusy"] = true
        }
        if let hiddenContext {
            fields["customMessage"] = hiddenContext.wireDictionary()
        }
        let response = try await sendCommand("prompt", try scoped(fields))
        guard response.success else {
            throw DaemonError.refused("prompt", response.error ?? "unknown error")
        }
        ownPendingPrompts.insert(text)
        return response
    }

    /// Redirects a running worker; delivered as a genuine user message at the next
    /// turn boundary (verified S1, latency ~1 ms).
    @discardableResult
    public func steer(_ text: String) async throws -> DaemonResponse {
        let response = try await sendCommand("steer", try scoped(["message": text]))
        guard response.success else {
            throw DaemonError.refused("steer", response.error ?? "unknown error")
        }
        return response
    }

    /// The Stop button (P6, verified S1): `abort_and_clear_queue` kills the running
    /// turn and tools and drops the queue — and every abort leaves queued input
    /// suspended, so `resume_queue` must follow. `resume_queue` on an empty queue
    /// answers `success: false` yet still restores admission; that refusal is
    /// expected and swallowed here.
    public func stop() async throws {
        let aborted = try await sendCommand("abort_and_clear_queue", try scoped([:]))
        guard aborted.success else {
            throw DaemonError.refused("abort_and_clear_queue", aborted.error ?? "unknown error")
        }
        _ = try await sendCommand("resume_queue", try scoped([:]))
    }

    /// Restores input admission after an abort. Returns the raw response so callers
    /// can see the verified `success: false`-with-empty-queue nuance.
    @discardableResult
    public func resumeQueue() async throws -> DaemonResponse {
        try await sendCommand("resume_queue", try scoped([:]))
    }

    /// Appends a hidden custom message to the session context without starting a
    /// turn. Rides in the `message` field (`customMessage` is a malformed command
    /// here — verified S1).
    public func appendCustomMessage(_ message: HiddenCustomMessage) async throws {
        let response = try await sendCommand(
            "append_custom_message",
            try scoped(["message": message.wireDictionary()])
        )
        guard response.success else {
            throw DaemonError.refused("append_custom_message", response.error ?? "unknown error")
        }
    }

    // MARK: - Side questions (A3 ask_about_result)

    /// Asks one side question against the attached session: sends
    /// `start_side_question` and suspends until the terminal `side_question_event`
    /// frame arrives (`complete` -> the answer; `cancelled` -> an error).
    public func askSideQuestion(
        _ question: String,
        previousTurns: Int? = nil,
        timeout: TimeInterval = 120
    ) async throws -> String {
        nextSideQuestionNumber += 1
        let id = "sq-\(nextSideQuestionNumber)"
        var fields: JSONDictionary = [
            "sideQuestionId": id,
            "question": question,
        ]
        if let previousTurns { fields["previousTurns"] = previousTurns }

        let slot = AsyncSlot<String>()
        sideQuestionSlots[id] = slot
        defer { sideQuestionSlots.removeValue(forKey: id) }

        let response = try await sendCommand("start_side_question", try scoped(fields))
        guard response.success else {
            throw DaemonError.refused("start_side_question", response.error ?? "unknown error")
        }
        return try await slot.wait(timeout: timeout) {
            DaemonError.eventTimeout("side question \(id)")
        }
    }

    /// Aborts a running side question. The terminal `cancelled` frame fails the
    /// matching `askSideQuestion` wait.
    @discardableResult
    public func abortSideQuestion(id: String) async throws -> DaemonResponse {
        let response = try await sendCommand(
            "abort_side_question",
            try scoped(["sideQuestionId": id])
        )
        guard response.success else {
            throw DaemonError.refused("abort_side_question", response.error ?? "unknown error")
        }
        return response
    }

    // MARK: - Event stream

    /// Subscribes to normalized `WorkerEvent`s. Every call returns an independent
    /// stream; cancel the consuming task to unsubscribe.
    public func events() -> AsyncStream<WorkerEvent> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .unbounded) { continuation in
            continuation.onTermination = { _ in
                Task { await self.removeSink(id) }
            }
            // The stream's build closure runs synchronously inside the actor, so the
            // registration task inherits the actor's isolation (no hop).
            Task { self.addSink(id, continuation: continuation) }
        }
    }

    private func addSink(_ id: UUID, continuation: AsyncStream<WorkerEvent>.Continuation) {
        eventSinks[id] = continuation
    }

    private func removeSink(_ id: UUID) {
        eventSinks.removeValue(forKey: id)
    }

    private func emit(_ event: WorkerEvent) {
        for continuation in eventSinks.values {
            continuation.yield(event)
        }
    }

    /// The `daemon_hello` summary, once the handshake completed.
    public func helloInfo() -> HelloInfo? {
        hello.map { greeting in
            HelloInfo(
                protocolName: greeting.protocolName,
                protocolVersion: greeting.protocolVersion,
                schemaId: greeting.schemaId,
                appVersion: greeting.appVersion,
                serverCapabilities: (greeting.raw["serverCapabilities"] as? [Any])?
                    .compactMap { $0 as? String } ?? []
            )
        }
    }

    // MARK: - Ingestion

    private func ingest(_ chunk: Data) {
        for line in buffer.feed(chunk) {
            guard let json = JSONText.parseObject(line) else { continue }
            route(json, line: line)
        }
    }

    private func route(_ json: JSONDictionary, line: Data) {
        if json["type"] as? String == "response" {
            if let slot = pendingSlots[json["id"] as? String ?? ""] {
                slot.complete(.success(WireResponse(
                    id: json["id"] as? String ?? "",
                    commandType: json["command"] as? String ?? "",
                    success: json["success"] as? Bool ?? false,
                    errorMessage: json["error"] as? String,
                    rawJSON: line
                )))
            }
            return
        }
        if let greeting = DaemonHello.decode(json) {
            handleHello(greeting)
            return
        }
        handleFrame(FrameRecord(receivedAt: Date(), raw: json, rawLine: ""))
    }

    private func handleHello(_ greeting: DaemonHello) {
        hello = greeting
        guard greeting.protocolName == CommandEnvelope.protocolName,
              greeting.protocolVersion >= DaemonKit.protocolVersion else {
            helloSlot?.complete(.failure(
                DaemonError.protocolMismatch("\(greeting.protocolName) v\(greeting.protocolVersion)")
            ))
            transport?.shutdown()
            return
        }
        reconnectAttempt = 0
        emit(.connected)
        helloSlot?.complete(.success(()))
    }

    private func handleFrame(_ record: FrameRecord) {
        // I8 replay dedup: a sequence at or below the high-water mark is a replay.
        if let sequence = eventSequence(of: record) {
            if let last = lastEventSequence, sequence <= last { return }
            lastEventSequence = sequence
        }

        switch record.frameType {
        case "session_snapshot_end":
            let endSequence = (record.raw["lastEventSequence"] as? Int) ?? lastEventSequence
            if let endSequence {
                lastEventSequence = max(lastEventSequence ?? endSequence, endSequence)
            }
            snapshotSlot?.complete(.success(endSequence))
        case "session_snapshot_chunk":
            for message in snapshotMessages(in: record) {
                emit(.transcriptAppended(message))
            }
        case "message_end":
            handleMessageEnd(record)
        case "session_action_update":
            handleActionUpdate(record)
        case "rlm_child_update":
            handleChildUpdate(record)
        case "turn_start":
            beginTurn(record)
        case "agent_start":
            // Tolerant: some turns surface as agent_start without a turn_start.
            if currentTurn == nil { beginTurn(record) }
        case "turn_end":
            endTurn()
        case "agent_end":
            // Tolerant: end the turn if turn_end was not seen.
            if currentTurn != nil { endTurn() }
        case "side_question_event":
            handleSideQuestionFrame(record)
        default:
            break
        }
    }

    private func eventSequence(of record: FrameRecord) -> Int? {
        if let sequence = record.metaSequence { return sequence }
        if let cursor = record.raw["meta"] as? JSONDictionary,
           let cursorObject = cursor["cursor"] as? JSONDictionary,
           let sequence = cursorObject["sequence"] as? Int {
            return sequence
        }
        return nil
    }

    // MARK: Frame handlers

    /// `message_end`: the completed transcript message. Hidden custom messages
    /// (`display: false`) are filtered here and in snapshots — hidden means "not
    /// displayed", not "not synced" (verified S1).
    private func handleMessageEnd(_ record: FrameRecord) {
        guard let event = record.sessionEvent,
              let message = WireTranscriptMessage.fromEvent(event) else { return }
        guard !message.isHiddenCustom else { return }

        var identifier: String
        var sequence: Int64
        if let seq = eventSequence(of: record) {
            identifier = "m\(seq)"
            sequence = Int64(seq)
        } else {
            // Sequence-less live message: synthetic negative sequence (daemon
            // sequences are non-negative, so ids never collide).
            snapshotSequence -= 1
            identifier = "m\(snapshotSequence)"
            sequence = snapshotSequence
        }

        if message.role == "assistant" {
            currentTurn?.assistantText = message.textContent ?? ""
        }
        emit(.transcriptAppended(Self.transcriptMessage(
            from: message,
            id: identifier,
            seq: sequence
        )))
    }

    private func handleActionUpdate(_ record: FrameRecord) {
        guard let update = SessionActionUpdate.fromFrame(record) else { return }
        lastActiveLabel = update.activeLabel
        emit(.queueDepth(depth: update.queuedCount))
    }

    private func handleChildUpdate(_ record: FrameRecord) {
        guard let update = RLMChildUpdate.fromFrame(record) else { return }
        let childID = ChildID(update.childId)
        if let name = update.sessionName { childNames[update.childId] = name }
        switch update.status {
        case "running":
            if seenChildren.insert(update.childId).inserted {
                emit(.childSpawned(childID: childID, taskID: nil))
            } else {
                emit(.childProgress(childID: childID))
            }
        case "done", "cancelled", "error":
            if settledChildren.insert(update.childId).inserted {
                emit(.childCompleted(childID: childID))
            }
        default:
            emit(.childProgress(childID: childID))
        }
    }

    private func handleSideQuestionFrame(_ record: FrameRecord) {
        guard let update = SideQuestionUpdate.decode(record) else { return }
        guard let slot = sideQuestionSlots[update.id] else { return }
        switch update.status {
        case "complete":
            slot.complete(.success(update.answer))
        case "cancelled":
            slot.complete(.failure(DaemonError.sideQuestionCancelled(update.id)))
        default:
            break
        }
    }

    // MARK: Turn mapping

    private func beginTurn(_ record: FrameRecord) {
        let sequence = eventSequence(of: record)
        let rawID = (record.sessionEvent?["turnId"] as? String) ?? "turn-\(sequence ?? 0)"
        let turnID = TurnID(rawID)
        let wakeReason = classifyWake(forTurn: turnID)
        currentTurn = (id: turnID, assistantText: "")
        emit(.turnStarted(turnID: turnID, wokenBy: wakeReason))
    }

    private func endTurn() {
        guard let turn = currentTurn else { return }
        currentTurn = nil
        emit(.turnEnded(turnID: turn.id, finalText: turn.assistantText))
    }

    /// Wake classification (A4, verified S1): a turn admitted right after a
    /// `[child-exited: ...]` active-action label is a tracked child's completion
    /// waking the parent; own prompts classify as user turns; anything else is
    /// unsolicited (label carried as the trigger).
    private func classifyWake(forTurn turnID: TurnID) -> WakeReason {
        guard let label = lastActiveLabel else {
            return .unsolicited(trigger: "unknown")
        }
        if label.hasPrefix("[child-exited:") {
            // The label names the child as `child:<sessionName>`.
            for (childID, name) in childNames where label.contains("child:\(name)") {
                return .trackedChild(childID: ChildID(childID))
            }
            return .unsolicited(trigger: label)
        }
        if ownPendingPrompts.remove(label) != nil || ownPendingPrompts.contains(label) {
            ownPendingPrompts.remove(label)
            return .userTurn(turnID: turnID)
        }
        return .unsolicited(trigger: label)
    }

    // MARK: Snapshot parsing

    /// Messages extracted from a `session_snapshot_chunk` frame, with hidden custom
    /// messages (`display: false`) filtered out before they can surface. The chunk
    /// payload shape was not byte-verified in S1 (chunks were suppressed in the
    /// dump), so parsing is tolerant: a `messages` array is honored wherever it
    /// appears in the frame.
    private func snapshotMessages(in record: FrameRecord) -> [TranscriptMessage] {
        let candidates: [Any?] = [
            (record.raw["chunk"] as? JSONDictionary)?["messages"],
            record.raw["messages"],
            record.sessionEvent?["messages"],
        ]
        guard let rawMessages = candidates.compactMap({ $0 as? [Any] }).first else { return [] }
        var messages: [TranscriptMessage] = []
        for element in rawMessages {
            guard let raw = element as? JSONDictionary else { continue }
            let message = WireTranscriptMessage.decode(raw)
            guard !message.isHiddenCustom else { continue }
            snapshotSequence -= 1
            messages.append(Self.transcriptMessage(
                from: message,
                id: "snapshot-\(-snapshotSequence)",
                seq: snapshotSequence
            ))
        }
        return messages
    }

    /// Maps a daemon transcript message onto the `CallCore` shape. Snapshot messages
    /// get negative synthetic sequence numbers (see `snapshotSequence`).
    private static func transcriptMessage(
        from message: WireTranscriptMessage,
        id: String,
        seq: Int64
    ) -> TranscriptMessage {
        let role: TranscriptRole
        switch message.role {
        case "user": role = .user
        case "assistant": role = .assistant
        case "toolResult", "tool": role = .tool
        default: role = .system
        }
        let at = Timestamp(
            millisecondsSinceEpoch: message.timestampMilliseconds ?? 0
        )
        return TranscriptMessage(
            id: MessageID(id),
            seq: seq,
            role: role,
            text: message.textContent ?? "",
            taskID: nil,
            turnID: nil,
            at: at
        )
    }

    // MARK: - Connection loss & reconnect

    private func handleTransportClosed(reason: Error?) {
        let wasConnected = transport != nil
        transport = nil
        hello = nil
        buffer = JSONLineBuffer()
        currentTurn = nil

        failInFlightWaits(with: reason ?? DaemonError.connectionClosed)

        let reasonText = reason.map { "\($0)" }
        emit(.disconnected(reason: reasonText))
        guard wasConnected, wantConnected, configuration.reconnect else { return }
        emit(.reconnecting)
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard reconnectTask == nil else { return }
        reconnectTask = Task { [weak self] in
            await self?.runReconnectLoop()
        }
    }

    private func runReconnectLoop() async {
        defer { reconnectTask = nil }
        while !Task.isCancelled {
            reconnectAttempt += 1
            let delay = min(
                configuration.reconnectInitialDelay
                    * pow(configuration.reconnectMultiplier, Double(reconnectAttempt - 1)),
                configuration.reconnectMaxDelay
            )
            try? await Task.sleep(for: .milliseconds(Int(max(delay, 0.01) * 1000)))
            guard wantConnected, !Task.isCancelled else { return }
            do {
                try await connectOnce()
                // Re-attach so events resume; replayed frames are deduped by the
                // sequence cursor (I8).
                if let sessionID = attachedSession {
                    _ = try await performAttach(sessionID: sessionID)
                }
                return
            } catch {
                continue
            }
        }
    }

    private func failInFlightWaits(with error: any Error) {
        helloSlot?.complete(.failure(error))
        snapshotSlot?.complete(.failure(error))
        for slot in pendingSlots.values { slot.complete(.failure(error)) }
        for slot in sideQuestionSlots.values { slot.complete(.failure(error)) }
    }
}
