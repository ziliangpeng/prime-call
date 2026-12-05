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
///   model turn with the three user-intent tools (A3) and speaks the reply.
/// - A model turn is ONE Chat Completions request identical to T1 (issue #35:
///   no chat round 2) — but streamed (issue #35 part 2, `stream: true` SSE):
///   content and `tool_calls` deltas are parsed as they arrive, the first
///   chunk stamps `chatFirstToken`, and the reply is merged into the same
///   shape the materialized parse produces. Tool calls are answered
///   immediately with `{"status": "dispatched"}` (I9) and appended
///   synchronously, and the spoken acknowledgement is the reply's own
///   content — or a local canned line in the transcript's language when the
///   model called tools without speaking.
/// - The first complete sentence is cut mid-stream and sent to TTS while the
///   model is still generating (issue #35 part 2); the rest follows as ONE
///   second request when the chat ends — at most two TTS requests in flight,
///   ordered, under one utterance id with one `agentSpeechStarted` and one
///   `agentSpeechEnded`.
/// - Speech is a `/audio/speech` POST (`response_format: "pcm"`, 24 kHz) whose
///   PCM16 body is streamed to the audio sink in fixed-size frames AS THE
///   BYTES ARRIVE (issue #35 part 2), alongside the `agentSpeechStarted` /
///   `agentSpeechDelta` / `agentSpeechEnded` triplet; `agentSpeechStarted`
///   fires on the first audio chunk, so first audio no longer waits for the
///   full body. An odd trailing byte is carried between chunks.
/// - On a barge-in / cancel, the interrupted turn's assistant history is
///   trimmed to the heard prefix: only whole sentences whose audio finished
///   playing stay, followed by an "[interrupted]" marker (issue #35 part 2).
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

    public init(
        apiKey: String,
        stt: F2ServiceEndpoint,
        chat: F2ServiceEndpoint,
        tts: F2ServiceEndpoint,
        ttsVoice: String,
        instructions: String = CallPrompts.foregroundVoiceSystemPrompt
    ) {
        self.apiKey = apiKey
        self.stt = stt
        self.chat = chat
        self.tts = tts
        self.ttsVoice = ttsVoice
        self.instructions = instructions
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

// MARK: - Sentence-1 cut (issue #35 part 2)

/// The sentence-1 cut of a streaming reply: the first complete sentence goes
/// to TTS as soon as it is complete; the remainder follows as ONE second
/// request when the chat ends. A sentence ends at a CJK or Latin terminator
/// (。！？.!?). An ASCII `.` never cuts inside a number (`3.14`): it is
/// rejected while the preceding character is a digit or a digit immediately
/// follows; at the end of the streamed text the next character is unknown,
/// so the cut fires there whenever the preceding character is not a digit.
/// The cut needs a minimum weighted length so a trivial "Ok." alone never
/// fires a request (CJK characters count double — eight of them carry more
/// information than twelve Latin ones).
enum F2SentenceCut {
    static let minimumWeightedLength = 12
    static let terminators: Set<Character> = ["。", "！", "？", ".", "!", "?"]
    /// Characters that may directly follow a terminator and still belong to
    /// the same sentence (quotes, brackets, closing punctuation).
    static let closers: Set<Character> = [
        "\"", "'", "\u{201D}", "\u{2019}", "」", "』", "）", ")", "】", "]", "》", "〉",
    ]

    /// The earliest valid cut of `text`: the first sentence (including its
    /// terminator and closers) and the rest. `nil` while no complete sentence
    /// of at least `minimumWeightedLength` has arrived.
    static func firstCut(of text: String) -> (sentence: String, rest: String)? {
        let characters = Array(text)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if terminators.contains(character) {
                if character == "." {
                    // A period inside a number never cuts: `3.14` has a digit
                    // before the period, `.5` a digit after it. At the end of
                    // the streamed text there is no next character — the
                    // stream may continue with a fraction — but waiting would
                    // delay every sentence that completes exactly at a chunk
                    // boundary, so the cut fires there whenever the previous
                    // character is not a digit.
                    let previous = index > 0 ? characters[index - 1] : nil
                    let next = index + 1 < characters.count ? characters[index + 1] : nil
                    if previous?.isNumber == true || next?.isNumber == true {
                        index += 1
                        continue
                    }
                }
                var end = index + 1
                while end < characters.count, closers.contains(characters[end]) {
                    end += 1
                }
                let sentence = String(characters[0..<end])
                if weightedLength(of: sentence) >= minimumWeightedLength {
                    return (sentence: sentence, rest: String(characters[end...]))
                }
            }
            index += 1
        }
        return nil
    }

    /// Rough information weight: CJK and fullwidth characters count double.
    static func weightedLength(of text: String) -> Int {
        text.unicodeScalars.reduce(0) { sum, scalar in
            sum + (scalar.value > 0x2E7F ? 2 : 1)
        }
    }
}

