import Testing
import Foundation

import CallCore
import DaemonKit
import DaemonTestSupport

// MARK: - Integration helpers

/// Collects `WorkerEvent`s from one client's event stream for assertions.
private actor EventLog {
    private var events: [WorkerEvent] = []

    func add(_ event: WorkerEvent) { events.append(event) }

    func all() -> [WorkerEvent] { events }

    func waitFor(timeout: TimeInterval, _ predicate: @Sendable ([WorkerEvent]) -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate(events) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return predicate(events)
    }
}

/// Subscribes to the client's event stream before any traffic, so nothing emitted
/// later can be missed. The extra actor turn guarantees the sink registration (queued
/// while the stream was built) has run before the caller proceeds.
private func subscribe(_ client: DaemonClient) async -> EventLog {
    let log = EventLog()
    let stream = await client.events()
    _ = await client.helloInfo()
    Task { for await event in stream { await log.add(event) } }
    return log
}

/// Tight timeouts and a fast reconnect backoff: failures surface in seconds, not
/// minutes, and the reconnect test reconnects almost immediately.
private func fastConfiguration(path: String) -> DaemonClient.Configuration {
    var configuration = DaemonClient.Configuration(socket: .path(path))
    configuration.helloTimeout = 3
    configuration.commandTimeout = 3
    configuration.snapshotTimeout = 3
    configuration.reconnectInitialDelay = 0.05
    configuration.reconnectMultiplier = 2
    configuration.reconnectMaxDelay = 0.2
    return configuration
}

