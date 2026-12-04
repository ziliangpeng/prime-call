import CallCore
import Foundation
import Testing
import VoiceProviders

/// F1 OpenAI-Realtime provider contract tests over a mock WebSocket transport
/// (issue #15; requirements A3, A5). Every wire shape asserted here is the one
/// Spike S2 verified live: client arbitration via `turn_detection: null`,
/// session-level `modalities`, out-of-band `conversation: "none"` announcements
/// and digests, exact played-ms truncation, benign soft errors that leave the
/// connection usable, and > 1 MiB frames.

// MARK: - Test helpers

/// Thread-safe collector for foreground events emitted by the provider.
final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [ForegroundEvent] = []
    private var waiters: [(
        minimum: Int,
        predicate: @Sendable (ForegroundEvent) -> Bool,
        continuation: CheckedContinuation<Int, Never>
    )] = []

    func append(_ event: ForegroundEvent) {
        lock.lock()
        items.append(event)
        let ready = waiters.filter { $0.minimum <= items.filter($0.predicate).count }
        waiters.removeAll { $0.minimum <= items.filter($0.predicate).count }
        let count = items.count
        lock.unlock()
        for waiter in ready {
            waiter.continuation.resume(returning: count)
        }
    }

    var all: [ForegroundEvent] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }

    /// Deterministically waits until at least `minimum` events matching
    /// `predicate` were appended (no polling, no wall clock); returns the
    /// total number appended so far.
    func awaitCount(
        minimum: Int,
        where predicate: @escaping @Sendable (ForegroundEvent) -> Bool
    ) async -> Int {
        await withCheckedContinuation { (continuation: CheckedContinuation<Int, Never>) in
            lock.lock()
            let matching = items.filter(predicate).count
            if matching >= minimum {
                let total = items.count
                lock.unlock()
                continuation.resume(returning: total)
            } else {
                waiters.append((minimum, predicate, continuation))
                lock.unlock()
            }
        }
    }
}

/// Thread-safe collector for decoded audio frames.
final class AudioFrameLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [RealtimeAudioFrame] = []

    func append(_ frame: RealtimeAudioFrame) {
        lock.lock()
        defer { lock.unlock() }
        items.append(frame)
    }

    var all: [RealtimeAudioFrame] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

/// Hands out scripted transports one per connection (rollover needs two).
final class TransportQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var transports: [RealtimeTransport]

    init(_ transports: [RealtimeTransport]) {
        self.transports = transports
    }

    func next() -> RealtimeTransport {
        lock.lock()
        defer { lock.unlock() }
        return transports.removeFirst()
    }
}

private func testConfiguration() -> OpenAIRealtimeConfiguration {
    OpenAIRealtimeConfiguration(
        endpoint: URL(string: "wss://api.example.com/v1/realtime")!,
        apiKey: "test-key",
        voice: "verse",
        model: "gpt-test-realtime",
        connectTimeout: 0.5,
        ackTimeout: 0.5,
        responseAckTimeout: 0.5,
        responseDoneTimeout: 1
    )
}

private func makeProvider(
    transports: [MockRealtimeTransport],
    events: EventLog,
    audio: AudioFrameLog? = nil
) -> OpenAIRealtimeProvider {
    let queue = TransportQueue(transports)
    var audioSink: (@Sendable (RealtimeAudioFrame) -> Void)?
    if let audio {
        let frames = audio
        audioSink = { frames.append($0) }
    }
    return OpenAIRealtimeProvider(
        configuration: testConfiguration(),
        transportFactory: { queue.next() },
        onEvent: { events.append($0) },
        onAudioFrame: audioSink
    )
}

private func makeBoard(_ titles: [String]) -> TaskBoard {
    TaskBoard(entries: titles.enumerated().map { index, title in
        TaskBoardEntry(
            taskID: TaskID("task_\(index)"),
            title: title,
            summary: "Summary for \(title).",
            phase: .running
        )
    })
}

/// Scripts a well-behaved dialect endpoint: handshake acks, item acks, and a
/// default response lifecycle. Tests override `response.create` (and others)
/// per scenario with their own `whenSent` calls.
private func scriptStandardServer(_ mock: MockRealtimeTransport, sessionID: String = "sess_alpha") {
    mock.enqueue(frame("session.created", ["session": ["id": sessionID]]))
    mock.whenSent("session.update") { _, _ in
        [frame("session.updated")]
    }
    mock.whenSent("conversation.item.create") { sent, nth in
        let item = (sent["item"] as? [String: Any]) ?? [:]
        switch item["role"] as? String {
        case "system":
            return [boardItemAck(itemID: "item_board")]
        case "user":
            return [userItemAck(itemID: "item_user_\(nth)")]
        default:
            return [] // function_call_output items: no ack needed
        }
    }
    mock.whenSent("response.create") { _, _ in
        responseLifecycle(responseID: "resp_auto", itemID: "item_auto", transcript: ["Okay."])
    }
    mock.whenSent("response.cancel") { _, _ in [] }
    mock.whenSent("conversation.item.truncate") { sent, _ in
        [frame("conversation.item.truncated", [
            "item_id": sent["item_id"] ?? "",
            "content_index": sent["content_index"] ?? 0,
            "audio_end_ms": sent["audio_end_ms"] ?? 0,
        ])]
    }
    mock.whenSent("conversation.item.delete") { sent, _ in
        [frame("conversation.item.deleted", ["item": ["id": sent["item_id"] ?? ""]])]
    }
}

