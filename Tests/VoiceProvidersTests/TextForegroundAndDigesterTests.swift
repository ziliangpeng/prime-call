import CallCore
import Foundation
import Testing
import VoiceProviders

/// M3 typed-as-speech provider + out-of-band HTTP digester tests over a scripted
/// mock HTTP transport (issue #13; requirements A3, A5, M3). Zero live network
/// calls: every exchange is a synthetic Chat Completions exchange through
/// `MockHTTPTransport`, and every endpoint value is example.com / synthetic.

// MARK: - Mock HTTP transport

/// Scriptable HTTP transport: outcomes are consumed in order (defaulting to a
/// hard 500 when a test under-scripts), and every request is recorded for
/// wire-shape assertions.
final class MockHTTPTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()

    private enum Outcome {
        case response(HTTPResponse, delay: TimeInterval)
        case failure(any Error)
        /// Suspends until the sending task is cancelled (issue #34): a
        /// deterministic in-flight request the provider must be able to stop.
        case hangUntilCancelled
    }

    private var outcomes: [Outcome] = []
    private var recorded: [HTTPRequest] = []
    private var activeSends = 0
    private var hangWaiters: [CheckedContinuation<Bool, Never>] = []

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        switch beginSend(request) {
        case .failure(let error):
            finishSend()
            throw error
        case .response(let response, let delay):
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            finishSend()
            return response
        case .hangUntilCancelled:
            // Park until task cancellation releases the hang, then surface
            // the cancellation like URLSession does.
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    parkHang(continuation)
                }
            } onCancel: {
                self.releaseHangs()
            }
            finishSend()
            throw CancellationError()
        }
    }

    /// Parks one hanging send (synchronous, lock-scoped).
    private func parkHang(_ continuation: CheckedContinuation<Bool, Never>) {
        lock.lock()
        hangWaiters.append(continuation)
        lock.unlock()
    }

    /// Resumes every parked hang (the cancellation handler).
    private func releaseHangs() {
        lock.lock()
        let waiters = hangWaiters
        hangWaiters.removeAll()
        lock.unlock()
        for waiter in waiters { waiter.resume(returning: true) }
    }

    /// Records the request and pops the next outcome (synchronous, lock-scoped).
    private func beginSend(_ request: HTTPRequest) -> Outcome {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(request)
        activeSends += 1
        if outcomes.isEmpty {
            return .response(HTTPResponse(statusCode: 500, body: Data("no scripted outcome".utf8)), delay: 0)
        }
        return outcomes.removeFirst()
    }

    private func finishSend() {
        lock.lock()
        activeSends -= 1
        lock.unlock()
    }

    // MARK: Test surface

    func enqueue(_ response: HTTPResponse, delay: TimeInterval = 0) {
        lock.lock()
        outcomes.append(.response(response, delay: delay))
        lock.unlock()
    }

    func enqueueFailure(_ error: any Error) {
        lock.lock()
        outcomes.append(.failure(error))
        lock.unlock()
    }

    /// The next send suspends until its task is cancelled (issue #34).
    func enqueueHangUntilCancelled() {
        lock.lock()
        outcomes.append(.hangUntilCancelled)
        lock.unlock()
    }

    /// True while a hanging send is parked.
    var isHanging: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !hangWaiters.isEmpty
    }

    var requests: [HTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recorded.count
    }

    var activeSendCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return activeSends
    }
}

// MARK: - Helpers

private func textEndpoint() -> HTTPChatEndpoint {
    HTTPChatEndpoint(
        baseURL: URL(string: "https://api.example.com/v1")!,
        apiKey: "test-key",
        model: "chat-test"
    )
}

private func makeTextBoard(_ titles: [String]) -> TaskBoard {
    TaskBoard(entries: titles.enumerated().map { index, title in
        TaskBoardEntry(
            taskID: TaskID("task_\(index)"),
            title: title,
            summary: "Summary for \(title).",
            phase: .running
        )
    })
}

