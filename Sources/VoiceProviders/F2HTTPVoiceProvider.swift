import CallCore
import Foundation

/// The F2 pure HTTP foreground voice provider: STT + Chat LLM + TTS over plain
/// HTTP, for OpenAI-compatible endpoints without a Realtime WebSocket dialect
/// (requirements A3, A7, M7; issue #18).
///
/// F2 runs the exact same `ForegroundVoiceProtocol` seam as F1 (Realtime) and T1
/// (typed-as-speech), so `CallCoordinator` needs zero changes to switch engines.
/// There is no persistent connection: the unified `start` path (initial entry,
/// re-entry, rollover, reconnect — A2) resets the conversation to the system
/// prompt plus the fresh TaskBoard catch-up, and every exchange is one plain
/// request through the injected `HTTPTransport`:
///
/// - `sendUserAudio` WAV-wraps captured PCM16 (24 kHz mono) into a multipart
///   `/audio/transcriptions` POST (STT), emits `userSpeechFinal`, then runs the
///   model turn with the five user-intent tools (A3) and speaks the reply.
/// - A model turn is a Chat Completions loop identical to T1: tool calls are
///   answered immediately with `{"status": "dispatched"}` (I9), bounded by
///   `maxToolRounds`, and the spoken acknowledgement is synthesized.
/// - Speech is a `/audio/speech` POST (`response_format: "pcm"`, 24 kHz) whose
///   returned PCM16 body is streamed to the audio sink in fixed-size frames
///   alongside the `agentSpeechStarted` / `agentSpeechDelta` / `agentSpeechEnded`
///   triplet. (The `HTTPTransport` seam materializes one response per request, so
///   "streaming" here means frame-by-frame handoff of the response body — the
///   production transport can chunk `URLSession` delivery the same way.)
/// - `speak` (announcements, I7) posts `/audio/speech` directly with the exact
///   text: zero LLM calls, no tools array anywhere in the request, and the text
///   never touches the conversation history.
///
/// All endpoint, model, voice, and key values are user-supplied through
/// `F2HTTPConfiguration`; this package hardcodes none of them (keys live in the
/// macOS Keychain in the app).

// MARK: - Configuration

/// One OpenAI-compatible HTTP service endpoint (STT, chat, or TTS). `baseURL`
/// and `model` are always user-supplied — no field has a hidden default endpoint
/// or model.
public struct F2ServiceEndpoint: Sendable, Equatable {
    /// Base URL of the API, for example `https://api.example.com/v1`.
    public var baseURL: URL
    /// Model id for this service. No default exists.
    public var model: String
    /// Path appended to `baseURL` for this service's requests.
    public var path: String
    /// Per-request timeout.
    public var requestTimeout: TimeInterval

    public init(
        baseURL: URL,
        model: String,
        path: String,
        requestTimeout: TimeInterval = 60
    ) {
        self.baseURL = baseURL
        self.model = model
        self.path = path
        self.requestTimeout = requestTimeout
    }

    /// The request URL: `baseURL` (any trailing slash trimmed) plus `path`.
    public var url: URL {
        var base = baseURL.absoluteString
        while base.hasSuffix("/") {
            base.removeLast()
        }
        return URL(string: base + path) ?? baseURL
    }
}

/// User-supplied F2 configuration (issue #18). Nothing here has a default
/// endpoint, model, voice, or key: everything comes from runtime settings
/// (endpoint URLs and the Keychain key in the app).
public struct F2HTTPConfiguration: Sendable, Equatable {
    /// API key shared by the three services, supplied at runtime. Never logged
    /// or persisted by this package.
    public var apiKey: String
    /// Speech-to-text service (`/audio/transcriptions` shape).
    public var stt: F2ServiceEndpoint
    /// Chat LLM service (`/chat/completions` shape).
    public var chat: F2ServiceEndpoint
    /// Text-to-speech service (`/audio/speech` shape).
    public var tts: F2ServiceEndpoint
    /// TTS voice name, user-configured. No default exists.
    public var ttsVoice: String
    /// Session instructions. Defaults to the pinned PR1 system prompt.
    public var instructions: String
    /// How many follow-up rounds the model may spend on tool calls inside one
    /// user turn before the turn fails.
    public var maxToolRounds: Int