private func audioDelta(
    responseID: String,
    itemID: String,
    pcmBytes: Int,
    wireName: String = "response.output_audio.delta",
    contentIndex: Int = 0
) -> String {
    frame(wireName, [
        "response_id": responseID,
        "item_id": itemID,
        "content_index": contentIndex,
        "delta": Data(count: pcmBytes).base64EncodedString(),
    ])
}

private func transcriptDelta(
    responseID: String,
    itemID: String,
    text: String,
    wireName: String = "response.output_audio_transcript.delta"
) -> String {
    frame(wireName, [
        "response_id": responseID,
        "item_id": itemID,
        "content_index": 0,
        "delta": text,
    ])
}

private func benignError(_ code: String) -> String {
    frame("error", ["error": ["type": "invalid_request_error", "code": code, "message": "synthetic benign error"]])
}

/// Polls an async condition with a deadline (server-side effects land
/// asynchronously through the provider's pump).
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

// MARK: - Session setup (client arbitration)

@Test func sessionSetupSendsClientArbitratedConfig() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)

    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard(["Deploy the widget"])
    )

    #expect(provider.providerID == "f1-realtime")
    #expect(provider.capabilities.supportsTruncation)
    #expect(provider.capabilities.supportsOutOfBandResponses)
    #expect(provider.capabilities.supportsHiddenPrefixMessages)

    let sent = mock.sentObjects
    #expect(sent.count == 2)

    // Client arbitration (S2 check 1): turn_detection null, session-level
    // modalities, the five intent tools, user voice. No create_response field —
    // the dialect rejects it.
    let update = sent[0]
    #expect(update["type"] as? String == "session.update")
    let session = try #require(update["session"] as? [String: Any])
    #expect(session["turn_detection"] is NSNull)
    #expect(session["create_response"] == nil)
    #expect((session["modalities"] as? [String]) == ["text", "audio"])
    #expect(session["voice"] as? String == "verse")
    #expect(session["input_audio_format"] as? String == "pcm16")
    #expect(session["output_audio_format"] as? String == "pcm16")
    let tools = try #require(session["tools"] as? [[String: Any]])
    #expect(tools.count == 3)
    #expect(Set(tools.compactMap { $0["name"] as? String }) == Set(RealtimeIntentTools.allNames))

    // Catch-up board as a silent system item (S2 check 3, A2 unified start path).
    let itemCreate = sent[1]
    #expect(itemCreate["type"] as? String == "conversation.item.create")
    let item = try #require(itemCreate["item"] as? [String: Any])
    #expect(item["role"] as? String == "system")
    let content = try #require(item["content"] as? [[String: Any]])
    let text = try #require(content.first?["text"] as? String)
    #expect(text.contains("Deploy the widget"))
    #expect(text.contains("running"))

    #expect(events.all.contains(.connected(providerID: "f1-realtime")))
}

@Test func startFailsWithoutSessionCreated() async throws {
    let mock = MockRealtimeTransport() // nothing scripted
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)

    do {
        try await provider.start(
            sessionID: SessionID("sess_alpha"),
            segmentID: SegmentID("seg_1"),
            board: makeBoard([])
        )
        Issue.record("start should have thrown")
    } catch let error as OpenAIRealtimeProviderError {
        guard case .handshakeFailed = error else {
            Issue.record("unexpected error: \(error)")
            return
        }
    }
    #expect(mock.closeCount == 1)
    #expect(events.all.isEmpty)
}

@Test func startRejectsSessionUpdateError() async throws {
    let mock = MockRealtimeTransport()
    mock.enqueue(frame("session.created", ["session": ["id": "sess_alpha"]]))
    mock.whenSent("session.update") { _, _ in
        [frame("error", ["error": ["type": "invalid_request_error", "code": "bad_session", "message": "synthetic rejection"]])]
    }
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)

    do {
        try await provider.start(
            sessionID: SessionID("sess_alpha"),
            segmentID: SegmentID("seg_1"),
            board: makeBoard([])
        )
        Issue.record("start should have thrown")
    } catch let error as OpenAIRealtimeProviderError {
        guard case .sessionUpdateRejected = error else {
            Issue.record("unexpected error: \(error)")
            return
        }
    }
    #expect(mock.closeCount == 1)
}

@Test func resolvedEndpointAppendsModelQueryOnce() {
    var configuration = testConfiguration()
    configuration.endpoint = URL(string: "wss://api.example.com/v1/realtime")!
    #expect(configuration.resolvedEndpoint.absoluteString.contains("model=gpt-test-realtime"))

    configuration.endpoint = URL(string: "wss://api.example.com/v1/realtime?model=other")!
    #expect(configuration.resolvedEndpoint.absoluteString.contains("model=other"))
    #expect(!configuration.resolvedEndpoint.absoluteString.contains("gpt-test-realtime"))

    configuration.model = nil
    configuration.endpoint = URL(string: "wss://api.example.com/v1/realtime")!
    #expect(configuration.resolvedEndpoint.absoluteString == "wss://api.example.com/v1/realtime")
}

// MARK: - User speech and the arbitrated reply