private func makeTextProvider(
    transport: HTTPTransport,
    events: EventLog,
    maxToolRounds: Int = 3
) -> TextForegroundProvider {
    TextForegroundProvider(
        configuration: TextForegroundProvider.Configuration(
            endpoint: textEndpoint(),
            maxToolRounds: maxToolRounds
        ),
        transport: transport,
        onEvent: { events.append($0) }
    )
}

private func makeDigester(transport: HTTPTransport) -> HTTPForegroundDigester {
    HTTPForegroundDigester(endpoint: textEndpoint(), transport: transport)
}

private func transcriptMessage(_ text: String, seq: Int64 = 1) -> TranscriptMessage {
    TranscriptMessage(
        id: MessageID("msg_\(seq)"),
        seq: seq,
        role: .assistant,
        text: text,
        at: Timestamp.zero
    )
}

/// A Chat Completions response body with plain content.
private func chatResponse(content: String) -> HTTPResponse {
    chatResponseBody(message: ["content": content])
}

/// A Chat Completions response body with one tool call (and optional content).
/// `arguments` is a JSON *string* value on the wire, like a real endpoint sends.
private func chatToolResponse(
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
    return chatResponseBody(message: message)
}

private func chatResponseBody(message: [String: Any]) -> HTTPResponse {
    let data = try! JSONSerialization.data(
        withJSONObject: ["choices": [["message": message]]],
        options: [.sortedKeys]
    )
    return HTTPResponse(statusCode: 200, body: data)
}

private func messages(of requestBody: [String: Any]) -> [[String: Any]] {
    (requestBody["messages"] as? [[String: Any]]) ?? []
}

private func toolNames(of requestBody: [String: Any]) -> [String] {
    let tools = (requestBody["tools"] as? [[String: Any]]) ?? []
    return tools.compactMap { tool in
        ((tool["function"] as? [String: Any])?["name"] as? String)
    }
}

/// Polls an async condition with a deadline.
private func waitUntil(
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

// MARK: - Start: unified path with TaskBoard catch-up

@Test func startInjectsBoardCatchUpIntoSystemPrompt() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeTextProvider(transport: mock, events: events)

    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: makeTextBoard(["Alpha task"]))
    mock.enqueue(chatResponse(content: "Hello!"))
    try await provider.submitTypedUtterance("Hi there.")

    #expect(events.all.first == .connected(providerID: "t1-text-foreground"))

    let request = try #require(mock.requests.first)
    #expect(request.url == URL(string: "https://api.example.com/v1/chat/completions")!)
    #expect(request.method == "POST")
    #expect(request.headers["Authorization"] == "Bearer test-key")
    #expect(request.headers["Content-Type"] == "application/json")

    let body = try #require(request.bodyJSONObject)
    #expect(body["model"] as? String == "chat-test")
    #expect(toolNames(of: body) == [
        "start_task", "update_task", "cancel_task", "get_status", "ask_about_result",
    ])

    let sentMessages = messages(of: body)
    #expect(sentMessages.count == 2)
    let system = try #require(sentMessages.first)
    let systemText = try #require(system["content"] as? String)
    #expect(system["role"] as? String == "system")
    #expect(systemText.contains(CallPrompts.foregroundVoiceSystemPrompt.prefix(60)))
    #expect(systemText.contains("Alpha task"))
    #expect(systemText.contains("Summary for Alpha task."))
    #expect(systemText.contains("[running]"))
    let user = try #require(sentMessages.last)
    #expect(user["role"] as? String == "user")
    #expect(user["content"] as? String == "Hi there.")
}

@Test func startWithEmptyBoardStatesNoTasks() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeTextProvider(transport: mock, events: events)

    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())
    mock.enqueue(chatResponse(content: "Hey."))
    try await provider.submitTypedUtterance("Hello.")

    let body = try #require(mock.requests.first?.bodyJSONObject)
    let systemText = try #require(messages(of: body).first?["content"] as? String)
    #expect(systemText.contains("Task board: no tasks."))
}

