import CallCore
import Foundation
import Testing
@testable import VoiceProviders

/// F2 pure HTTP voice engine tests over a scripted mock HTTP transport (issue #18;
/// requirements A3, A7, M7). Zero live network calls: STT, chat, and TTS are all
/// synthetic exchanges through `MockHTTPTransport`, and every endpoint value is
/// example.com / synthetic. `MockHTTPTransport` and `EventLog` are shared with the
/// T1 provider tests in this target.

// MARK: - Helpers

private func f2Endpoint(path: String) -> F2ServiceEndpoint {
    F2ServiceEndpoint(
        baseURL: URL(string: "https://api.example.com/v1")!,
        model: "\(path)-test-model",
        path: path
    )
}

private func f2Configuration() -> F2HTTPConfiguration {
    F2HTTPConfiguration(
        apiKey: "test-key",
        stt: f2Endpoint(path: "/audio/transcriptions"),
        chat: f2Endpoint(path: "/chat/completions"),
        tts: f2Endpoint(path: "/audio/speech"),
        ttsVoice: "verse"
    )
}

private func makeF2Provider(
    transport: HTTPTransport,
    events: EventLog,
    frames: F2FrameLog? = nil
) -> F2HTTPVoiceProvider {
    var audioSink: (@Sendable (F2AudioDelta) -> Void)?
    if let frames {
        let log = frames
        audioSink = { log.append($0) }
    }
    return F2HTTPVoiceProvider(
        configuration: f2Configuration(),
        transport: transport,
        onEvent: { events.append($0) },
        onAudioDelta: audioSink
    )
}

private func makeF2Board(_ titles: [String]) -> TaskBoard {
    TaskBoard(entries: titles.enumerated().map { index, title in
        TaskBoardEntry(
            taskID: TaskID("task_\(index)"),
            title: title,
            summary: "Summary for \(title).",
            phase: .running
        )
    })
}

/// Synthetic silence: `milliseconds` of PCM16 at 24 kHz mono.
private func silentPCM(milliseconds: Int) -> Data {
    Data(count: milliseconds * 48)
}

/// One PCM16 TTS body of `milliseconds` of audio.
private func ttsPCM(milliseconds: Int) -> HTTPResponse {
    HTTPResponse(statusCode: 200, body: silentPCM(milliseconds: milliseconds))
}