@Test func sendUserSpeechCreatesItemThenArbitratedReply() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    mock.whenSent("response.create") { _, _ in
        [
            frame("response.created", ["response": ["id": "resp_1", "status": "in_progress"]]),
            transcriptDelta(responseID: "resp_1", itemID: "item_1", text: "Hello "),
            transcriptDelta(responseID: "resp_1", itemID: "item_1", text: "there."),
            frame("response.done", ["response": ["id": "resp_1", "status": "completed", "output": [["type": "message"]]]]),
        ]
    }
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard([])
    )

    try await provider.sendUserSpeech(utteranceID: UtteranceID("u1"), transcript: "Hello from a fake session.")
    // `sendUserSpeech` returns once the response is created; the deltas and
    // `response.done` stream through the pump afterwards — wait for the
    // stream to finish before asserting on it (issue #34 review: the direct
    // event assertions raced the pump on slow runners).
    #expect(await waitUntil {
        events.all.contains(.agentSpeechEnded(utteranceID: UtteranceID("u1")))
    })

    let sent = mock.sentObjects
    // [session.update, board item, user item, response.create]
    #expect(sent.count == 4)
    let userItem = try #require(sent[2]["item"] as? [String: Any])
    #expect(userItem["role"] as? String == "user")
    let userContent = try #require(userItem["content"] as? [[String: Any]])
    #expect(userContent.first?["text"] as? String == "Hello from a fake session.")

    // The arbitrated reply: response.create with session tools (no override).
    let create = sent[3]
    #expect(create["type"] as? String == "response.create")
    let response = try #require(create["response"] as? [String: Any])
    #expect(response.isEmpty)

    let utterance = UtteranceID("u1")
    #expect(events.all.contains(.agentSpeechStarted(utteranceID: utterance, kind: .smallTalk)))
    #expect(events.all.contains(.agentSpeechDelta(utteranceID: utterance, text: "Hello ")))
    #expect(events.all.contains(.agentSpeechDelta(utteranceID: utterance, text: "there.")))
    #expect(events.all.contains(.agentSpeechEnded(utteranceID: utterance)))
}

@Test func betaAndGADeltaDialectsBothDecode() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    mock.whenSent("response.create") { _, _ in
        [
            frame("response.created", ["response": ["id": "resp_b", "status": "in_progress"]]),
            audioDelta(responseID: "resp_b", itemID: "item_b", pcmBytes: 4_800, wireName: "response.output_audio.delta"),
            audioDelta(responseID: "resp_b", itemID: "item_b", pcmBytes: 4_800, wireName: "response.audio.delta"),
            transcriptDelta(responseID: "resp_b", itemID: "item_b", text: "hi", wireName: "response.audio_transcript.delta"),
            transcriptDelta(responseID: "resp_b", itemID: "item_b", text: " there", wireName: "response.output_audio_transcript.delta"),
            frame("response.done", ["response": ["id": "resp_b", "status": "completed", "output": []]]),
        ]
    }
    let events = EventLog()
    let audio = AudioFrameLog()
    let provider = makeProvider(transports: [mock], events: events, audio: audio)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard([])
    )

    let utterance = UtteranceID("a1")
    try await provider.speak(utteranceID: utterance, text: "hi there", kind: .smallTalk)

    // Both wire-name generations decode to the same normalized events.
    #expect(audio.all.count == 2)
    #expect(audio.all.allSatisfy { $0.utteranceID == utterance })
    #expect(audio.all.allSatisfy { $0.pcm16.count == 4_800 })
    #expect(audio.all.allSatisfy { $0.milliseconds == 100 })
    #expect(events.all.contains(.agentSpeechDelta(utteranceID: utterance, text: "hi")))
    #expect(events.all.contains(.agentSpeechDelta(utteranceID: utterance, text: " there")))
    #expect(events.all.contains(.agentSpeechEnded(utteranceID: utterance)))
}

// MARK: - Live context: board updates + delivered announcements (issue #36)

@Test func boardUpdatedReplacesTheBoardContextItem() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard(["Deploy the widget"])
    )

    var updated = makeBoard(["Deploy the widget"])
    updated.entries[0] = TaskBoardEntry(
        taskID: TaskID("task_0"),
        title: "Deploy the widget",
        summary: "Deployed to production.",
        phase: .completed
    )
    await provider.boardUpdated(board: updated)

    // The stale board item is deleted, then the fresh board added as a new
    // silent system item (issue #36) — never a second stale board.
    let deletes = mock.sentObjects(ofType: "conversation.item.delete")
    #expect(deletes.count == 1)
    #expect(deletes[0]["item_id"] as? String == "item_board")

    let systemItems = mock.sentObjects(ofType: "conversation.item.create")
        .filter { ($0["item"] as? [String: Any])?["role"] as? String == "system" }
    #expect(systemItems.count == 2)
    let freshText = try #require(
        ((systemItems.last?["item"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String
    )
    #expect(freshText.contains("Deployed to production."))
    #expect(!freshText.contains("Summary for Deploy the widget."))
}

@Test func announcementSpokenAppendsAnAssistantConversationItem() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard([])
    )

    await provider.announcementSpoken(utteranceID: UtteranceID("utt-9"), text: "The build passed.", kind: .final)

    let items = mock.sentObjects(ofType: "conversation.item.create")
        .filter { ($0["item"] as? [String: Any])?["role"] as? String == "assistant" }
    #expect(items.count == 1)
    let text = try #require(
        ((items.first?["item"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String
    )
    #expect(text == "The build passed.")

    // An empty announcement (nothing was actually spoken) appends nothing.
    await provider.announcementSpoken(utteranceID: UtteranceID("utt-10"), text: "", kind: .final)
    let still = mock.sentObjects(ofType: "conversation.item.create")
        .filter { ($0["item"] as? [String: Any])?["role"] as? String == "assistant" }
    #expect(still.count == 1)
}

// MARK: - Intent tools

@Test func toolCallsAnswerImmediatelyWithDispatchedOutput() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    mock.whenSent("response.create") { _, _ in
        [
            frame("response.created", ["response": ["id": "resp_t", "status": "in_progress"]]),
            frame("response.output_item.done", [
                "response_id": "resp_t",
                "output_index": 0,
                "item": [
                    "id": "item_fc",
                    "type": "function_call",
                    "call_id": "call_1",
                    "name": "start_task",
                    "arguments": "{\"instruction\":\"deploy the widget\"}",
                ],
            ]),
            frame("response.done", [
                "response": [
                    "id": "resp_t",
                    "status": "completed",
                    "output": [[
                        "type": "function_call",
                        "call_id": "call_2",
                        "name": "cancel_task",
                        "arguments": "{}",
                    ]],
                ],
            ]),
        ]
    }
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard([])
    )
    try await provider.sendUserSpeech(utteranceID: UtteranceID("u1"), transcript: "Deploy the widget.")

    // The remaining lifecycle frames land asynchronously through the pump.
    #expect(await waitUntil {
        events.all.filter { if case .toolCall = $0 { return true }; return false }.count == 2
    })

    // Both call shapes (output_item.done item + response.done output array)
    // surface as foreground tool events, deduplicated per call id.
    #expect(events.all.contains(.toolCall(name: "start_task", argumentsJSON: "{\"instruction\":\"deploy the widget\"}")))
    #expect(events.all.contains(.toolResult(name: "start_task", status: "dispatched")))
    #expect(events.all.contains(.toolCall(name: "cancel_task", argumentsJSON: "{}")))
    #expect(events.all.contains(.toolResult(name: "cancel_task", status: "dispatched")))
    #expect(events.all.filter { if case .toolCall = $0 { return true }; return false }.count == 2)

    // Every tool answers immediately with {"status":"dispatched"} (A3, I9).
    let outputs = mock.sentObjects(ofType: "conversation.item.create")
        .filter { ($0["item"] as? [String: Any])?["type"] as? String == "function_call_output" }
    #expect(outputs.count == 2)
    let firstOutput = try #require(outputs.first?["item"] as? [String: Any])
    #expect(firstOutput["call_id"] as? String == "call_1")
    #expect(firstOutput["output"] as? String == "{\"status\":\"dispatched\"}")
}