/// Polls an async condition until it holds or the timeout elapses.
@discardableResult
private func waitUntil(
    timeout: TimeInterval = 5,
    _ condition: @escaping @Sendable () async -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// Texts of all transcript messages in the log, in order.
private func transcriptTexts(_ events: [WorkerEvent]) -> [String] {
    events.compactMap { event in
        guard case .transcriptAppended(let message) = event else { return nil }
        return message.text
    }
}

/// The standard attach script: success plus a snapshot end frame. `lastSequence`
/// seeds the client's dedup cursor.
private func attachScript(
    _ command: FakeDaemonServer.ReceivedCommand,
    _ client: FakeDaemonServer.Client,
    lastSequence: Int
) {
    client.respond(to: command, success: true)
    client.send(["type": "session_snapshot_begin", "activeSessionId": "session-alpha"])
    client.send(["type": "session_snapshot_end", "activeSessionId": "session-alpha", "lastEventSequence": lastSequence])
}

// MARK: - Handshake

@Test func clientConnectsAfterSlowHello() async throws {
    let server = try FakeDaemonServer.start(helloDelay: 0.3)
    defer { server.stop() }

    let client = DaemonClient(clientId: "test:slow-hello", configuration: fastConfiguration(path: server.path))
    let log = await subscribe(client)

    try await client.connect()

    let hello = await client.helloInfo()
    #expect(hello?.protocolName == "prime-agent.daemon")
    #expect(hello?.protocolVersion == 7)
    #expect(hello?.serverCapabilities.contains("chunked_snapshot") == true)

    let connected = await log.waitFor(timeout: 2) { $0.contains(.connected) }
    #expect(connected)

    await client.disconnect()
}

@Test func connectRejectsWrongProtocolVersion() async throws {
    let wrongHello: JSONDictionary = [
        "type": "daemon_hello",
        "protocol": ["name": "prime-agent.daemon", "version": 5],
    ]
    let server = try FakeDaemonServer.start(helloOverride: wrongHello)
    defer { server.stop() }

    let client = DaemonClient(clientId: "test:wrong-protocol", configuration: fastConfiguration(path: server.path))
    _ = await subscribe(client)

    do {
        try await client.connect()
        Issue.record("connect() should reject a v5 daemon")
    } catch let error as DaemonError {
        guard case .protocolMismatch = error else {
            Issue.record("unexpected error: \(error)")
            return
        }
    }

    await client.disconnect()
}

// MARK: - Timeout bounds (PR #21 review: waits must fail fast, not hang)

@Test func missingHelloTimesOutConnectWithinTheBound() async throws {
    // A daemon that accepts the socket but never sends daemon_hello: connect()
    // must throw helloTimeout within the configured bound (previously the wait
    // hung forever because a cancelled continuation never resumed).
    let server = try FakeDaemonServer.start(silentHello: true)
    defer { server.stop() }

    var configuration = fastConfiguration(path: server.path)
    configuration.helloTimeout = 0.5
    let client = DaemonClient(clientId: "test:hello-timeout", configuration: configuration)
    _ = await subscribe(client)

    let started = Date()
    do {
        try await client.connect()
        Issue.record("connect() should time out without daemon_hello")
    } catch let error as DaemonError {
        #expect(error == .helloTimeout)
    }
    let elapsed = Date().timeIntervalSince(started)
    // This bound guards against a HANG (the old bug: a cancelled continuation
    // never resumed), not timer precision: the CI pool's parallel test load
    // can delay the 0.5 s timeout well past itself, so the margin is generous.
    #expect(elapsed < 5.0, "connect() took \(elapsed)s to time out; the bound is 0.5s")

    await client.disconnect()
}

@Test func silentDaemonTimesOutCommandsWithinTheBound() async throws {
    // A connected daemon that never answers a command: sendCommand must throw
    // responseTimeout within the configured bound.
    let server = try FakeDaemonServer.start()
    defer { server.stop() }
    // Handshake arrives, but every command is swallowed.
    server.onCommand = { _, _ in }

    let client = DaemonClient(clientId: "test:command-timeout", configuration: fastConfiguration(path: server.path))
    _ = await subscribe(client)
    try await client.connect()

    let started = Date()
    do {
        _ = try await client.sendCommand("list", timeout: 0.5)
        Issue.record("sendCommand should time out against a silent daemon")
    } catch let error as DaemonError {
        #expect(error == DaemonError.responseTimeout("list", 0.5))
    }
    let elapsed = Date().timeIntervalSince(started)
    #expect(elapsed < 1.5, "sendCommand took \(elapsed)s to time out; the bound is 0.5s")

    await client.disconnect()
}

// MARK: - Framing (arbitrary chunk splits, >1 MiB frames, multi-frame reads)

@Test func largeFrameSurvivesArbitraryChunkSplits() async throws {
    let server = try FakeDaemonServer.start()
    defer { server.stop() }

    let client = DaemonClient(clientId: "test:large-frame", configuration: fastConfiguration(path: server.path))
    let log = await subscribe(client)
    try await client.connect()
    guard let peer = server.latestClient() else {
        Issue.record("server has no client")
        return
    }

    // A ~1.2 MiB assistant message, delivered in 64 KiB writes with pauses: each
    // piece lands mid-line, so the client's line buffer reassembles the frame from
    // dozens of arbitrary partial chunks.
    let bigText = String(repeating: "LARGE-FRAME-PAYLOAD ", count: 60_000)
    let frame = FakeDaemonServer.sessionEvent(
        activeSessionId: "session-alpha",
        sequence: 1,
        event: FakeDaemonServer.messageEnd(message: FakeDaemonServer.assistantMessage(bigText))
    )
    peer.sendChunked(frame, chunkSize: 1 << 16, chunkPause: 0.002)

    let delivered = await log.waitFor(timeout: 15) { events in
        transcriptTexts(events).contains(bigText)
    }
    #expect(delivered)

    await client.disconnect()
}

@Test func multipleFramesInOneWriteAreAllDelivered() async throws {
    let server = try FakeDaemonServer.start()
    defer { server.stop() }

    let client = DaemonClient(clientId: "test:multi-frame", configuration: fastConfiguration(path: server.path))
    let log = await subscribe(client)
    try await client.connect()
    guard let peer = server.latestClient() else {
        Issue.record("server has no client")
        return
    }

    // Two frames in a single write, plus a third split across two writes.
    let one = JSONText.compact(FakeDaemonServer.sessionEvent(
        activeSessionId: "session-alpha", sequence: 1,
        event: FakeDaemonServer.messageEnd(message: FakeDaemonServer.userMessage("FIRST"))
    ))
    let two = JSONText.compact(FakeDaemonServer.sessionEvent(
        activeSessionId: "session-alpha", sequence: 2,
        event: FakeDaemonServer.messageEnd(message: FakeDaemonServer.assistantMessage("SECOND"))
    ))
    peer.sendRaw(one + "\n" + two + "\n")

    let third = JSONText.compact(FakeDaemonServer.sessionEvent(
        activeSessionId: "session-alpha", sequence: 3,
        event: FakeDaemonServer.messageEnd(message: FakeDaemonServer.assistantMessage("THIRD"))
    )) + "\n"
    let bytes = Array(third.utf8)
    peer.sendRaw(String(decoding: bytes[0..<bytes.count / 2], as: UTF8.self))
    try await Task.sleep(for: .milliseconds(20))
    peer.sendRaw(String(decoding: bytes[(bytes.count / 2)...], as: UTF8.self))

    let delivered = await log.waitFor(timeout: 5) { events in
        transcriptTexts(events) == ["FIRST", "SECOND", "THIRD"]
    }
    #expect(delivered)

    await client.disconnect()
}

// MARK: - Stop = abort_and_clear_queue + resume_queue (verified S1)

@Test func stopSendsAbortAndClearQueueThenResumeQueue() async throws {
    let server = try FakeDaemonServer.start()
    defer { server.stop() }

    server.onCommand = { command, client in
        switch command.type {
        case "attach":
            attachScript(command, client, lastSequence: 0)
        case "abort_and_clear_queue":
            // S1: the purged queue is echoed in the response data.
            client.respond(to: command, success: true, data: ["followUp": ["A queued follow-up."], "steering": []])
        case "resume_queue":
            // S1 nuance: resume_queue on an empty queue answers success:false yet
            // still restores admission — stop() must tolerate it.
            client.respond(to: command, success: false, error: "Queue is empty")
        default:
            client.respond(to: command, success: true)
        }
    }

    let client = DaemonClient(clientId: "test:stop", configuration: fastConfiguration(path: server.path))
    _ = await subscribe(client)
    try await client.connect()
    _ = try await client.attach(to: "session-alpha")

    try await client.send(.abort)

    let ordered = await waitUntil {
        let verbs = server.received()
            .filter { ["abort_and_clear_queue", "resume_queue"].contains($0.type) }
            .map(\.type)
        return verbs == ["abort_and_clear_queue", "resume_queue"]
    }
    #expect(ordered)

    await client.disconnect()
}

// MARK: - Steer

@Test func steerSendsMessageAndMapsQueueDepth() async throws {
    let server = try FakeDaemonServer.start()
    defer { server.stop() }

    server.onCommand = { command, client in
        switch command.type {
        case "attach":
            attachScript(command, client, lastSequence: 0)
        case "steer":
            // S1: instant ack, data {"queued": true}; the queue window arrives as a
            // session_action_update event.
            client.respond(to: command, success: true, data: ["queued": true])
            client.send(FakeDaemonServer.sessionEvent(
                activeSessionId: "session-alpha",
                sequence: 1,
                event: FakeDaemonServer.actionUpdate(
                    queuedCount: 1,
                    activeLabel: "Steering update: include the word PINEAPPLE."
                )
            ))
        default:
            client.respond(to: command, success: true)
        }
    }

    let client = DaemonClient(clientId: "test:steer", configuration: fastConfiguration(path: server.path))
    let log = await subscribe(client)
    try await client.connect()
    _ = try await client.attach(to: "session-alpha")

    _ = try await client.steer("Steering update: include the word PINEAPPLE.")

    let steerCommand = server.received().first { $0.type == "steer" }
    #expect(steerCommand?.command["message"] as? String == "Steering update: include the word PINEAPPLE.")
    #expect(steerCommand?.command["activeSessionId"] as? String == "session-alpha")

    let queueDepth = await log.waitFor(timeout: 3) { $0.contains(.queueDepth(depth: 1)) }
    #expect(queueDepth)

    await client.disconnect()
}

// MARK: - Prompt with hidden customMessage; hidden echoes stay invisible

@Test func promptCarriesHiddenCustomMessageAndFiltersHiddenEchoes() async throws {
    let server = try FakeDaemonServer.start()
    defer { server.stop() }

    let hidden = DaemonClient.HiddenCustomMessage(
        customType: "prime_call_test_marker",
        content: "Probe marker: the secret word is BRAVO."
    )

    server.onCommand = { command, client in
        switch command.type {
        case "attach":
            attachScript(command, client, lastSequence: 0)
        case "prompt":
            client.respond(to: command, success: true)
            // Echo the injected hidden custom message, the visible user message, and
            // the assistant reply — the client must surface only the visible two.
            client.send(FakeDaemonServer.sessionEvent(
                activeSessionId: "session-alpha", sequence: 1,
                event: FakeDaemonServer.messageEnd(message: FakeDaemonServer.hiddenCustomMessage(
                    customType: "prime_call_test_marker",
                    content: "Probe marker: the secret word is BRAVO."
                ))
            ))
            client.send(FakeDaemonServer.sessionEvent(
                activeSessionId: "session-alpha", sequence: 2,
                event: FakeDaemonServer.messageEnd(message: FakeDaemonServer.userMessage("What is the secret word?"))
            ))
            client.send(FakeDaemonServer.sessionEvent(
                activeSessionId: "session-alpha", sequence: 3,
                event: FakeDaemonServer.messageEnd(message: FakeDaemonServer.assistantMessage("BRAVO"))
            ))
        default:
            client.respond(to: command, success: true)
        }
    }

    let client = DaemonClient(clientId: "test:hidden-context", configuration: fastConfiguration(path: server.path))
    let log = await subscribe(client)
    try await client.connect()
    _ = try await client.attach(to: "session-alpha")

    _ = try await client.prompt("What is the secret word?", hiddenContext: hidden)

    // The customMessage rides in the prompt envelope with display:false and a u64
    // epoch-milliseconds timestamp.
    let promptCommand = server.received().first { $0.type == "prompt" }
    let custom = promptCommand?.command["customMessage"] as? JSONDictionary
    #expect(custom != nil)
    #expect(custom?["display"] as? Bool == false)
    #expect(custom?["customType"] as? String == "prime_call_test_marker")
    #expect(custom?["timestamp"] is Int)

    let filtered = await log.waitFor(timeout: 3) { events in
        let texts = transcriptTexts(events)
        return texts.contains("What is the secret word?")
            && texts.contains("BRAVO")
            && !texts.contains { $0.contains("BRAVO marker") || $0.contains("Probe marker") }
    }
    #expect(filtered)

    await client.disconnect()
}

@Test func appendCustomMessageRidesInMessageField() async throws {
    let server = try FakeDaemonServer.start()
    defer { server.stop() }

    server.onCommand = { command, client in
        switch command.type {
        case "attach":
            attachScript(command, client, lastSequence: 0)
        default:
            client.respond(to: command, success: true)
        }
    }

    let client = DaemonClient(clientId: "test:append-custom", configuration: fastConfiguration(path: server.path))
    _ = await subscribe(client)
    try await client.connect()
    _ = try await client.attach(to: "session-alpha")

    try await client.appendCustomMessage(DaemonClient.HiddenCustomMessage(
        customType: "prime_call_test_marker",
        content: "Appended while idle."
    ))

    // S1: the custom message rides in the `message` field (customMessage is a
    // malformed command here).
    let appended = await waitUntil {
        server.received().contains { $0.type == "append_custom_message" }
    }
    #expect(appended)
    let command = server.received().first { $0.type == "append_custom_message" }
    #expect(command?.command["customMessage"] == nil)
    let message = command?.command["message"] as? JSONDictionary
    #expect(message?["customType"] as? String == "prime_call_test_marker")
    #expect(message?["display"] as? Bool == false)
    #expect(message?["timestamp"] is Int)

    await client.disconnect()
}

// MARK: - Side questions (A3 ask_about_result)

@Test func sideQuestionRoundTripAndCancellation() async throws {
    let server = try FakeDaemonServer.start()
    defer { server.stop() }

    server.onCommand = { command, client in
        switch command.type {
        case "attach":
            attachScript(command, client, lastSequence: 0)
        case "start_side_question":
            client.respond(to: command, success: true)
            let id = command.command["sideQuestionId"] as? String ?? "sq-unknown"
            let question = command.command["question"] as? String ?? ""
            if question.contains("CANCEL-ME") {
                // S1: abort_side_question yields a terminal cancelled frame.
                client.send(FakeDaemonServer.sideQuestionEvent(id: id, question: question, answer: "", status: "running"))
                client.send(FakeDaemonServer.sideQuestionEvent(id: id, question: question, answer: "", status: "cancelled"))
            } else {
                client.send(FakeDaemonServer.sideQuestionEvent(id: id, question: question, answer: "", status: "running"))
                client.send(FakeDaemonServer.sideQuestionEvent(id: id, question: question, answer: "blue", status: "complete"))
            }
        default:
            client.respond(to: command, success: true)
        }
    }

    let client = DaemonClient(clientId: "test:side-question", configuration: fastConfiguration(path: server.path))
    _ = await subscribe(client)
    try await client.connect()
    _ = try await client.attach(to: "session-alpha")

    let answer = try await client.askSideQuestion(
        "Answer in one word: what color is a clear daytime sky?",
        previousTurns: 3,
        timeout: 3
    )
    #expect(answer == "blue")

    let started = server.received().first { $0.type == "start_side_question" }
    #expect((started?.command["question"] as? String)?.contains("daytime sky") == true)
    #expect(started?.command["previousTurns"] as? Int == 3)

    do {
        _ = try await client.askSideQuestion("Please CANCEL-ME: a doomed question", timeout: 3)
        Issue.record("cancelled side question should throw")
    } catch let error as DaemonError {
        guard case .sideQuestionCancelled = error else {
            Issue.record("unexpected error: \(error)")
            return
        }
    }

    // Aborting an already-finished side question is protocol data, not an error.
    let aborted = try await client.abortSideQuestion(id: "sq-1")
    #expect(aborted.success)
    #expect(server.received().contains { $0.type == "abort_side_question" })

    await client.disconnect()
}

// MARK: - rlm_child_update and parent wake classification (A4)

@Test func rlmChildUpdatesAndChildExitedWakeClassification() async throws {
    let server = try FakeDaemonServer.start()
    defer { server.stop() }

    server.onCommand = { command, client in
        if command.type == "attach" {
            attachScript(command, client, lastSequence: 0)
        } else {
            client.respond(to: command, success: true)
        }
    }

    let client = DaemonClient(clientId: "test:child-wake", configuration: fastConfiguration(path: server.path))
    let log = await subscribe(client)
    try await client.connect()
    _ = try await client.attach(to: "session-alpha")
    guard let peer = server.latestClient() else {
        Issue.record("server has no client")
        return
    }

    peer.send(FakeDaemonServer.sessionEvent(
        activeSessionId: "session-alpha", sequence: 1,
        event: FakeDaemonServer.rlmChildUpdate(id: "sub-1a2b3c4d", sessionName: "fake-child", status: "running")
    ))
    peer.send(FakeDaemonServer.sessionEvent(
        activeSessionId: "session-alpha", sequence: 2,
        event: FakeDaemonServer.rlmChildUpdate(id: "sub-1a2b3c4d", sessionName: "fake-child", status: "running")
    ))
    peer.send(FakeDaemonServer.sessionEvent(
        activeSessionId: "session-alpha", sequence: 3,
        event: FakeDaemonServer.rlmChildUpdate(
            id: "sub-1a2b3c4d", sessionName: "fake-child", status: "done", answerPreview: "CHILD-DONE"
        )
    ))
    // The child-exited wake: an active-action label naming the child, then a turn.
    peer.send(FakeDaemonServer.sessionEvent(
        activeSessionId: "session-alpha", sequence: 4,
        event: FakeDaemonServer.actionUpdate(
            queuedCount: 1,
            activeLabel: "[child-exited: no-reply child:fake-child] Last assistant text: `CHILD-DONE`"
        )
    ))
    peer.send(FakeDaemonServer.sessionEvent(
        activeSessionId: "session-alpha", sequence: 5,
        event: ["type": "turn_start", "turnId": "turn-42"]
    ))
    peer.send(FakeDaemonServer.sessionEvent(
        activeSessionId: "session-alpha", sequence: 6,
        event: FakeDaemonServer.messageEnd(message: FakeDaemonServer.assistantMessage("CHILD-DONE"))
    ))
    peer.send(FakeDaemonServer.sessionEvent(
        activeSessionId: "session-alpha", sequence: 7,
        event: ["type": "turn_end"]
    ))

    let childID = ChildID("sub-1a2b3c4d")
    let mapped = await log.waitFor(timeout: 3) { events in
        events.contains(.childSpawned(childID: childID, taskID: nil))
            && events.contains(.childProgress(childID: childID))
            && events.contains(.childCompleted(childID: childID))
            && events.contains(.turnStarted(
                turnID: TurnID("turn-42"),
                wokenBy: .trackedChild(childID: childID)
            ))
            && events.contains(.turnEnded(turnID: TurnID("turn-42"), finalText: "CHILD-DONE"))
    }
    #expect(mapped)

    await client.disconnect()
}

// MARK: - Reconnect with sequence dedup (I8)

@Test func reconnectReplaysEventsWithoutDuplicates() async throws {
    let server = try FakeDaemonServer.start()
    defer { server.stop() }

    // First attach seeds the cursor at 0; the reconnect attach reports the snapshot
    // high-water mark (2) and replays sequences 1–2 plus one new event.
    final class AttachCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func next() -> Int {
            lock.lock()
            defer { lock.unlock() }
            count += 1
            return count
        }
    }
    let attaches = AttachCounter()

    server.onCommand = { command, client in
        if command.type == "attach" {
            let round = attaches.next()
            attachScript(command, client, lastSequence: round == 1 ? 0 : 2)
            if round >= 2 {
                client.send(FakeDaemonServer.sessionEvent(
                    activeSessionId: "session-alpha", sequence: 1,
                    event: FakeDaemonServer.messageEnd(message: FakeDaemonServer.assistantMessage("ONE"))
                ))
                client.send(FakeDaemonServer.sessionEvent(
                    activeSessionId: "session-alpha", sequence: 2,
                    event: FakeDaemonServer.messageEnd(message: FakeDaemonServer.assistantMessage("TWO"))
                ))
                client.send(FakeDaemonServer.sessionEvent(
                    activeSessionId: "session-alpha", sequence: 3,
                    event: FakeDaemonServer.messageEnd(message: FakeDaemonServer.assistantMessage("THREE"))
                ))
            }
        } else {
            client.respond(to: command, success: true)
        }
    }

    let client = DaemonClient(clientId: "test:reconnect", configuration: fastConfiguration(path: server.path))
    let log = await subscribe(client)
    try await client.connect()
    _ = try await client.attach(to: "session-alpha")
    guard let first = server.latestClient() else {
        Issue.record("server has no client")
        return
    }

    first.send(FakeDaemonServer.sessionEvent(
        activeSessionId: "session-alpha", sequence: 1,
        event: FakeDaemonServer.messageEnd(message: FakeDaemonServer.assistantMessage("ONE"))
    ))
    first.send(FakeDaemonServer.sessionEvent(
        activeSessionId: "session-alpha", sequence: 2,
        event: FakeDaemonServer.messageEnd(message: FakeDaemonServer.assistantMessage("TWO"))
    ))

    let beforeDrop = await log.waitFor(timeout: 3) { events in
        transcriptTexts(events) == ["ONE", "TWO"]
    }
    #expect(beforeDrop)

    // Drop the connection; the client must reconnect, re-attach, and survive the
    // replay of sequences 1–2 without duplicating anything (I8).
    server.dropClients()

    let deduped = await log.waitFor(timeout: 5) { events in
        let texts = transcriptTexts(events)
        return texts.filter { $0 == "ONE" }.count == 1
            && texts.filter { $0 == "TWO" }.count == 1
            && texts.filter { $0 == "THREE" }.count == 1
            && events.contains(.reconnecting)
    }
    #expect(deduped)

    await client.disconnect()
}