private func sttResponse(_ text: String) -> HTTPResponse {
    .json(#"{"text": "\#(text)"}"#)
}

private func f2ChatResponse(content: String) -> HTTPResponse {
    f2ChatResponseBody(message: ["content": content])
}

private func f2ChatToolResponse(
    id: String,
    name: String,
    arguments: String,
    content: String? = nil
) -> HTTPResponse {
    var message: [String: Any] = [
        "tool_calls": [
            [
                "id": id,
                "type": "function",
                "function": ["name": name, "arguments": arguments],
            ]
        ],
    ]
    if let content {
        message["content"] = content
    }
    return f2ChatResponseBody(message: message)
}

private func f2ChatResponseBody(message: [String: Any]) -> HTTPResponse {
    let data = try! JSONSerialization.data(
        withJSONObject: ["choices": [["message": message]]],
        options: [.sortedKeys]
    )
    return HTTPResponse(statusCode: 200, body: data)
}

private func f2WaitUntil(
    timeout: TimeInterval = 2,
    _ condition: @escaping () async -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return await condition()
}

/// Thread-safe collector for streamed F2 audio frames.
final class F2FrameLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [F2AudioDelta] = []

    func append(_ frame: F2AudioDelta) {
        lock.lock()
        defer { lock.unlock() }
        items.append(frame)
    }

    var all: [F2AudioDelta] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

/// The WAV payload inside a scripted multipart STT request body.
private func wavPayload(of request: HTTPRequest) -> Data? {
    let body = request.body
    let marker = Data("Content-Type: audio/wav\r\n\r\n".utf8)
    guard let range = body.range(of: marker) else { return nil }
    let wav = body.subdata(in: range.upperBound..<body.count)
    // The WAV chunk ends right before the closing boundary line.
    let closing = Data("\r\n--\(F2SpeechToText.boundary)".utf8)
    guard let end = wav.range(of: closing, options: [.backwards]) else { return nil }
    return wav.subdata(in: wav.startIndex..<end.lowerBound)
}

// MARK: - Registration

@Test func f2RegistersInTheProviderList() {
    #expect(F2HTTPVoiceProvider.providerIdentifier == "f2-http")
    #expect(VoiceProviders.availableProviderIDs.contains("f2-http"))
}

// MARK: - Full spoken round trip: STT -> chat tools -> TTS PCM

@Test func f2FullSpokenRoundTripRunsSttChatToolsAndStreamingTts() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let frames = F2FrameLog()
    let provider = makeF2Provider(transport: mock, events: events, frames: frames)

    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeF2Board(["Alpha task"])
    )
    mock.enqueue(sttResponse("Please build the demo page."))
    mock.enqueue(f2ChatToolResponse(
        id: "call_1",
        name: "start_task",
        arguments: #"{"instruction":"Build the demo page.","title":"Demo"}"#
    ))
    mock.enqueue(ttsPCM(milliseconds: 200))

    let utteranceID = try await provider.sendUserAudio(silentPCM(milliseconds: 900))

    #expect(utteranceID == UtteranceID("spoken_1"))
    #expect(events.all == [
        .connected(providerID: "f2-http"),
        .userSpeechFinal(utteranceID: UtteranceID("spoken_1"), transcript: "Please build the demo page."),
        .chatCompleted(utteranceID: UtteranceID("spoken_1")),
        .agentSpeechStarted(utteranceID: UtteranceID("spoken_1"), kind: .smallTalk),
        .agentSpeechDelta(utteranceID: UtteranceID("spoken_1"), text: LocalSpokenText.english),
        .agentSpeechEnded(utteranceID: UtteranceID("spoken_1")),
        .toolCall(name: "start_task", argumentsJSON: #"{"instruction":"Build the demo page.","title":"Demo"}"#),
        .toolResult(name: "start_task", status: "dispatched"),
        .turnFinished(utteranceID: UtteranceID("spoken_1"), spoke: true),
    ])

    // Request 1 — STT: WAV-wrapped multipart POST to /audio/transcriptions.
    let stt = try #require(mock.requests.first)
    #expect(stt.url == URL(string: "https://api.example.com/v1/audio/transcriptions")!)
    #expect(stt.method == "POST")
    #expect(stt.headers["Authorization"] == "Bearer test-key")
    #expect(stt.headers["Content-Type"] == "multipart/form-data; boundary=\(F2SpeechToText.boundary)")
    let bodyText = String(decoding: stt.body, as: UTF8.self)
    #expect(bodyText.contains("name=\"model\""))
    #expect(bodyText.contains("audio/test-model") == false)
    let wav = try #require(wavPayload(of: stt))
    #expect(wav.count == F2SpeechToText.wavHeaderLength + silentPCM(milliseconds: 900).count)
    #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
    #expect(String(decoding: wav.subdata(in: 8..<12), as: UTF8.self) == "WAVE")
    // 24,000 Hz little-endian at byte offset 24.
    let sampleRateBytes = [UInt8](wav.subdata(in: 24..<28))
    #expect(sampleRateBytes == [0xC0, 0x5D, 0x00, 0x00])

    // Request 2 — chat (the ONLY chat request: no round 2, issue #35): the
    // five intent tools and the board-grounded system prompt.
    let chat = try #require(mock.requests.count >= 2 ? mock.requests[1] : nil)
    #expect(chat.url == URL(string: "https://api.example.com/v1/chat/completions")!)
    let chatBody = try #require(chat.bodyJSONObject)
    #expect((chatBody["model"] as? String) == "/chat/completions-test-model")
    let toolNames = ((chatBody["tools"] as? [[String: Any]]) ?? []).compactMap {
        (($0["function"] as? [String: Any])?["name"] as? String)
    }
    #expect(toolNames == [
        "start_task", "update_task", "cancel_task", "get_status", "ask_about_result",
    ])
    let sentMessages = (chatBody["messages"] as? [[String: Any]]) ?? []
    #expect(sentMessages.count == 2)
    let systemText = try #require(sentMessages.first?["content"] as? String)
    #expect(systemText.contains("Alpha task"))
    #expect(sentMessages.last?["content"] as? String == "Please build the demo page.")

    // Request 3 — TTS: direct /audio/speech, pcm, 24 kHz, no tools, no
    // history; the input is the canned acknowledgement (the reply carried no
    // content of its own, issue #35).
    let tts = try #require(mock.requests.count >= 3 ? mock.requests[2] : nil)
    #expect(tts.url == URL(string: "https://api.example.com/v1/audio/speech")!)
    let ttsBody = try #require(tts.bodyJSONObject)
    #expect(ttsBody["input"] as? String == LocalSpokenText.english)
    #expect(ttsBody["voice"] as? String == "verse")
    #expect(ttsBody["response_format"] as? String == "pcm")
    #expect((ttsBody["model"] as? String) == "/audio/speech-test-model")
    #expect(ttsBody["tools"] == nil)
    #expect(ttsBody["messages"] == nil)

    // 200 ms of PCM streamed as two 100 ms frames.
    #expect(frames.all.count == 2)
    #expect(frames.all.map(\.milliseconds) == [100, 100])
    #expect(frames.all.first?.utteranceID == UtteranceID("spoken_1"))
    let total = frames.all.reduce(0) { $0 + $1.pcm16.count }
    #expect(total == silentPCM(milliseconds: 200).count)

    #expect(mock.requestCount == 3)

    // The tool call and its immediate dispatched result are in the history the
    // NEXT turn sends (issue #35: appended synchronously, turn already over).
    mock.enqueue(f2ChatResponse(content: "Done."))
    mock.enqueue(ttsPCM(milliseconds: 100))
    try await provider.sendUserSpeech(utteranceID: UtteranceID("fg_1"), transcript: "And the tests?")
    let followUp = try #require(mock.requests.count == 5 ? mock.requests[3] : nil)
    let followUpMessages = try #require(followUp.bodyJSONObject?["messages"] as? [[String: Any]])
    #expect(followUpMessages.count == 5)
    #expect(followUpMessages[2]["tool_calls"] != nil)
    #expect(followUpMessages[3]["role"] as? String == "tool")
    #expect(followUpMessages[3]["content"] as? String == #"{"status":"dispatched"}"#)
    #expect(followUpMessages.last?["content"] as? String == "And the tests?")
}

