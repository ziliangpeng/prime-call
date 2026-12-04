import CallCore
import Foundation

/// The F1 foreground voice provider: OpenAI-Realtime dialect, client-arbitrated
/// (requirements A3, provider priority pc-001; Spike S2 7/7 PASS; issue #15).
///
/// Client arbitration means this provider — on behalf of `CallCoordinator`, the
/// only Floor owner — decides when every response starts. The session is opened
/// with `turn_detection: null` (the only reliable arbitration gate on this
/// dialect; `session.create_response` is rejected as an unknown parameter), so
/// the server never creates a response on its own. Responses exist only where
/// this provider sends `response.create`:
///
/// - `sendUserSpeech` adds the finalized user transcript as a conversation item
///   and immediately creates the agent reply (session tools = the 3 user-intent
///   tools of A3).
/// - `speak` creates an out-of-band announcement with `conversation: "none"`,
///   explicit input, and per-response `tools: []` (I7), so announcements never
///   pollute the conversation history (S2 check 7).
/// - `speechText` (the `Digester` conformance) runs the same out-of-band shape
///   and collects the transcript instead of playing it (S2 check 7).
///
/// All endpoint, key, model, and voice values are user-supplied through
/// `OpenAIRealtimeConfiguration`; this package hardcodes none of them.

// MARK: - Configuration

/// User-supplied F1 configuration. No field has a hidden default endpoint, key,
/// model, or voice: everything comes from runtime settings (endpoint URL and
/// Keychain token in the app).
public struct OpenAIRealtimeConfiguration: Sendable, Equatable {
    /// The `ws://` / `wss://` endpoint URL. No default exists.
    public var endpoint: URL
    /// Bearer token, supplied at runtime (macOS Keychain in the app). Never
    /// logged or persisted by this package.
    public var apiKey: String
    /// Realtime model id, appended as a `model` query parameter when the
    /// endpoint URL does not already carry one. No default exists.
    public var model: String?
    /// Voice name, user-configured. No default exists.
    public var voice: String
    /// Session instructions for the foreground voice. Defaults to the pinned
    /// PR1 system prompt (a versioned in-repo artifact, not a secret).
    public var instructions: String
    public var inputAudioFormat: String
    public var outputAudioFormat: String
    /// How long to wait for `session.created` after connecting.
    public var connectTimeout: TimeInterval
    /// How long to wait for single ack events (session.update, item acks).
    public var ackTimeout: TimeInterval
    /// How long to wait for `response.created` after a `response.create`.
    public var responseAckTimeout: TimeInterval
    /// How long to wait for `response.done` of a created response.
    public var responseDoneTimeout: TimeInterval

    public init(
        endpoint: URL,
        apiKey: String,
        voice: String,
        model: String? = nil,
        instructions: String = CallPrompts.foregroundVoiceSystemPrompt,
        inputAudioFormat: String = "pcm16",
        outputAudioFormat: String = "pcm16",
        connectTimeout: TimeInterval = 30,
        ackTimeout: TimeInterval = 10,
        responseAckTimeout: TimeInterval = 5,
        responseDoneTimeout: TimeInterval = 30
    ) {
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.voice = voice
        self.model = model
        self.instructions = instructions
        self.inputAudioFormat = inputAudioFormat
        self.outputAudioFormat = outputAudioFormat
        self.connectTimeout = connectTimeout
        self.ackTimeout = ackTimeout
        self.responseAckTimeout = responseAckTimeout
        self.responseDoneTimeout = responseDoneTimeout
    }

    /// The endpoint with the model query parameter applied (S2 reproduced the
    /// endpoint this way). If the URL already carries `model`, it is untouched.
    public var resolvedEndpoint: URL {
        guard let model, !model.isEmpty else { return endpoint }
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) ?? URLComponents()
        let items = components.queryItems ?? []
        guard !items.contains(where: { $0.name == "model" }) else { return endpoint }
        components.queryItems = items + [URLQueryItem(name: "model", value: model)]
        return components.url ?? endpoint
    }
}

// MARK: - Rollover

/// 60-minute segment rollover timing (requirements A2, issue #15).
///
/// The coordinator schedules the `rolloverDue` timer; the trigger fires while
/// the Floor is open at `triggerAfterMilliseconds` (55 min) so the seamless
/// rollover — a fresh transport plus the unified `ForegroundVoice.start` path
/// with a rebuilt catch-up board — completes well before the 60-minute hard
/// limit.
public enum RealtimeRollover {
    /// Rollover trigger: 55 minutes into the segment (idle-floor window start).
    public static let triggerAfterMilliseconds: Int64 = 55 * 60_000
    /// Hard segment limit: 60 minutes.
    public static let hardLimitMilliseconds: Int64 = 60 * 60_000

    /// True once the segment is old enough that a rollover should be triggered.
    public static func shouldTriggerRollover(segmentStartedAt: Timestamp, now: Timestamp) -> Bool {
        segmentStartedAt.milliseconds(until: now) >= triggerAfterMilliseconds
    }
}

// MARK: - Audio frames

/// One decoded PCM16 audio frame attributed to a foreground utterance. Frames
/// are handed to `AudioIO` for playback through the injected `onAudioFrame`
/// sink; they never enter `CallCore` (A6).
public struct RealtimeAudioFrame: Sendable, Equatable {
    public let utteranceID: UtteranceID
    public let responseID: String?
    /// Decoded PCM16 payload (24 kHz mono by dialect default).
    public let pcm16: Data
    /// How many milliseconds of audio this frame represents.
    public let milliseconds: Int

    public init(utteranceID: UtteranceID, responseID: String?, pcm16: Data, milliseconds: Int) {
        self.utteranceID = utteranceID
        self.responseID = responseID
        self.pcm16 = pcm16
        self.milliseconds = milliseconds
    }
}

// MARK: - Intent tools

/// The three foreground user-intent tools (requirements A3, issue #36): the
/// foreground voice never speaks raw daemon verbs. Status questions need no
/// tool — the board context item carries the live TaskBoard, refreshed before
/// every chat request. Every tool returns immediately with
/// `{"status": "dispatched"}` (I9) — the provider answers function calls with
/// that output itself, so tools never block on the Background Agent.
public enum RealtimeIntentTools {
    public static let startTask = "start_task"
    public static let updateTask = "update_task"
    public static let cancelTask = "cancel_task"

    public static var allNames: [String] {
        [startTask, updateTask, cancelTask]
    }