// MARK: - Session lifecycle round trip

@Test func createAttachListDetachRoundTrip() async throws {
    let server = try FakeDaemonServer.start()
    defer { server.stop() }

    server.onCommand = { command, client in
        switch command.type {
        case "create":
            client.respond(to: command, success: true, data: [
                "activeSessionId": "session-alpha",
                "sessionFile": "~/.prime/agent/sessions/session-alpha.json",
            ])
        case "attach":
            client.respond(to: command, success: true)
            client.send(["type": "session_snapshot_begin", "activeSessionId": "session-alpha"])
            // One snapshot chunk: a visible message and a hidden custom message —
            // only the visible one may surface.
            client.send([
                "type": "session_snapshot_chunk", "activeSessionId": "session-alpha",
                "chunk": ["messages": [
                    FakeDaemonServer.userMessage("Hello from a fake session."),
                    FakeDaemonServer.hiddenCustomMessage(customType: "prime_call_test_marker", content: "SECRET-MARKER"),
                    FakeDaemonServer.assistantMessage("Fake session ready."),
                ]],
            ])
            client.send(["type": "session_snapshot_end", "activeSessionId": "session-alpha", "lastEventSequence": 5])
        case "list":
            client.respond(to: command, success: true, data: ["sessions": [
                [
                    "activeSessionId": "session-alpha",
                    "sessionName": "alpha",
                    "model": "example-provider/example-model",
                    "isDefault": true,
                    "attachedClients": 1,
                    "sessionFile": "~/.prime/agent/sessions/session-alpha.json",
                ],
            ]])
        case "detach":
            client.respond(to: command, success: true)
        default:
            client.respond(to: command, success: true)
        }
    }

    let client = DaemonClient(clientId: "test:lifecycle", configuration: fastConfiguration(path: server.path))
    let log = await subscribe(client)
    try await client.connect()

    let created = try await client.createSession(model: "example-provider/example-model")
    #expect(created.activeSessionId == "session-alpha")
    #expect(created.sessionFile == "~/.prime/agent/sessions/session-alpha.json")

    let attached = try await client.attach(to: created.activeSessionId)
    #expect(attached.lastEventSequence == 5)

    // The attach requested the S1 capability set.
    let attachCommand = server.received().first { $0.type == "attach" }
    let capabilities = (attachCommand?.command["capabilities"] as? [Any])?.compactMap { $0 as? String } ?? []
    #expect(capabilities.contains("event_sequence"))
    #expect(capabilities.contains("chunked_snapshot"))

    let sessions = try await client.listSessions()
    #expect(sessions.count == 1)
    #expect(sessions.first?.activeSessionId == "session-alpha")
    #expect(sessions.first?.isDefault == true)
    #expect(sessions.first?.attachedClients == 1)

    // Snapshot messages surfaced: visible ones only.
    let snapshotVisible = await log.waitFor(timeout: 3) { events in
        let texts = transcriptTexts(events)
        return texts.contains("Hello from a fake session.")
            && texts.contains("Fake session ready.")
            && !texts.contains { $0.contains("SECRET-MARKER") }
    }
    #expect(snapshotVisible)

    try await client.detach()
    #expect(server.received().contains { $0.type == "detach" })

    // After detach, session-scoped commands fail fast.
    do {
        _ = try await client.prompt("orphaned prompt")
        Issue.record("prompt after detach should throw notAttached")
    } catch let error as DaemonError {
        #expect(error == .notAttached)
    }

    await client.disconnect()
}