@Test func f2SendUserSpeechSkipsSttAndRunsTheTurn() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let frames = F2FrameLog()
    let provider = makeF2Provider(transport: mock, events: events, frames: frames)

    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())
    mock.enqueue(f2ChatResponse(content: "All good."))
    mock.enqueue(ttsPCM(milliseconds: 100))

    try await provider.sendUserSpeech(utteranceID: UtteranceID("fg_1"), transcript: "Status?")

    #expect(mock.requestCount == 2)
    #expect(mock.requests.first?.url == URL(string: "https://api.example.com/v1/chat/completions")!)
    #expect(events.all.contains(.agentSpeechDelta(utteranceID: UtteranceID("fg_1"), text: "All good.")))
    #expect(frames.all.count == 1)
}

// MARK: - speak: direct TTS, zero LLM calls (I7)

@Test func f2SpeakRunsDirectTtsWithZeroLlmCallsAndNeverTouchesTheConversation() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let frames = F2FrameLog()
    let provider = makeF2Provider(transport: mock, events: events, frames: frames)

    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())
    mock.enqueue(ttsPCM(milliseconds: 150))

    try await provider.speak(utteranceID: UtteranceID("u_ann"), text: "Task one is finished.", kind: .final)

    // I7: exactly one HTTP call — the TTS POST itself. No chat request, no tools
    // array, no message history anywhere in the body.
    #expect(mock.requestCount == 1)
    let tts = try #require(mock.requests.first)
    #expect(tts.url == URL(string: "https://api.example.com/v1/audio/speech")!)
    let bodyText = String(decoding: tts.body, as: UTF8.self)
    #expect(!bodyText.contains("tools"))
    #expect(!bodyText.contains("messages"))
    let ttsBody = try #require(tts.bodyJSONObject)
    #expect(ttsBody["input"] as? String == "Task one is finished.")

    #expect(events.all == [
        .connected(providerID: "f2-http"),
        .agentSpeechStarted(utteranceID: UtteranceID("u_ann"), kind: .final),
        .agentSpeechDelta(utteranceID: UtteranceID("u_ann"), text: "Task one is finished."),
        .agentSpeechEnded(utteranceID: UtteranceID("u_ann")),
    ])
    #expect(frames.all.map(\.milliseconds) == [100, 50])

    // The announcement never entered the conversation: the next model turn sees
    // only system + its own user message.
    mock.enqueue(f2ChatResponse(content: "Hello!"))
    mock.enqueue(ttsPCM(milliseconds: 100))
    try await provider.sendUserSpeech(utteranceID: UtteranceID("fg_1"), transcript: "Hi again.")
    let chatRequest = try #require(mock.requests.count == 3 ? mock.requests[1] : nil)
    let turnMessages = try #require(chatRequest.bodyJSONObject?["messages"] as? [[String: Any]])
    #expect(turnMessages.count == 2)
    #expect(turnMessages.last?["content"] as? String == "Hi again.")
    let systemText = try #require(turnMessages.first?["content"] as? String)
    #expect(!systemText.contains("Task one is finished."))
}

// MARK: - truncate: clean cancellation

@Test func f2TruncateDuringInFlightTtsSuppressesAllSpeechAndFrames() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let frames = F2FrameLog()
    let provider = makeF2Provider(transport: mock, events: events, frames: frames)

    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())
    mock.enqueue(sttResponse("Hello."))
    mock.enqueue(f2ChatResponse(content: "Slow reply."))
    mock.enqueue(ttsPCM(milliseconds: 200), delay: 0.3)

    let turn = Task { try await provider.sendUserAudio(silentPCM(milliseconds: 100)) }
    // Wait until the turn is parked inside the delayed TTS exchange.
    let inFlight = await f2WaitUntil { mock.requestCount == 3 }
    #expect(inFlight)
    guard case .userSpeechFinal(let utteranceID, _)? = events.all.last(where: {
        if case .userSpeechFinal = $0 { return true }
        return false
    }) else {
        Issue.record("expected userSpeechFinal before truncation")
        return
    }
    try await provider.truncate(utteranceID: utteranceID)
    _ = try await turn.value

    #expect(!events.all.contains { event in
        if case .agentSpeechStarted(let id, _) = event { return id == utteranceID }
        return false
    })
    #expect(!events.all.contains { event in
        if case .agentSpeechDelta(let id, _) = event { return id == utteranceID }
        return false
    })
    #expect(!events.all.contains { event in
        if case .agentSpeechEnded(let id) = event { return id == utteranceID }
        return false
    })
    #expect(frames.all.isEmpty)

    // Truncation of one utterance never poisons the next turn.
    mock.enqueue(sttResponse("Again."))
    mock.enqueue(f2ChatResponse(content: "Fresh reply."))
    mock.enqueue(ttsPCM(milliseconds: 100))
    try await provider.sendUserAudio(silentPCM(milliseconds: 100))
    #expect(events.all.contains(.agentSpeechDelta(utteranceID: UtteranceID("spoken_2"), text: "Fresh reply.")))
    #expect(frames.all.count == 1)
}

