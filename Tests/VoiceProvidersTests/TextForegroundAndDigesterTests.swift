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

    // MARK: Streaming (issue #35 part 2)

    private enum StreamOutcome {
        /// Chunks in delivery order; `gated` chunks wait for the gate.
        case chunks([(data: Data, gated: Bool)])
        /// Delivers the chunks, then fails the stream with the error (a
        /// mid-body transport/HTTP failure).
        case chunksThenFailure([(data: Data, gated: Bool)], error: any Error)
        /// Suspends until the producing task is cancelled, then ends the
        /// stream without delivering anything.
        case hangUntilCancelled
    }

    /// One parked gate waiter: resumed with `true` on release, `false` when
    /// the parked producing task was cancelled.
    private final class GateWaiter: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool, Never>?
        private var resolved = false

        func park(_ continuation: CheckedContinuation<Bool, Never>) {
            lock.lock()
            if resolved {
                lock.unlock()
                continuation.resume(returning: true)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }

        func resume(_ released: Bool) {
            lock.lock()
            let continuation = self.continuation
            self.continuation = nil
            resolved = true
            lock.unlock()
            continuation?.resume(returning: released)
        }

        /// Resolves without a parked continuation yet (the gate was already
        /// open when the waiter registered).
        func markResolved() {
            lock.lock()
            resolved = true
            lock.unlock()
        }
    }

    private var streamOutcomes: [StreamOutcome] = []
    private var gateWaiters: [GateWaiter] = []
    private var gateOpen = false
    private var deliveredChunkCount = 0
    private var deliveredWaiters: [(Int, CheckedContinuation<Int, Never>)] = []
    private var cancelledStreamWaiters: [(Int, CheckedContinuation<Int, Never>)] = []
    private var cancelledStreams = 0

    public func stream(_ request: HTTPRequest) -> AsyncThrowingStream<Data, Error> {
        // No scripted stream outcome: materialize through the `send` queue —
        // the same fallback the protocol's default implementation provides,
        // so send-scripted tests stream for free.
        guard let outcome = takeStreamOutcome(request) else {
            return AsyncThrowingStream { continuation in
                let sendTask = Task {
                    do {
                        let response = try await self.send(request)
                        guard (200..<300).contains(response.statusCode) else {
                            throw HTTPStreamFailure(
                                status: response.statusCode,
                                detail: String(decoding: response.body.prefix(200), as: UTF8.self)
                            )
                        }
                        if !response.body.isEmpty {
                            continuation.yield(response.body)
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in
                    sendTask.cancel()
                }
            }
        }
        return AsyncThrowingStream { continuation in
            let streamTask = Task {
                switch outcome {
                case .chunks(let chunks):
                    for chunk in chunks {
                        if chunk.gated {
                            guard await self.awaitGate(), !Task.isCancelled else {
                                self.recordCancelledStream()
                                break
                            }
                        } else if Task.isCancelled {
                            self.recordCancelledStream()
                            break
                        }
                        continuation.yield(chunk.data)
                        self.signalDeliveredChunk()
                    }
                    continuation.finish()
                case .chunksThenFailure(let chunks, let error):
                    for chunk in chunks {
                        if chunk.gated {
                            guard await self.awaitGate(), !Task.isCancelled else {
                                self.recordCancelledStream()
                                break
                            }
                        } else if Task.isCancelled {
                            self.recordCancelledStream()
                            break
                        }
                        continuation.yield(chunk.data)
                        self.signalDeliveredChunk()
                    }
                    continuation.finish(throwing: error)
                case .hangUntilCancelled:
                    await self.parkStreamHang()
                    self.recordCancelledStream()
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in
                streamTask.cancel()
            }
        }
    }

    /// Pops the next scripted stream outcome, recording the request (sync,
    /// async-context-safe locking).
    private func takeStreamOutcome(_ request: HTTPRequest) -> StreamOutcome? {
        lock.lock()
        defer { lock.unlock() }
        guard !streamOutcomes.isEmpty else { return nil }
        recorded.append(request)
        return streamOutcomes.removeFirst()
    }

    /// Registers a gate waiter (sync, lock-scoped).
    private func parkGate() -> GateWaiter {
        let waiter = GateWaiter()
        lock.lock()
        if gateOpen {
            lock.unlock()
            waiter.markResolved()
            return waiter
        }
        gateWaiters.append(waiter)
        lock.unlock()
        return waiter
    }

    /// Waits for the gate; `false` when the producing task was cancelled.
    private func awaitGate() async -> Bool {
        let waiter = parkGate()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiter.park(continuation)
            }
        } onCancel: {
            waiter.resume(false)
        }
    }

    /// Parks one hanging stream (suspends until the producing task is
    /// cancelled), on the same waiters `isHanging` reports.
    private func parkStreamHang() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                parkHang(continuation)
            }
        } onCancel: {
            releaseHangs()
        }
    }

    private func recordCancelledStream() {
        lock.lock()
        cancelledStreams += 1
        let ready = cancelledStreamWaiters.filter { $0.0 <= cancelledStreams }
        cancelledStreamWaiters.removeAll { $0.0 <= cancelledStreams }
        let count = cancelledStreams
        lock.unlock()
        for (_, continuation) in ready {
            continuation.resume(returning: count)
        }
    }

    private func signalDeliveredChunk() {
        lock.lock()
        deliveredChunkCount += 1
        let ready = deliveredWaiters.filter { $0.0 <= deliveredChunkCount }
        deliveredWaiters.removeAll { $0.0 <= deliveredChunkCount }
        let count = deliveredChunkCount
        lock.unlock()
        for (_, continuation) in ready {
            continuation.resume(returning: count)
        }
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

    /// The next `stream` exchange delivers these chunks in order. Chunks from
    /// `gatingFromIndex` on wait for `releaseGatedChunk()` (deterministic
    /// pacing, no wall-clock sleeps).
    func enqueueStreamChunks(_ chunks: [Data], gatingFromIndex: Int = Int.max) {
        lock.lock()
        streamOutcomes.append(.chunks(chunks.enumerated().map { index, data in
            (data: data, gated: index >= gatingFromIndex)
        }))
        lock.unlock()
    }

    /// The next `stream` exchange delivers these chunks, then fails with the
    /// error (a mid-body failure after partial delivery). Chunks from
    /// `gatingFromIndex` on wait for `releaseGatedChunk()`.
    func enqueueStreamChunksThenFailure(
        _ chunks: [Data],
        error: any Error,
        gatingFromIndex: Int = Int.max
    ) {
        lock.lock()
        streamOutcomes.append(.chunksThenFailure(
            chunks.enumerated().map { index, data in
                (data: data, gated: index >= gatingFromIndex)
            },
            error: error
        ))
        lock.unlock()
    }

    /// The next `stream` exchange delivers nothing until its producing task
    /// is cancelled (a cancelled in-flight request).
    func enqueueStreamHangUntilCancelled() {
        lock.lock()
        streamOutcomes.append(.hangUntilCancelled)
        lock.unlock()
    }

    /// Opens the gate: every gated chunk (of this stream and later ones)
    /// flows. 
    func releaseGatedChunk() {
        lock.lock()
        gateOpen = true
        let waiters = gateWaiters
        gateWaiters.removeAll()
        lock.unlock()
        for waiter in waiters {
            waiter.resume(true)
        }
    }

    /// Waits until at least `minimum` scripted stream chunks have been
    /// delivered; returns the delivered count.
    func awaitDeliveredStreamChunks(_ minimum: Int) async -> Int {
        await withCheckedContinuation { (continuation: CheckedContinuation<Int, Never>) in
            lock.lock()
            if deliveredChunkCount >= minimum {
                let value = deliveredChunkCount
                lock.unlock()
                continuation.resume(returning: value)
            } else {
                deliveredWaiters.append((minimum, continuation))
                lock.unlock()
            }
        }
    }

    /// Streams whose producing task observed cancellation.
    var cancelledStreamCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return cancelledStreams
    }

    /// Deterministically waits until at least `minimum` streams were
    /// cancelled.
    func awaitCancelledStreams(_ minimum: Int) async -> Int {
        await withCheckedContinuation { (continuation: CheckedContinuation<Int, Never>) in
            lock.lock()
            if cancelledStreams >= minimum {
                let value = cancelledStreams
                lock.unlock()
                continuation.resume(returning: value)
            } else {
                cancelledStreamWaiters.append((minimum, continuation))
                lock.unlock()
            }
        }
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
    events: EventLog
) -> TextForegroundProvider {
    TextForegroundProvider(
        configuration: TextForegroundProvider.Configuration(endpoint: textEndpoint()),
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
        "start_task", "update_task", "cancel_task",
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

@Test func typedTurnRunsOneChatRoundAndSpeaksTheCannedAcknowledgement() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeTextProvider(transport: mock, events: events)

    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: makeTextBoard(["Alpha task"]))
    // Round 1 carries the tool call and NO content: the spoken acknowledgement
    // is the local canned line (issue #35), and there is no round 2.
    mock.enqueue(chatToolResponse(id: "call_1", name: "start_task", arguments: #"{"instruction":"Build the demo page.","title":"Demo"}"#))

    try await provider.submitTypedUtterance("Please build the demo page.")

    #expect(events.all == [
        .connected(providerID: "t1-text-foreground"),
        .userSpeechFinal(utteranceID: UtteranceID("typed_1"), transcript: "Please build the demo page."),
        .chatCompleted(utteranceID: UtteranceID("typed_1")),
        .agentSpeechStarted(utteranceID: UtteranceID("typed_1"), kind: .smallTalk),
        .agentSpeechDelta(utteranceID: UtteranceID("typed_1"), text: LocalSpokenText.english),
        .agentSpeechEnded(utteranceID: UtteranceID("typed_1")),
        .toolCall(name: "start_task", argumentsJSON: #"{"instruction":"Build the demo page.","title":"Demo"}"#),
        .toolResult(name: "start_task", status: "dispatched"),
        .turnFinished(utteranceID: UtteranceID("typed_1"), spoke: true),
    ])

    // No chat round 2 (issue #35): the whole turn was ONE chat request.
    #expect(mock.requestCount == 1)

    // The assistant tool call and its immediate dispatched output (I9) are in
    // the conversation history the NEXT turn sends.
    mock.enqueue(chatResponse(content: "Done."))
    try await provider.submitTypedUtterance("And the tests?")
    #expect(mock.requestCount == 2)
    let second = try #require(mock.requests.count == 2 ? mock.requests[1] : nil)
    let body = try #require(second.bodyJSONObject)
    let sentMessages = messages(of: body)
    #expect(sentMessages.count == 5)
    #expect(sentMessages[2]["role"] as? String == "assistant")
    let toolCalls = try #require(sentMessages[2]["tool_calls"] as? [[String: Any]])
    #expect(toolCalls.first?["id"] as? String == "call_1")
    let toolMessage = try #require(sentMessages[3])
    #expect(toolMessage["role"] as? String == "tool")
    #expect(toolMessage["tool_call_id"] as? String == "call_1")
    #expect(toolMessage["content"] as? String == #"{"status":"dispatched"}"#)
    #expect(sentMessages[4]["role"] as? String == "user")
    #expect(sentMessages[4]["content"] as? String == "And the tests?")
}

@Test func toolCallWithContentSpeaksTheReplyContentOnce() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeTextProvider(transport: mock, events: events)

    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())
    // The PR1 prompt asks the model to include one short spoken sentence in a
    // tool message (issue #35); when it does, that content IS the
    // acknowledgement — spoken once, no second round.
    mock.enqueue(chatToolResponse(
        id: "call_2",
        name: "update_task",
        arguments: #"{"instruction":"Also add tests."}"#,
        content: "I will add the tests now."
    ))

    try await provider.submitTypedUtterance("Please add tests.")

    #expect(events.all.contains(.agentSpeechDelta(utteranceID: UtteranceID("typed_1"), text: "I will add the tests now.")))
    #expect(events.all.contains(.toolResult(name: "update_task", status: "dispatched")))
    #expect(events.all.contains(.turnFinished(utteranceID: UtteranceID("typed_1"), spoke: true)))
    #expect(mock.requestCount == 1)
}