    public init(
        apiKey: String,
        stt: F2ServiceEndpoint,
        chat: F2ServiceEndpoint,
        tts: F2ServiceEndpoint,
        ttsVoice: String,
        instructions: String = CallPrompts.foregroundVoiceSystemPrompt,
        maxToolRounds: Int = 3
    ) {
        self.apiKey = apiKey
        self.stt = stt
        self.chat = chat
        self.tts = tts
        self.ttsVoice = ttsVoice
        self.instructions = instructions
        self.maxToolRounds = maxToolRounds
    }

    /// The chat endpoint in the shared `HTTPChatEndpoint` shape, so F2's model
    /// turns run through the exact same request/parse code as T1 (no drift).
    var chatEndpoint: HTTPChatEndpoint {
        HTTPChatEndpoint(
            baseURL: chat.baseURL,
            apiKey: apiKey,
            model: chat.model,
            chatCompletionsPath: chat.path,
            requestTimeout: chat.requestTimeout
        )
    }
}

// MARK: - Errors

public enum F2HTTPVoiceError: Error, Equatable, CustomStringConvertible {
    /// A method that needs a live segment was called before `start` (or after
    /// `stop`).
    case notStarted
    /// A service answered a non-2xx status. `stage` is "stt", "chat", or "tts".
    case httpFailure(stage: String, status: Int, detail: String)
    /// A response body was not usable for its stage.
    case malformedResponse(stage: String, why: String)
    /// The transport itself failed (connection error, timeout).
    case transportFailed(stage: String, why: String)
    /// The model kept calling tools for more rounds than configured.
    case toolLoopExceeded(rounds: Int)

    public var description: String {
        switch self {
        case .notStarted:
            return "f2 http provider session not started"
        case .httpFailure(let stage, let status, let detail):
            return "\(stage) HTTP \(status): \(detail)"
        case .malformedResponse(let stage, let why):
            return "malformed \(stage) response: \(why)"
        case .transportFailed(let stage, let why):
            return "\(stage) http transport failed: \(why)"
        case .toolLoopExceeded(let rounds):
            return "tool loop exceeded \(rounds) rounds without spoken content"
        }
    }
}

// MARK: - Audio frames

/// One PCM16 frame attributed to a foreground utterance, handed to `AudioIO` for
/// playback through the injected `onAudioDelta` sink; frames never enter
/// `CallCore` (A6). 24 kHz mono by dialect default: 48,000 bytes per second.
public struct F2AudioDelta: Sendable, Equatable {
    public let utteranceID: UtteranceID
    /// Decoded PCM16 payload (24 kHz mono).
    public let pcm16: Data
    /// How many milliseconds of audio this frame represents.
    public let milliseconds: Int

    public init(utteranceID: UtteranceID, pcm16: Data, milliseconds: Int) {
        self.utteranceID = utteranceID
        self.pcm16 = pcm16
        self.milliseconds = milliseconds
    }
}

// MARK: - STT request building

/// Builds the WAV-wrapped multipart `/audio/transcriptions` request (issue #18).
/// The multipart body and the 44-byte WAV header (PCM16, 24 kHz, mono) are
/// assembled by hand: no Foundation multipart API exists, and the shape stays
/// deterministic for tests.
enum F2SpeechToText {
    /// PCM16 24 kHz mono: 2 bytes per sample, 24,000 samples per second.
    static let sampleRate = 24_000
    static let bytesPerSecond = sampleRate * 2

    static let boundary = "prime-call-f2-form-boundary"
    static let wavHeaderLength = 44