// MARK: - Announcements (out-of-band, tools disabled)

@Test func speakRunsOutOfBandWithToolsDisabled() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    mock.whenSent("response.create") { _, _ in
        responseLifecycle(responseID: "resp_a", itemID: "item_a", transcript: ["The deployment finished."])
    }
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard([])
    )

    let utterance = UtteranceID("a1")
    try await provider.speak(utteranceID: utterance, text: "The deployment finished.", kind: .final)

    let creates = mock.sentObjects(ofType: "response.create")
    #expect(creates.count == 1)
    let response = try #require(creates.first?["response"] as? [String: Any])
    // S2 check 7 shape: out-of-band, explicit input, per-response tools disabled.
    #expect(response["conversation"] as? String == "none")
    #expect((response["tools"] as? [Any])?.isEmpty == true)
    #expect((response["modalities"] as? [Any]) == nil) // session-level only on this dialect
    let input = try #require(response["input"] as? [[String: Any]])
    let inputItem = try #require(input.first?["content"] as? [[String: Any]])
    #expect(inputItem.first?["text"] as? String == "Announcement to speak: The deployment finished.")
    #expect((response["instructions"] as? String)?.contains("verbatim") == true)

    #expect(events.all.contains(.agentSpeechStarted(utteranceID: utterance, kind: .final)))
    #expect(events.all.contains(.agentSpeechDelta(utteranceID: utterance, text: "The deployment finished.")))
    #expect(events.all.contains(.agentSpeechEnded(utteranceID: utterance)))
}

// MARK: - Barge-in truncation

@Test func truncateSendsCancelThenExactPlayedMsTruncate() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    mock.whenSent("response.create") { _, _ in
        [
            frame("response.created", ["response": ["id": "resp_c", "status": "in_progress"]]),
            audioDelta(responseID: "resp_c", itemID: "item_c", pcmBytes: 9_600), // 200 ms
        ]
        // No response.done: the response stays in flight, like a mid-utterance barge-in.
    }
    let events = EventLog()
    let frames = AudioFrameLog()
    let provider = makeProvider(transports: [mock], events: events, audio: frames)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard([])
    )
    try await provider.sendUserSpeech(utteranceID: UtteranceID("u1"), transcript: "Keep counting.")
    // The audio item (id + content index) is learned from the first pumped
    // audio delta — wait until the pump has processed it before truncating.
    #expect(await waitUntil { !frames.all.isEmpty })

    await provider.updatePlayedMilliseconds(utteranceID: UtteranceID("u1"), playedMilliseconds: 1234)
    try await provider.truncate(utteranceID: UtteranceID("u1"))

    let sent = mock.sentObjects
    #expect(sent.count == 6) // update, board, user item, response.create, cancel, truncate
    #expect(sent[4]["type"] as? String == "response.cancel")
    let truncate = sent[5]
    #expect(truncate["type"] as? String == "conversation.item.truncate")
    #expect(truncate["item_id"] as? String == "item_c")
    #expect(truncate["content_index"] as? Int == 0)
    // Exact played position from the playback side — not the received estimate.
    #expect(truncate["audio_end_ms"] as? Int == 1234)
}

