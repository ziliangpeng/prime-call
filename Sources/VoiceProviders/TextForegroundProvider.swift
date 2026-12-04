import CallCore
import Foundation

/// The M3 typed-as-speech foreground voice provider: any OpenAI-compatible
/// Chat Completions HTTP endpoint, no audio (requirements A3, M3; issue #13).
///
/// Voice Mode without audio hardware runs the exact same ForegroundVoice seam as
/// the F1 realtime engine: the user "speaks" by typing (`submitTypedUtterance`
/// emits `userSpeechFinal` exactly like finalized ASR would), the provider drives
/// the model turn over HTTP, and announcements (`speak`) run strictly out-of-band
/// with tools disabled (`tool_choice: "none"`, no tools array — I7).
///
/// There is no persistent connection: the unified `start` path (initial entry,
/// re-entry, rollover, reconnect — A2) resets the conversation to the system
/// prompt plus the fresh `< 50 ms` TaskBoard catch-up, and every model exchange is
/// a fresh request through the injected `HTTPTransport`. All endpoint, model, and
/// key values are user-supplied; this package hardcodes none of them.

// MARK: - Endpoint configuration

/// User-supplied OpenAI-compatible Chat Completions endpoint (issue #13). No field
/// has a hidden default endpoint, key, or model: everything comes from runtime
/// settings (endpoint URL and Keychain key in the app).
public struct HTTPChatEndpoint: Sendable, Equatable {
    /// Base URL of the API, for example `https://host/v1`.
    public var baseURL: URL
    /// API key, supplied at runtime. Never logged or persisted by this package.
    public var apiKey: String
    /// Chat model id. No default exists.
    public var model: String
    /// Path appended to `baseURL` for Chat Completions requests.
    public var chatCompletionsPath: String
    /// Per-request timeout.
    public var requestTimeout: TimeInterval

    public init(
        baseURL: URL,
        apiKey: String,
        model: String,
        chatCompletionsPath: String = "/chat/completions",
        requestTimeout: TimeInterval = 60
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.chatCompletionsPath = chatCompletionsPath
        self.requestTimeout = requestTimeout
    }

    /// The Chat Completions request URL: `baseURL` (any trailing slash trimmed)
    /// plus `chatCompletionsPath`.
    public var chatCompletionsURL: URL {
        var base = baseURL.absoluteString
        while base.hasSuffix("/") {
            base.removeLast()
        }
        return URL(string: base + chatCompletionsPath) ?? baseURL
    }
}

// MARK: - Errors

public enum TextForegroundError: Error, Equatable, CustomStringConvertible {
    /// A method that needs a live segment was called before `start` (or after
    /// `stop`).
    case notStarted
    /// The endpoint answered a non-2xx status (for example 429 or 500).
    case httpFailure(status: Int, detail: String)
    /// The response body was not a usable Chat Completions payload.
    case malformedResponse(String)
    /// The transport itself failed (connection error, timeout).
    case transportFailed(String)

    public var description: String {
        switch self {
        case .notStarted:
            return "text foreground provider session not started"
        case .httpFailure(let status, let detail):
            return "chat completions HTTP \(status): \(detail)"
        case .malformedResponse(let why):
            return "malformed chat completions response: \(why)"
        case .transportFailed(let why):
            return "http transport failed: \(why)"
        }
    }
}

// MARK: - Intent tools

/// The three foreground user-intent tools (requirements A3, issue #36) in Chat
/// Completions wire shape. Status questions need no tool: the system message
/// carries the live TaskBoard, refreshed before every chat request. Tool *names* come from `RealtimeIntentTools` so the two providers
/// can never drift; the foreground voice never speaks raw daemon verbs.
public enum ChatIntentTools {
    /// Chat Completions tool schemas for the request `tools` array.
    public static func schemas() -> [RealtimeJSON] {
        func tool(_ name: String, _ description: String, parameters: RealtimeJSON) -> RealtimeJSON {
            .object([
                "type": .string("function"),
                "function": .object([
                    "name": .string(name),
                    "description": .string(description),
                    "parameters": parameters,
                ]),
            ])
        }
        let emptyObject = RealtimeJSON.object([
            "type": .string("object"),
            "properties": .object([:]),
            "additionalProperties": .bool(false),
        ])
        return [
            tool(
                RealtimeIntentTools.startTask,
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
                RealtimeIntentTools.updateTask,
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
                RealtimeIntentTools.cancelTask,
                "Cancel the current background task. Use when the user clearly asks to cancel the running task, not just to stop speaking. Returns immediately with a dispatched status.",
                parameters: emptyObject
            ),
        ]
    }
}