// MARK: - Typed-as-speech turns with tool calls

@Test func typedTurnRunsToolCallThenSpokenAcknowledgement() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeTextProvider(transport: mock, events: events)

    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: makeTextBoard(["Alpha task"]))
    mock.enqueue(chatToolResponse(id: "call_1", name: "start_task", arguments: #"{"instruction":"Build the demo page.","title":"Demo"}"#))
    mock.enqueue(chatResponse(content: "On it."))

    try await provider.submitTypedUtterance("Please build the demo page.")

    #expect(events.all == [
        .connected(providerID: "t1-text-foreground"),
        .userSpeechFinal(utteranceID: UtteranceID("typed_1"), transcript: "Please build the demo page."),
        .toolCall(name: "start_task", argumentsJSON: #"{"instruction":"Build the demo page.","title":"Demo"}"#),
        .toolResult(name: "start_task", status: "dispatched"),
        .agentSpeechStarted(utteranceID: UtteranceID("typed_1"), kind: .smallTalk),
        .agentSpeechDelta(utteranceID: UtteranceID("typed_1"), text: "On it."),
        .agentSpeechEnded(utteranceID: UtteranceID("typed_1")),
        .turnFinished(utteranceID: UtteranceID("typed_1"), spoke: true),
    ])

    // The follow-up round carries the assistant tool call and the immediate
    // dispatched tool output (I9) in conversation history.
    #expect(mock.requestCount == 2)
    let followUp = try #require(mock.requests.count == 2 ? mock.requests[1] : nil)
    let body = try #require(followUp.bodyJSONObject)
    let sentMessages = messages(of: body)
    #expect(sentMessages.count == 4)
    #expect(sentMessages[2]["role"] as? String == "assistant")
    let toolCalls = try #require(sentMessages[2]["tool_calls"] as? [[String: Any]])
    #expect(toolCalls.first?["id"] as? String == "call_1")
    let toolMessage = try #require(sentMessages.last)
    #expect(toolMessage["role"] as? String == "tool")
    #expect(toolMessage["tool_call_id"] as? String == "call_1")
    #expect(toolMessage["content"] as? String == #"{"status":"dispatched"}"#)
}