// MARK: - Provider

public actor F2HTTPVoiceProvider: ForegroundVoiceProtocol {
    public static let providerIdentifier = "f2-http"

    private let configuration: F2HTTPConfiguration
    private let transport: HTTPTransport
    private let onEvent: @Sendable (ForegroundEvent) -> Void
    private let onAudioDelta: (@Sendable (F2AudioDelta) -> Void)?
    /// Exact played position of one utterance's audio, in milliseconds,
    /// queried from the playback side at truncate/cancel time (issue #35
    /// part 2: the heard-prefix trim). `nil` when there is no live playback
    /// side — then audio whose stream completed counts as heard.
    private let playedAudioMilliseconds: (@Sendable (UtteranceID) -> Double)?
    /// Flight recorder (A7): STT / chat / TTS request lines into the
    /// session's `debug.jsonl`. `nil` in tests that do not inject one.
    private let debugLog: DebugLog?

    /// Conversation history for the live segment: `[0]` is the system message
    /// (PR1 instructions + catch-up board); user/assistant/tool messages follow.
    private var conversation: [RealtimeJSON] = []
    /// The latest TaskBoard (issue #36): the system message is rebuilt from it
    /// on every board update, so status questions are answered from the live
    /// board.
    private var currentBoard: TaskBoard = TaskBoard()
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

    // MARK: Streaming speech (issue #35 part 2)

    /// The sentence-1 TTS stream of the in-flight turn, launched while the
    /// chat is still generating. Cancelled on every cancel path, so a
    /// superseded turn never emits its speech.
    private var speechInFlight: (utteranceID: UtteranceID, task: Task<SpeechPieceOutcome, Error>)?

    /// One streamed TTS piece of a turn: its text and — once its audio stream
    /// fully arrived — its audio duration in milliseconds, the unit the
    /// heard-prefix trim counts whole sentences in.
    private struct TurnSpeechPiece {
        let text: String
        var audioMilliseconds: Int?
    }

    /// The speech bookkeeping of the most recent user turn (issue #35 part 2):
    /// the streamed pieces (sentence 1, then the remainder) and where the
    /// turn's assistant message sits in the conversation. Kept past the turn's
    /// end — a barge-in during playback still trims the history — and reset by
    /// the next turn, a trim, or `stop`.
    private struct TurnSpeech {
        let utteranceID: UtteranceID
        var pieces: [TurnSpeechPiece] = []
        /// The first complete sentence already left for TTS.
        var cutFired = false
        var assistantMessageIndex: Int?
        /// Speech events were emitted for this turn (PR #41 review nit 1:
        /// every exit path after this point must end the utterance exactly
        /// once, or the Floor stays `.agent` with a cancelled watchdog).
        var speechStarted = false
        /// The turn's one `agentSpeechEnded` was emitted.
        var endedEmitted = false
    }

    private var turnSpeech: TurnSpeech?

    /// The outcome of one streamed TTS piece.
    private enum SpeechPieceOutcome {
        /// No speech events were emitted (truncated or superseded before the
        /// first chunk arrived).
        case suppressed
        /// The piece's audio was handed off; `completed` is false when a
        /// truncation stopped the stream mid-body.
        case delivered(completed: Bool)
        /// The owning turn was cancelled or superseded mid-stream: nothing
        /// further may be emitted for it.
        case superseded
    }

    private static let truncatedUtteranceLimit = 64

    public init(
        configuration: F2HTTPConfiguration,
        transport: HTTPTransport = URLSessionHTTPTransport(),
        onEvent: @escaping @Sendable (ForegroundEvent) -> Void = { _ in },
        onAudioDelta: (@Sendable (F2AudioDelta) -> Void)? = nil,
        playedAudioMilliseconds: (@Sendable (UtteranceID) -> Double)? = nil,
        debugLog: DebugLog? = nil
    ) {
        self.configuration = configuration
        self.transport = transport
        self.onEvent = onEvent
        self.onAudioDelta = onAudioDelta
        self.playedAudioMilliseconds = playedAudioMilliseconds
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
    /// with the fresh catch-up board injected and emits `connected`.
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
    /// `disconnected` (no reason — an HTTP provider has no connection to lose).
    /// No-op when no segment is live. An in-flight turn is cancelled first —
    /// its history is closed synchronously — so nothing dangles past the
    /// segment (issue #34).
    public func stop() async {
        cancelSpeechInFlight()
        turnSpeech = nil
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
    /// streams the returned PCM frames as the bytes arrive (issue #35 part 2).
    public func speak(utteranceID: UtteranceID, text: String, kind: UtteranceKind) async throws {
        try requireSession()
        let outcome = try await streamSpeech(
            utteranceID: utteranceID,
            kind: kind,
            cumulativeText: text,
            pieceText: text,
            generation: nil,
            pieceIndex: nil,
            emitStart: true,
            body: transport.stream(F2TextToSpeech.request(
                endpoint: configuration.tts,
                apiKey: configuration.apiKey,
                voice: configuration.ttsVoice,
                text: text
            ))
        )
        if case .delivered = outcome {
            onEvent(.agentSpeechEnded(utteranceID: utteranceID))
        }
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
        } else if turnSpeech?.utteranceID == utteranceID {
            // Barge-in during playback: the turn itself already finished, but
            // its history still carries unheard text — trim it to the heard
            // prefix (issue #35 part 2).
            trimHeardPrefixAndCloseSpeech()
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
        cancelSpeechInFlight()
        guard let turn = currentTurn else { return }
        currentTurn = nil
        turnGeneration &+= 1
        // Close the history synchronously, BEFORE the cancelled task can
        // resume: every unanswered tool call gets its result message, and the
        // assistant message keeps only what the user actually heard (issue
        // #35 part 2).
        appendMissingToolResults()
        trimHeardPrefixAndCloseSpeech()
        turn.task.cancel()
        // The cancelled turn's terminal event, emitted exactly once and at
        // once (issue #34): the turn task's own exit path stays silent for a
        // superseded generation.
        onEvent(.turnFinished(utteranceID: turn.utteranceID, spoke: currentTurnSpoke))
    }

    // MARK: Spoken input (STT + model turn + TTS)

    /// One full spoken user turn (issue #18 pipeline): WAV-wrapped multipart STT
    /// POST → `userSpeechFinal` → Chat Completions with the three intent tools →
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
            // Optional utterance capture (Settings toggle): the exact PCM
            // this turn sends to STT, as a WAV next to the logs.
            debugLog?.saveUtteranceAudio(utteranceID: utteranceID, pcm16: pcm24k)
            do {
                transcript = try await transcribe(pcm24k: pcm24k, utteranceID: utteranceID)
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
        try await runTurn(utteranceID: utteranceID, kind: .smallTalk, transcript: transcript, generation: generation)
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
    /// event (so the normalized event stream stays complete) and throw. The
    /// request, its result, and its duration land in the debug log (host as
    /// configured; never the key or the headers).
    private func transcribe(pcm24k: Data, utteranceID: UtteranceID) async throws -> String {
        let request = F2SpeechToText.request(
            endpoint: configuration.stt,
            apiKey: configuration.apiKey,
            pcm24k: pcm24k
        )
        debugLog?.log("stt.request", [
            "utteranceID": utteranceID.rawValue,
            "host": request.url.host ?? "",
            "path": request.url.path,
            "model": configuration.stt.model,
            "bytes": "\(pcm24k.count)",
        ])
        let started = Date()
        let response: HTTPResponse
        do {
            response = try await transport.send(request)
        } catch {
            let error = F2HTTPVoiceError.transportFailed(stage: "stt", why: "\(error)")
            debugLog?.log("stt.error", [
                "utteranceID": utteranceID.rawValue,
                "error": "\(error)",
                "durationMs": "\(Int(Date().timeIntervalSince(started) * 1000))",
            ])
            onEvent(.error(message: "\(error)"))
            throw error
        }
        do {
            let text = try F2SpeechToText.parse(response)
            debugLog?.log("stt.result", [
                "utteranceID": utteranceID.rawValue,
                "text": text,
                "durationMs": "\(Int(Date().timeIntervalSince(started) * 1000))",
            ])
            return text
        } catch {
            debugLog?.log("stt.error", [
                "utteranceID": utteranceID.rawValue,
                "error": "\(error)",
                "durationMs": "\(Int(Date().timeIntervalSince(started) * 1000))",
            ])
            onEvent(.error(message: "\(error)"))
            throw error
        }
    }

    /// Drives one user turn (issue #35: no chat round 2): ONE request with the
    /// three intent tools (the exact T1 request/parse path, so the two engines
    /// cannot drift). Tool calls are answered immediately with
    /// `{"status": "dispatched"}` (I9) and appended to the history
    /// synchronously, then the turn stops. The spoken acknowledgement is the
    /// round-1 reply's own `content`, synthesized to speech — or a local
    /// canned line in the transcript's language when the model called tools
    /// without speaking (zero LLM calls). The acknowledgement is never
    /// appended to the conversation as audio.
    ///
    /// Emits `turnFinished(utteranceID, spoke:)` exactly once on every exit —
    /// success, throw, or cancellation (issue #34) — so a failed, silent, or
    /// cancelled turn can never leave the Floor stuck in `.thinking`. On a
    /// cancel the emission belongs to `cancelCurrentTurn` (immediate); this
    /// body stays silent for a superseded generation. `spoke` is true when the
    /// agent produced any speech for this turn.
    /// Drives one user turn (issue #35: no chat round 2; part 2: streamed):
    /// ONE Chat Completions request with the three intent tools, `stream: true`
    /// — content and `tool_calls` deltas parse as they arrive, the first chunk
    /// stamps `chatFirstToken`, and the first complete sentence leaves for TTS
    /// while the model is still generating. Tool calls are answered
    /// immediately with `{"status": "dispatched"}` (I9) and appended to the
    /// history synchronously with the assistant message, then the turn stops.
    /// The spoken acknowledgement is the reply's own content — sentence 1,
    /// then the remainder as ONE second TTS request when the chat ends (at
    /// most two TTS requests in flight, ordered) — or a local canned line in
    /// the transcript's language when the model called tools without speaking.
    ///
    /// Emits `turnFinished(utteranceID, spoke:)` exactly once on every exit —
    /// success, throw, or cancellation (issue #34) — so a failed, silent, or
    /// cancelled turn can never leave the Floor stuck in `.thinking`. On a
    /// cancel the emission belongs to `cancelCurrentTurn` (immediate); this
    /// body stays silent for a superseded generation. `spoke` is true when the
    /// agent produced any speech for this turn.
    private func runTurn(utteranceID: UtteranceID, kind: UtteranceKind, transcript: String, generation: Int) async throws {
        var spoke = false
        turnSpeech = TurnSpeech(utteranceID: utteranceID)
        // The sentence-1 TTS stream, stopped on every exit path so a
        // superseded or failed turn never emits its speech (issue #35 part 2).
        defer { cancelSpeechInFlight() }
        do {
            // ---- Streamed chat (issue #35 part 2) ----
            let request = ChatCompletions.request(
                endpoint: configuration.chatEndpoint,
                messages: conversation,
                tools: ChatIntentTools.schemas(),
                toolChoiceNone: false,
                stream: true
            )
            debugLog?.log("chat.request", [
                "utteranceID": utteranceID.rawValue,
                "host": request.url.host ?? "",
                "path": request.url.path,
                "model": configuration.chat.model,
                "messages": "\(conversation.count)",
                "promptVersion": "\(CallPrompts.foregroundVoicePromptVersion)",
                "userText": transcript,
                "stream": "true",
            ])
            let body = transport.stream(request)
            var parser = ChatCompletionsStream.SSEParser()
            var accumulator = ChatCompletions.Reply.StreamAccumulator()
            var rawBody = Data()
            var sawFirstToken = false
            do {
                for try await chunk in body {
                    if !sawFirstToken {
                        sawFirstToken = true
                        if turnGeneration == generation {
                            onEvent(.chatFirstToken(utteranceID: utteranceID))
                        }
                    }
                    rawBody.append(chunk)
                    for payload in parser.feed(chunk) {
                        try applyChatPayload(
                            payload,
                            accumulator: &accumulator,
                            utteranceID: utteranceID,
                            kind: kind,
                            generation: generation
                        )
                    }
                }
                // A trailing event without its blank line still counts.
                for payload in parser.finish() {
                    try applyChatPayload(
                        payload,
                        accumulator: &accumulator,
                        utteranceID: utteranceID,
                        kind: kind,
                        generation: generation
                    )
                }
                try Task.checkCancellation()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                throw emitChatError(error)
            }
            guard turnGeneration == generation else { return }
            let reply: ChatCompletions.Reply
            do {
                if parser.sawDataEvent {
                    reply = try accumulator.reply()
                } else if !rawBody.isEmpty {
                    // The endpoint ignored `stream: true` and answered with one
                    // complete body: the shared materialized parse (same
                    // request shape, same rejection rules, no drift).
                    reply = try ChatCompletions.parse(HTTPResponse(statusCode: 200, body: rawBody))
                } else {
                    throw TextForegroundError.malformedResponse("no choices[0].message in response body")
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw emitChatError(error)
            }
            onEvent(.chatCompleted(utteranceID: utteranceID))
            debugLog?.log("chat.completed", [
                "utteranceID": utteranceID.rawValue,
                "finish": reply.toolCalls.isEmpty ? "stop" : "tool_calls",
                "content": reply.content ?? "",
                "toolCallCount": "\(reply.toolCalls.count)",
            ])
            conversation.append(reply.assistantMessage)
            turnSpeech?.assistantMessageIndex = conversation.count - 1
            unansweredToolCalls = reply.toolCalls
            // Tool calls are answered at once, synchronously with the
            // assistant message (issue #35 part 2): no await separates the
            // appends, so no `tool_calls` message can ever be left dangling
            // (issue #34) — and the worker receives its task while the
            // acknowledgement still streams.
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

            // ---- Streamed speech (issue #35 part 2) ----
            // The spoken text: the reply's own content, or the local canned
            // acknowledgement for a silent tool dispatch (issue #35, zero LLM).
            let content = reply.content
            let spokenText: String?
            if let content, !content.isEmpty {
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
            // The remainder of a cut reply: fired NOW, while sentence 1's
            // audio may still be streaming (issue #35: at most two TTS
            // requests in flight), but consumed only after sentence 1's
            // audio fully left, so the playback order never swaps.
            var restBody: (text: String, body: AsyncThrowingStream<Data, Error>)?
            if turnSpeech?.cutFired == true, let content, !content.isEmpty,
               let sentence = turnSpeech?.pieces.first?.text,
               content.hasPrefix(sentence) {
                var rest = String(content.dropFirst(sentence.count))
                while let first = rest.first, first.isWhitespace {
                    rest.removeFirst()
                }
                if !rest.isEmpty {
                    restBody = (text: rest, body: transport.stream(F2TextToSpeech.request(
                        endpoint: configuration.tts,
                        apiKey: configuration.apiKey,
                        voice: configuration.ttsVoice,
                        text: rest
                    )))
                }
            }
            // Sentence 1's stream finishes first (ordered handoff).
            if let inFlight = speechInFlight {
                let outcome = try await inFlight.task.value
                speechInFlight = nil
                if case .delivered = outcome { spoke = true }
                guard turnGeneration == generation else { return }
            }
            if let restBody {
                turnSpeech?.pieces.append(TurnSpeechPiece(text: restBody.text))
                // The caption shows the whole reply so far (the piece texts
                // are the TTS inputs; the content keeps the original spacing).
                let cumulative = content ?? turnSpeech?.pieces.map(\.text).joined() ?? restBody.text
                let outcome = try await streamSpeech(
                    utteranceID: utteranceID,
                    kind: kind,
                    cumulativeText: cumulative,
                    pieceText: restBody.text,
                    generation: generation,
                    pieceIndex: (turnSpeech?.pieces.count ?? 1) - 1,
                    emitStart: false,
                    body: restBody.body
                )
                if case .delivered = outcome { spoke = true }
            } else if turnSpeech?.cutFired != true, let text = spokenText {
                turnSpeech?.pieces.append(TurnSpeechPiece(text: text))
                let outcome = try await streamSpeech(
                    utteranceID: utteranceID,
                    kind: kind,
                    cumulativeText: text,
                    pieceText: text,
                    generation: generation,
                    pieceIndex: (turnSpeech?.pieces.count ?? 1) - 1,
                    emitStart: true,
                    body: transport.stream(F2TextToSpeech.request(
                        endpoint: configuration.tts,
                        apiKey: configuration.apiKey,
                        voice: configuration.ttsVoice,
                        text: text
                    ))
                )
                if case .delivered = outcome { spoke = true }
            }
            guard turnGeneration == generation else { return }
            // One end-of-stream for the whole reply, whatever the piece count.
            emitEndOfSpeechIfNeeded(utteranceID: utteranceID)
        } catch is CancellationError {
            // A cancelled task: the cancel already emitted the terminal
            // event and closed the history (the generation check keeps this
            // exactly-once even when the cancellation raced a real failure).
            appendMissingToolResults()
            if turnGeneration == generation {
                emitEndOfSpeechIfNeeded(utteranceID: utteranceID)
                onEvent(.turnFinished(utteranceID: utteranceID, spoke: spoke || turnSpeechDidStart()))
            }
            throw CancellationError()
        } catch {
            // A failed turn whose speech already started still ends the
            // utterance (PR #41 review nit 1): without the end-of-stream the
            // FIFO never drains and the Floor stays `.agent` — a silent
            // "Speaking" pill until the user interrupts.
            appendMissingToolResults()
            if turnGeneration == generation {
                emitEndOfSpeechIfNeeded(utteranceID: utteranceID)
                onEvent(.turnFinished(utteranceID: utteranceID, spoke: spoke || turnSpeechDidStart()))
            }
            throw error
        }
        onEvent(.turnFinished(utteranceID: utteranceID, spoke: spoke))
    }

    /// Applies one streamed chat payload (issue #35 part 2): accumulate the
    /// delta, and fire the sentence-1 cut as soon as the first complete
    /// sentence has arrived.
    private func applyChatPayload(
        _ payload: Data,
        accumulator: inout ChatCompletions.Reply.StreamAccumulator,
        utteranceID: UtteranceID,
        kind: UtteranceKind,
        generation: Int
    ) throws {
        guard let delta = try ChatCompletionsStream.parsePayload(payload) else { return }
        accumulator.apply(delta)
        fireSentenceCutIfNeeded(
            utteranceID: utteranceID,
            kind: kind,
            generation: generation,
            content: accumulator.content
        )
    }

    /// Maps one chat-stage error to its F2 shape, emitting the `error` event
    /// (so the normalized event stream stays complete).
    private func emitChatError(_ error: any Error) -> F2HTTPVoiceError {
        let mapped: F2HTTPVoiceError
        switch error {
        case let failure as HTTPStreamFailure:
            mapped = .httpFailure(stage: "chat", status: failure.status, detail: failure.detail)
        case let error as TextForegroundError:
            switch error {
            case .httpFailure(let status, let detail):
                mapped = .httpFailure(stage: "chat", status: status, detail: detail)
            case .malformedResponse(let why):
                mapped = .malformedResponse(stage: "chat", why: why)
            default:
                mapped = .malformedResponse(stage: "chat", why: "\(error)")
            }
        default:
            mapped = .transportFailed(stage: "chat", why: "\(error)")
        }
        debugLog?.log("chat.error", ["error": "\(mapped)"])
        onEvent(.error(message: "\(mapped)"))
        return mapped
    }

    /// Fires the sentence-1 cut (issue #35 part 2): the first complete
    /// sentence leaves for TTS while the chat is still generating, as the
    /// turn's one concurrent speech task.
    private func fireSentenceCutIfNeeded(
        utteranceID: UtteranceID,
        kind: UtteranceKind,
        generation: Int,
        content: String
    ) {
        guard turnSpeech?.cutFired != true, speechInFlight == nil,
              let speech = turnSpeech, speech.utteranceID == utteranceID,
              let cut = F2SentenceCut.firstCut(of: content) else { return }
        turnSpeech?.cutFired = true
        turnSpeech?.pieces.append(TurnSpeechPiece(text: cut.sentence))
        debugLog?.log("tts.sentenceCut", [
            "utteranceID": utteranceID.rawValue,
            "sentence": cut.sentence,
        ])
        let pieceIndex = (turnSpeech?.pieces.count ?? 1) - 1
        let request = F2TextToSpeech.request(
            endpoint: configuration.tts,
            apiKey: configuration.apiKey,
            voice: configuration.ttsVoice,
            text: cut.sentence
        )
        speechInFlight = (utteranceID, Task {
            do {
                return try await self.streamSpeech(
                    utteranceID: utteranceID,
                    kind: kind,
                    cumulativeText: cut.sentence,
                    pieceText: cut.sentence,
                    generation: generation,
                    pieceIndex: pieceIndex,
                    emitStart: true,
                    body: self.transport.stream(request)
                )
            } catch is CancellationError {
                return .superseded
            }
        })
    }

    /// Cancels the in-flight sentence-1 TTS stream (issue #35 part 2): every
    /// cancel path stops it, so a superseded turn never emits its speech.
    private func cancelSpeechInFlight() {
        speechInFlight?.task.cancel()
        speechInFlight = nil
    }

    /// Streams ONE TTS piece into the playback sink as the bytes arrive
    /// (issue #35 part 2): fixed-size frames flow to `onAudioDelta` while the
    /// body is still downloading, `agentSpeechStarted` fires on the FIRST
    /// chunk — the real tts-first-byte moment — and an odd trailing byte is
    /// carried between chunks inside the frame buffer. A truncation stops the
    /// stream at the next chunk boundary; a cancel of the owning turn stops
    /// it at once. The piece's total audio duration is recorded for the
    /// heard-prefix trim. `emitStart` is true only for the FIRST piece of a
    /// reply — one `agentSpeechStarted` per utterance, however many pieces.
    /// `pieceText` is the exact TTS input (logged); `cumulativeText` is the
    /// caption shown so far.
    private func streamSpeech(
        utteranceID: UtteranceID,
        kind: UtteranceKind,
        cumulativeText: String,
        pieceText: String,
        generation: Int?,
        pieceIndex: Int?,
        emitStart: Bool,
        body: AsyncThrowingStream<Data, Error>
    ) async throws -> SpeechPieceOutcome {
        if let index = truncatedUtterances.firstIndex(of: utteranceID) {
            truncatedUtterances.remove(at: index)
            return .suppressed
        }
        debugLog?.log("tts.request", [
            "utteranceID": utteranceID.rawValue,
            "text": pieceText,
            "voice": configuration.ttsVoice,
            "host": configuration.tts.baseURL.host ?? "",
            "model": configuration.tts.model,
            "piece": pieceIndex.map(String.init) ?? "announcement",
        ])
        let requestStarted = Date()
        var started = false
        var frameBuffer = Data()
        var receivedBytes = 0
        let frameBytes = F2TextToSpeech.frameBytes
        do {
            for try await chunk in body {
                if let generation, turnGeneration != generation {
                    return .superseded
                }
                if truncatedUtterances.contains(utteranceID) {
                    break
                }
                if !started {
                    started = true
                    if generation != nil {
                        currentTurnSpoke = true
                        if turnSpeech?.utteranceID == utteranceID {
                            turnSpeech?.speechStarted = true
                        }
                    }
                    if emitStart {
                        onEvent(.agentSpeechStarted(utteranceID: utteranceID, kind: kind))
                    }
                    onEvent(.agentSpeechDelta(utteranceID: utteranceID, text: cumulativeText))
                }
                frameBuffer.append(chunk)
                while frameBuffer.count >= frameBytes {
                    receivedBytes += frameBytes
                    onAudioDelta?(F2AudioDelta(
                        utteranceID: utteranceID,
                        pcm16: Data(frameBuffer.prefix(frameBytes)),
                        milliseconds: frameBytes * 1_000 / F2SpeechToText.bytesPerSecond
                    ))
                    frameBuffer.removeFirst(frameBytes)
                }
            }
            // A cancelled consumer can end iteration gracefully instead of
            // throwing; that is a supersession, not a completed body.
            if Task.isCancelled {
                return .superseded
            }
        } catch is CancellationError {
            return .superseded
        } catch {
            if Task.isCancelled { return .superseded }
            if started, generation == nil {
                // An announcement whose body failed mid-stream: end the
                // utterance so the playback FIFO drains (PR #41 review nit
                // 1); the coordinator's `speakFailed` recovers the grant
                // (issue #34). Turn pieces leave this to `runTurn`, which
                // owns the reply's one end-of-stream.
                onEvent(.agentSpeechEnded(utteranceID: utteranceID))
            }
            let error = Self.ttsStreamError(error)
            debugLog?.log("tts.error", [
                "utteranceID": utteranceID.rawValue,
                "error": "\(error)",
                "durationMs": "\(Int(Date().timeIntervalSince(requestStarted) * 1000))",
            ])
            onEvent(.error(message: "\(error)"))
            throw error
        }
        guard started else {
            // No chunk ever arrived: truncated or superseded in flight, or an
            // empty body — the same rejection the materialized path applies.
            if truncatedUtterances.contains(utteranceID) { return .suppressed }
            if let generation, turnGeneration != generation { return .superseded }
            throw F2HTTPVoiceError.malformedResponse(stage: "tts", why: "empty pcm body")
        }
        if truncatedUtterances.contains(utteranceID) {
            // Clean stop mid-body at a chunk boundary: the audio already
            // handed off stays; this piece did not complete.
            return .delivered(completed: false)
        }
        if let generation, turnGeneration != generation {
            return .superseded
        }
        if !frameBuffer.isEmpty {
            receivedBytes += frameBuffer.count
            onAudioDelta?(F2AudioDelta(
                utteranceID: utteranceID,
                pcm16: frameBuffer,
                milliseconds: frameBuffer.count * 1_000 / F2SpeechToText.bytesPerSecond
            ))
        }
        // The piece's audio duration, in whole milliseconds — the unit the
        // heard-prefix trim counts finished sentences in (issue #35 part 2).
        if let pieceIndex, turnSpeech?.utteranceID == utteranceID,
           turnSpeech?.pieces.indices.contains(pieceIndex) == true {
            turnSpeech?.pieces[pieceIndex].audioMilliseconds =
                receivedBytes * 1_000 / F2SpeechToText.bytesPerSecond
        }
        debugLog?.log("tts.done", [
            "utteranceID": utteranceID.rawValue,
            "bytes": "\(receivedBytes)",
            "durationMs": "\(receivedBytes * 1_000 / F2SpeechToText.bytesPerSecond)",
            "requestMs": "\(Int(Date().timeIntervalSince(requestStarted) * 1000))",
        ])
        return .delivered(completed: true)
    }

    /// Maps one TTS-stream error to its F2 shape.
    private static func ttsStreamError(_ error: any Error) -> F2HTTPVoiceError {
        if let failure = error as? HTTPStreamFailure {
            return .httpFailure(stage: "tts", status: failure.status, detail: failure.detail)
        }
        return .transportFailed(stage: "tts", why: "\(error)")
    }

    /// The turn's one `agentSpeechEnded`, emitted on EVERY exit path once
    /// speech started (PR #41 review nit 1): a chat or TTS stream failure
    /// after the first audio chunk would otherwise leave the Floor in
    /// `.agent` with the watchdog already cancelled and the playback FIFO
    /// never draining. Exactly once per utterance via `endedEmitted`.
    private func emitEndOfSpeechIfNeeded(utteranceID: UtteranceID) {
        guard turnSpeech?.utteranceID == utteranceID,
              turnSpeech?.speechStarted == true,
              turnSpeech?.endedEmitted != true else { return }
        turnSpeech?.endedEmitted = true
        onEvent(.agentSpeechEnded(utteranceID: utteranceID))
    }

    /// Whether the current turn's speech events were emitted (for the
    /// `turnFinished(spoke:)` of the error exits).
    private func turnSpeechDidStart() -> Bool {
        turnSpeech?.speechStarted == true
    }

    /// Trims the interrupted turn's assistant history to the heard prefix
    /// (issue #35 part 2): only whole sentences whose audio FINISHED PLAYING
    /// stay — sentence 1 once its audio fully played, the remainder once all
    /// of it played — followed by an "[interrupted]" marker. Milliseconds are
    /// never mapped to characters: the sentence boundaries are the TTS cut
    /// boundaries, and the played position only decides whether a whole
    /// piece's audio made it to the speaker. With no live playback side
    /// (typed runs), audio whose stream completed counts as heard.
    private func trimHeardPrefixAndCloseSpeech() {
        guard let speech = turnSpeech else { return }
        turnSpeech = nil
        let played: Double
        if let playedAudioMilliseconds {
            played = playedAudioMilliseconds(speech.utteranceID)
        } else {
            played = Double(speech.pieces.compactMap(\.audioMilliseconds).reduce(0, +))
        }
        var heardText = ""
        var totalMilliseconds = 0.0
        var allPiecesComplete = !speech.pieces.isEmpty
        for piece in speech.pieces {
            guard let milliseconds = piece.audioMilliseconds else {
                allPiecesComplete = false
                break
            }
            totalMilliseconds += Double(milliseconds)
            if played + 0.5 < totalMilliseconds {
                break
            }
            heardText += piece.text
        }
        if speech.assistantMessageIndex != nil, allPiecesComplete, played + 0.5 >= totalMilliseconds {
            // The user heard the whole reply and it is already in the
            // history: it stays as is.
            return
        }
        let trimmed = heardText.isEmpty
            ? "[interrupted]"
            : heardText + " [interrupted]"
        if let index = speech.assistantMessageIndex,
           conversation.indices.contains(index),
           case .object(let pairs) = conversation[index],
           pairs["role"] == .string("assistant") {
            var updated = pairs
            updated["content"] = .string(trimmed)
            conversation[index] = .object(updated)
        } else if !heardText.isEmpty {
            // The chat was still streaming when the turn was cancelled, but
            // sentence 1 already played: the model keeps exactly what was
            // heard, never text it did not say aloud.
            conversation.append(.object([
                "role": .string("assistant"),
                "content": .string(trimmed),
            ]))
        }
    }
}

extension F2HTTPVoiceProvider: LiveContextForegroundVoice {}