@Test func truncateFallsBackToReceivedAudioEstimate() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    mock.whenSent("response.create") { _, _ in
        [
            frame("response.created", ["response": ["id": "resp_c", "status": "in_progress"]]),
            audioDelta(responseID: "resp_c", itemID: "item_c", pcmBytes: 9_600), // 200 ms
        ]
    }
    let events = EventLog()
    let frames = AudioFrameLog()
    let provider = makeProvider(transports: [mock], events: events, audio: frames)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard([])
    )
    try await provider.sendUserSpeech(utteranceID: UtteranceID("u1"), transcript: "Keep counting.")
    // The audio item is learned from the first pumped audio delta — wait
    // until the pump has processed it before truncating.
    #expect(await waitUntil { !frames.all.isEmpty })

    // No played-ms report: the received-bytes estimate is used (24 kHz PCM16).
    try await provider.truncate(utteranceID: UtteranceID("u1"))
    let truncate = mock.sentObjects.last!
    #expect(truncate["type"] as? String == "conversation.item.truncate")
    #expect(truncate["audio_end_ms"] as? Int == 200)
}

@Test func truncateWithNothingInFlightSkipsCancel() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    mock.whenSent("response.create") { _, _ in
        [
            frame("response.created", ["response": ["id": "resp_c", "status": "in_progress"]]),
            audioDelta(responseID: "resp_c", itemID: "item_c", pcmBytes: 4_800),
            frame("response.done", ["response": ["id": "resp_c", "status": "completed", "output": []]]),
        ]
    }
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard([])
    )
    try await provider.sendUserSpeech(utteranceID: UtteranceID("u1"), transcript: "Count to ten.")

    // Wait until the response is fully finished before truncating.
    #expect(await waitUntil { events.all.contains(.agentSpeechEnded(utteranceID: UtteranceID("u1"))) })

    // The response already finished; a cancel would only draw the benign
    // response_cancel_not_active soft error, so only the truncate is sent.
    try await provider.truncate(utteranceID: UtteranceID("u1"))
    let sent = mock.sentObjects
    #expect(sent.last?["type"] as? String == "conversation.item.truncate")
    #expect(sent.filter { $0["type"] as? String == "response.cancel" }.isEmpty)
}

// MARK: - Unspoken item deletion

@Test func deleteUnspokenItemAwaitsAckAndClearsMapping() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    let ackedUserItemID = LockedBox<String?>(nil)
    mock.whenSent("conversation.item.create") { sent, nth in
        let item = (sent["item"] as? [String: Any]) ?? [:]
        switch item["role"] as? String {
        case "system":
            return [boardItemAck(itemID: "item_board")]
        case "user":
            let id = "item_user_\(nth)"
            ackedUserItemID.set(id)
            return [userItemAck(itemID: id)]
        default:
            return []
        }
    }
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard([])
    )
    try await provider.sendUserSpeech(utteranceID: UtteranceID("u1"), transcript: "Scratch note.")

    try await provider.deleteUnspokenItem(utteranceID: UtteranceID("u1"))
    let deletes = mock.sentObjects(ofType: "conversation.item.delete")
    #expect(deletes.count == 1)
    #expect(deletes.first?["item_id"] as? String == ackedUserItemID.get)

    // The mapping is gone: a second delete has nothing to delete.
    do {
        try await provider.deleteUnspokenItem(utteranceID: UtteranceID("u1"))
        Issue.record("second delete should have thrown")
    } catch let error as OpenAIRealtimeProviderError {
        guard case .noItemForUtterance = error else {
            Issue.record("unexpected error: \(error)")
            return
        }
    }
}

// MARK: - Soft errors (S2 check 6)

@Test func benignSoftErrorsLeaveConnectionUsable() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard([])
    )

    // All three S2-observed benign codes, pushed live onto the connection.
    mock.pushServer(benignError("response_cancel_not_active"))
    mock.pushServer(benignError("conversation_already_has_active_response"))
    mock.pushServer(benignError("input_audio_buffer_commit_empty"))
    #expect(await waitUntil { await provider.benignSoftErrorsObserved.count == 3 })

    // The connection stayed usable: the announcement after the soft errors
    // completes normally.
    try await provider.speak(utteranceID: UtteranceID("a1"), text: "Still here.", kind: .liveness)

    let errorEvents = events.all.filter { if case .error = $0 { return true }; return false }
    #expect(errorEvents.isEmpty)
    let observed = await provider.benignSoftErrorsObserved
    #expect(Set(observed) == [
        "response_cancel_not_active",
        "conversation_already_has_active_response",
        "input_audio_buffer_commit_empty",
    ])
    #expect(events.all.contains(.agentSpeechEnded(utteranceID: UtteranceID("a1"))))
}

@Test func speakRejectedByBenignSoftErrorStaysRecoverable() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    mock.whenSent("response.create") { _, nth in
        if nth == 1 {
            // The first response.create draws the benign active-response rejection.
            return [frame("error", ["error": ["type": "invalid_request_error", "code": "conversation_already_has_active_response", "message": "synthetic race"]])]
        }
        return responseLifecycle(responseID: "resp_r", itemID: "item_r", transcript: ["Second try."])
    }
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard([])
    )

    do {
        try await provider.speak(utteranceID: UtteranceID("a1"), text: "First try.", kind: .milestone)
        Issue.record("speak should have thrown")
    } catch let error as OpenAIRealtimeProviderError {
        guard case .responseCreateRejected(let code) = error else {
            Issue.record("unexpected error: \(error)")
            return
        }
        #expect(code == "conversation_already_has_active_response")
    }

    // The connection is still usable: the retry completes.
    try await provider.speak(utteranceID: UtteranceID("a2"), text: "Second try.", kind: .milestone)
    #expect(events.all.contains(.agentSpeechEnded(utteranceID: UtteranceID("a2"))))
}