@Test func f2TruncateWithNothingInFlightIsClean() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeF2Provider(transport: mock, events: events)

    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())
    try await provider.truncate(utteranceID: UtteranceID("u_idle"))

    mock.enqueue(sttResponse("Hi."))
    mock.enqueue(f2ChatResponse(content: "Still speaking."))
    mock.enqueue(ttsPCM(milliseconds: 100))
    try await provider.sendUserAudio(silentPCM(milliseconds: 100))
    #expect(events.all.contains(.agentSpeechDelta(utteranceID: UtteranceID("spoken_1"), text: "Still speaking.")))
}

// MARK: - Error resilience: 429/500 surface as error events and throw; the provider stays usable

@Test func f2SttHttp429SurfacesErrorAndTheNextTurnStillWorks() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeF2Provider(transport: mock, events: events)

    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())
    mock.enqueue(HTTPResponse(statusCode: 429, body: Data(#"{"error":{"message":"rate limited"}}"#.utf8)))

    do {
        try await provider.sendUserAudio(silentPCM(milliseconds: 100))
        Issue.record("expected httpFailure")
    } catch let error as F2HTTPVoiceError {
        #expect(error == .httpFailure(stage: "stt", status: 429, detail: #"{"error":{"message":"rate limited"}}"#))
    }
    #expect(events.all.contains { event in
        if case .error(let message) = event { return message.contains("stt HTTP 429") }
        return false
    })

    // Resilience: the failed turn left the segment fully usable.
    mock.enqueue(sttResponse("Retry."))
    mock.enqueue(f2ChatResponse(content: "Back online."))
    mock.enqueue(ttsPCM(milliseconds: 100))
    try await provider.sendUserAudio(silentPCM(milliseconds: 100))
    // The failed turn consumed spoken_1; the retry is spoken_2.
    #expect(events.all.contains(.userSpeechFinal(utteranceID: UtteranceID("spoken_2"), transcript: "Retry.")))
    #expect(events.all.contains(.agentSpeechDelta(utteranceID: UtteranceID("spoken_2"), text: "Back online.")))
}

@Test func f2ChatHttp500SurfacesErrorAndTheNextTurnStillWorks() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeF2Provider(transport: mock, events: events)

    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())
    mock.enqueue(sttResponse("Hello."))
    mock.enqueue(HTTPResponse(statusCode: 500, body: Data("internal error".utf8)))

    do {
        try await provider.sendUserAudio(silentPCM(milliseconds: 100))
        Issue.record("expected httpFailure")
    } catch let error as F2HTTPVoiceError {
        #expect(error == .httpFailure(stage: "chat", status: 500, detail: "internal error"))
    }
    #expect(events.all.contains { event in
        if case .error(let message) = event { return message.contains("chat HTTP 500") }
        return false
    })

    mock.enqueue(sttResponse("Again."))
    mock.enqueue(f2ChatResponse(content: "Recovered."))
    mock.enqueue(ttsPCM(milliseconds: 100))
    try await provider.sendUserAudio(silentPCM(milliseconds: 100))
    // The failed turn consumed spoken_1; the retry is spoken_2.
    #expect(events.all.contains(.agentSpeechDelta(utteranceID: UtteranceID("spoken_2"), text: "Recovered.")))
}

@Test func f2TtsHttp429SurfacesErrorAndAnnouncementStillWorksAfterwards() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeF2Provider(transport: mock, events: events)

    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())
    mock.enqueue(sttResponse("Hello."))
    mock.enqueue(f2ChatResponse(content: "Speaking."))
    mock.enqueue(HTTPResponse(statusCode: 429, body: Data(#"{"error":{"message":"rate limited"}}"#.utf8)))

    do {
        try await provider.sendUserAudio(silentPCM(milliseconds: 100))
        Issue.record("expected httpFailure")
    } catch let error as F2HTTPVoiceError {
        #expect(error == .httpFailure(stage: "tts", status: 429, detail: #"{"error":{"message":"rate limited"}}"#))
    }
    // The TTS failure happened before any speech event was emitted.
    #expect(!events.all.contains { event in
        if case .agentSpeechStarted = event { return true }
        return false
    })

    mock.enqueue(ttsPCM(milliseconds: 100))
    try await provider.speak(utteranceID: UtteranceID("u_ann"), text: "Recovered.", kind: .milestone)
    #expect(events.all.contains(.agentSpeechDelta(utteranceID: UtteranceID("u_ann"), text: "Recovered.")))
}

@Test func f2TransportFailureThrowsTransportFailedPerStage() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeF2Provider(transport: mock, events: events)

    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())
    mock.enqueueFailure(URLError(.timedOut))
    do {
        try await provider.sendUserAudio(silentPCM(milliseconds: 100))
        Issue.record("expected transportFailed")
    } catch let error as F2HTTPVoiceError {
        guard case .transportFailed(let stage, _) = error else {
            Issue.record("unexpected error \(error)")
            return
        }
        #expect(stage == "stt")
    }
    #expect(events.all.contains { event in
        if case .error(let message) = event { return message.contains("stt http transport failed") }
        return false
    })
}