@Test func allFiveIntentToolsEmitToolCallEvents() async throws {
    let cases: [(name: String, arguments: String)] = [
        ("start_task", #"{"instruction":"Do the thing."}"#),
        ("update_task", #"{"instruction":"Also add tests."}"#),
        ("cancel_task", #"{}"#),
        ("get_status", #"{}"#),
        ("ask_about_result", #"{"question":"Did it pass?"}"#),
    ]
    for testCase in cases {
        let mock = MockHTTPTransport()
        let events = EventLog()
        let provider = makeTextProvider(transport: mock, events: events)
        try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())
        mock.enqueue(chatToolResponse(id: "call_x", name: testCase.name, arguments: testCase.arguments))
        mock.enqueue(chatResponse(content: "Done."))

        try await provider.submitTypedUtterance("Go.")

        #expect(events.all.contains(.toolCall(name: testCase.name, argumentsJSON: testCase.arguments)))
        #expect(events.all.contains(.toolResult(name: testCase.name, status: "dispatched")))
        #expect(events.all.contains(.agentSpeechDelta(utteranceID: UtteranceID("typed_1"), text: "Done.")))
    }
}

@Test func toolLoopIsBounded() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeTextProvider(transport: mock, events: events, maxToolRounds: 2)

    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())
    for index in 1...3 {
        mock.enqueue(chatToolResponse(id: "call_\(index)", name: "get_status", arguments: #"{}"#))
    }

    do {
        try await provider.submitTypedUtterance("Status?")
        Issue.record("expected toolLoopExceeded")
    } catch let error as TextForegroundError {
        #expect(error == .toolLoopExceeded(rounds: 2))
        #expect(events.all.contains { event in
            if case .error(let message) = event { return message.contains("tool loop exceeded") }
            return false
        })
    }
}

// MARK: - speak: tools disabled, out-of-band (I7)

@Test func speakRunsToolsNoneAndNeverTouchesTheConversation() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeTextProvider(transport: mock, events: events)

    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())
    mock.enqueue(chatResponse(content: "Task one is finished."))
    try await provider.speak(utteranceID: UtteranceID("u_ann"), text: "Task one is finished.", kind: .final)

    let announcement = try #require(mock.requests.first)
    let body = try #require(announcement.bodyJSONObject)
    #expect(body["tools"] == nil)
    #expect(body["tool_choice"] as? String == "none")
    let sentMessages = messages(of: body)
    #expect(sentMessages.count == 2)
    #expect(sentMessages.first?["role"] as? String == "system")
    #expect(sentMessages.last?["role"] as? String == "user")
    #expect(sentMessages.last?["content"] as? String == "Announcement to speak: Task one is finished.")

    #expect(events.all.contains(.agentSpeechStarted(utteranceID: UtteranceID("u_ann"), kind: .final)))
    #expect(events.all.contains(.agentSpeechDelta(utteranceID: UtteranceID("u_ann"), text: "Task one is finished.")))
    #expect(events.all.contains(.agentSpeechEnded(utteranceID: UtteranceID("u_ann"))))

    // The announcement never entered the conversation: the next typed turn sees
    // only system + its own user message.
    mock.enqueue(chatResponse(content: "Hello!"))
    try await provider.submitTypedUtterance("Hi again.")
    let turnBody = try #require(mock.requests.last?.bodyJSONObject)
    let turnMessages = messages(of: turnBody)
    #expect(turnMessages.count == 2)
    let userText = try #require(turnMessages.last?["content"] as? String)
    #expect(userText == "Hi again.")
    let systemText = try #require(turnMessages.first?["content"] as? String)
    #expect(!systemText.contains("Task one is finished."))
}

// MARK: - truncate

@Test func truncateMidFlightSuppressesPendingSpeech() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeTextProvider(transport: mock, events: events)

    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())
    mock.enqueue(chatResponse(content: "Slow reply."), delay: 0.3)

    let turn = Task { try await provider.submitTypedUtterance("Hello.") }
    // Wait until the turn is parked inside the (delayed) HTTP exchange.
    let inFlight = await waitUntil { mock.requestCount == 1 }
    #expect(inFlight)
    guard case .userSpeechFinal(let utteranceID, _)? = events.all.last else {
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

    // Truncation of one utterance never poisons the next turn.
    mock.enqueue(chatResponse(content: "Fresh reply."))
    try await provider.submitTypedUtterance("Again.")
    #expect(events.all.contains(.agentSpeechDelta(utteranceID: UtteranceID("typed_2"), text: "Fresh reply.")))
}

@Test func truncateWithNothingInFlightIsClean() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeTextProvider(transport: mock, events: events)

    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())
    try await provider.truncate(utteranceID: UtteranceID("u_idle"))

    mock.enqueue(chatResponse(content: "Still speaking."))
    try await provider.submitTypedUtterance("Hi.")
    #expect(events.all.contains(.agentSpeechDelta(utteranceID: UtteranceID("typed_1"), text: "Still speaking.")))
}

// MARK: - Re-entry / rollover: unified start resets the conversation

