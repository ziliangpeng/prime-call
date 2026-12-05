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

    /// One daemon agent run: `agent_start` ... `agent_end` (verified live: ONE prompt
    /// yields one run containing N `turn_start`/`turn_end` pairs, one per model step
    /// of a tool loop). A run maps to ONE worker turn.
    private struct AgentRun {
        let id: TurnID
        /// The latest non-empty assistant text of the run (the final reply wins).
        var assistantText = ""
        /// The `active` label of the action that admitted this run, when one was seen.
        var label: String?
        /// `nil` until the wake is classified and `turnStarted` is emitted.
        var wake: WakeReason?
        /// Began at a bare `turn_start` (no `agent_start` seen, e.g. attached mid-run).
        let implicit: Bool
    }

    private var currentRun: AgentRun?
    private var nextFallbackTurnNumber = 0
    /// The most recent `session_action_update` active label; cleared when a run ends
    /// (the label describes the run that just finished).
    private var lastActiveLabel: String?
    /// Own `prompt`/`followUp` dispatches not yet matched to the run they started,
    /// in dispatch order (A4 user turns).
    private struct PendingPrompt {
        /// Whitespace-normalized prompt text (what an `active` label shows).
        let text: String
        /// The hidden voice envelope sent with it, if any (what a run shows).
        let envelope: String?
    }

    private var ownPendingPrompts: [PendingPrompt] = []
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
        // Registered BEFORE the command is written: the daemon's `agent_start` and
        // user `message_end` can be decoded in the same chunk as the response, before
        // this call resumes.
        let pending = PendingPrompt(text: Self.normalizedPromptText(text), envelope: hiddenContext?.content)
        ownPendingPrompts.append(pending)
        let response: DaemonResponse
        do {
            response = try await sendCommand("prompt", try scoped(fields))
        } catch {
            forgetPendingPrompt(pending)
            throw error
        }
        guard response.success else {
            forgetPendingPrompt(pending)
            throw DaemonError.refused("prompt", response.error ?? "unknown error")
        }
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
        // The queue is gone: no queued own prompt will ever start a run.
        ownPendingPrompts.removeAll()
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
        case "agent_start":
            // A run missing its `agent_end` (lost frame) is closed before the next.
            endRun()
            beginRun(record, implicit: false)
        case "turn_start":
            // Inner model step of a run: not a worker turn boundary. Only a bare
            // `turn_start` (attached mid-run, or a minimal mock) opens a run.
            if currentRun == nil { beginRun(record, implicit: true) }
        case "turn_end":
            // An implicit run has no `agent_end` to wait for unless the step ended
            // in tool use (more steps follow); real runs end at `agent_end`.
            if currentRun?.implicit == true, !Self.stepContinues(record) { endRun() }
        case "agent_end":
            endRun()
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

        resolveWakeFromMessage(message)
        guard !message.isHiddenCustom else { return }
        if message.role == "assistant", let text = message.textContent, !text.isEmpty {
            currentRun?.assistantText = text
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
        // A label that lands after `agent_start` still names the pending run.
        if currentRun?.wake == nil, let label = update.activeLabel {
            currentRun?.label = label
            resolveWakeFromLabel()
        }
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

    /// Real daemon lifecycle (verified live): `agent_start`, then one or more
    /// `turn_start`/`turn_end` pairs (a tool loop is several), then `agent_end`. The
    /// worker turn is the whole run, so `turnStarted` is emitted for the run and
    /// `turnEnded` only at `agent_end`, carrying the run's final assistant text.
    private func beginRun(_ record: FrameRecord, implicit: Bool) {
        let rawID: String
        if let turnID = record.sessionEvent?["turnId"] as? String {
            rawID = turnID
        } else if let sequence = eventSequence(of: record) {
            rawID = "turn-\(sequence)"
        } else {
            nextFallbackTurnNumber += 1
            rawID = "turn-local-\(nextFallbackTurnNumber)"
        }
        currentRun = AgentRun(id: TurnID(rawID), label: lastActiveLabel, implicit: implicit)
        resolveWakeFromLabel()
    }

    private func endRun() {
        guard let run = currentRun else { return }
        if run.wake == nil { resolveWake(.unsolicited(trigger: run.label ?? "unknown")) }
        currentRun = nil
        lastActiveLabel = nil
        emit(.turnEnded(turnID: run.id, finalText: run.assistantText))
    }

    private func resolveWake(_ wake: WakeReason) {
        guard let run = currentRun, run.wake == nil else { return }
        currentRun?.wake = wake
        emit(.turnStarted(turnID: run.id, wokenBy: wake))
    }

    private static func stepContinues(_ record: FrameRecord) -> Bool {
        (record.sessionEvent?["message"] as? JSONDictionary)?["stopReason"] as? String == "toolUse"
    }

    /// Wake classification (A4). A run is a user turn only when it provably is one
    /// of OUR dispatched `prompt`/`followUp` commands, so a heartbeat or another
    /// client's prompt can never claim a task. Two kinds of evidence, in the order
    /// the daemon makes them available (verified live):
    ///
    /// - The `active` label of `session_action_update`. It is sent BEFORE
    ///   `agent_start` for anything that waited in a queue (a queued follow-up, a
    ///   heartbeat, a `[child-exited: ...]` wake), but a prompt on an IDLE session
    ///   starts with no action update at all, so the label can be missing, late (it
    ///   still counts while the run is unclassified), or truncated: the daemon
    ///   collapses whitespace and cuts at 160 characters ending in `...`.
    ///   `[child-exited: ...]` names a tracked child; a label matching a pending
    ///   own prompt (normalized, by prefix when truncated) is a user turn.
    /// - The run's first message. A prompt sent with a hidden `customMessage` (the
    ///   voice envelope) shows NO user message: the envelope itself is the first
    ///   message, so an equal envelope identifies the run. A prompt without one
    ///   shows its text as the first user message.
    ///
    /// A label that matches nothing does not decide alone (a mangled label must not
    /// turn our own prompt into an unsolicited turn): the first message decides, and
    /// only when it matches no pending own prompt either is the run unsolicited
    /// (heartbeat, another client), with the label as its trigger. A matched
    /// pending prompt is consumed, so identical repeated prompts claim their runs
    /// in order.
    private func resolveWakeFromLabel() {
        guard let run = currentRun, run.wake == nil, let label = run.label else { return }
        if label.hasPrefix("[child-exited:") {
            // The label names the child as `child:<sessionName>`.
            for (childID, name) in childNames where label.contains("child:\(name)") {
                resolveWake(.trackedChild(childID: ChildID(childID)))
                return
            }
            resolveWake(.unsolicited(trigger: label))
            return
        }
        let normalized = Self.normalizedPromptText(label)
        let truncated = normalized.hasSuffix("...")
        let labelPrefix = truncated ? String(normalized.dropLast(3)) : normalized
        if let index = ownPendingPrompts.firstIndex(where: { pending in
            truncated ? pending.text.hasPrefix(labelPrefix) : pending.text == normalized
        }) {
            ownPendingPrompts.remove(at: index)
            resolveWake(.userTurn(turnID: run.id))
        }
    }

    private func resolveWakeFromMessage(_ message: WireTranscriptMessage) {
        guard let run = currentRun, run.wake == nil else { return }
        switch message.role {
        case "user":
            let normalized = Self.normalizedPromptText(message.textContent ?? "")
            if let index = ownPendingPrompts.firstIndex(where: { $0.text == normalized }) {
                ownPendingPrompts.remove(at: index)
                resolveWake(.userTurn(turnID: run.id))
            } else {
                resolveWake(.unsolicited(trigger: run.label ?? "external-prompt"))
            }
        case "custom":
            if let envelope = message.textContent,
               let index = ownPendingPrompts.firstIndex(where: { $0.envelope == envelope }) {
                ownPendingPrompts.remove(at: index)
                resolveWake(.userTurn(turnID: run.id))
            } else {
                resolveWake(.unsolicited(trigger: run.label ?? message.customType ?? "custom"))
            }
        default:
            resolveWake(.unsolicited(trigger: run.label ?? "unknown"))
        }
    }

    private func forgetPendingPrompt(_ pending: PendingPrompt) {
        if let index = ownPendingPrompts.lastIndex(where: { $0.text == pending.text && $0.envelope == pending.envelope }) {
            ownPendingPrompts.remove(at: index)
        }
    }

    private static func normalizedPromptText(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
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
        currentRun = nil
        lastActiveLabel = nil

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