@Test func f2ToolCallTurnNeverRunsASecondChatRound() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let frames = F2FrameLog()
    let provider = makeF2Provider(transport: mock, events: events, frames: frames)

    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())
    mock.enqueue(sttResponse("Do two things."))
    // One reply, two tool calls, no content: every call is answered, the
    // canned acknowledgement is spoken, and the turn STOPS (issue #35).
    mock.enqueue(f2ChatResponseBody(message: [
        "tool_calls": [
            [
                "id": "call_a",
                "type": "function",
                "function": ["name": "start_task", "arguments": #"{"instruction":"first"}"#],
            ],
            [
                "id": "call_b",
                "type": "function",
                "function": ["name": "update_task", "arguments": #"{"instruction":"second"}"#],
            ],
        ],
    ]))
    mock.enqueue(ttsPCM(milliseconds: 100))

    try await provider.sendUserAudio(silentPCM(milliseconds: 100))

    #expect(events.all.contains(.toolCall(name: "start_task", argumentsJSON: #"{"instruction":"first"}"#)))
    #expect(events.all.contains(.toolResult(name: "start_task", status: "dispatched")))
    #expect(events.all.contains(.toolCall(name: "update_task", argumentsJSON: #"{"instruction":"second"}"#)))
    #expect(events.all.contains(.toolResult(name: "update_task", status: "dispatched")))
    #expect(events.all.contains(.agentSpeechDelta(utteranceID: UtteranceID("spoken_1"), text: LocalSpokenText.english)))
    #expect(events.all.contains(.turnFinished(utteranceID: UtteranceID("spoken_1"), spoke: true)))
    // Exactly STT + one chat + TTS: no round 2.
    #expect(mock.requestCount == 3)
    #expect(frames.all.count == 1)
}

@Test func f2ReentryStartsFreshEachTimeLikeTheUnifiedPathRequires() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeF2Provider(transport: mock, events: events)

    let boards = [["Task A"], ["Task B"]]
    for (index, titles) in boards.enumerated() {
        try await provider.start(
            sessionID: SessionID("sess_alpha"),
            segmentID: SegmentID("seg_\(index + 1)"),
            board: makeF2Board(titles)
        )
        mock.enqueue(f2ChatResponse(content: "Reply \(index + 1)."))
        mock.enqueue(ttsPCM(milliseconds: 100))
        try await provider.sendUserSpeech(utteranceID: UtteranceID("fg_\(index + 1)"), transcript: "Go \(index + 1).")
    }

    #expect(events.all.filter { event in
        if case .connected(let providerID) = event { return providerID == "f2-http" }
        return false
    }.count == 2)

    // The second segment's system prompt carries only the second board
    // (requests alternate chat, tts per segment: [chat, tts, chat, tts]).
    let secondChat = try #require(mock.requests.count == 4 ? mock.requests[2] : nil)
    let secondMessages = try #require(secondChat.bodyJSONObject?["messages"] as? [[String: Any]])
    let systemText = try #require(secondMessages.first?["content"] as? String)
    #expect(systemText.contains("Task B"))
    #expect(!systemText.contains("Task A"))
}

@Test func f2MethodsBeforeStartOrAfterStopThrowNotStarted() async {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeF2Provider(transport: mock, events: events)

    func expectNotStarted(_ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("expected notStarted")
        } catch let error as F2HTTPVoiceError {
            #expect(error == .notStarted)
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    await expectNotStarted {
        _ = try await provider.sendUserAudio(silentPCM(milliseconds: 100))
    }
    await expectNotStarted {
        try await provider.sendUserSpeech(utteranceID: UtteranceID("u_1"), transcript: "Hi.")
    }
    await expectNotStarted {
        try await provider.speak(utteranceID: UtteranceID("u_1"), text: "Hi.", kind: .final)
    }
    await expectNotStarted {
        try await provider.truncate(utteranceID: UtteranceID("u_1"))
    }
    #expect(mock.requestCount == 0)
    #expect(!events.all.contains { event in
        if case .userSpeechFinal = event { return true }
        return false
    })

    try? await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())
    await provider.stop()
    await expectNotStarted {
        try await provider.sendUserSpeech(utteranceID: UtteranceID("u_1"), transcript: "Hi.")
    }
    #expect(mock.requestCount == 0)

    // A clean local stop emits disconnected exactly once; a redundant stop is a no-op.
    #expect(events.all.contains(.disconnected(reason: nil)))
    await provider.stop()
    #expect(events.all.filter { event in
        if case .disconnected = event { return true }
        return false
    }.count == 1)
}


// MARK: - Typed-as-speech input (the shared T1 seam, M7)