@Test func reentryThreeTimesStartsFreshEachTime() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeTextProvider(transport: mock, events: events)

    let boards = [["Task A"], ["Task B"], ["Task C"]]
    let typed = ["first", "second", "third"]
    for (index, boardTitles) in boards.enumerated() {
        try await provider.start(
            sessionID: SessionID("sess_alpha"),
            segmentID: SegmentID("seg_\(index + 1)"),
            board: makeTextBoard(boardTitles)
        )
        mock.enqueue(chatResponse(content: "Reply \(index + 1)."))
        try await provider.submitTypedUtterance(typed[index])
    }

    #expect(events.all.filter { event in
        if case .connected(let providerID) = event { return providerID == "t1-text-foreground" }
        return false
    }.count == 3)

    #expect(mock.requestCount == 3)
    let requestBodies = try mock.requests.map { request -> [String: Any] in
        try #require(request.bodyJSONObject)
    }
    for (index, body) in requestBodies.enumerated() {
        let sentMessages = messages(of: body)
        #expect(sentMessages.count == 2)
        let systemText = try #require(sentMessages.first?["content"] as? String)
        #expect(systemText.contains(boards[index][0]))
    }
    // Each fresh segment sees only its own board and turn.
    let thirdSystem = try #require(messages(of: requestBodies[2]).first?["content"] as? String)
    #expect(!thirdSystem.contains("Task A"))
    #expect(!thirdSystem.contains("Task B"))
    let thirdUser = try #require(messages(of: requestBodies[2]).last?["content"] as? String)
    #expect(thirdUser == "third")
}

// MARK: - Error handling

@Test func http429SurfacesErrorEventAndThrows() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeTextProvider(transport: mock, events: events)
    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())

    mock.enqueue(HTTPResponse(statusCode: 429, body: Data(#"{"error":{"message":"rate limited"}}"#.utf8)))
    do {
        try await provider.submitTypedUtterance("Hello.")
        Issue.record("expected httpFailure")
    } catch let error as TextForegroundError {
        guard case .httpFailure(let status, _) = error else {
            Issue.record("unexpected error \(error)")
            return
        }
        #expect(status == 429)
    }
    #expect(events.all.contains { event in
        if case .error(let message) = event { return message.contains("429") }
        return false
    })
}

@Test func http500SurfacesErrorEventAndThrows() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeTextProvider(transport: mock, events: events)
    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())

    mock.enqueue(HTTPResponse(statusCode: 500, body: Data("internal error".utf8)))
    do {
        try await provider.speak(utteranceID: UtteranceID("u_ann"), text: "Announcement.", kind: .milestone)
        Issue.record("expected httpFailure")
    } catch let error as TextForegroundError {
        guard case .httpFailure(let status, _) = error else {
            Issue.record("unexpected error \(error)")
            return
        }
        #expect(status == 500)
    }
}

@Test func malformedResponseBodyThrows() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeTextProvider(transport: mock, events: events)
    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())

    // Not JSON at all.
    mock.enqueue(.json("<html>gateway error page</html>", status: 200))
    // JSON, but no choices[0].message.
    mock.enqueue(.json(#"{"choices":[]}"#))
    // A message with neither content nor tool calls.
    mock.enqueue(.json(#"{"choices":[{"message":{}}]}"#))

    for _ in 1...3 {
        do {
            try await provider.submitTypedUtterance("Hello.")
            Issue.record("expected malformedResponse")
        } catch let error as TextForegroundError {
            guard case .malformedResponse = error else {
                Issue.record("unexpected error \(error)")
                return
            }
        }
    }
    #expect(events.all.filter { event in
        if case .error = event { return true }
        return false
    }.count == 3)
}

@Test func transportFailureThrowsTransportFailed() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeTextProvider(transport: mock, events: events)
    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())

    mock.enqueueFailure(URLError(.timedOut))
    do {
        try await provider.submitTypedUtterance("Hello.")
        Issue.record("expected transportFailed")
    } catch let error as TextForegroundError {
        guard case .transportFailed = error else {
            Issue.record("unexpected error \(error)")
            return
        }
    }
    #expect(events.all.contains { event in
        if case .error(let message) = event { return message.contains("http transport failed") }
        return false
    })
}