    static func request(endpoint: F2ServiceEndpoint, apiKey: String, pcm24k: Data) -> HTTPRequest {
        let wav = wavWrapped(pcm16: pcm24k)
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"model\"\r\n\r\n".utf8))
        body.append(Data(endpoint.model.utf8))
        body.append(Data("\r\n--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n".utf8))
        body.append(Data("Content-Type: audio/wav\r\n\r\n".utf8))
        body.append(wav)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var headers = [
            "Content-Type": "multipart/form-data; boundary=\(boundary)",
        ]
        if !apiKey.isEmpty {
            headers["Authorization"] = "Bearer \(apiKey)"
        }
        return HTTPRequest(
            url: endpoint.url,
            method: "POST",
            headers: headers,
            body: body,
            timeoutInterval: endpoint.requestTimeout
        )
    }

    /// A minimal RIFF/WAVE header for PCM16 mono at `sampleRate`, plus the PCM
    /// payload.
    static func wavWrapped(pcm16: Data) -> Data {
        func littleEndian(_ value: UInt32) -> [UInt8] {
            [UInt8(value & 0xff), UInt8((value >> 8) & 0xff), UInt8((value >> 16) & 0xff), UInt8((value >> 24) & 0xff)]
        }
        func littleEndian16(_ value: UInt16) -> [UInt8] {
            [UInt8(value & 0xff), UInt8((value >> 8) & 0xff)]
        }
        let dataLength = UInt32(pcm16.count)
        var wav = Data()
        wav.append(Data("RIFF".utf8))
        wav.append(contentsOf: littleEndian(36 + dataLength))
        wav.append(Data("WAVE".utf8))
        wav.append(Data("fmt ".utf8))
        wav.append(contentsOf: littleEndian(16))                  // fmt chunk size
        wav.append(contentsOf: littleEndian16(1))                 // PCM
        wav.append(contentsOf: littleEndian16(1))                 // mono
        wav.append(contentsOf: littleEndian(UInt32(sampleRate)))  // sample rate
        wav.append(contentsOf: littleEndian(UInt32(bytesPerSecond))) // byte rate
        wav.append(contentsOf: littleEndian16(2))                 // block align
        wav.append(contentsOf: littleEndian16(16))                // bits per sample
        wav.append(Data("data".utf8))
        wav.append(contentsOf: littleEndian(dataLength))
        wav.append(pcm16)
        return wav
    }

    /// Parses an STT response: `{"text": "..."}`. Non-2xx statuses and unusable
    /// bodies throw `F2HTTPVoiceError`.
    static func parse(_ response: HTTPResponse) throws -> String {
        guard (200..<300).contains(response.statusCode) else {
            throw F2HTTPVoiceError.httpFailure(
                stage: "stt",
                status: response.statusCode,
                detail: Self.bodySnippet(response.body)
            )
        }
        guard
            let object = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any],
            let text = object["text"] as? String,
            !text.isEmpty
        else {
            throw F2HTTPVoiceError.malformedResponse(stage: "stt", why: "no \"text\" field in response body")
        }
        return text
    }

    private static func bodySnippet(_ body: Data) -> String {
        let text = String(decoding: body.prefix(200), as: UTF8.self)
        return text.isEmpty ? "(empty body)" : text
    }
}

// MARK: - TTS request building

/// Builds and parses the `/audio/speech` exchange (issue #18). The request is a
/// plain JSON POST (`response_format: "pcm"`, 24 kHz); the response body is raw
/// PCM16 bytes. There is never a `tools` array or a `messages` history here —
/// announcements run with zero LLM calls (I7).
enum F2TextToSpeech {
    /// One streaming frame: 100 ms of PCM16 at 24 kHz mono.
    static let frameBytes = 4_800

    static func request(endpoint: F2ServiceEndpoint, apiKey: String, voice: String, text: String) -> HTTPRequest {
        let payload = RealtimeJSON.object([
            "model": .string(endpoint.model),
            "input": .string(text),
            "voice": .string(voice),
            "response_format": .string("pcm"),
        ])
        var headers = [
            "Content-Type": "application/json",
            "Accept": "application/octet-stream",
        ]
        if !apiKey.isEmpty {
            headers["Authorization"] = "Bearer \(apiKey)"
        }
        return HTTPRequest(
            url: endpoint.url,
            method: "POST",
            headers: headers,
            body: Data(payload.encoded.utf8),
            timeoutInterval: endpoint.requestTimeout
        )
    }