@Test func fatalProviderErrorDisconnects() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard([])
    )

    mock.pushServer(frame("error", ["error": ["type": "rate_limit_error", "code": "rate_limit", "message": "quota exceeded"]]))
    #expect(await waitUntil {
        events.all.contains { if case .disconnected = $0 { return true }; return false }
    })
    #expect(events.all.contains { if case .error = $0 { return true }; return false })

    // The session is dead: further calls fail fast instead of hanging.
    do {
        try await provider.speak(utteranceID: UtteranceID("a1"), text: "Hello.", kind: .smallTalk)
        Issue.record("speak after fatal error should have thrown")
    } catch is OpenAIRealtimeProviderError {
        // Expected: not-started.
    }
}

@Test func unknownErrorIsEmittedButConnectionStays() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard([])
    )

    mock.pushServer(frame("error", ["error": ["type": "server_error", "code": "weird_code", "message": "synthetic unknown error"]]))
    #expect(await waitUntil {
        events.all.contains { if case .error = $0 { return true }; return false }
    })

    try await provider.speak(utteranceID: UtteranceID("a1"), text: "Fine.", kind: .smallTalk)

    let errorEvents = events.all.filter { if case .error = $0 { return true }; return false }
    #expect(errorEvents.count == 1)
    #expect(events.all.contains(.agentSpeechEnded(utteranceID: UtteranceID("a1"))))
    let disconnected = events.all.filter { if case .disconnected = $0 { return true }; return false }
    #expect(disconnected.isEmpty)
}

// MARK: - Out-of-band Digester (S2 check 7)

@Test func digesterReturnsTranscriptWithoutPollutingConversation() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    mock.whenSent("response.create") { _, _ in
        responseLifecycle(responseID: "resp_d", itemID: "item_d", transcript: ["Deploy ", "done."])
    }
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard(["Deploy the widget"])
    )

    let message = TranscriptMessage(
        id: MessageID("m1"),
        seq: 1,
        role: .assistant,
        text: "The deployment finished with all checks green.",
        at: Timestamp.zero
    )
    let speech = await provider.speechText(for: message, board: makeBoard(["Deploy the widget"]))
    #expect(speech == "Deploy done.")

    // Out-of-band shape: conversation "none", tools disabled, explicit input.
    let creates = mock.sentObjects(ofType: "response.create")
    #expect(creates.count == 1)
    let response = try #require(creates.first?["response"] as? [String: Any])
    #expect(response["conversation"] as? String == "none")
    #expect((response["tools"] as? [Any])?.isEmpty == true)
    let input = try #require(response["input"] as? [[String: Any]])
    let inputItem = try #require(input.first?["content"] as? [[String: Any]])
    let inputText = try #require(inputItem.first?["text"] as? String)
    #expect(inputText.contains("The deployment finished with all checks green."))
    #expect(inputText.contains("Deploy the widget"))

    // The digest is foreground-internal: no agent speech events, no tool calls.
    #expect(events.all.filter { event in
        switch event {
        case .agentSpeechStarted, .agentSpeechDelta, .agentSpeechEnded, .toolCall, .toolResult: return true
        default: return false
        }
    }.isEmpty)
}

@Test func digesterFallsBackWithoutSession() async {
    let mock = MockRealtimeTransport()
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)

    let message = TranscriptMessage(
        id: MessageID("m1"),
        seq: 1,
        role: .assistant,
        text: "The deployment finished with all checks green. Second sentence follows here.",
        at: Timestamp.zero
    )
    let speech = await provider.speechText(for: message, board: makeBoard([]))
    #expect(!speech.isEmpty)
    #expect(speech.contains("The deployment finished"))
}

// MARK: - Large frames

@Test func oversizedFrameDeliversFullAudio() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    // > 1 MiB single frame: ~1.07 MiB of base64 text (800_000 PCM bytes).
    let pcmBytes = 800_000
    let bigFrame = audioDelta(responseID: "resp_big", itemID: "item_big", pcmBytes: pcmBytes)
    #expect(bigFrame.utf8.count > 1_048_576)
    mock.whenSent("response.create") { _, _ in
        [
            frame("response.created", ["response": ["id": "resp_big", "status": "in_progress"]]),
            bigFrame,
            frame("response.done", ["response": ["id": "resp_big", "status": "completed", "output": []]]),
        ]
    }
    let events = EventLog()
    let audio = AudioFrameLog()
    let provider = makeProvider(transports: [mock], events: events, audio: audio)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard([])
    )

    try await provider.speak(utteranceID: UtteranceID("a1"), text: "Big frame.", kind: .final)

    #expect(audio.all.count == 1)
    #expect(audio.all.first?.pcm16.count == pcmBytes)
    #expect(audio.all.first?.utteranceID == UtteranceID("a1"))
    #expect(events.all.contains(.agentSpeechEnded(utteranceID: UtteranceID("a1"))))
}

@Test func transportMaximumMessageSizeCoversMultiMiBFrames() {
    #expect(URLSessionRealtimeTransport.maximumMessageSize >= 8 * 1_048_576)
}

// MARK: - Rollover (A2: 55-minute trigger, 60-minute hard limit)

@Test func rolloverTimingMath() {
    let segmentStart = Timestamp(millisecondsSinceEpoch: 0)
    #expect(RealtimeRollover.triggerAfterMilliseconds == 55 * 60_000)
    #expect(RealtimeRollover.hardLimitMilliseconds == 60 * 60_000)
    #expect(!RealtimeRollover.shouldTriggerRollover(
        segmentStartedAt: segmentStart,
        now: segmentStart.adding(RealtimeRollover.triggerAfterMilliseconds - 1)
    ))
    #expect(RealtimeRollover.shouldTriggerRollover(
        segmentStartedAt: segmentStart,
        now: segmentStart.adding(RealtimeRollover.triggerAfterMilliseconds)
    ))
}