@Test func f2TypedUtteranceRunsTheModelTurnWithoutSTT() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeF2Provider(transport: mock, events: events)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeF2Board(["Alpha task"])
    )
    mock.enqueue(f2ChatToolResponse(
        id: "call_1",
        name: "start_task",
        arguments: #"{"instruction":"Build the demo page."}"#,
        content: "Starting the demo page now."
    ))
    mock.enqueue(ttsPCM(milliseconds: 100))

    let utteranceID = try await provider.submitTypedUtterance("Please build the demo page.")

    #expect(utteranceID == UtteranceID("typed_1"))
    // Typed input skips STT entirely: the first request is chat, not a
    // multipart transcription POST.
    let first = try #require(mock.requests.first)
    #expect(first.url.absoluteString.hasSuffix("/chat/completions"))
    #expect(events.all == [
        .connected(providerID: "f2-http"),
        .userSpeechFinal(utteranceID: UtteranceID("typed_1"), transcript: "Please build the demo page."),
        .chatCompleted(utteranceID: UtteranceID("typed_1")),
        .agentSpeechStarted(utteranceID: UtteranceID("typed_1"), kind: .smallTalk),
        .agentSpeechDelta(utteranceID: UtteranceID("typed_1"), text: "Starting the demo page now."),
        .agentSpeechEnded(utteranceID: UtteranceID("typed_1")),
        .toolCall(name: "start_task", argumentsJSON: #"{"instruction":"Build the demo page."}"#),
        .toolResult(name: "start_task", status: "dispatched"),
        .turnFinished(utteranceID: UtteranceID("typed_1"), spoke: true),
    ])
    // One chat round only (issue #35): chat + TTS, nothing else.
    #expect(mock.requestCount == 2)
}


// MARK: - turnFinished: exactly one terminal event per turn (issue #34)

/// Every failure mode still ends the turn with exactly one `turnFinished`
/// (issue #34): STT error, empty STT text, chat error, and a truncated reply —
/// so a failed or silent turn can never leave the Floor stuck in `.thinking`.
/// The success paths (spoke: true) are covered by the round-trip tests above.
@Suite struct F2TurnFinishedTests {

    private func makeStartedProvider(
        transport: MockHTTPTransport,
        events: EventLog
    ) async throws -> F2HTTPVoiceProvider {
        let provider = makeF2Provider(transport: transport, events: events)
        try await provider.start(
            sessionID: SessionID("sess_alpha"),
            segmentID: SegmentID("seg_1"),
            board: makeF2Board(["Alpha task"])
        )
        return provider
    }

    @Test func sttHTTPFailureEmitsTurnFinishedSpokeFalseAndThrows() async throws {
        let mock = MockHTTPTransport()
        let events = EventLog()
        let provider = try await makeStartedProvider(transport: mock, events: events)
        mock.enqueue(HTTPResponse(statusCode: 500, body: Data("gateway down".utf8)))

        await #expect(throws: (any Error).self) {
            _ = try await provider.sendUserAudio(silentPCM(milliseconds: 500))
        }
        #expect(events.all == [
            .connected(providerID: "f2-http"),
            .error(message: "stt HTTP 500: gateway down"),
            .turnFinished(utteranceID: UtteranceID("spoken_1"), spoke: false),
        ])
    }

    @Test func emptySTTTextEmitsTurnFinishedSpokeFalseAndThrows() async throws {
        let mock = MockHTTPTransport()
        let events = EventLog()
        let provider = try await makeStartedProvider(transport: mock, events: events)
        // Every noise-triggered utterance: the model answers an empty
        // transcript, which the STT parse rejects.
        mock.enqueue(sttResponse(""))

        await #expect(throws: (any Error).self) {
            _ = try await provider.sendUserAudio(silentPCM(milliseconds: 500))
        }
        #expect(events.all.last == .turnFinished(utteranceID: UtteranceID("spoken_1"), spoke: false))
        #expect(events.all.filter { if case .turnFinished = $0 { return true }; return false }.count == 1)
    }

    @Test func chatFailureEmitsTurnFinishedSpokeFalseAndThrows() async throws {
        let mock = MockHTTPTransport()
        let events = EventLog()
        let provider = try await makeStartedProvider(transport: mock, events: events)
        mock.enqueue(sttResponse("Please build the demo page."))
        mock.enqueue(HTTPResponse(statusCode: 503, body: Data("overloaded".utf8)))

        await #expect(throws: (any Error).self) {
            _ = try await provider.sendUserAudio(silentPCM(milliseconds: 500))
        }
        #expect(events.all.last == .turnFinished(utteranceID: UtteranceID("spoken_1"), spoke: false))
    }

    @Test func truncatedReplyEmitsTurnFinishedSpokeFalse() async throws {
        let mock = MockHTTPTransport()
        let events = EventLog()
        let frames = F2FrameLog()
        let provider = makeF2Provider(transport: mock, events: events, frames: frames)
        try await provider.start(
            sessionID: SessionID("sess_alpha"),
            segmentID: SegmentID("seg_1"),
            board: makeF2Board(["Alpha task"])
        )
        mock.enqueue(sttResponse("Say something."))
        mock.enqueue(f2ChatResponse(content: "A reply that will be truncated."))
        mock.enqueue(ttsPCM(milliseconds: 200))
        // The Floor owner truncated the utterance before the TTS body
        // arrived: the synthesize returns silently (no speech triplet).
        try await provider.truncate(utteranceID: UtteranceID("spoken_1"))

        let utteranceID = try await provider.sendUserAudio(silentPCM(milliseconds: 500))
        #expect(utteranceID == UtteranceID("spoken_1"))
        #expect(events.all.last == .turnFinished(utteranceID: UtteranceID("spoken_1"), spoke: false))
        #expect(frames.all.isEmpty)
        #expect(events.all.filter { if case .agentSpeechStarted = $0 { return true }; return false }.isEmpty)
    }

    @Test func speakThrowsNothingTurnFinishedButAnnouncementIsSpeakFailed() async throws {
        // The announcement path (`speak`) emits NO turnFinished — its terminal
        // event is the coordinator's `speakFailed` (issue #34).
        let mock = MockHTTPTransport()
        let events = EventLog()
        let provider = try await makeStartedProvider(transport: mock, events: events)
        mock.enqueue(HTTPResponse(statusCode: 500, body: Data("tts down".utf8)))

        await #expect(throws: (any Error).self) {
            try await provider.speak(utteranceID: UtteranceID("utt-ann"), text: "Done.", kind: .final)
        }
        #expect(events.all.filter { if case .turnFinished = $0 { return true }; return false }.isEmpty)
    }
}