    /// JSON tool schemas for `session.update`.
    public static func schemas() -> [RealtimeJSON] {
        func tool(_ name: String, _ description: String, parameters: RealtimeJSON) -> RealtimeJSON {
            .object([
                "type": .string("function"),
                "name": .string(name),
                "description": .string(description),
                "strict": .bool(false),
                "parameters": parameters,
            ])
        }
        let emptyObject = RealtimeJSON.object([
            "type": .string("object"),
            "properties": .object([:]),
            "additionalProperties": .bool(false),
        ])
        return [
            tool(
                startTask,
                "Start a new task on the attached background session. Use for anything needing work: search, code, files, or commands. Returns immediately with a dispatched status.",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "instruction": .object([
                            "type": .string("string"),
                            "description": .string("What the user asked for, as a self-contained instruction."),
                        ]),
                        "title": .object([
                            "type": .string("string"),
                            "description": .string("Short task title, if the user gave one."),
                        ]),
                    ]),
                    "required": .array([.string("instruction")]),
                ])
            ),
            tool(
                updateTask,
                "Update or redirect the current task. Use when the user adds instructions or changes direction while a task runs. Returns immediately with a dispatched status.",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "instruction": .object([
                            "type": .string("string"),
                            "description": .string("The update or redirection, as a self-contained instruction."),
                        ]),
                    ]),
                    "required": .array([.string("instruction")]),
                ])
            ),
            tool(
                cancelTask,
                "Cancel the current background task. Use when the user clearly asks to cancel the running task, not just to stop speaking. Returns immediately with a dispatched status.",
                parameters: emptyObject
            ),
        ]
    }
}

// MARK: - Errors

public enum OpenAIRealtimeProviderError: Error, Equatable, CustomStringConvertible {
    /// A method that needs a live session was called before `start`.
    case notStarted
    /// `session.created` did not arrive in time.
    case handshakeFailed(String)
    /// `session.update` was rejected by the endpoint.
    case sessionUpdateRejected(String)
    /// A `response.create` was rejected; carries the benign soft-error code
    /// (for example `conversation_already_has_active_response`). The connection
    /// stays usable afterwards.
    case responseCreateRejected(String)
    /// A response never finished within the configured timeout.
    case responseTimedOut(utterance: String)
    /// No conversation item id is known for the utterance (`deleteUnspokenItem`).
    case noItemForUtterance(String)
    /// A spoken-utterance submission carried no audio at all.
    case emptyAudioInput

    public var description: String {
        switch self {
        case .notStarted: return "realtime provider session not started"
        case .handshakeFailed(let why): return "realtime handshake failed: \(why)"
        case .sessionUpdateRejected(let why): return "session.update rejected: \(why)"
        case .responseCreateRejected(let code): return "response.create rejected (soft error \(code))"
        case .responseTimedOut(let utterance): return "response timed out for \(utterance)"
        case .noItemForUtterance(let utterance): return "no conversation item known for \(utterance)"
        case .emptyAudioInput: return "spoken utterance carried no audio"
        }
    }
}

// MARK: - Provider