@Test func rolloverClosesOldTransportAndReusesStartPath() async throws {
    let first = MockRealtimeTransport()
    let second = MockRealtimeTransport()
    scriptStandardServer(first, sessionID: "sess_1")
    scriptStandardServer(second, sessionID: "sess_2")
    let events = EventLog()
    let provider = makeProvider(transports: [first, second], events: events)

    try await provider.start(
        sessionID: SessionID("sess_1"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard(["First board task"])
    )
    #expect(first.connectCount == 1)
    #expect(first.sentObjects(ofType: "session.update").count == 1)

    // Seamless rollover: the same unified start path with a new segment id and
    // a rebuilt catch-up board (A2).
    try await provider.start(
        sessionID: SessionID("sess_1"),
        segmentID: SegmentID("seg_2"),
        board: makeBoard(["Second board task"])
    )

    #expect(first.closeCount == 1)
    #expect(second.connectCount == 1)
    #expect(second.sentObjects(ofType: "session.update").count == 1)
    let boardItems = second.sentObjects(ofType: "conversation.item.create")
    #expect(boardItems.count == 1)
    let item = try #require(boardItems.first?["item"] as? [String: Any])
    let content = try #require(item["content"] as? [[String: Any]])
    #expect(content.first?["text"] as? String == OpenAIRealtimeProvider.boardContextText(makeBoard(["Second board task"])))

    // Two clean connects, no spurious disconnect events from the rollover.
    let connected = events.all.filter { if case .connected = $0 { return true }; return false }
    #expect(connected.count == 2)
    let disconnected = events.all.filter { if case .disconnected = $0 { return true }; return false }
    #expect(disconnected.isEmpty)
}

// MARK: - Stop

@Test func stopClosesTransportWithoutDisconnectEvent() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard([])
    )

    await provider.stop()
    #expect(mock.closeCount == 1)
    let disconnected = events.all.filter { if case .disconnected = $0 { return true }; return false }
    #expect(disconnected.isEmpty)

    do {
        try await provider.speak(utteranceID: UtteranceID("a1"), text: "Hello.", kind: .smallTalk)
        Issue.record("speak after stop should have thrown")
    } catch is OpenAIRealtimeProviderError {
        // Expected.
    }
}


// MARK: - Spoken audio input + typed-as-speech input (M7 audio path)

@Test func sendUserAudioAppendsCommitsAndCreatesAttributedResponse() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    mock.whenSent("input_audio_buffer.append") { _, _ in [] }
    mock.whenSent("input_audio_buffer.commit") { _, _ in
        [frame("input_audio_buffer.committed")]
    }
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard(["Deploy the widget"])
    )

    let pcm = Data([0x01, 0x02, 0x03, 0x04])
    let utteranceID = try await provider.sendUserAudio(pcm)

    #expect(utteranceID.rawValue.hasPrefix("spoken_"))
    // Wire shape: one append carrying the base64 PCM, one commit, one
    // attributed response.create (client arbitration).
    let append = try #require(mock.sentObjects(ofType: "input_audio_buffer.append").first)
    #expect(append["audio"] as? String == pcm.base64EncodedString())
    #expect(mock.sentObjects(ofType: "input_audio_buffer.commit").count == 1)
    #expect(mock.sentObjects(ofType: "response.create").count == 1)

    // The utterance flowed as speech: finalized for the coordinator, then the
    // attributed reply's start/end triplet (I15 + A3).
    #expect(events.all.contains(.userSpeechFinal(utteranceID: utteranceID, transcript: "")))
    #expect(events.all.contains(.agentSpeechStarted(utteranceID: utteranceID, kind: .smallTalk)))
    #expect(events.all.contains(.agentSpeechEnded(utteranceID: utteranceID)))
}

@Test func sendUserAudioRejectsEmptyPCM() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard([])
    )

    await #expect(throws: OpenAIRealtimeProviderError.self) {
        try await provider.sendUserAudio(Data())
    }
    #expect(mock.sentObjects(ofType: "input_audio_buffer.append").isEmpty)
}

@Test func submitTypedUtteranceRunsTheUserItemPath() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard([])
    )

    let utteranceID = try await provider.submitTypedUtterance("Hello there")

    #expect(utteranceID.rawValue.hasPrefix("typed_"))
    #expect(events.all.contains(.userSpeechFinal(utteranceID: utteranceID, transcript: "Hello there")))
    // The typed text became a user conversation item and the attributed reply
    // was created (the exact `sendUserSpeech` wire shape).
    let userItem = try #require(mock.sentObjects(ofType: "conversation.item.create").first { object in
        ((object["item"] as? [String: Any])?["role"] as? String) == "user"
    })
    let content = try #require(
        ((userItem["item"] as? [String: Any])?["content"] as? [[String: Any]])?.first
    )
    #expect(content["text"] as? String == "Hello there")
    #expect(mock.sentObjects(ofType: "response.create").count == 1)
    #expect(events.all.contains(.agentSpeechEnded(utteranceID: utteranceID)))
}


// MARK: - turnFinished: exactly one terminal event per turn (issue #34)

@Test func sendUserAudioEmitsTurnFinishedSpokeTrueOnSuccess() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    mock.whenSent("input_audio_buffer.append") { _, _ in [] }
    mock.whenSent("input_audio_buffer.commit") { _, _ in
        [frame("input_audio_buffer.committed")]
    }
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard(["Deploy the widget"])
    )

    let utteranceID = try await provider.sendUserAudio(Data([0x01, 0x02]))
    let finished = events.all.filter { if case .turnFinished = $0 { return true }; return false }
    #expect(finished == [.turnFinished(utteranceID: utteranceID, spoke: true)])
}