// MARK: - Turn cancellation (issue #34 A2)

/// One cancellable turn task with a generation counter (issue #34): a new
/// utterance, a `truncate` of the turn's id, or `cancelCurrentTurn` cancels
/// the in-flight turn — its URLSession requests stop, the conversation history
/// is closed synchronously (no `tool_calls` message is ever left separated
/// from its `tool` messages), and `turnFinished` is emitted exactly once.
@Suite(.serialized) struct F2TurnCancellationTests {

    private func makeStartedProvider(
        transport: MockHTTPTransport,
        events: EventLog
    ) async throws -> F2HTTPVoiceProvider {
        let provider = makeF2Provider(transport: transport, events: events)
        try await provider.start(
            sessionID: SessionID("sess_alpha"),
            segmentID: SegmentID("seg_1"),
            board: makeF2Board(["Alpha task"])
        )
        return provider
    }

    /// The messages array of one recorded Chat Completions request.
    private func chatMessages(of request: HTTPRequest) -> [[String: Any]] {
        let body = request.bodyJSONObject ?? [:]
        return (body["messages"] as? [[String: Any]]) ?? []
    }

    /// Every Chat Completions request's messages, in request order.
    private func allChatMessages(_ mock: MockHTTPTransport) -> [[[String: Any]]] {
        mock.requests
            .filter { $0.url.absoluteString.hasSuffix("/chat/completions") }
            .map { chatMessages(of: $0) }
    }

    /// The history invariant (issue #34): every assistant message that
    /// carries `tool_calls` is followed (before any other user or assistant
    /// message) by one `tool` message per call id — a
    /// `tool_calls`-separated-from-`tool` history is what
    /// OpenAI-compatible servers reject with 400.
    private func historyIsWellFormed(_ messages: [[String: Any]]) -> Bool {
        var pendingToolCallIDs: [String] = []
        for message in messages {
            switch message["role"] as? String {
            case "assistant":
                if let calls = message["tool_calls"] as? [[String: Any]] {
                    guard pendingToolCallIDs.isEmpty else { return false }
                    pendingToolCallIDs = calls.compactMap { $0["id"] as? String }
                } else if !pendingToolCallIDs.isEmpty {
                    return false
                }
            case "tool":
                guard let id = message["tool_call_id"] as? String,
                      let index = pendingToolCallIDs.firstIndex(of: id) else {
                    return false
                }
                pendingToolCallIDs.remove(at: index)
            case "user", "system":
                guard pendingToolCallIDs.isEmpty else { return false }
            default:
                break
            }
        }
        return pendingToolCallIDs.isEmpty
    }

    private func turnFinishedEvents(_ events: EventLog) -> [UtteranceID] {
        events.all.compactMap { event in
            if case .turnFinished(let utteranceID, _) = event { return utteranceID }
            return nil
        }
    }

    // MARK: The PR-A checklist line: press during .thinking keeps the F2
    // history valid (no tool message separated from its tool_calls).