// MARK: - Chat Completions request/parse

/// Builds and parses OpenAI-compatible Chat Completions exchanges over the
/// `HTTPTransport` seam (issue #13). Requests are built from the checked
/// `RealtimeJSON` value tree; responses are parsed with `JSONSerialization`.
enum ChatCompletions {
    /// One parsed assistant message.
    struct Reply: Sendable, Equatable {
        struct ToolCall: Sendable, Equatable {
            let id: String
            let name: String
            /// Raw JSON text of the call arguments, passed through verbatim.
            let arguments: String
        }

        /// Message text; `nil` when the model called tools without speaking.
        let content: String?
        let toolCalls: [ToolCall]

        /// The assistant message echoed back into conversation history, carrying
        /// content and/or tool calls so follow-up rounds stay well-formed.
        var assistantMessage: RealtimeJSON {
            var object: [String: RealtimeJSON] = ["role": .string("assistant")]
            if let content, !content.isEmpty {
                object["content"] = .string(content)
            }
            if !toolCalls.isEmpty {
                object["tool_calls"] = .array(toolCalls.map { call in
                    .object([
                        "id": .string(call.id),
                        "type": .string("function"),
                        "function": .object([
                            "name": .string(call.name),
                            "arguments": .string(call.arguments),
                        ]),
                    ])
                })
            }
            return .object(object)
        }
    }

    /// One Chat Completions request.
    ///
    /// `tools: nil` sends no tools array; `toolChoiceNone: true` additionally sets
    /// `tool_choice: "none"` — announcements (`speak`) and digests always run this
    /// way (A3, I7). `stream: true` (issue #35 part 2) requests server-sent
    /// events; the provider tolerates an endpoint that ignores the flag and
    /// returns one complete JSON body.
    static func request(
        endpoint: HTTPChatEndpoint,
        messages: [RealtimeJSON],
        tools: [RealtimeJSON]?,
        toolChoiceNone: Bool,
        stream: Bool = false
    ) -> HTTPRequest {
        var object: [String: RealtimeJSON] = [
            "model": .string(endpoint.model),
            "messages": .array(messages),
        ]
        if let tools, !tools.isEmpty {
            object["tools"] = .array(tools)
        }
        if toolChoiceNone {
            object["tool_choice"] = .string("none")
        }
        if stream {
            object["stream"] = .bool(true)
        }
        var headers = [
            "Content-Type": "application/json",
            "Accept": stream ? "text/event-stream" : "application/json",
        ]
        if !endpoint.apiKey.isEmpty {
            headers["Authorization"] = "Bearer \(endpoint.apiKey)"
        }
        return HTTPRequest(
            url: endpoint.chatCompletionsURL,
            method: "POST",
            headers: headers,
            body: Data(RealtimeJSON.object(object).encoded.utf8),
            timeoutInterval: endpoint.requestTimeout
        )
    }

    /// Parses one response into a `Reply`, throwing `TextForegroundError` for
    /// non-2xx statuses, unusable JSON, or an empty message.
    static func parse(_ response: HTTPResponse) throws -> Reply {
        guard (200..<300).contains(response.statusCode) else {
            throw TextForegroundError.httpFailure(
                status: response.statusCode,
                detail: Self.bodySnippet(response.body)
            )
        }
        guard
            let object = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any],
            let choices = object["choices"] as? [[String: Any]],
            let firstChoice = choices.first,
            let message = firstChoice["message"] as? [String: Any]
        else {
            throw TextForegroundError.malformedResponse("no choices[0].message in response body")
        }
        let content = message["content"] as? String
        var calls: [Reply.ToolCall] = []
        if let rawCalls = message["tool_calls"] as? [[String: Any]] {
            for raw in rawCalls {
                guard
                    let id = raw["id"] as? String,
                    let function = raw["function"] as? [String: Any],
                    let name = function["name"] as? String
                else {
                    throw TextForegroundError.malformedResponse("tool call without id or function name")
                }
                calls.append(Reply.ToolCall(
                    id: id,
                    name: name,
                    arguments: (function["arguments"] as? String) ?? "{}"
                ))
            }
        }
        if (content?.isEmpty ?? true) && calls.isEmpty {
            throw TextForegroundError.malformedResponse("message has neither content nor tool calls")
        }
        return Reply(content: content, toolCalls: calls)
    }

    private static func bodySnippet(_ body: Data) -> String {
        let text = String(decoding: body.prefix(200), as: UTF8.self)
        return text.isEmpty ? "(empty body)" : text
    }
}