@Test func sendUserAudioEmitsTurnFinishedSpokeFalseWhenTheTurnDiesEarly() async throws {
    let mock = MockRealtimeTransport()
    scriptStandardServer(mock)
    mock.whenSent("input_audio_buffer.append") { _, _ in [] }
    // The commit is never acknowledged: the turn times out before any
    // response (and before any agent speech) exists.
    mock.whenSent("input_audio_buffer.commit") { _, _ in [] }
    let events = EventLog()
    let provider = makeProvider(transports: [mock], events: events)
    try await provider.start(
        sessionID: SessionID("sess_alpha"),
        segmentID: SegmentID("seg_1"),
        board: makeBoard(["Deploy the widget"])
    )

    await #expect(throws: OpenAIRealtimeProviderError.self) {
        _ = try await provider.sendUserAudio(Data([0x01, 0x02]))
    }
    let finished = events.all.filter { if case .turnFinished = $0 { return true }; return false }
    #expect(finished == [.turnFinished(utteranceID: UtteranceID("spoken_1"), spoke: false)])
}


// MARK: - Turn cancellation (issue #34 A2)

/// One cancellable turn task per provider (issue #34, the F1 realtime
/// engine): a press's `cancelCurrentTurn` cancels the in-flight turn task and
/// asks the server to cancel the turn's response, and `turnFinished` is
/// emitted exactly once. Truncating the in-flight turn's id cancels it too.
@Suite(.serialized) struct F1TurnCancellationTests {

    @Test func cancelCurrentTurnCancelsTheResponseAndEmitsTurnFinishedOnce() async throws {
        let mock = MockRealtimeTransport()
        scriptStandardServer(mock)
        mock.whenSent("input_audio_buffer.append") { _, _ in [] }
        mock.whenSent("input_audio_buffer.commit") { _, _ in
            [frame("input_audio_buffer.committed")]
        }
        // The response starts but never completes on its own: the turn parks
        // in awaitDone.
        mock.whenSent("response.create") { _, _ in
            [frame("response.created", ["response": ["id": "resp_auto", "status": "in_progress"]])]
        }
        // The server ends the response when asked to cancel — exactly what a
        // real endpoint does for `response.cancel`.
        mock.whenSent("response.cancel") { _, _ in
            [frame("response.done", [
                "response": ["id": "resp_auto", "status": "cancelled", "output": [["type": "message"]]],
            ])]
        }
        let events = EventLog()
        let provider = makeProvider(transports: [mock], events: events)
        try await provider.start(
            sessionID: SessionID("sess_alpha"),
            segmentID: SegmentID("seg_1"),
            board: makeBoard(["Deploy the widget"])
        )

        let turn = Task { try? await provider.sendUserAudio(Data([0x01, 0x02, 0x03, 0x04])) }
        // The response is in flight AND attributed: `agentSpeechStarted` is
        // emitted by the pump when `response.created` is processed, so at
        // this point the provider knows the turn's response id and it is the
        // active one — the cancel provably has a response to cancel (the
        // wire-shape assertion below depends on it).
        let inFlight = await waitUntil(timeout: 5) {
            events.all.contains(.agentSpeechStarted(utteranceID: UtteranceID("spoken_1"), kind: .smallTalk))
        }
        #expect(inFlight)

        await provider.cancelCurrentTurn()
        _ = await turn.value

        // The server was asked to cancel the turn's response, and the turn
        // ended with exactly one terminal event (spoke: the response had
        // started streaming before the cancel — F1's `spoke` semantics).
        #expect(mock.sentObjects(ofType: "response.cancel").count == 1)
        let finished = events.all.filter { if case .turnFinished = $0 { return true }; return false }
        #expect(finished == [.turnFinished(utteranceID: UtteranceID("spoken_1"), spoke: true)])
    }

    @Test func truncateOfTheInFlightTurnCancelsIt() async throws {
        let mock = MockRealtimeTransport()
        scriptStandardServer(mock)
        mock.whenSent("input_audio_buffer.append") { _, _ in [] }
        mock.whenSent("input_audio_buffer.commit") { _, _ in
            [frame("input_audio_buffer.committed")]
        }
        mock.whenSent("response.create") { _, _ in
            [frame("response.created", ["response": ["id": "resp_auto", "status": "in_progress"]])]
        }
        mock.whenSent("response.cancel") { _, _ in
            [frame("response.done", [
                "response": ["id": "resp_auto", "status": "cancelled", "output": [["type": "message"]]],
            ])]
        }
        let events = EventLog()
        let provider = makeProvider(transports: [mock], events: events)
        try await provider.start(
            sessionID: SessionID("sess_alpha"),
            segmentID: SegmentID("seg_1"),
            board: makeBoard([])
        )

        let turn = Task { try? await provider.sendUserAudio(Data([0x01, 0x02, 0x03, 0x04])) }
        // The response is in flight AND attributed (see the cancel test):
        // the truncate provably has an active response to cancel — exactly
        // once (no duplicate `response.cancel`, review nit 4).
        let inFlight = await waitUntil(timeout: 5) {
            events.all.contains(.agentSpeechStarted(utteranceID: UtteranceID("spoken_1"), kind: .smallTalk))
        }
        #expect(inFlight)

        try await provider.truncate(utteranceID: UtteranceID("spoken_1"))
        _ = await turn.value
        #expect(mock.sentObjects(ofType: "response.cancel").count == 1)

        let finished = events.all.filter { if case .turnFinished = $0 { return true }; return false }
        #expect(finished == [.turnFinished(utteranceID: UtteranceID("spoken_1"), spoke: true)])
    }
}