@Test func methodsBeforeStartOrAfterStopThrowNotStarted() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeTextProvider(transport: mock, events: events)

    func expectNotStarted(_ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("expected notStarted")
        } catch let error as TextForegroundError {
            #expect(error == .notStarted)
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    await expectNotStarted { try await provider.sendUserSpeech(utteranceID: UtteranceID("u_1"), transcript: "Hi.") }
    await expectNotStarted { try await provider.speak(utteranceID: UtteranceID("u_1"), text: "Hi.", kind: .final) }
    await expectNotStarted { try await provider.truncate(utteranceID: UtteranceID("u_1")) }
    await expectNotStarted { try await provider.submitTypedUtterance("Hi.") }
    #expect(mock.requestCount == 0)
    // userSpeechFinal is never emitted on a dead segment.
    #expect(!events.all.contains { event in
        if case .userSpeechFinal = event { return true }
        return false
    })

    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())
    await provider.stop()
    await expectNotStarted { try await provider.submitTypedUtterance("Hi.") }
    #expect(mock.requestCount == 0)

    // A clean local stop emits disconnected exactly once; a redundant stop is a no-op.
    #expect(events.all.contains(.disconnected(reason: nil)))
    await provider.stop()
    #expect(events.all.filter { event in
        if case .disconnected = event { return true }
        return false
    }.count == 1)
}

// MARK: - HTTPForegroundDigester

@Test func digesterTurnsMarkdownAndCodeIntoConciseSpeech() async throws {
    let mock = MockHTTPTransport()
    let digester = makeDigester(transport: mock)

    let message = transcriptMessage(
        "## Build finished\n"
            + "All 42 tests pass.\n"
            + "```swift\nlet fixed = try parse(input)\n```\n"
            + "Trace: FatalError at worker.swift:42"
    )
    mock.enqueue(chatResponse(content: "The build finished and all 42 tests pass. The crash is fixed; details are on screen."))
    let speech = await digester.speechText(for: message, board: makeTextBoard(["Alpha task"]))
    #expect(speech == "The build finished and all 42 tests pass. The crash is fixed; details are on screen.")

    // Out-of-band shape: fresh single-shot request, no tools, tool_choice none,
    // grounded in the board, and no spoken-format markers anywhere.
    let request = try #require(mock.requests.first)
    let body = try #require(request.bodyJSONObject)
    #expect(body["tools"] == nil)
    #expect(body["tool_choice"] as? String == "none")
    let bodyText = String(decoding: request.body, as: UTF8.self)
    #expect(!bodyText.contains("SPOKEN:"))
    #expect(!bodyText.contains("QUESTION:"))

    let sentMessages = messages(of: body)
    #expect(sentMessages.count == 2)
    #expect(sentMessages.first?["role"] as? String == "system")
    let userText = try #require(sentMessages.last?["content"] as? String)
    #expect(userText.contains("Alpha task"))
    #expect(userText.contains("All 42 tests pass."))
    #expect(userText.contains("worker.swift:42"))
}

@Test func digesterFallsBackLocallyOnFailures() async {
    let message = transcriptMessage("First sentence. Second sentence. Third sentence with details.")
    let board = makeTextBoard(["Alpha task"])

    // Transport failure, HTTP 429, HTTP 500, malformed JSON, and an empty reply
    // all degrade to the same local fallback — never silence, never a throw.
    for outcome in MockOutcome.allCases {
        let mock = MockHTTPTransport()
        outcome.apply(to: mock)
        let digester = makeDigester(transport: mock)
        let speech = await digester.speechText(for: message, board: board)
        #expect(speech == "First sentence. Second sentence.")
    }
}

private enum MockOutcome: CaseIterable {
    case transportFailure
    case http429
    case http500
    case malformedBody
    case emptyReply