// MARK: - Chat Completions streaming (issue #35 part 2)

/// Server-sent-events parsing and delta accumulation for streamed Chat
/// Completions exchanges. The byte-level parser turns arbitrary transport
/// chunks into `data:` payloads; the accumulator merges content and
/// `tool_calls` deltas into the same `ChatCompletions.Reply` shape the
/// materialized path produces, so the two paths cannot drift.
enum ChatCompletionsStream {
    /// One parsed `data:` payload (one SSE event's data), or `nil` for the
    /// `[DONE]` sentinel. Keep-alive payloads (no delta fields) parse to an
    /// empty delta.
    static func parsePayload(_ payload: Data) throws -> ChatCompletions.Reply.StreamDelta? {
        if payload == Data("[DONE]".utf8) { return nil }
        guard let object = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else {
            throw TextForegroundError.malformedResponse("streamed chunk is not a JSON object")
        }
        var delta = ChatCompletions.Reply.StreamDelta()
        if let choices = object["choices"] as? [[String: Any]], let first = choices.first {
            if let message = first["delta"] as? [String: Any] {
                delta.contentFragment = message["content"] as? String
                if let rawCalls = message["tool_calls"] as? [[String: Any]] {
                    delta.toolCallFragments = rawCalls.compactMap { raw in
                        guard let index = raw["index"] as? Int else { return nil }
                        let function = raw["function"] as? [String: Any]
                        return ChatCompletions.Reply.StreamDelta.ToolCallFragment(
                            index: index,
                            id: raw["id"] as? String,
                            name: function?["name"] as? String,
                            argumentsFragment: function?["arguments"] as? String
                        )
                    }
                }
            }
            delta.finishReason = first["finish_reason"] as? String
        }
        return delta
    }

    /// Incremental SSE byte parser: feeds transport chunks in, returns every
    /// completed `data:` payload. Tolerates `\r\n` line endings, comment
    /// lines (`:`), and multi-line data; a trailing event without its blank
    /// line is flushed by `finish()`.
    struct SSEParser {
        private var buffer = Data()
        private var eventLines: [String] = []
        /// Whether any `data:` line was seen at all — an endpoint that ignores
        /// `stream: true` sends one complete JSON body with none, which the
        /// caller then parses with the materialized parser.
        private(set) var sawDataEvent = false

        mutating func feed(_ chunk: Data) -> [Data] {
            buffer.append(chunk)
            var payloads: [Data] = []
            while true {
                guard let newline = buffer.firstIndex(of: 0x0A) else { break }
                let lineData = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                let line = String(decoding: lineData, as: UTF8.self)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
                if line.isEmpty {
                    payloads.append(contentsOf: collectEvent())
                } else {
                    eventLines.append(line)
                }
            }
            return payloads
        }

        /// Flushes a final event that arrived without its terminating blank
        /// line (some servers end the stream right after `[DONE]`).
        mutating func finish() -> [Data] {
            let payloads = collectEvent()
            buffer.removeAll()
            return payloads
        }

        /// One event's `data:` lines joined with newlines, per the SSE spec;
        /// comment lines (`:`) and non-data lines are ignored.
        private mutating func collectEvent() -> [Data] {
            defer { eventLines.removeAll() }
            let dataLines = eventLines.filter { $0.hasPrefix("data:") }
            guard !dataLines.isEmpty else { return [] }
            sawDataEvent = true
            let joined = dataLines
                .map { line -> String in
                    var payload = String(line.dropFirst("data:".count))
                    if payload.hasPrefix(" ") { payload.removeFirst() }
                    return payload
                }
                .joined(separator: "\n")
            return [Data(joined.utf8)]
        }
    }
}