    @Test func cancelDuringTTSClosesTheHistoryWithMissingToolResults() async throws {
        let mock = MockHTTPTransport()
        let events = EventLog()
        let provider = try await makeStartedProvider(transport: mock, events: events)

        // Round 1 answers with content AND a tool call; the acknowledgement
        // TTS hangs — the exact window between the assistant `tool_calls`
        // message and the tool results (issue #34).
        mock.enqueue(sttResponse("Please build the demo page."))
        mock.enqueue(f2ChatToolResponse(
            id: "call_1",
            name: "start_task",
            arguments: #"{"instruction":"Build the demo page."}"#,
            content: "On it."
        ))
        mock.enqueueHangUntilCancelled()
        let turn = Task { try? await provider.sendUserAudio(silentPCM(milliseconds: 900)) }
        let hanging = await f2WaitUntil { mock.isHanging }
        #expect(hanging, "the TTS request is in flight")

        // A push-to-talk press cancels the turn outright.
        await provider.cancelCurrentTurn()
        await turn.value

        // Exactly one terminal event for the cancelled turn, and it never
        // spoke.
        #expect(turnFinishedEvents(events) == [UtteranceID("spoken_1")])
        #expect(events.all.filter { if case .agentSpeechStarted = $0 { return true }; return false }.isEmpty)

        // A follow-up turn stays valid: its request shows the cancelled
        // turn's tool result appended synchronously (no dangling tool_calls).
        mock.enqueue(f2ChatResponse(content: "All set."))
        mock.enqueue(ttsPCM(milliseconds: 100))
        try await provider.submitTypedUtterance("What is the status?")
        let histories = allChatMessages(mock)
        #expect(histories.count == 2)
        let cancelledToolMessages = histories[1].filter { ($0["role"] as? String) == "tool" }
        #expect(cancelledToolMessages.count == 1)
        #expect((cancelledToolMessages.first?["tool_call_id"] as? String) == "call_1")
        #expect((cancelledToolMessages.first?["content"] as? String)?.contains("cancelled") == true)
        for history in histories {
            #expect(historyIsWellFormed(history), "no tool message separated from its tool_calls")
        }
    }

    @Test func cancelDuringSTTEmitsTurnFinishedOnceAndNeverSpeaks() async throws {
        let mock = MockHTTPTransport()
        let events = EventLog()
        let provider = try await makeStartedProvider(transport: mock, events: events)

        mock.enqueueHangUntilCancelled()
        let turn = Task { try? await provider.sendUserAudio(silentPCM(milliseconds: 900)) }
        let hanging = await f2WaitUntil { mock.isHanging }
        #expect(hanging)

        await provider.cancelCurrentTurn()
        await turn.value

        #expect(turnFinishedEvents(events) == [UtteranceID("spoken_1")])
        #expect(events.all.filter { if case .userSpeechFinal = $0 { return true }; return false }.isEmpty,
                "the cancelled turn never produced a transcript")
        #expect(events.all.filter { if case .agentSpeechStarted = $0 { return true }; return false }.isEmpty)

        // The provider stays usable: the next turn runs normally.
        mock.enqueue(sttResponse("Hello again."))
        mock.enqueue(f2ChatResponse(content: "Hi."))
        mock.enqueue(ttsPCM(milliseconds: 100))
        _ = try await provider.sendUserAudio(silentPCM(milliseconds: 400))
        #expect(turnFinishedEvents(events).count == 2)
        #expect(events.all.last == .turnFinished(utteranceID: UtteranceID("spoken_2"), spoke: true))
    }

    @Test func newUtteranceCancelsThePreviousTurn() async throws {
        let mock = MockHTTPTransport()
        let events = EventLog()
        let provider = try await makeStartedProvider(transport: mock, events: events)

        // Turn 1 hangs in STT; turn 2 (typed) supersedes it.
        mock.enqueueHangUntilCancelled()
        let first = Task { try? await provider.sendUserAudio(silentPCM(milliseconds: 900)) }
        let hanging = await f2WaitUntil { mock.isHanging }
        #expect(hanging)

        mock.enqueue(f2ChatResponse(content: "On it."))
        mock.enqueue(ttsPCM(milliseconds: 100))
        try await provider.submitTypedUtterance("Do something else.")
        await first.value

        // Turn 1 ended with exactly one terminal event (from the cancel);
        // turn 2 ran to completion and spoke.
        #expect(turnFinishedEvents(events) == [UtteranceID("spoken_1"), UtteranceID("typed_1")])
        #expect(events.all.filter { if case .agentSpeechStarted = $0 { return true }; return false }
            == [.agentSpeechStarted(utteranceID: UtteranceID("typed_1"), kind: .smallTalk)])
        for history in allChatMessages(mock) {
            #expect(historyIsWellFormed(history))
        }
    }

    @Test func truncateOfTheInFlightTurnCancelsIt() async throws {
        let mock = MockHTTPTransport()
        let events = EventLog()
        let provider = try await makeStartedProvider(transport: mock, events: events)

        mock.enqueueHangUntilCancelled()
        let turn = Task { try? await provider.sendUserAudio(silentPCM(milliseconds: 900)) }
        let hanging = await f2WaitUntil { mock.isHanging }
        #expect(hanging)

        // The Floor owner truncated the turn's utterance id: the whole turn
        // is cancelled (issue #34), not just its speech.
        try await provider.truncate(utteranceID: UtteranceID("spoken_1"))
        await turn.value

        #expect(turnFinishedEvents(events) == [UtteranceID("spoken_1")])
        #expect(events.all.filter { if case .agentSpeechStarted = $0 { return true }; return false }.isEmpty)
    }

    @Test func stopCancelsAnInFlightTurn() async throws {
        let mock = MockHTTPTransport()
        let events = EventLog()
        let provider = try await makeStartedProvider(transport: mock, events: events)

        mock.enqueueHangUntilCancelled()
        let turn = Task { try? await provider.sendUserAudio(silentPCM(milliseconds: 900)) }
        let hanging = await f2WaitUntil { mock.isHanging }
        #expect(hanging)

        await provider.stop()
        await turn.value

        #expect(turnFinishedEvents(events) == [UtteranceID("spoken_1")])
    }
}