// MARK: - DaemonCommand vocabulary

@Test func daemonCommandVocabularyMapsOntoWireVerbs() async throws {
    let server = try FakeDaemonServer.start()
    defer { server.stop() }

    server.onCommand = { command, client in
        if command.type == "attach" {
            attachScript(command, client, lastSequence: 0)
        } else {
            client.respond(to: command, success: true)
        }
    }

    let client = DaemonClient(clientId: "test:vocabulary", configuration: fastConfiguration(path: server.path))
    _ = await subscribe(client)
    try await client.connect()
    _ = try await client.attach(to: "session-alpha")

    try await client.send(.prompt(text: "Plain prompt", envelope: nil))
    try await client.send(.followUp(text: "Follow-up while running", envelope: "voice envelope"))
    try await client.send(.steer(text: "Steer mid-turn", envelope: "voice envelope"))

    let mapped = await waitUntil {
        let verbs = server.received().map(\.type)
        return verbs.filter { ["prompt", "steer"].contains($0) }.count == 3
    }
    #expect(mapped)

    await client.disconnect()

    let prompts = server.received().filter { $0.type == "prompt" }
    #expect(prompts.count == 2)
    #expect(prompts.first?.command["message"] as? String == "Plain prompt")
    #expect(prompts.first?.command["streamingBehavior"] == nil)

    // The follow-up variant queues behind a running turn (verified S1).
    let followUp = prompts.last
    #expect(followUp?.command["message"] as? String == "Follow-up while running")
    #expect(followUp?.command["streamingBehavior"] as? String == "followUp")
    #expect(followUp?.command["queueIfBusy"] as? Bool == true)

    let steer = server.received().first { $0.type == "steer" }
    #expect(steer?.command["message"] as? String == "Steer mid-turn")

    await client.disconnect()
}