extension ChatCompletions.Reply {
    /// One streamed delta of an assistant message (issue #35 part 2).
    struct StreamDelta: Sendable, Equatable {
        struct ToolCallFragment: Sendable, Equatable {
            /// Position of the call in the reply's `tool_calls` array.
            let index: Int
            /// The call id, sent once with the first fragment of the call.
            let id: String?
            /// The function name, sent once with the first fragment.
            let name: String?
            /// A suffix of the call's raw JSON arguments text.
            let argumentsFragment: String?
        }

        /// A suffix of the message content.
        var contentFragment: String? = nil
        var toolCallFragments: [ToolCallFragment] = []
        var finishReason: String? = nil

        init(
            contentFragment: String? = nil,
            toolCallFragments: [ToolCallFragment] = [],
            finishReason: String? = nil
        ) {
            self.contentFragment = contentFragment
            self.toolCallFragments = toolCallFragments
            self.finishReason = finishReason
        }
    }

    /// Merges streamed deltas into the same `Reply` the materialized parse
    /// produces (issue #35 part 2). `content` stays available while the reply
    /// is still streaming, so callers can cut the first sentence mid-stream.
    struct StreamAccumulator: Sendable {
        public private(set) var content: String = ""
        private var callsByIndex: [Int: (id: String, name: String, arguments: String)] = [:]
        private var callOrder: [Int] = []

        public init() {}

        public mutating func apply(_ delta: StreamDelta) {
            if let fragment = delta.contentFragment {
                content += fragment
            }
            for fragment in delta.toolCallFragments {
                let entry = callsByIndex[fragment.index] ?? ("", "", "")
                callsByIndex[fragment.index] = (
                    id: fragment.id ?? entry.id,
                    name: fragment.name ?? entry.name,
                    arguments: entry.arguments + (fragment.argumentsFragment ?? "")
                )
                if !callOrder.contains(fragment.index) {
                    callOrder.append(fragment.index)
                }
            }
        }

        /// The accumulated reply. Throws when the stream produced neither
        /// content nor tool calls — the same rejection the materialized parse
        /// applies to an empty message.
        public func reply() throws -> ChatCompletions.Reply {
            let calls = callOrder.sorted().map { index -> ChatCompletions.Reply.ToolCall in
                let entry = callsByIndex[index] ?? ("", "", "")
                return ChatCompletions.Reply.ToolCall(
                    id: entry.id,
                    name: entry.name,
                    arguments: entry.arguments.isEmpty ? "{}" : entry.arguments
                )
            }
            if content.isEmpty && calls.isEmpty {
                throw TextForegroundError.malformedResponse("stream produced neither content nor tool calls")
            }
            return ChatCompletions.Reply(content: content.isEmpty ? nil : content, toolCalls: calls)
        }
    }
}

// MARK: - Provider