@Test func cannedAcknowledgementFollowsTheTranscriptLanguage() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeTextProvider(transport: mock, events: events)

    try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())
    mock.enqueue(chatToolResponse(id: "call_zh", name: "start_task", arguments: #"{"instruction":"重构这个模块"}"#))

    try await provider.submitTypedUtterance("帮我重构这个模块")

    #expect(events.all.contains(.agentSpeechDelta(utteranceID: UtteranceID("typed_1"), text: LocalSpokenText.chinese)))
    // The English canned line was not used for a Chinese transcript.
    #expect(!events.all.contains(.agentSpeechDelta(utteranceID: UtteranceID("typed_1"), text: LocalSpokenText.english)))
    #expect(mock.requestCount == 1)
}

@Test func allThreeIntentToolsEmitToolCallEvents() async throws {
    let cases: [(name: String, arguments: String)] = [
        ("start_task", #"{"instruction":"Do the thing."}"#),
        ("update_task", #"{"instruction":"Also add tests."}"#),
        ("cancel_task", #"{}"#),
    ]
    for testCase in cases {
        let mock = MockHTTPTransport()
        let events = EventLog()
        let provider = makeTextProvider(transport: mock, events: events)
        try await provider.start(sessionID: SessionID("sess_alpha"), segmentID: SegmentID("seg_1"), board: TaskBoard())
        mock.enqueue(chatToolResponse(id: "call_x", name: testCase.name, arguments: testCase.arguments))

        try await provider.submitTypedUtterance("Go.")

        #expect(events.all.contains(.toolCall(name: testCase.name, argumentsJSON: testCase.arguments)))
        #expect(events.all.contains(.toolResult(name: testCase.name, status: "dispatched")))
        // No content in the reply: the canned acknowledgement (issue #35).
        #expect(events.all.contains(.agentSpeechDelta(utteranceID: UtteranceID("typed_1"), text: LocalSpokenText.english)))
        #expect(mock.requestCount == 1)
    }
}


// MARK: - Live context: board updates + delivered announcements (issue #36)

@Test func boardUpdatedRebuildsTheSystemMessageForTheNextRequest() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeTextProvider(transport: mock, events: events)

    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeTextBoard(["Alpha task"])
    )
    // The board changes (a task completed): the NEXT chat request must carry
    // the fresh board in its system message.
    var updated = makeTextBoard(["Alpha task"])
    updated.entries[0] = TaskBoardEntry(
        taskID: TaskID("task_0"),
        title: "Alpha task",
        summary: "All done.",
        phase: .completed
    )
    await provider.boardUpdated(board: updated)

    mock.enqueue(chatResponse(content: "Anything else?"))
    try await provider.submitTypedUtterance("What is left?")

    let request = try #require(mock.requests.last)
    let sentMessages = messages(of: request.bodyJSONObject ?? [:])
    let systemText = try #require(sentMessages.first?["content"] as? String)
    #expect(systemText.contains("All done."))
    #expect(systemText.contains("completed"))
    #expect(!systemText.contains("Summary for Alpha task."))
}

@Test func boardUpdatedBeforeStartIsIgnoredSafely() async {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeTextProvider(transport: mock, events: events)
    // No live segment: a late board update changes nothing and throws nothing.
    await provider.boardUpdated(board: makeTextBoard(["Late"]))
    #expect(mock.requestCount == 0)
}

@Test func announcementSpokenAppendsAnAssistantMessageWithTheSpokenText() async throws {
    let mock = MockHTTPTransport()
    let events = EventLog()
    let provider = makeTextProvider(transport: mock, events: events)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeTextBoard(["Alpha task"])
    )
    mock.enqueue(chatResponse(content: "On it."))
    try await provider.submitTypedUtterance("Run the suite")
    #expect(mock.requestCount == 1)

    // A delivered announcement (I4): its actually-spoken text — the digest,
    // not the raw worker text — becomes an assistant message in the history.
    await provider.announcementSpoken(
        utteranceID: UtteranceID("utt-9"),
        text: "The suite passed.",
        kind: .final
    )

    mock.enqueue(chatResponse(content: "Great."))
    try await provider.submitTypedUtterance("Nice")
    let request = try #require(mock.requests.last)
    let sentMessages = messages(of: request.bodyJSONObject ?? [:])
    // system, user (1), assistant tool echo..., announcement, user (2) — the
    // announcement sits before the newest user message.
    #expect(sentMessages.count >= 3)
    let roles = sentMessages.map { $0["role"] as? String }
    #expect(roles.contains("assistant"))
    let announcementMessage = sentMessages.first { message in
        (message["role"] as? String) == "assistant"
            && (message["content"] as? String) == "The suite passed."
    }
    #expect(announcementMessage != nil)
    // The announcement text is what the NEXT turn's context carries.
    let lastUserIndex = try #require(sentMessages.lastIndex { ($0["role"] as? String) == "user" })
    let announcementIndex = try #require(sentMessages.firstIndex { ($0["content"] as? String) == "The suite passed." })
    #expect(announcementIndex < lastUserIndex)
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