    func apply(to mock: MockHTTPTransport) {
        switch self {
        case .transportFailure:
            mock.enqueueFailure(URLError(.notConnectedToInternet))
        case .http429:
            mock.enqueue(HTTPResponse(statusCode: 429, body: Data(#"{"error":{"message":"rate limited"}}"#.utf8)))
        case .http500:
            mock.enqueue(HTTPResponse(statusCode: 500, body: Data("internal error".utf8)))
        case .malformedBody:
            mock.enqueue(.json("not json at all", status: 200))
        case .emptyReply:
            mock.enqueue(.json(#"{"choices":[{"message":{"content":""}}]}"#))
        }
    }
}

@Test func digesterStripsSpokenMarkersFromReplies() async throws {
    let mock = MockHTTPTransport()
    let digester = makeDigester(transport: mock)
    let message = transcriptMessage("The task is done.")

    mock.enqueue(chatResponse(content: "SPOKEN: The build passed."))
    var speech = await digester.speechText(for: message, board: TaskBoard())
    #expect(speech == "The build passed.")

    mock.enqueue(chatResponse(content: "QUESTION: Do you want to continue?"))
    speech = await digester.speechText(for: message, board: TaskBoard())
    #expect(speech == "Do you want to continue?")
}

@Test func digesterIsStatelessAcrossCalls() async throws {
    let mock = MockHTTPTransport()
    let digester = makeDigester(transport: mock)

    mock.enqueue(chatResponse(content: "The first task finished."))
    _ = await digester.speechText(for: transcriptMessage("First task output."), board: makeTextBoard(["Alpha task"]))
    mock.enqueue(chatResponse(content: "The second task finished."))
    _ = await digester.speechText(for: transcriptMessage("Second task output."), board: makeTextBoard(["Beta task"]))

    #expect(mock.requestCount == 2)
    for (index, request) in mock.requests.enumerated() {
        let body = try #require(request.bodyJSONObject)
        let sentMessages = messages(of: body)
        #expect(sentMessages.count == 2)
        #expect(body["tools"] == nil)
        #expect(body["tool_choice"] as? String == "none")
        let userText = try #require(sentMessages.last?["content"] as? String)
        #expect(userText.contains(index == 0 ? "Alpha task" : "Beta task"))
        #expect(userText.contains(index == 0 ? "First task output." : "Second task output."))
        #expect(!userText.contains(index == 0 ? "Second task output." : "First task output."))
    }
}


// MARK: - turnFinished (issue #34)

@Suite struct T1TurnFinishedTests {

    private func makeEndpoint() -> HTTPChatEndpoint {
        HTTPChatEndpoint(
            baseURL: URL(string: "https://api.example.com/v1")!,
            apiKey: "test-key",
            model: "test-model"
        )
    }

    @Test func chatFailureEmitsTurnFinishedSpokeFalseAndThrows() async throws {
        let mock = MockHTTPTransport()
        let events = EventLog()
        let provider = TextForegroundProvider(
            configuration: .init(endpoint: makeEndpoint()),
            transport: mock,
            onEvent: { events.append($0) }
        )
        try await provider.start(
            sessionID: SessionID("sess_alpha"),
            segmentID: SegmentID("seg_1"),
            board: TaskBoard()
        )
        mock.enqueue(HTTPResponse(statusCode: 500, body: Data("boom".utf8)))

        await #expect(throws: (any Error).self) {
            _ = try await provider.submitTypedUtterance("run the tests")
        }
        #expect(events.all.last == .turnFinished(utteranceID: UtteranceID("typed_1"), spoke: false))
        #expect(events.all.filter { if case .turnFinished = $0 { return true }; return false }.count == 1)
    }

    @Test func successEmitsExactlyOneTurnFinishedSpokeTrue() async throws {
        let mock = MockHTTPTransport()
        let events = EventLog()
        let provider = TextForegroundProvider(
            configuration: .init(endpoint: makeEndpoint()),
            transport: mock,
            onEvent: { events.append($0) }
        )
        try await provider.start(
            sessionID: SessionID("sess_alpha"),
            segmentID: SegmentID("seg_1"),
            board: TaskBoard()
        )
        mock.enqueue(HTTPResponse(
            statusCode: 200,
            body: Data(#"{"choices":[{"message":{"content":"On it."}}]}"#.utf8)
        ))

        _ = try await provider.submitTypedUtterance("run the tests")
        let finished = events.all.filter { if case .turnFinished = $0 { return true }; return false }
        #expect(finished == [.turnFinished(utteranceID: UtteranceID("typed_1"), spoke: true)])
    }
}


// MARK: - Turn cancellation (issue #34 A2)

/// One cancellable turn task per provider (issue #34, the T1 typed engine): a
/// new utterance, a `truncate` of the turn's id, or `cancelCurrentTurn`
/// cancels the in-flight turn — the URLSession request stops, and
/// `turnFinished` is emitted exactly once.
@Suite(.serialized) struct T1TurnCancellationTests {

    private func makeStartedProvider(
        transport: MockHTTPTransport,
        events: EventLog
    ) async throws -> TextForegroundProvider {
        let provider = makeTextProvider(transport: transport, events: events)
        try await provider.start(
            sessionID: SessionID("sess_alpha"),
            segmentID: SegmentID("seg_1"),
            board: makeTextBoard(["Alpha task"])
        )
        return provider
    }

    private func turnFinishedEvents(_ events: EventLog) -> [UtteranceID] {
        events.all.compactMap { event in
            if case .turnFinished(let utteranceID, _) = event { return utteranceID }
            return nil
        }
    }

    @Test func cancelDuringChatEmitsTurnFinishedOnceAndKeepsTheProviderUsable() async throws {
        let mock = MockHTTPTransport()
        let events = EventLog()
        let provider = try await makeStartedProvider(transport: mock, events: events)

        mock.enqueueHangUntilCancelled()
        let turn = Task { try? await provider.submitTypedUtterance("run the tests") }
        let hanging = await waitUntil { mock.isHanging }
        #expect(hanging, "the chat request is in flight")

        await provider.cancelCurrentTurn()
        await turn.value

        #expect(turnFinishedEvents(events) == [UtteranceID("typed_1")])
        #expect(events.all.filter { if case .agentSpeechStarted = $0 { return true }; return false }.isEmpty)

        // The next turn runs normally over the closed history.
        mock.enqueue(HTTPResponse(
            statusCode: 200,
            body: Data(#"{"choices":[{"message":{"content":"On it."}}]}"#.utf8)
        ))
        _ = try await provider.submitTypedUtterance("try again")
        #expect(turnFinishedEvents(events) == [UtteranceID("typed_1"), UtteranceID("typed_2")])
    }

    @Test func newUtteranceCancelsThePreviousTurn() async throws {
        let mock = MockHTTPTransport()
        let events = EventLog()
        let provider = try await makeStartedProvider(transport: mock, events: events)

        mock.enqueueHangUntilCancelled()
        let first = Task { try? await provider.submitTypedUtterance("first request") }
        let hanging = await waitUntil { mock.isHanging }
        #expect(hanging)

        mock.enqueue(HTTPResponse(
            statusCode: 200,
            body: Data(#"{"choices":[{"message":{"content":"On it."}}]}"#.utf8)
        ))
        try await provider.submitTypedUtterance("second request")
        await first.value

        #expect(turnFinishedEvents(events) == [UtteranceID("typed_1"), UtteranceID("typed_2")])
        #expect(events.all.filter { if case .agentSpeechStarted = $0 { return true }; return false }
            == [.agentSpeechStarted(utteranceID: UtteranceID("typed_2"), kind: .smallTalk)])
    }

    @Test func truncateOfTheInFlightTurnCancelsIt() async throws {
        let mock = MockHTTPTransport()
        let events = EventLog()
        let provider = try await makeStartedProvider(transport: mock, events: events)

        mock.enqueueHangUntilCancelled()
        let turn = Task { try? await provider.submitTypedUtterance("run the tests") }
        let hanging = await waitUntil { mock.isHanging }
        #expect(hanging)

        try await provider.truncate(utteranceID: UtteranceID("typed_1"))
        await turn.value

        #expect(turnFinishedEvents(events) == [UtteranceID("typed_1")])
    }
}