    static func parse(_ response: HTTPResponse) throws -> Data {
        guard (200..<300).contains(response.statusCode) else {
            throw F2HTTPVoiceError.httpFailure(
                stage: "tts",
                status: response.statusCode,
                detail: String(decoding: response.body.prefix(200), as: UTF8.self)
            )
        }
        guard !response.body.isEmpty else {
            throw F2HTTPVoiceError.malformedResponse(stage: "tts", why: "empty pcm body")
        }
        return response.body
    }
}

// MARK: - Provider

public actor F2HTTPVoiceProvider: ForegroundVoiceProtocol {
    public static let providerIdentifier = "f2-http"

    private let configuration: F2HTTPConfiguration
    private let transport: HTTPTransport
    private let onEvent: @Sendable (ForegroundEvent) -> Void
    private let onAudioDelta: (@Sendable (F2AudioDelta) -> Void)?

    /// Conversation history for the live segment: `[0]` is the system message
    /// (PR1 instructions + catch-up board); user/assistant/tool messages follow.
    private var conversation: [RealtimeJSON] = []
    private var sessionReady = false
    /// Utterances truncated while their speech was still in flight: pending
    /// speech and frames for them are suppressed, and an in-progress frame
    /// stream stops cleanly at the next frame boundary.
    private var truncatedUtterances: [UtteranceID] = []
    private var spokenUtteranceCount = 0
    private var typedUtteranceCount = 0

    // MARK: Turn arbitration (issue #34)

    /// The in-flight user turn, if any: the turn's utterance id and its
    /// cancellable task. One turn at a time — a new utterance or a
    /// `cancelCurrentTurn` / `truncate` of its id cancels the task, which
    /// cancels the URLSession requests it is suspended in.
    private var currentTurn: (utteranceID: UtteranceID, generation: Int, task: Task<Void, Error>)?
    /// Bumped on every new turn and every cancel: a turn body that observes a
    /// mismatch after one of its awaits stops at once — its results are stale.
    private var turnGeneration = 0
    /// Tool calls of the in-flight turn whose `tool` result messages are not
    /// yet appended to the conversation (the window between appending the
    /// assistant `tool_calls` message and the synchronous result append,
    /// which spans the TTS `synthesize` await). A cancel appends them at
    /// once, so the history never keeps an assistant `tool_calls` message
    /// separated from its `tool` messages (issue #34).
    private var unansweredToolCalls: [ChatCompletions.Reply.ToolCall] = []
    /// Whether the in-flight turn already spoke (issue #34): the cancel's
    /// `turnFinished` reports it, like F1 does — a turn cancelled after its
    /// acknowledgement played did speak.
    private var currentTurnSpoke = false

    private static let truncatedUtteranceLimit = 64

    public init(
        configuration: F2HTTPConfiguration,
        transport: HTTPTransport = URLSessionHTTPTransport(),
        onEvent: @escaping @Sendable (ForegroundEvent) -> Void = { _ in },
        onAudioDelta: (@Sendable (F2AudioDelta) -> Void)? = nil
    ) {
        self.configuration = configuration
        self.transport = transport
        self.onEvent = onEvent
        self.onAudioDelta = onAudioDelta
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
    /// with the fresh catch-up board injected and emits `connected`.
    public func start(sessionID: SessionID, segmentID: SegmentID, board: TaskBoard) async throws {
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

    /// Ends the segment locally: clears the conversation and emits a clean
    /// `disconnected` (no reason — an HTTP provider has no connection to lose).
    /// No-op when no segment is live. An in-flight turn is cancelled first —
    /// its history is closed synchronously — so nothing dangles past the
    /// segment (issue #34).
    public func stop() async {
        cancelCurrentTurn()
        guard sessionReady else { return }
        sessionReady = false
        conversation = []
        truncatedUtterances.removeAll()
        onEvent(.disconnected(reason: nil))
    }

    /// Streams one finalized user utterance (transcript already known, for
    /// example from a different STT front end) through the model turn and speaks
    /// the reply. Runs as the segment's one cancellable user turn (issue #34).
    public func sendUserSpeech(utteranceID: UtteranceID, transcript: String) async throws {
        try requireSession()
        try await runAsCurrentTurn(utteranceID: utteranceID, input: .transcript(transcript))
    }

    /// Announcement speech (I7: zero LLM calls). Posts `/audio/speech` directly
    /// with the exact text — no tools array, no conversation history — and
    /// streams the returned PCM frames.
    public func speak(utteranceID: UtteranceID, text: String, kind: UtteranceKind) async throws {
        try requireSession()
        try await synthesize(utteranceID: utteranceID, kind: kind, text: text)
    }

    /// Barge-in (I3): cancels the active TTS stream of `utteranceID` cleanly —
    /// speech events and frames still pending for it are suppressed, and a frame
    /// stream already in progress stops at the next frame boundary. Speech and
    /// frames already emitted cannot be retracted; the `Floor` owner handles
    /// playback state. Truncating the in-flight turn's id cancels the whole
    /// turn task (issue #34).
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
    /// synchronously: unanswered `tool` results are appended and the
    /// interrupted assistant message marked, so the history never keeps an
    /// assistant `tool_calls` message separated from its `tool` messages.
    /// The cancelled turn's `turnFinished` was emitted by its own task at
    /// cancel time; a late reply is suppressed. A no-op when no turn is in
    /// flight.
    public func cancelCurrentTurn() {
        guard let turn = currentTurn else { return }
        currentTurn = nil
        turnGeneration &+= 1
        // Close the history synchronously, BEFORE the cancelled task can
        // resume: every unanswered tool call gets its result message.
        appendMissingToolResults()
        turn.task.cancel()
        // The cancelled turn's terminal event, emitted exactly once and at
        // once (issue #34): the turn task's own exit path stays silent for a
        // superseded generation.
        onEvent(.turnFinished(utteranceID: turn.utteranceID, spoke: currentTurnSpoke))
    }

    // MARK: Spoken input (STT + model turn + TTS)

    /// One full spoken user turn (issue #18 pipeline): WAV-wrapped multipart STT
    /// POST → `userSpeechFinal` → Chat Completions with the five intent tools →
    /// `/audio/speech` for the spoken acknowledgement, streamed as PCM frames.
    /// Runs as the segment's one cancellable user turn (issue #34). Returns
    /// the generated utterance id.
    @discardableResult
    public func sendUserAudio(_ pcm24k: Data) async throws -> UtteranceID {
        try requireSession()
        spokenUtteranceCount += 1
        let utteranceID = UtteranceID("spoken_\(spokenUtteranceCount)")
        try await runAsCurrentTurn(utteranceID: utteranceID, input: .spokenAudio(pcm24k))
        return utteranceID
    }

    /// Typed-as-speech input (the same seam the T1 provider implements): the
    /// typed text is treated exactly like a finalized transcript and drives
    /// the same STT-less model turn, so the Voice Bar simulator works on F2.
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
    /// any previous turn is cancelled first (its URLSession requests stop and
    /// its history is closed synchronously), then the turn executes inside a
    /// cancellable task tagged with a fresh generation. The turn checks the
    /// generation after each await and stops at once when it was superseded.
    /// A cancelled turn's error is swallowed — its terminal `turnFinished`
    /// was emitted by the cancel itself; every other error surfaces to the
    /// caller as before.
    /// One user turn's input (issue #34): captured mic audio (STT first) or
    /// an already-finalized transcript.
    private enum TurnInput {
        case spokenAudio(Data)
        case transcript(String)
    }

    private func runAsCurrentTurn(utteranceID: UtteranceID, input: TurnInput) async throws {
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
            try await performTurn(generation: generation, utteranceID: utteranceID, input: input)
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

    /// The turn body (issue #34): STT for spoken input, the user message, and
    /// the model turn — with a generation check after every await so a
    /// superseded turn appends and emits nothing further.
    private func performTurn(generation: Int, utteranceID: UtteranceID, input: TurnInput) async throws {
        let transcript: String
        switch input {
        case .spokenAudio(let pcm24k):
            do {
                transcript = try await transcribe(pcm24k: pcm24k)
            } catch {
                // STT failure (or empty transcript — every noise-triggered
                // utterance on some models) ends the turn without speech at
                // once (issue #34). A cancelled turn's terminal event was
                // already emitted by the cancel itself.
                if turnGeneration == generation {
                    onEvent(.turnFinished(utteranceID: utteranceID, spoke: false))
                }
                throw error
            }
            // A cancel may have landed while STT was in flight (a transport
            // that ignores task cancellation still returns here): everything
            // this stale turn would append or emit is suppressed.
            guard turnGeneration == generation else { return }
            onEvent(.userSpeechFinal(utteranceID: utteranceID, transcript: transcript))
        case .transcript(let text):
            transcript = text
        }
        conversation.append(.object([
            "role": .string("user"),
            "content": .string(transcript),
        ]))
        try await runTurn(utteranceID: utteranceID, kind: .smallTalk, generation: generation)
    }

    // MARK: Internals

    private func requireSession() throws {
        guard sessionReady else { throw F2HTTPVoiceError.notStarted }
    }

    /// The system prompt for one segment: PR1 instructions plus the catch-up
    /// board, injected into the single system message (A2).
    private func systemPromptText(board: TaskBoard) -> String {
        configuration.instructions + "\n\n" + ForegroundSpeechDigest.boardText(board)
    }

    /// One STT exchange through the transport seam. Failures emit an `error`
    /// event (so the normalized event stream stays complete) and throw.
    private func transcribe(pcm24k: Data) async throws -> String {
        let request = F2SpeechToText.request(
            endpoint: configuration.stt,
            apiKey: configuration.apiKey,
            pcm24k: pcm24k
        )
        let response: HTTPResponse
        do {
            response = try await transport.send(request)
        } catch {
            let error = F2HTTPVoiceError.transportFailed(stage: "stt", why: "\(error)")
            onEvent(.error(message: "\(error)"))
            throw error
        }
        do {
            return try F2SpeechToText.parse(response)
        } catch {
            onEvent(.error(message: "\(error)"))
            throw error
        }
    }

    /// Drives one user turn: request with the five intent tools (the exact T1
    /// request/parse path, so the two engines cannot drift); tool calls are
    /// answered immediately with `{"status": "dispatched"}` (I9) and echoed into
    /// history, then the model is asked again for its spoken acknowledgement,
    /// bounded by `maxToolRounds`. The acknowledgement is synthesized to speech,
    /// never appended to the conversation as audio.
    ///
    /// Emits `turnFinished(utteranceID, spoke:)` exactly once on every exit —
    /// success, throw, or cancellation (issue #34) — so a failed, silent, or
    /// cancelled turn can never leave the Floor stuck in `.thinking`. On a
    /// cancel the emission belongs to `cancelCurrentTurn` (immediate); this
    /// body stays silent for a superseded generation. `spoke` is true when the
    /// agent produced any speech for this turn.
    private func runTurn(utteranceID: UtteranceID, kind: UtteranceKind, generation: Int) async throws {
        var spoke = false
        do {
            var round = 0
            while true {
                let reply = try await chatExchange(messages: conversation, tools: ChatIntentTools.schemas())
                guard turnGeneration == generation else { return }
                conversation.append(reply.assistantMessage)
                // The results for these calls are appended only after the
                // content synthesis below — the one await-spanning window of
                // the round. A cancel or throw inside it is closed with
                // `{"status":"cancelled"}` results (issue #34).
                unansweredToolCalls = reply.toolCalls
                if let content = reply.content, !content.isEmpty {
                    if try await synthesize(utteranceID: utteranceID, kind: kind, text: content, generation: generation) {
                        spoke = true
                        currentTurnSpoke = true
                    }
                }
                guard turnGeneration == generation else { return }
                guard !reply.toolCalls.isEmpty else { break }
                for call in reply.toolCalls {
                    onEvent(.toolCall(name: call.name, argumentsJSON: call.arguments))
                    onEvent(.toolResult(name: call.name, status: "dispatched"))
                    // The results are appended synchronously with the
                    // assistant message: this whole loop iteration has no
                    // await between append and append, so an
                    // `assistant(tool_calls) -> user -> tool` history can
                    // never form, even mid-cancel (issue #34). The window
                    // bookkeeping exists for the cancel that lands between
                    // rounds.
                    conversation.append(.object([
                        "role": .string("tool"),
                        "tool_call_id": .string(call.id),
                        "content": .string(#"{"status":"dispatched"}"#),
                    ]))
                }
                unansweredToolCalls = []
                round += 1
                guard round <= configuration.maxToolRounds else {
                    let error = F2HTTPVoiceError.toolLoopExceeded(rounds: configuration.maxToolRounds)
                    onEvent(.error(message: "\(error)"))
                    throw error
                }
            }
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

    /// One Chat Completions exchange (shared shape with T1). Failures emit an
    /// `error` event and throw.
    private func chatExchange(
        messages: [RealtimeJSON],
        tools: [RealtimeJSON]?
    ) async throws -> ChatCompletions.Reply {
        let request = ChatCompletions.request(
            endpoint: configuration.chatEndpoint,
            messages: messages,
            tools: tools,
            toolChoiceNone: false
        )
        let response: HTTPResponse
        do {
            response = try await transport.send(request)
        } catch {
            let error = F2HTTPVoiceError.transportFailed(stage: "chat", why: "\(error)")
            onEvent(.error(message: "\(error)"))
            throw error
        }
        do {
            return try ChatCompletions.parse(response)
        } catch let error as TextForegroundError {
            let mapped: F2HTTPVoiceError
            switch error {
            case .httpFailure(let status, let detail):
                mapped = .httpFailure(stage: "chat", status: status, detail: detail)
            case .malformedResponse(let why):
                mapped = .malformedResponse(stage: "chat", why: why)
            default:
                mapped = .malformedResponse(stage: "chat", why: "\(error)")
            }
            onEvent(.error(message: "\(mapped)"))
            throw mapped
        }
    }

    /// One TTS exchange: POST `/audio/speech` with the exact text (no LLM, no
    /// tools — I7) and stream the returned PCM16 body as frames. A truncation
    /// that landed before or during the stream suppresses everything not yet
    /// emitted and stops the stream at the next frame boundary; so does a
    /// cancel of the turn the synthesis belongs to (`generation`, issue #34 —
    /// a cancelled turn never emits its speech). Returns true when the
    /// agent-speech triplet was emitted (issue #34 `turnFinished`).
    @discardableResult
    private func synthesize(
        utteranceID: UtteranceID,
        kind: UtteranceKind,
        text: String,
        generation: Int? = nil
    ) async throws -> Bool {
        if let index = truncatedUtterances.firstIndex(of: utteranceID) {
            truncatedUtterances.remove(at: index)
            return false
        }
        let request = F2TextToSpeech.request(
            endpoint: configuration.tts,
            apiKey: configuration.apiKey,
            voice: configuration.ttsVoice,
            text: text
        )
        let response: HTTPResponse
        do {
            response = try await transport.send(request)
        } catch {
            let error = F2HTTPVoiceError.transportFailed(stage: "tts", why: "\(error)")
            onEvent(.error(message: "\(error)"))
            throw error
        }
        let pcm: Data
        do {
            pcm = try F2TextToSpeech.parse(response)
        } catch {
            onEvent(.error(message: "\(error)"))
            throw error
        }
        // The truncation may have landed while the request was in flight.
        if let index = truncatedUtterances.firstIndex(of: utteranceID) {
            truncatedUtterances.remove(at: index)
            return false
        }
        // So may a cancel of the owning turn (issue #34): a transport that
        // ignores task cancellation still returns here — a superseded turn
        // never emits its speech.
        if let generation, turnGeneration != generation {
            return false
        }
        onEvent(.agentSpeechStarted(utteranceID: utteranceID, kind: kind))
        onEvent(.agentSpeechDelta(utteranceID: utteranceID, text: text))
        var offset = 0
        let frameBytes = F2TextToSpeech.frameBytes
        while offset < pcm.count {
            if truncatedUtterances.contains(utteranceID) {
                // Clean cancel mid-stream: stop at this frame boundary.
                break
            }
            let end = min(offset + frameBytes, pcm.count)
            onAudioDelta?(F2AudioDelta(
                utteranceID: utteranceID,
                pcm16: pcm.subdata(in: offset..<end),
                milliseconds: (end - offset) * 1_000 / F2SpeechToText.bytesPerSecond
            ))
            offset = end
        }
        onEvent(.agentSpeechEnded(utteranceID: utteranceID))
        return true
    }
}