public actor TextForegroundProvider: ForegroundVoiceProtocol {
    public static let providerIdentifier = "t1-text-foreground"

    /// User-supplied provider configuration.
    public struct Configuration: Sendable, Equatable {
        public var endpoint: HTTPChatEndpoint
        /// Session instructions. Defaults to the pinned PR1 system prompt.
        public var instructions: String

        public init(
            endpoint: HTTPChatEndpoint,
            instructions: String = CallPrompts.foregroundVoiceSystemPrompt
        ) {
            self.endpoint = endpoint
            self.instructions = instructions
        }
    }

    private let configuration: Configuration
    private let transport: HTTPTransport
    private let onEvent: @Sendable (ForegroundEvent) -> Void
    /// Flight recorder (A7): chat request/reply lines into the session's
    /// `debug.jsonl`. `nil` in tests that do not inject one.
    private let debugLog: DebugLog?

    /// Conversation history for the live segment: `[0]` is the system message
    /// (PR1 instructions + catch-up board); user/assistant/tool messages follow.
    private var conversation: [RealtimeJSON] = []
    /// The latest TaskBoard (issue #36): the system message is rebuilt from it
    /// on every board update, so status questions are answered from the live
    /// board.
    private var currentBoard: TaskBoard = TaskBoard()
    private var sessionReady = false
    /// Utterances truncated while their turn was still in flight: pending speech
    /// for them is suppressed (there is no audio to flush in typed mode).
    private var truncatedUtterances: [UtteranceID] = []
    private var typedUtteranceCount = 0

    // MARK: Turn arbitration (issue #34)

    /// The in-flight user turn, if any: its utterance id, its generation, and
    /// its cancellable task. One turn at a time — a new utterance or a
    /// `cancelCurrentTurn` / `truncate` of its id cancels the task, which
    /// cancels the URLSession request it is suspended in.
    private var currentTurn: (utteranceID: UtteranceID, generation: Int, task: Task<Void, Error>)?
    /// Bumped on every new turn and every cancel: a turn body that observes a
    /// mismatch after one of its awaits stops at once.
    private var turnGeneration = 0
    /// Tool calls of the in-flight turn whose `tool` result messages are not
    /// yet appended to the conversation. A cancel appends them at once, so the
    /// history never keeps an assistant `tool_calls` message separated from
    /// its `tool` messages (issue #34).
    private var unansweredToolCalls: [ChatCompletions.Reply.ToolCall] = []
    /// Whether the in-flight turn already spoke (issue #34): the cancel's
    /// `turnFinished` reports it, like F1 does — a turn cancelled after its
    /// acknowledgement played did speak.
    private var currentTurnSpoke = false

    private static let truncatedUtteranceLimit = 64

    public init(
        configuration: Configuration,
        transport: HTTPTransport = URLSessionHTTPTransport(),
        onEvent: @escaping @Sendable (ForegroundEvent) -> Void = { _ in },
        debugLog: DebugLog? = nil
    ) {
        self.configuration = configuration
        self.transport = transport
        self.onEvent = onEvent
        self.debugLog = debugLog
    }

    public nonisolated var providerID: String { Self.providerIdentifier }

    public nonisolated let capabilities = ForegroundCapabilities(
        supportsTruncation: true,
        supportsOutOfBandResponses: true,
        supportsHiddenPrefixMessages: false
    )

    // MARK: ForegroundVoiceProtocol

    /// Unified start path (A2): initial entry, re-entry, rollover, and reconnect
    /// all take exactly this call. Resets the conversation to the system prompt
    /// with the fresh catch-up board injected (the `< 50 ms` TaskBoard from
    /// `SessionCore`) and emits `connected`.
    public func start(sessionID: SessionID, segmentID: SegmentID, board: TaskBoard) async throws {
        currentBoard = board
        conversation = [
            .object([
                "role": .string("system"),
                "content": .string(systemPromptText(board: board)),
            ])
        ]
        truncatedUtterances.removeAll()
        sessionReady = true
        onEvent(.connected(providerID: Self.providerIdentifier))
    }

    /// The live TaskBoard changed (issue #36): the system message is rebuilt
    /// from the fresh board, so every later chat request answers status
    /// questions from the current state.
    public func boardUpdated(board: TaskBoard) async {
        currentBoard = board
        guard sessionReady, !conversation.isEmpty else { return }
        conversation[0] = .object([
            "role": .string("system"),
            "content": .string(systemPromptText(board: board)),
        ])
    }

    /// A delivered announcement (issue #36): its actually-spoken text becomes
    /// an assistant message in the conversation, so later turns can refer to
    /// what the agent said aloud. The announcement itself never touches the
    /// history (I7); only the delivered text does.
    public func announcementSpoken(utteranceID: UtteranceID, text: String, kind: UtteranceKind) async {
        guard sessionReady, !text.isEmpty else { return }
        conversation.append(.object([
            "role": .string("assistant"),
            "content": .string(text),
        ]))
    }

    /// Ends the segment locally: clears the conversation and emits a clean
    /// `disconnected` (no reason — unlike F1, where `disconnected` with a reason
    /// marks an unexpected transport loss, an HTTP provider has no connection to
    /// lose). No-op when no segment is live.
    public func stop() async {
        cancelCurrentTurn()
        guard sessionReady else { return }
        sessionReady = false
        conversation = []
        truncatedUtterances.removeAll()
        onEvent(.disconnected(reason: nil))
    }

    /// Streams one finalized user utterance into the conversation and drives the
    /// model turn to completion, including tool-call rounds and the spoken
    /// acknowledgement. Runs as the segment's one cancellable user turn
    /// (issue #34); the `Floor` owner no longer needs to serialize turns
    /// itself — a newer utterance or a cancel stops the previous turn at its
    /// next await.
    public func sendUserSpeech(utteranceID: UtteranceID, transcript: String) async throws {
        try requireSession()
        try await runAsCurrentTurn(utteranceID: utteranceID, transcript: transcript)
    }

    /// Announcement speech (I7: tools disabled). Runs strictly out-of-band: a
    /// single-shot request with no tools array and `tool_choice: "none"`, whose
    /// messages never touch the conversation history.
    public func speak(utteranceID: UtteranceID, text: String, kind: UtteranceKind) async throws {
        try requireSession()
        let reply = try await exchange(
            messages: [
                .object([
                    "role": .string("system"),
                    "content": .string(Self.announcementInstructions),
                ]),
                .object([
                    "role": .string("user"),
                    "content": .string("Announcement to speak: \(text)"),
                ]),
            ],
            tools: nil,
            toolChoiceNone: true,
            purpose: "announcement"
        )
        guard let content = reply.content, !content.isEmpty else {
            let error = TextForegroundError.malformedResponse("announcement reply without content")
            onEvent(.error(message: "\(error)"))
            throw error
        }
        emitSpeech(utteranceID: utteranceID, kind: kind, text: content)
    }

    /// Barge-in (I3): in typed mode there is no audio to flush, so truncation
    /// suppresses any not-yet-emitted speech of `utteranceID` — in practice a
    /// turn still awaiting its HTTP reply. Speech already emitted cannot be
    /// retracted; the `Floor` owner handles playback state. Truncating the
    /// in-flight turn's id cancels the whole turn task (issue #34).
    public func truncate(utteranceID: UtteranceID) async throws {
        try requireSession()
        if currentTurn?.utteranceID == utteranceID {
            cancelCurrentTurn()
        }
        if !truncatedUtterances.contains(utteranceID) {
            truncatedUtterances.append(utteranceID)
            if truncatedUtterances.count > Self.truncatedUtteranceLimit {
                truncatedUtterances.removeFirst(truncatedUtterances.count - Self.truncatedUtteranceLimit)
            }
        }
    }

    /// Cancels the in-flight user turn outright (issue #34, the press-cancels
    /// rule): the turn task is cancelled — which cancels the URLSession request
    /// it is suspended in — and the conversation history is closed
    /// synchronously (unanswered `tool` results are appended), so the history
    /// never keeps an assistant `tool_calls` message separated from its `tool`
    /// messages. The cancelled turn's `turnFinished` is emitted exactly once,
    /// here. A no-op when no turn is in flight.
    public func cancelCurrentTurn() {
        guard let turn = currentTurn else { return }
        currentTurn = nil
        turnGeneration &+= 1
        appendMissingToolResults()
        turn.task.cancel()
        onEvent(.turnFinished(utteranceID: turn.utteranceID, spoke: currentTurnSpoke))
    }

    // MARK: Typed-as-speech entry (M3)

    /// Typed-as-speech input (M3): the typed text is treated exactly like a
    /// finalized ASR transcript — `userSpeechFinal` is emitted for the
    /// coordinator, then the turn runs like any spoken utterance. Returns the
    /// generated utterance id.
    @discardableResult
    public func submitTypedUtterance(_ text: String) async throws -> UtteranceID {
        try requireSession()
        typedUtteranceCount += 1
        let utteranceID = UtteranceID("typed_\(typedUtteranceCount)")
        onEvent(.userSpeechFinal(utteranceID: utteranceID, transcript: text))
        try await sendUserSpeech(utteranceID: utteranceID, transcript: text)
        return utteranceID
    }

    // MARK: Turn arbitration (issue #34)

    /// Runs one user turn as the segment's ONE in-flight turn (issue #34):
    /// any previous turn is cancelled first (its URLSession request stops and
    /// its history is closed synchronously), then the turn executes inside a
    /// cancellable task tagged with a fresh generation. The turn checks the
    /// generation after each await and stops at once when it was superseded.
    /// A cancelled turn's error is swallowed — its terminal `turnFinished`
    /// was emitted by the cancel itself; every other error surfaces to the
    /// caller as before.
    private func runAsCurrentTurn(utteranceID: UtteranceID, transcript: String) async throws {
        cancelCurrentTurn()
        turnGeneration &+= 1
        let generation = turnGeneration
        unansweredToolCalls = []
        currentTurnSpoke = false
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
            try await performTurn(generation: generation, utteranceID: utteranceID, transcript: transcript)
        }
        currentTurn = (utteranceID, generation, task)
        do {
            _ = try await task.value
        } catch {
            // A cancelled or superseded turn reports nothing further to the
            // caller: its terminal event was emitted by the cancel itself.
            if !task.isCancelled { throw error }
        }
    }

    /// The turn body (issue #34): the user message and the model turn — with
    /// a generation check after every await so a superseded turn appends and
    /// emits nothing further.
    private func performTurn(generation: Int, utteranceID: UtteranceID, transcript: String) async throws {
        conversation.append(.object([
            "role": .string("user"),
            "content": .string(transcript),
        ]))
        try await runTurn(utteranceID: utteranceID, kind: .smallTalk, transcript: transcript, generation: generation)
    }

    /// Appends a `{"status":"cancelled"}` tool result for every unanswered
    /// tool call of the in-flight turn (issue #34): the history never keeps an
    /// assistant `tool_calls` message separated from its `tool` messages —
    /// not on cancel, not on a mid-round throw. Idempotent.
    private func appendMissingToolResults() {
        guard !unansweredToolCalls.isEmpty else { return }
        for call in unansweredToolCalls {
            conversation.append(.object([
                "role": .string("tool"),
                "tool_call_id": .string(call.id),
                "content": .string(#"{"status":"cancelled"}"#),
            ]))
        }
        unansweredToolCalls = []
    }

    // MARK: Internals

    private func requireSession() throws {
        guard sessionReady else { throw TextForegroundError.notStarted }
    }

    /// The system prompt for one segment: PR1 instructions plus the catch-up
    /// board, injected into the single system message (A2).
    private func systemPromptText(board: TaskBoard) -> String {
        configuration.instructions + "\n\n" + ForegroundSpeechDigest.boardText(board)
    }

    /// Drives one user turn: request with the three intent tools; tool calls are
    /// answered immediately with `{"status": "dispatched"}` (I9) and echoed into
    /// history, then the model is asked again for its spoken acknowledgement,
    /// bounded by `maxToolRounds`.
    /// Emits `turnFinished(utteranceID, spoke:)` exactly once on every exit —
    /// success, throw, or cancellation (issue #34) — so a failed, silent, or
    /// cancelled turn can never leave the Floor stuck in `.thinking`. On a
    /// cancel the emission belongs to `cancelCurrentTurn` (immediate); this
    /// body stays silent for a superseded generation.
    /// Drives one user turn (issue #35: no chat round 2): ONE request with the
    /// three intent tools. Tool calls are answered immediately with
    /// `{"status": "dispatched"}` (I9) and appended to the history
    /// synchronously, then the turn stops — the spoken acknowledgement is the
    /// round-1 reply's own `content`, or a local canned line in the
    /// transcript's language when the model called tools without speaking.
    /// Emits `turnFinished(utteranceID, spoke:)` exactly once on every exit —
    /// success, throw, or cancellation (issue #34) — so a failed, silent, or
    /// cancelled turn can never leave the Floor stuck in `.thinking`. On a
    /// cancel the emission belongs to `cancelCurrentTurn` (immediate); this
    /// body stays silent for a superseded generation.
    private func runTurn(utteranceID: UtteranceID, kind: UtteranceKind, transcript: String, generation: Int) async throws {
        var spoke = false
        do {
            let reply = try await exchange(
                messages: conversation,
                tools: ChatIntentTools.schemas(),
                toolChoiceNone: false,
                extraLogFields: [
                    "utteranceID": utteranceID.rawValue,
                    "promptVersion": "\(CallPrompts.foregroundVoicePromptVersion)",
                    "userText": transcript,
                ]
            )
            guard turnGeneration == generation else { return }
            onEvent(.chatCompleted(utteranceID: utteranceID))
            debugLog?.log("chat.completed", [
                "utteranceID": utteranceID.rawValue,
                "finish": reply.toolCalls.isEmpty ? "stop" : "tool_calls",
                "content": reply.content ?? "",
                "toolCallCount": "\(reply.toolCalls.count)",
            ])
            conversation.append(reply.assistantMessage)
            // T1 emits speech synchronously, so the results append in
            // the same actor turn as the assistant message today; the
            // bookkeeping keeps that guarantee if an await ever lands in
            // between (it already exists for F2, issue #34).
            unansweredToolCalls = reply.toolCalls
            // The spoken text: the reply's own content, or the local canned
            // acknowledgement for a silent tool dispatch (issue #35, zero LLM).
            let spokenText: String?
            if let content = reply.content, !content.isEmpty {
                spokenText = content
            } else if !reply.toolCalls.isEmpty {
                spokenText = LocalSpokenText.acknowledgement(forTranscript: transcript)
                debugLog?.log("chat.cannedAck", [
                    "utteranceID": utteranceID.rawValue,
                    "text": spokenText ?? "",
                ])
            } else {
                spokenText = nil
            }
            if let text = spokenText, emitSpeech(utteranceID: utteranceID, kind: kind, text: text) {
                spoke = true
                currentTurnSpoke = true
            }
            guard turnGeneration == generation else { return }
            for call in reply.toolCalls {
                debugLog?.log("chat.toolCall", [
                    "utteranceID": utteranceID.rawValue,
                    "name": call.name,
                    "arguments": call.arguments,
                ])
                onEvent(.toolCall(name: call.name, argumentsJSON: call.arguments))
                onEvent(.toolResult(name: call.name, status: "dispatched"))
                conversation.append(.object([
                    "role": .string("tool"),
                    "tool_call_id": .string(call.id),
                    "content": .string(#"{"status":"dispatched"}"#),
                ]))
            }
            unansweredToolCalls = []
        } catch is CancellationError {
            // A cancelled task: the cancel already emitted the terminal
            // event and closed the history (the generation check keeps this
            // exactly-once even when the cancellation raced a real failure).
            appendMissingToolResults()
            if turnGeneration == generation {
                onEvent(.turnFinished(utteranceID: utteranceID, spoke: spoke))
            }
            throw CancellationError()
        } catch {
            appendMissingToolResults()
            if turnGeneration == generation {
                onEvent(.turnFinished(utteranceID: utteranceID, spoke: spoke))
            }
            throw error
        }
        onEvent(.turnFinished(utteranceID: utteranceID, spoke: spoke))
    }
    /// One HTTP exchange. Failures emit an `error` event (so the normalized event
    /// stream stays complete for the UI and flight recorder) and throw.
    private func exchange(
        messages: [RealtimeJSON],
        tools: [RealtimeJSON]?,
        toolChoiceNone: Bool,
        purpose: String = "turn",
        extraLogFields: [String: String] = [:]
    ) async throws -> ChatCompletions.Reply {
        let request = ChatCompletions.request(
            endpoint: configuration.endpoint,
            messages: messages,
            tools: tools,
            toolChoiceNone: toolChoiceNone
        )
        var requestFields: [String: String] = [
            "host": request.url.host ?? "",
            "path": request.url.path,
            "model": configuration.endpoint.model,
            "messages": "\(messages.count)",
            "purpose": purpose,
        ]
        for (key, value) in extraLogFields {
            requestFields[key] = value
        }
        debugLog?.log("chat.request", requestFields)
        let response: HTTPResponse
        do {
            response = try await transport.send(request)
        } catch {
            let error = TextForegroundError.transportFailed("\(error)")
            debugLog?.log("chat.error", ["purpose": purpose, "error": "\(error)"])
            onEvent(.error(message: "\(error)"))
            throw error
        }
        do {
            return try ChatCompletions.parse(response)
        } catch {
            debugLog?.log("chat.error", ["purpose": purpose, "error": "\(error)"])
            onEvent(.error(message: "\(error)"))
            throw error
        }
    }

    /// Emits the agent-speech triplet for one reply, unless the utterance was
    /// truncated in flight (typed mode: one delta carries the whole text).
    /// Returns true when the triplet was emitted (issue #34 `turnFinished`).
    @discardableResult
    private func emitSpeech(utteranceID: UtteranceID, kind: UtteranceKind, text: String) -> Bool {
        if let index = truncatedUtterances.firstIndex(of: utteranceID) {
            truncatedUtterances.remove(at: index)
            return false
        }
        onEvent(.agentSpeechStarted(utteranceID: utteranceID, kind: kind))
        onEvent(.agentSpeechDelta(utteranceID: utteranceID, text: text))
        onEvent(.agentSpeechEnded(utteranceID: utteranceID))
        return true
    }

    /// Announcement instruction (same wording as the F1 provider so both engines
    /// speak announcements identically).
    static let announcementInstructions =
        "You are the announcement voice of a foreground assistant. Speak exactly the following text, verbatim, in the user's language, and say nothing else."
}

extension TextForegroundProvider: LiveContextForegroundVoice {}