public actor OpenAIRealtimeProvider: ForegroundVoiceProtocol, DigesterProtocol {
    public static let providerIdentifier = "f1-realtime"

    private let configuration: OpenAIRealtimeConfiguration
    private let transportFactory: @Sendable () -> RealtimeTransport
    private let onEvent: @Sendable (ForegroundEvent) -> Void
    private let onAudioFrame: (@Sendable (RealtimeAudioFrame) -> Void)?
    /// Flight recorder (A7): connection / audio-in lines into the session's
    /// `debug.jsonl`. `nil` in tests that do not inject one.
    private let debugLog: DebugLog?

    // MARK: Connection state

    private var transport: RealtimeTransport?
    private var pumpTask: Task<Void, Never>?
    private var localCloseExpected = false
    private var sessionReady = false
    /// Bumped on every teardown; a pump task whose generation no longer matches
    /// stops silently instead of tearing down its successor (rollover race).
    private var connectionGeneration = 0

    // MARK: Arbitration bookkeeping

    /// The utterance the next `response.created` belongs to (set just before
    /// each `response.create` is sent).
    private var pendingUtterance: (utteranceID: UtteranceID, kind: UtteranceKind)?
    private var utteranceByResponseID: [String: (utteranceID: UtteranceID, kind: UtteranceKind)] = [:]
    private var responseIDByUtterance: [UtteranceID: String] = [:]
    /// The response currently in flight (arbitration: at most one, I2).
    private var activeResponseID: String?
    /// The utterance whose user item `conversation.item.create` is awaiting its ack.
    private var pendingUserUtterance: UtteranceID?
    private var itemIDByUtterance: [UtteranceID: String] = [:]
    /// The board context item of the live session (issue #36): deleted and
    /// re-created on every board update, so the conversation always carries the
    /// live TaskBoard instead of a stale catch-up.
    private var boardItemID: String?
    /// Audio item (id + content index) of each response, learned from its first
    /// audio delta — needed for `conversation.item.truncate` (S2 check 4).
    private var audioItemByResponse: [String: (itemID: String, contentIndex: Int)] = [:]
    private var audioBytesByResponse: [String: Int] = [:]
    /// Exact played milliseconds per utterance, reported by the playback side
    /// (`updatePlayedMilliseconds`); the received-bytes estimate is the fallback.
    private var playedMillisecondsByUtterance: [UtteranceID: Int] = [:]
    /// Function calls already answered with an immediate dispatched output (I9).
    private var answeredCallKeys: Set<String> = []
    /// Digest transcripts of out-of-band (unattributed) responses.
    private var digestBuffers: [String: String] = [:]
    private var spokenUtteranceCount = 0
    private var typedUtteranceCount = 0
    /// Utterances whose attributed response actually started streaming
    /// (issue #34: the `spoke` flag of `turnFinished`). Bounded like the
    /// providers' other per-utterance memories.
    private var spokenUtteranceIDs: [UtteranceID] = []
    private static let spokenUtteranceLimit = 64

    // MARK: Turn arbitration (issue #34)

    /// The in-flight user turn, if any: its utterance id, its generation, and
    /// its cancellable task. One turn at a time — a new utterance or a
    /// `cancelCurrentTurn` / `truncate` of its id cancels the task and asks
    /// the server to cancel the turn's response.
    private var currentTurn: (utteranceID: UtteranceID, generation: Int, task: Task<Void, Error>)?
    /// Bumped on every new turn and every cancel: a turn body that observes a
    /// mismatch after one of its awaits stops at once. (The realtime waits
    /// are timeout-bounded, not cancellation-throwing, so a cancelled body
    /// exits at its next check or bounded timeout — never later.)
    private var turnGeneration = 0

    // MARK: Event observation

    private var eventBuffer: [RealtimeEvent] = []
    private var waiters: [WaiterEntry] = []
    /// Benign soft-error codes seen so far (S2 check 6); observable for tests
    /// and the flight recorder, never surfaced as failures.
    public private(set) var benignSoftErrorsObserved: [String] = []

    /// One registered wait. Waits are registered BEFORE the request that
    /// triggers the event is sent, so the response (or its rejection error) can
    /// never be processed by the pump before the wait exists.
    private struct WaiterEntry {
        let id: UUID
        let predicate: @Sendable (RealtimeEvent) -> Bool
        var continuation: CheckedContinuation<RealtimeEvent?, Never>?
        /// Set when the event landed before `awaitWaiter` suspended.
        var result: RealtimeEvent?
        var resolved = false
    }

    /// PCM16 audio is 24 kHz mono by dialect default: 48,000 bytes per second.
    private static let pcm16BytesPerSecond = 48_000
    private static let eventBufferLimit = 256

    // MARK: Init

    /// Creates the provider. `transportFactory` builds one transport per
    /// connection lifetime; the default production factory wraps
    /// `URLSessionWebSocketTask`. Tests inject mock transports here.
    public init(
        configuration: OpenAIRealtimeConfiguration,
        transportFactory: (@Sendable () -> RealtimeTransport)? = nil,
        onEvent: @escaping @Sendable (ForegroundEvent) -> Void = { _ in },
        onAudioFrame: (@Sendable (RealtimeAudioFrame) -> Void)? = nil,
        debugLog: DebugLog? = nil
    ) {
        self.configuration = configuration
        self.transportFactory = transportFactory
            ?? { URLSessionRealtimeTransport(endpoint: configuration.resolvedEndpoint, bearerToken: configuration.apiKey) }
        self.onEvent = onEvent
        self.onAudioFrame = onAudioFrame
        self.debugLog = debugLog
    }

    // MARK: ForegroundVoiceProtocol

    public nonisolated var providerID: String { Self.providerIdentifier }

    public nonisolated let capabilities = ForegroundCapabilities(
        supportsTruncation: true,
        supportsOutOfBandResponses: true,
        supportsHiddenPrefixMessages: true
    )

    /// Unified start path (A2): initial entry, re-entry, 60-minute rollover, and
    /// foreground reconnect all take exactly this call. Calling `start` while a
    /// previous connection is live performs the seamless rollover: the old
    /// transport closes, a fresh one connects, the session is reconfigured, and
    /// the new catch-up board is added as a silent system item (S2 check 3).
    public func start(sessionID: SessionID, segmentID: SegmentID, board: TaskBoard) async throws {
        await tearDownTransport(emitEvents: false)

        let transport = transportFactory()
        self.transport = transport
        localCloseExpected = false
        do {
            try await transport.connect()
        } catch {
            self.transport = nil
            throw OpenAIRealtimeProviderError.handshakeFailed("\(error)")
        }

        let generation = connectionGeneration
        pumpTask = Task { [weak self] in
            await self?.receiveLoop(generation: generation)
        }

        // Handshake: session.created, then the client-arbitrated session.update.
        // Every failure path tears the fresh transport down again.
        do {
            guard await waitFor(timeout: configuration.connectTimeout, where: { $0.kind == .sessionCreated }) != nil
            else {
                throw OpenAIRealtimeProviderError.handshakeFailed(
                    "no session.created within \(Int(configuration.connectTimeout)) s"
                )
            }

            // Arm the ack wait before the send: the pump may process the ack
            // (or a rejection error) before this task re-suspends.
            let updatedWaiterID = registerWaiter { $0.kind == .sessionUpdated || $0.kind == .error }

            try await send(.object([
                "type": .string("session.update"),
                "session": .object([
                    // `modalities` is session-level only on this dialect;
                    // per-response `modalities` is rejected as an unknown
                    // parameter (S2 check 2).
                    "modalities": .array([.string("text"), .string("audio")]),
                    "instructions": .string(configuration.instructions),
                    "voice": .string(configuration.voice),
                    "input_audio_format": .string(configuration.inputAudioFormat),
                    "output_audio_format": .string(configuration.outputAudioFormat),
                    // The arbitration gate: `turn_detection: null` (S2 check 1).
                    // `session.create_response` is NOT supported by this dialect.
                    "turn_detection": .null,
                    "tools": .array(RealtimeIntentTools.schemas()),
                ]),
            ]))

            guard let updated = await awaitWaiter(updatedWaiterID, timeout: configuration.ackTimeout) else {
                throw OpenAIRealtimeProviderError.handshakeFailed(
                    "no session.updated acknowledgement within \(Int(configuration.ackTimeout)) s"
                )
            }
            if updated.kind == .error {
                throw OpenAIRealtimeProviderError.sessionUpdateRejected(
                    updated.errorMessage ?? updated.errorCode ?? "unknown"
                )
            }

            // Catch-up board as a silent system item: acknowledged, never
            // triggers a response with `turn_detection: null` (S2 check 3).
            // The ack's item id is kept so a later board update can replace
            // exactly this item (issue #36).
            let boardWaiterID = registerWaiter { $0.kind == .conversationItemCreated && $0.itemRole == "system" }
            do {
                try await send(.object([
                    "type": .string("conversation.item.create"),
                    "item": .object([
                        "type": .string("message"),
                        "role": .string("system"),
                        "content": .array([
                            .object(["type": .string("input_text"), "text": .string(Self.boardContextText(board))]),
                        ]),
                    ]),
                ]))
            } catch {
                removeWaiter(boardWaiterID)
                throw error
            }
            if let boardAck = await awaitWaiter(boardWaiterID, timeout: configuration.ackTimeout) {
                boardItemID = boardAck.itemID
            }
        } catch {
            await tearDownTransport(emitEvents: false)
            throw error
        }

        sessionReady = true
        debugLog?.log("f1.connect", [
            "host": configuration.resolvedEndpoint.host ?? "",
            "model": configuration.model ?? "",
            "voice": configuration.voice,
            "promptVersion": "\(CallPrompts.foregroundVoicePromptVersion)",
        ])
        onEvent(.connected(providerID: Self.providerIdentifier))
    }

    public func stop() async {
        await cancelCurrentTurn()
        localCloseExpected = true
        await tearDownTransport(emitEvents: false)
        sessionReady = false
        debugLog?.log("f1.disconnect", ["reason": "stop"])
    }

    /// The live TaskBoard changed (issue #36): the board context item is
    /// replaced — the stale one deleted, the fresh board added as a new silent
    /// system item (the same shape `start` uses) — so every later chat request
    /// answers status questions from the current state. A missing delete ack
    /// or a rejected delete is non-fatal: the fresh item still lands.
    public func boardUpdated(board: TaskBoard) async {
        guard sessionReady else { return }
        if let staleItemID = boardItemID {
            boardItemID = nil
            try? await send(.object([
                "type": .string("conversation.item.delete"),
                "item_id": .string(staleItemID),
            ]))
        }
        let boardWaiterID = registerWaiter { $0.kind == .conversationItemCreated && $0.itemRole == "system" }
        do {
            try await send(.object([
                "type": .string("conversation.item.create"),
                "item": .object([
                    "type": .string("message"),
                    "role": .string("system"),
                    "content": .array([
                        .object(["type": .string("input_text"), "text": .string(Self.boardContextText(board))]),
                    ]),
                ]),
            ]))
        } catch {
            removeWaiter(boardWaiterID)
            return
        }
        if let boardAck = await awaitWaiter(boardWaiterID, timeout: configuration.ackTimeout) {
            boardItemID = boardAck.itemID
        }
    }

    /// A delivered announcement (issue #36): its actually-spoken text is added
    /// to the conversation as an assistant message, so later turns can refer
    /// to what the agent said aloud. The announcement itself ran out-of-band
    /// (`conversation: "none"`, S2 check 7); this is the only way its text
    /// enters the model's context. With `turn_detection: null` the item never
    /// triggers a response (S2 check 3).
    public func announcementSpoken(utteranceID: UtteranceID, text: String, kind: UtteranceKind) async {
        guard sessionReady, !text.isEmpty else { return }
        try? await send(.object([
            "type": .string("conversation.item.create"),
            "item": .object([
                "type": .string("message"),
                "role": .string("assistant"),
                "content": .array([
                    .object(["type": .string("input_text"), "text": .string(text)]),
                ]),
            ]),
        ]))
    }

    /// Streams one finalized user utterance: adds it as a user conversation
    /// item, then — client arbitration — immediately creates the agent reply.
    /// The reply runs with the session's three intent tools; announcement speech
    /// never goes through this path (it is out-of-band with `tools: []`).
    public func sendUserSpeech(utteranceID: UtteranceID, transcript: String) async throws {
        try requireSession()

        pendingUserUtterance = utteranceID
        do {
            try await send(.object([
                "type": .string("conversation.item.create"),
                "item": .object([
                    "type": .string("message"),
                    "role": .string("user"),
                    "content": .array([
                        .object(["type": .string("input_text"), "text": .string(transcript)]),
                    ]),
                ]),
            ]))
        } catch {
            pendingUserUtterance = nil
            throw error
        }
        // Wait for the item ack so the item id is known for later deletion;
        // both ack names (`conversation.item.added` / `.created`) parse to the
        // same kind. A missing ack is non-fatal — the reply still works.
        _ = await waitFor(timeout: min(configuration.ackTimeout, 2), where: {
            $0.kind == .conversationItemCreated && $0.itemRole == "user"
        })
        pendingUserUtterance = nil

        try await createResponse(
            utteranceID: utteranceID,
            kind: .smallTalk,
            response: .object([:]) // session instructions + session tools apply
        )
    }

    /// Announcement speech (I7: tools disabled). Runs out-of-band with
    /// `conversation: "none"` and explicit input, so neither the announcement
    /// nor its input becomes a conversation item (S2 check 7).
    public func speak(utteranceID: UtteranceID, text: String, kind: UtteranceKind) async throws {
        try requireSession()
        try await runAttributed(
            utteranceID: utteranceID,
            kind: kind,
            instructions: "You are the announcement voice of a foreground assistant. Speak exactly the following text, verbatim, in the user's language, and say nothing else.",
            inputText: "Announcement to speak: \(text)"
        )
    }

    /// Barge-in (I3): cancels the in-flight response and truncates its audio
    /// item at the exact played position. `playedMilliseconds` is exact when the
    /// playback side reports it via `updatePlayedMilliseconds`; otherwise the
    /// received-audio estimate is used. Truncating the in-flight turn's id
    /// cancels the whole turn task (issue #34).
    public func truncate(utteranceID: UtteranceID) async throws {
        try requireSession()
        var cancelledTheTurn = false
        if currentTurn?.utteranceID == utteranceID {
            await cancelCurrentTurn()
            cancelledTheTurn = true
        }
        guard let responseID = responseIDByUtterance[utteranceID] else { return }

        // Cancel first, then truncate the audio item at the played position
        // (S2 check 4 order). Cancelling with nothing in flight would only draw
        // the benign `response_cancel_not_active` soft error, so skip it then.
        // The turn cancel above already sent it (the server's `response.done`
        // has not been pumped yet, so the active-response check alone would
        // send it twice — issue #34 review nit 4).
        if responseID == activeResponseID, !cancelledTheTurn {
            try await send(.object(["type": .string("response.cancel")]))
        }
        guard let audioItem = audioItemByResponse[responseID] else { return }
        let playedMilliseconds = playedMillisecondsByUtterance[utteranceID]
            ?? Self.estimatedMilliseconds(bytes: audioBytesByResponse[responseID] ?? 0)
        try await send(.object([
            "type": .string("conversation.item.truncate"),
            "item_id": .string(audioItem.itemID),
            "content_index": .int(audioItem.contentIndex),
            "audio_end_ms": .int(playedMilliseconds),
        ]))
    }

    // MARK: Spoken and typed input (M7 audio path)

    /// One captured spoken utterance (24 kHz mono PCM16): appends the audio to
    /// the input buffer, commits it, and — client arbitration — creates the
    /// attributed reply. The transcript is not known locally on this dialect
    /// (the server hears the audio item), so `userSpeechFinal` carries an empty
    /// transcript and the model's intent tools carry the instruction.
    @discardableResult
    public func sendUserAudio(_ pcm24k: Data) async throws -> UtteranceID {
        try requireSession()
        guard !pcm24k.isEmpty else { throw OpenAIRealtimeProviderError.emptyAudioInput }
        spokenUtteranceCount += 1
        let utteranceID = UtteranceID("spoken_\(spokenUtteranceCount)")
        debugLog?.log("f1.audioIn", [
            "utteranceID": utteranceID.rawValue,
            "bytes": "\(pcm24k.count)",
        ])
        // Optional utterance capture (Settings toggle): the exact PCM this
        // turn uploads to the realtime endpoint, as a WAV next to the logs.
        debugLog?.saveUtteranceAudio(utteranceID: utteranceID, pcm16: pcm24k)
        onEvent(.userSpeechFinal(utteranceID: utteranceID, transcript: ""))
        try await runAsCurrentTurn(utteranceID: utteranceID, input: .spokenAudio(pcm24k))
        return utteranceID
    }

    /// The spoken-turn body (issue #34): upload, commit, the attributed
    /// response, and its completion — with a generation check after every
    /// await so a superseded turn sends nothing further to the server.
    private func performSpokenTurn(generation: Int, utteranceID: UtteranceID, pcm24k: Data) async throws {
        do {
            try await send(.object([
                "type": .string("input_audio_buffer.append"),
                "audio": .string(pcm24k.base64EncodedString()),
            ]))
            guard turnGeneration == generation else { return }

            // Commit, then wait for the committed ack before creating the response.
            let commitWaiterID = registerWaiter { $0.kind == .inputAudioBufferCommitted || $0.kind == .error }
            do {
                try await send(.object(["type": .string("input_audio_buffer.commit")]))
            } catch {
                removeWaiter(commitWaiterID)
                throw error
            }
            guard let committed = await awaitWaiter(commitWaiterID, timeout: configuration.ackTimeout) else {
                throw OpenAIRealtimeProviderError.responseTimedOut(utterance: "input_audio_buffer.commit")
            }
            if committed.kind == .error {
                throw OpenAIRealtimeProviderError.sessionUpdateRejected(
                    committed.errorMessage ?? committed.errorCode ?? "input_audio_buffer.commit rejected"
                )
            }
            guard turnGeneration == generation else { return }

            try await createResponse(utteranceID: utteranceID, kind: .smallTalk, response: .object([:]))
            guard turnGeneration == generation else { return }
            try await awaitDone(utteranceID: utteranceID)
            // A cancel may have landed while the response was in flight (its
            // `response.done` arriving from the server-side cancel): the
            // terminal event belongs to the cancel, not this stale body.
            guard turnGeneration == generation else { return }
        } catch {
            // Exactly one terminal event per turn, success, throw, or
            // cancellation (issue #34): a cancelled turn's event was
            // already emitted by the cancel itself.
            if turnGeneration == generation {
                onEvent(.turnFinished(
                    utteranceID: utteranceID,
                    spoke: spokenUtteranceIDs.contains(utteranceID)
                ))
            }
            throw error
        }
        onEvent(.turnFinished(
            utteranceID: utteranceID,
            spoke: spokenUtteranceIDs.contains(utteranceID)
        ))
    }

    /// Typed-as-speech input (the same seam the T1 provider implements): the
    /// typed text becomes a user conversation item and the attributed reply is
    /// created, so the Voice Bar simulator works on F1.
    @discardableResult
    public func submitTypedUtterance(_ text: String) async throws -> UtteranceID {
        try requireSession()
        typedUtteranceCount += 1
        let utteranceID = UtteranceID("typed_\(typedUtteranceCount)")
        onEvent(.userSpeechFinal(utteranceID: utteranceID, transcript: text))
        try await runAsCurrentTurn(utteranceID: utteranceID, input: .typedText(text))
        return utteranceID
    }

    /// The typed-turn body (issue #34): the user item, the attributed
    /// response, and its completion — with a generation check after every
    /// await so a superseded turn sends nothing further to the server.
    private func performTypedTurn(generation: Int, utteranceID: UtteranceID, text: String) async throws {
        do {
            try await sendUserSpeech(utteranceID: utteranceID, transcript: text)
            // The typed turn is complete only when the attributed response
            // finished; its terminal event follows the same contract as the
            // spoken path (issue #34).
            guard turnGeneration == generation else { return }
            try await awaitDone(utteranceID: utteranceID)
            // A cancel may have landed while the response was in flight: the
            // terminal event belongs to the cancel, not this stale body.
            guard turnGeneration == generation else { return }
        } catch {
            // Exactly one terminal event per turn, success, throw, or
            // cancellation (issue #34): a cancelled turn's event was
            // already emitted by the cancel itself.
            if turnGeneration == generation {
                onEvent(.turnFinished(
                    utteranceID: utteranceID,
                    spoke: spokenUtteranceIDs.contains(utteranceID)
                ))
            }
            throw error
        }
        onEvent(.turnFinished(
            utteranceID: utteranceID,
            spoke: spokenUtteranceIDs.contains(utteranceID)
        ))
    }

    // MARK: Turn arbitration (issue #34)

    /// Cancels the in-flight user turn outright (issue #34, the
    /// press-cancels rule): the turn task is cancelled, the server is asked
    /// to cancel the turn's response (so the body's bounded waits return at
    /// once instead of at their timeouts), and the turn's `turnFinished` is
    /// emitted exactly once, here. The realtime conversation lives
    /// server-side, so there is no client history to close. A no-op when no
    /// turn is in flight.
    public func cancelCurrentTurn() async {
        guard let turn = currentTurn else { return }
        currentTurn = nil
        turnGeneration &+= 1
        turn.task.cancel()
        if let responseID = responseIDByUtterance[turn.utteranceID], responseID == activeResponseID {
            // Cancelling with nothing in flight would only draw the benign
            // `response_cancel_not_active` soft error; skip it then.
            try? await send(.object(["type": .string("response.cancel")]))
        }
        onEvent(.turnFinished(
            utteranceID: turn.utteranceID,
            spoke: spokenUtteranceIDs.contains(turn.utteranceID)
        ))
    }

    /// One user turn's input (issue #34): captured mic audio or typed text.
    private enum TurnInput {
        case spokenAudio(Data)
        case typedText(String)
    }

    /// Runs one user turn as the segment's ONE in-flight turn (issue #34):
    /// any previous turn is cancelled first, then the turn executes inside a
    /// cancellable task tagged with a fresh generation. The turn checks the
    /// generation after each await and stops at once when it was superseded;
    /// the realtime waits themselves are timeout-bounded, so a cancelled turn
    /// always exits. A cancelled turn's error is swallowed — its terminal
    /// `turnFinished` was emitted by the cancel itself; every other error
    /// surfaces to the caller as before.
    private func runAsCurrentTurn(utteranceID: UtteranceID, input: TurnInput) async throws {
        await cancelCurrentTurn()
        turnGeneration &+= 1
        let generation = turnGeneration
        let task = Task {
            // The body leaves the turn slot itself, synchronously with its
            // own completion: a cancel that lands between the body's final
            // event and this defer cannot run (no await in between), so the
            // exactly-once terminal event is unconditional — the cancel finds
            // an empty slot and stays silent.
            defer {
                if currentTurn?.generation == generation {
                    currentTurn = nil
                }
            }
            try await performTurn(generation: generation, utteranceID: utteranceID, input: input)
        }
        currentTurn = (utteranceID, generation, task)
        do {
            _ = try await task.value
        } catch {
            // A cancelled or superseded turn reports nothing further to the
            // caller: its terminal event was emitted by the cancel.
            if !task.isCancelled { throw error }
        }
    }

    /// Dispatches one turn body by input kind (issue #34).
    private func performTurn(generation: Int, utteranceID: UtteranceID, input: TurnInput) async throws {
        switch input {
        case .spokenAudio(let pcm24k):
            try await performSpokenTurn(generation: generation, utteranceID: utteranceID, pcm24k: pcm24k)
        case .typedText(let text):
            try await performTypedTurn(generation: generation, utteranceID: utteranceID, text: text)
        }
    }

    // MARK: DigesterProtocol

    /// Speech text for one worker transcript message, generated out-of-band
    /// (A3: no worker output markers, no Text-Mode bleed). Runs the same
    /// `conversation: "none"` response as announcements (S2 check 7) and
    /// collects the output-audio transcript; the audio itself is discarded.
    /// When no session is live, falls back to a local trim of the message text.
    public func speechText(for message: TranscriptMessage, board: TaskBoard) async -> String {
        guard sessionReady else { return ForegroundSpeechDigest.fallback(for: message) }
        do {
            return try await runOutofBand(
                instructions: "You write the spoken text for the voice interface of an assistant session. Turn the assistant message below into at most two short, natural spoken sentences in the message's own language. Never read code, diffs, file paths, or URLs aloud; give the gist and say the details are on screen. Return only the words to speak.",
                inputText: ForegroundSpeechDigest.digestInput(message: message, board: board)
            )
        } catch {
            return ForegroundSpeechDigest.fallback(for: message)
        }
    }

    // MARK: Provider-specific control surface

    /// Reports the exact played position of an utterance (A6: AudioIO's
    /// played-sample counter), used by `truncate` for exact `audio_end_ms`.
    public func updatePlayedMilliseconds(utteranceID: UtteranceID, playedMilliseconds: Int) {
        playedMillisecondsByUtterance[utteranceID] = playedMilliseconds
    }

    /// Deletes an unspoken conversation item (S2 check 5): retract-before-speak
    /// and scratch-context pruning. Throws when the item has no known id.
    public func deleteUnspokenItem(utteranceID: UtteranceID) async throws {
        try requireSession()
        guard let itemID = itemIDByUtterance[utteranceID] else {
            throw OpenAIRealtimeProviderError.noItemForUtterance(utteranceID.rawValue)
        }
        itemIDByUtterance[utteranceID] = nil
        let ackWaiterID = registerWaiter {
            $0.kind == .conversationItemDeleted && $0.itemID == itemID || $0.kind == .error
        }
        do {
            try await send(.object([
                "type": .string("conversation.item.delete"),
                "item_id": .string(itemID),
            ]))
        } catch {
            removeWaiter(ackWaiterID)
            throw error
        }
        guard let deleted = await awaitWaiter(ackWaiterID, timeout: configuration.ackTimeout) else {
            throw OpenAIRealtimeProviderError.responseTimedOut(utterance: utteranceID.rawValue)
        }
        if deleted.kind == .error {
            throw OpenAIRealtimeProviderError.sessionUpdateRejected(
                deleted.errorMessage ?? deleted.errorCode ?? "delete rejected"
            )
        }
    }

    // MARK: - Internals

    private func requireSession() throws {
        guard sessionReady else { throw OpenAIRealtimeProviderError.notStarted }
    }

    private func send(_ payload: RealtimeJSON) async throws {
        guard let transport else { throw OpenAIRealtimeProviderError.notStarted }
        try await transport.send(text: payload.encoded)
    }

    /// Waits (bounded) for the in-flight response to finish, so the next
    /// `response.create` does not draw `conversation_already_has_active_response`.
    private func awaitIdle(timeout: TimeInterval) async {
        guard let responseID = activeResponseID else { return }
        _ = await waitFor(timeout: timeout, where: { $0.kind == .responseDone && $0.responseID == responseID })
    }

    /// Sends one attributed `response.create` and waits for its completion, so
    /// failures surface as throws and the caller's Floor bookkeeping stays
    /// synchronous with the wire.
    private func runAttributed(
        utteranceID: UtteranceID,
        kind: UtteranceKind,
        instructions: String,
        inputText: String
    ) async throws {
        try await createResponse(
            utteranceID: utteranceID,
            kind: kind,
            response: .object([
                "conversation": .string("none"),
                "instructions": .string(instructions),
                "tools": .array([]),
                "input": .array([Self.userInputItem(text: inputText)]),
            ])
        )
        try await awaitDone(utteranceID: utteranceID)
    }

    /// Sends one unattributed (digest) out-of-band `response.create` and
    /// returns the collected output-audio transcript.
    private func runOutofBand(instructions: String, inputText: String) async throws -> String {
        try requireSession()
        await awaitIdle(timeout: configuration.responseDoneTimeout)

        let responseID = try await sendCreate(.object([
            "conversation": .string("none"),
            "instructions": .string(instructions),
            "tools": .array([]),
            "input": .array([Self.userInputItem(text: inputText)]),
        ]))

        guard await waitFor(
            timeout: configuration.responseDoneTimeout,
            where: { $0.kind == .responseDone && $0.responseID == responseID }
        ) != nil else {
            throw OpenAIRealtimeProviderError.responseTimedOut(utterance: responseID)
        }
        defer { digestBuffers[responseID] = nil }
        return digestBuffers[responseID] ?? ""
    }

    /// Sends a `response.create` (arbitration step) and waits for
    /// `response.created` so the response is attributed before any delta can
    /// arrive. Benign soft-error rejections surface as
    /// `responseCreateRejected`; the connection stays usable.
    private func createResponse(
        utteranceID: UtteranceID,
        kind: UtteranceKind,
        response: RealtimeJSON
    ) async throws {
        try requireSession()
        await awaitIdle(timeout: configuration.responseAckTimeout)

        pendingUtterance = (utteranceID, kind)
        do {
            let responseID = try await sendCreate(response)
            responseIDByUtterance[utteranceID] = responseID
        } catch {
            pendingUtterance = nil
            throw error
        }
    }

    @discardableResult
    private func sendCreate(_ response: RealtimeJSON) async throws -> String {
        // Arm the wait before the send: the response (or its rejection error)
        // can be processed by the pump before this task re-suspends.
        let waiterID = registerWaiter { $0.kind == .responseCreated || $0.kind == .error }
        do {
            try await send(.object(["type": .string("response.create"), "response": response]))
        } catch {
            removeWaiter(waiterID)
            throw error
        }
        guard let created = await awaitWaiter(waiterID, timeout: configuration.responseAckTimeout) else {
            pendingUtterance = nil
            throw OpenAIRealtimeProviderError.responseTimedOut(utterance: "response.create")
        }
        if created.kind == .error {
            pendingUtterance = nil
            let classification = RealtimeDialect.classifyError(created)
            if classification.severity == .benign {
                throw OpenAIRealtimeProviderError.responseCreateRejected(
                    created.errorCode ?? created.errorType ?? "benign"
                )
            }
            throw OpenAIRealtimeProviderError.responseCreateRejected(
                created.errorCode ?? created.errorType ?? created.errorMessage ?? "rejected"
            )
        }
        guard let responseID = created.responseID else {
            pendingUtterance = nil
            throw OpenAIRealtimeProviderError.responseCreateRejected("response.created without id")
        }
        return responseID
    }

    private func awaitDone(utteranceID: UtteranceID) async throws {
        guard let responseID = responseIDByUtterance[utteranceID] else { return }
        guard await waitFor(
            timeout: configuration.responseDoneTimeout,
            where: { $0.kind == .responseDone && $0.responseID == responseID }
        ) != nil else {
            throw OpenAIRealtimeProviderError.responseTimedOut(utterance: utteranceID.rawValue)
        }
    }

    // MARK: Receive loop

    private func receiveLoop(generation: Int) async {
        while connectionGeneration == generation, let transport {
            let text: String
            do {
                text = try await transport.receive()
            } catch {
                await handleTransportFailure(error, generation: generation)
                return
            }
            if let event = RealtimeDialect.parseEvent(text) {
                await handle(event)
            }
        }
    }

    private func handleTransportFailure(_ error: Error, generation: Int) async {
        // A stale pump (superseded by rollover, reconnect, or stop) exits silently.
        guard connectionGeneration == generation, transport != nil else { return }
        let reason: String?
        if case RealtimeTransportError.closed(let why) = error { reason = why }
        else if case RealtimeTransportError.failed(let why) = error { reason = why }
        else if case RealtimeTransportError.invalidState(let why) = error { reason = why }
        else { reason = "\(error)" }
        debugLog?.log("f1.error", ["reason": reason ?? ""])
        await tearDownTransport(emitEvents: !localCloseExpected, reason: reason)
    }

    private func tearDownTransport(emitEvents: Bool, reason: String? = nil) async {
        connectionGeneration += 1
        pumpTask = nil
        let transport = transport
        self.transport = nil
        sessionReady = false
        if let transport {
            await transport.close()
        }
        if emitEvents {
            onEvent(.disconnected(reason: reason))
        }
        // Waiters would otherwise hang until their own timeouts.
        let waiters = self.waiters
        self.waiters = []
        for waiter in waiters {
            waiter.continuation?.resume(returning: nil)
        }
        eventBuffer.removeAll()
        activeResponseID = nil
        pendingUtterance = nil
        pendingUserUtterance = nil
        // Response attribution is per-connection: a fresh session (rollover,
        // reconnect) starts with a clean slate.
        utteranceByResponseID = [:]
        responseIDByUtterance = [:]
        audioItemByResponse = [:]
        audioBytesByResponse = [:]
        playedMillisecondsByUtterance = [:]
        itemIDByUtterance = [:]
        boardItemID = nil
        digestBuffers = [:]
        answeredCallKeys = []
        spokenUtteranceIDs = []
    }

    // MARK: Event handling

    private func handle(_ event: RealtimeEvent) async {
        switch event.kind {
        case .sessionCreated, .sessionUpdated:
            break

        case .conversationItemCreated:
            // Map the acked user item to its utterance (both ack names parse
            // here; S2 dialect note).
            if event.itemRole == "user", let pending = pendingUserUtterance {
                if let itemID = event.itemID {
                    itemIDByUtterance[pending] = itemID
                }
            }

        case .conversationItemDeleted, .conversationItemTruncated:
            break

        case .inputAudioBufferCommitted:
            break

        case .responseCreated:
            let responseID = event.responseID ?? ""
            if let pending = pendingUtterance {
                utteranceByResponseID[responseID] = (pending.utteranceID, pending.kind)
                // Record the reverse mapping in the same synchronous block as
                // the attribution (issue #34): `agentSpeechStarted` observers
                // (a truncate or turn cancel from the coordinator) can act
                // before `sendCreate`'s caller resumes to record it itself.
                responseIDByUtterance[pending.utteranceID] = responseID
                pendingUtterance = nil
                if !spokenUtteranceIDs.contains(pending.utteranceID) {
                    spokenUtteranceIDs.append(pending.utteranceID)
                    if spokenUtteranceIDs.count > Self.spokenUtteranceLimit {
                        spokenUtteranceIDs.removeFirst(spokenUtteranceIDs.count - Self.spokenUtteranceLimit)
                    }
                }
                onEvent(.agentSpeechStarted(utteranceID: pending.utteranceID, kind: pending.kind))
            } else {
                // Unattributed: an out-of-band digest response.
                digestBuffers[responseID] = ""
            }
            activeResponseID = responseID

        case .responseAudioDelta:
            let responseID = event.responseID ?? ""
            if let base64 = event.audioBase64, let pcm16 = Data(base64Encoded: base64) {
                audioBytesByResponse[responseID, default: 0] += pcm16.count
                if audioItemByResponse[responseID] == nil, let itemID = event.itemID {
                    audioItemByResponse[responseID] = (itemID, event.contentIndex ?? 0)
                }
                if let attributed = utteranceByResponseID[responseID] {
                    onAudioFrame?(RealtimeAudioFrame(
                        utteranceID: attributed.utteranceID,
                        responseID: responseID,
                        pcm16: pcm16,
                        milliseconds: Self.estimatedMilliseconds(bytes: pcm16.count)
                    ))
                }
                // Unattributed audio (digest responses) is discarded.
            }

        case .responseAudioTranscriptDelta:
            let responseID = event.responseID ?? ""
            let delta = event.transcriptDelta ?? ""
            if let attributed = utteranceByResponseID[responseID] {
                onEvent(.agentSpeechDelta(utteranceID: attributed.utteranceID, text: delta))
            } else {
                digestBuffers[responseID, default: ""] += delta
            }

        case .responseOutputItemDone, .responseDone:
            for call in event.functionCalls {
                await answerFunctionCall(call)
            }

            if event.kind == .responseDone {
                let responseID = event.responseID ?? ""
                if let attributed = utteranceByResponseID[responseID] {
                    onEvent(.agentSpeechEnded(utteranceID: attributed.utteranceID))
                    // The response→utterance/item mappings stay: a barge-in can
                    // land while locally buffered audio is still draining after
                    // `response.done`, and truncating the audio item at the
                    // played position is still meaningful then (S2 check 4).
                }
                if activeResponseID == responseID {
                    activeResponseID = nil
                }
            }

        case .error:
            let classification = RealtimeDialect.classifyError(event)
            switch classification.severity {
            case .benign:
                // Benign arbitration soft errors (S2 check 6): the connection
                // stays fully usable; record and move on.
                benignSoftErrorsObserved.append(event.errorCode ?? "benign")
            case .fatal:
                onEvent(.error(message: event.errorMessage ?? event.errorCode ?? "rate limited"))
                await tearDownTransport(emitEvents: true, reason: "fatal provider error")
            case .unknown:
                onEvent(.error(message: event.errorMessage ?? event.errorCode ?? "provider error"))
            }

        case .unknown:
            break
        }

        offerToWaiter(event)
    }

    /// Answers a foreground intent tool call immediately (A3, I9): emit the
    /// call for the coordinator, emit the immediate dispatched result, and send
    /// the `function_call_output` so the model can continue.
    private func answerFunctionCall(_ call: RealtimeFunctionCall) async {
        let key = call.callID ?? call.itemID ?? (call.name + call.arguments)
        guard answeredCallKeys.insert(key).inserted else { return }

        onEvent(.toolCall(name: call.name, argumentsJSON: call.arguments))
        onEvent(.toolResult(name: call.name, status: "dispatched"))

        let output = RealtimeJSON.object(["status": .string("dispatched")]).encoded
        var item: [String: RealtimeJSON] = [
            "type": .string("function_call_output"),
            "output": .string(output),
        ]
        if let callID = call.callID ?? call.itemID {
            item["call_id"] = .string(callID)
        }
        try? await send(.object(["type": .string("conversation.item.create"), "item": .object(item)]))
    }

    // MARK: Waiters

    /// Observes the next event matching `predicate` (bounded by `timeout`).
    /// Events are never consumed: every event is fully processed by `handle`
    /// first; waiters only observe, with a short replay buffer for events that
    /// arrived before the wait started.
    private func waitFor(
        timeout: TimeInterval,
        where predicate: @escaping @Sendable (RealtimeEvent) -> Bool
    ) async -> RealtimeEvent? {
        if let index = eventBuffer.lastIndex(where: predicate) {
            return eventBuffer.remove(at: index)
        }
        let id = registerWaiter(predicate)
        return await awaitWaiter(id, timeout: timeout)
    }

    /// Registers a wait without suspending, so it can be armed before the
    /// request that triggers the event is sent (see `sendCreate`, `start`).
    @discardableResult
    private func registerWaiter(
        _ predicate: @escaping @Sendable (RealtimeEvent) -> Bool
    ) -> UUID {
        let id = UUID()
        waiters.append(WaiterEntry(id: id, predicate: predicate, continuation: nil, result: nil, resolved: false))
        return id
    }

    /// Suspends on a registered wait, bounded by `timeout`. Returns `nil` on
    /// timeout.
    private func awaitWaiter(_ id: UUID, timeout: TimeInterval) async -> RealtimeEvent? {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
        if waiters[index].resolved {
            let result = waiters.remove(at: index).result
            return result
        }
        return await withCheckedContinuation { continuation in
            guard let index = waiters.firstIndex(where: { $0.id == id }) else {
                continuation.resume(returning: nil)
                return
            }
            if waiters[index].resolved {
                let result = waiters.remove(at: index).result
                continuation.resume(returning: result)
                return
            }
            waiters[index].continuation = continuation
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                self.expireWaiter(id)
            }
        }
    }

    /// Drops a registered wait without suspending (the triggering send failed).
    private func removeWaiter(_ id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            _ = waiters.remove(at: index)
        }
    }

    private func expireWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation?.resume(returning: nil)
    }

    private func offerToWaiter(_ event: RealtimeEvent) {
        if let index = waiters.firstIndex(where: { $0.predicate(event) }) {
            if let continuation = waiters[index].continuation {
                waiters.remove(at: index)
                continuation.resume(returning: event)
            } else {
                waiters[index].result = event
                waiters[index].resolved = true
            }
            return
        }
        // Error events are never replayed from the buffer: a stale benign soft
        // error must not be misattributed to a fresh request's wait. Requests
        // register their waiters before sending, so live delivery suffices.
        guard event.kind != .error else { return }
        eventBuffer.append(event)
        if eventBuffer.count > Self.eventBufferLimit {
            eventBuffer.removeFirst(eventBuffer.count - Self.eventBufferLimit)
        }
    }

    // MARK: Text builders

    private static func userInputItem(text: String) -> RealtimeJSON {
        .object([
            "type": .string("message"),
            "role": .string("user"),
            "content": .array([.object(["type": .string("input_text"), "text": .string(text)])]),
        ])
    }

    /// Renders the catch-up board as silent system-item context (A2). Shared with
    /// the HTTP digester via `ForegroundSpeechDigest` so the two never drift.
    public static func boardContextText(_ board: TaskBoard) -> String {
        ForegroundSpeechDigest.boardText(board)
    }

    private static func estimatedMilliseconds(bytes: Int) -> Int {
        bytes * 1_000 / pcm16BytesPerSecond
    }
}

extension OpenAIRealtimeProvider: LiveContextForegroundVoice {}
