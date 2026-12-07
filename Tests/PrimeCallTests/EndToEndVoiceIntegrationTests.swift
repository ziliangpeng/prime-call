import Foundation
import Observation
import Testing

import CallCore
import DaemonKit
import DaemonTestSupport
import VoiceProviders

@testable import PrimeCall

// MARK: - End-to-end voice integration
//
// These tests wire the REAL `DaemonClient` (talking over a real Unix socket to a
// scripted fake daemon that replays the exact frame schema and ordering of a live
// `prime-agent.daemon`), the REAL `VoiceModeController` and `CallReducer`, and the
// REAL `F2HTTPVoiceProvider` over a scripted HTTP transport, with a real `DebugLog`.
// Only the daemon peer, the HTTP transport, the digester, and the clock are fakes.
//
// Determinism: nothing sleeps and nothing polls. Waits are event driven:
// - the daemon peer sends frames only after the command that triggers them was seen;
// - `E2EEventTap` tells when the controller finished processing a given worker event;
// - observable controller state is awaited with `withObservationTracking`;
// - the virtual clock is advanced by hand so pacing windows never need real time.

// MARK: Event tap (controller-processing barrier)

/// Wraps the client's event stream so a test can wait until the controller has fully
/// processed a given event. The controller pulls the next event only after it finished
/// the previous one, so "the consumer asked for element i + 2" means "events 0...i are
/// processed".
final class E2EEventTap: @unchecked Sendable {
    private struct Waiter {
        let isDone: @Sendable ([WorkerEvent], Int) -> Bool
        let continuation: CheckedContinuation<Void, Never>
    }

    private let lock = NSLock()
    private var delivered: [WorkerEvent] = []
    private var requested = 0
    private var waiters: [Waiter] = []

    var events: [WorkerEvent] {
        lock.lock()
        defer { lock.unlock() }
        return delivered
    }

    func didRequest() {
        lock.lock()
        requested += 1
        let ready = takeReadyWaiters()
        lock.unlock()
        ready.forEach { $0.continuation.resume() }
    }

    func didDeliver(_ event: WorkerEvent) {
        lock.lock()
        delivered.append(event)
        let ready = takeReadyWaiters()
        lock.unlock()
        ready.forEach { $0.continuation.resume() }
    }

    private func takeReadyWaiters() -> [Waiter] {
        var ready: [Waiter] = []
        waiters.removeAll { waiter in
            guard waiter.isDone(delivered, requested) else { return false }
            ready.append(waiter)
            return true
        }
        return ready
    }

    private func wait(until isDone: @escaping @Sendable ([WorkerEvent], Int) -> Bool) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if isDone(delivered, requested) {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(Waiter(isDone: isDone, continuation: continuation))
                lock.unlock()
            }
        }
    }

    /// The controller started consuming the stream (its subscription is live).
    func awaitConsumerStarted() async {
        await wait { _, requested in requested >= 1 }
    }

    /// Waits until the `nth` (1-based) event matching `matches` was delivered AND the
    /// controller completely processed it, effects included.
    func awaitProcessed(nth: Int = 1, _ matches: @escaping @Sendable (WorkerEvent) -> Bool) async {
        await wait { delivered, requested in
            var seen = 0
            for (index, event) in delivered.enumerated() where matches(event) {
                seen += 1
                if seen == nth { return requested >= index + 2 }
            }
            return false
        }
    }
}

/// Single consumer only (the controller's worker task), so the iterator needs no lock.
final class E2EPump: @unchecked Sendable {
    private var iterator: AsyncStream<WorkerEvent>.AsyncIterator
    private let tap: E2EEventTap

    init(upstream: AsyncStream<WorkerEvent>, tap: E2EEventTap) {
        self.iterator = upstream.makeAsyncIterator()
        self.tap = tap
    }

    func next() async -> WorkerEvent? {
        tap.didRequest()
        guard let event = await iterator.next() else { return nil }
        tap.didDeliver(event)
        return event
    }
}

/// The real `DaemonClient` behind the controller's `TextDaemonService`, with its event
/// stream routed through the tap.
final class E2ETappedService: TextDaemonService, @unchecked Sendable {
    let inner: DaemonClient
    let tap = E2EEventTap()

    init(inner: DaemonClient) { self.inner = inner }

    func connect() async throws { try await inner.connect() }
    func disconnect() async { await inner.disconnect() }
    func listSessions(includeAll: Bool) async throws -> [DaemonClient.SessionSummary] {
        try await inner.listSessions(includeAll: includeAll)
    }
    func createSession(cwd: String?, provider: String?, model: String?) async throws -> DaemonClient.CreatedSession {
        try await inner.createSession(cwd: cwd, provider: provider, model: model)
    }
    func attach(to sessionID: String) async throws -> DaemonClient.AttachResult {
        try await inner.attach(to: sessionID)
    }
    func detach() async throws { try await inner.detach() }
    func prompt(
        _ text: String,
        asFollowUp: Bool,
        hiddenContext: DaemonClient.HiddenCustomMessage?
    ) async throws -> DaemonResponse {
        try await inner.prompt(text, asFollowUp: asFollowUp, hiddenContext: hiddenContext)
    }
    func steer(_ text: String) async throws -> DaemonResponse { try await inner.steer(text) }
    func appendCustomMessage(_ message: DaemonClient.HiddenCustomMessage) async throws {
        try await inner.appendCustomMessage(message)
    }
    func stop() async throws { try await inner.stop() }

    func events() async -> AsyncStream<WorkerEvent> {
        let upstream = await inner.events()
        _ = await inner.helloInfo()  // the sink registration queued by `events()` has run
        let pump = E2EPump(upstream: upstream, tap: tap)
        return AsyncStream { await pump.next() }
    }
}

// MARK: Fake daemon command log

final class E2ECommandLog: @unchecked Sendable {
    private struct Waiter {
        let type: String
        let count: Int
        let continuation: CheckedContinuation<[FakeDaemonServer.ReceivedCommand], Never>
    }

    private let lock = NSLock()
    private var commands: [FakeDaemonServer.ReceivedCommand] = []
    private var waiters: [Waiter] = []

    func record(_ command: FakeDaemonServer.ReceivedCommand) {
        lock.lock()
        commands.append(command)
        var ready: [(Waiter, [FakeDaemonServer.ReceivedCommand])] = []
        waiters.removeAll { waiter in
            let matching = commands.filter { $0.type == waiter.type }
            guard matching.count >= waiter.count else { return false }
            ready.append((waiter, matching))
            return true
        }
        lock.unlock()
        ready.forEach { $0.0.continuation.resume(returning: $0.1) }
    }

    /// All commands of `type` once at least `count` of them were received.
    func awaitCommands(type: String, count: Int) async -> [FakeDaemonServer.ReceivedCommand] {
        await withCheckedContinuation { continuation in
            lock.lock()
            let matching = commands.filter { $0.type == type }
            if matching.count >= count {
                lock.unlock()
                continuation.resume(returning: matching)
            } else {
                waiters.append(Waiter(type: type, count: count, continuation: continuation))
                lock.unlock()
            }
        }
    }
}

extension FakeDaemonServer.ReceivedCommand {
    var promptMessage: String? { command["message"] as? String }
    /// The hidden voice envelope a prompt carries as `customMessage`.
    var hiddenEnvelope: String? { (command["customMessage"] as? JSONDictionary)?["content"] as? String }
    var streamingBehavior: String? { command["streamingBehavior"] as? String }
}

// MARK: Scripted HTTP transport (chat SSE + TTS PCM)

struct E2EChatReply {
    var contentChunks: [String]
    var toolName: String?
    var toolArguments: String?

    static func say(_ chunks: String...) -> E2EChatReply {
        E2EChatReply(contentChunks: chunks)
    }

    static func startTask(ack: String, instruction: String, title: String) -> E2EChatReply {
        let arguments = try! JSONSerialization.data(
            withJSONObject: ["instruction": instruction, "title": title],
            options: [.sortedKeys]
        )
        return E2EChatReply(
            contentChunks: [ack],
            toolName: "start_task",
            toolArguments: String(decoding: arguments, as: UTF8.self)
        )
    }

    static func cancelTask(ack: String) -> E2EChatReply {
        E2EChatReply(contentChunks: [ack], toolName: "cancel_task", toolArguments: "{}")
    }
}

final class E2EVoiceTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var chatReplies: [E2EChatReply] = []
    private var chatBodies: [Data] = []
    private var speechInputs: [String] = []
    private var toolCallCount = 0

    func enqueueChat(_ reply: E2EChatReply) {
        lock.lock()
        chatReplies.append(reply)
        lock.unlock()
    }

    /// The `input` of every `/audio/speech` request, in request order.
    var ttsInputs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return speechInputs
    }

    /// The `messages` array of the `index`-th chat request.
    func chatMessages(at index: Int) -> [[String: Any]] {
        lock.lock()
        let body = chatBodies[index]
        lock.unlock()
        let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        return (object?["messages"] as? [[String: Any]]) ?? []
    }

    var chatRequestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return chatBodies.count
    }

    /// The transcript every `/audio/transcriptions` request answers (nil: unscripted).
    var transcript: String?

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        if request.url.path.hasSuffix("/audio/transcriptions"), let transcript {
            let body = try JSONSerialization.data(withJSONObject: ["text": transcript])
            return HTTPResponse(statusCode: 200, body: body)
        }
        return HTTPResponse(statusCode: 500, body: Data("unscripted exchange".utf8))
    }

    func stream(_ request: HTTPRequest) -> AsyncThrowingStream<Data, Error> {
        lock.lock()
        defer { lock.unlock() }
        if request.url.path.hasSuffix("/chat/completions") {
            chatBodies.append(request.body)
            guard !chatReplies.isEmpty else {
                return AsyncThrowingStream { $0.finish(throwing: HTTPStreamFailure(status: 500, detail: "no scripted chat reply")) }
            }
            let reply = chatReplies.removeFirst()
            toolCallCount += 1
            let callID = "call_\(toolCallCount)"
            return AsyncThrowingStream { continuation in
                for chunk in reply.contentChunks {
                    continuation.yield(Self.sse(["content": chunk]))
                }
                if let name = reply.toolName {
                    continuation.yield(Self.sse(["tool_calls": [
                        ["index": 0, "id": callID, "function": ["name": name, "arguments": ""]],
                    ]]))
                    continuation.yield(Self.sse(["tool_calls": [
                        ["index": 0, "function": ["arguments": reply.toolArguments ?? "{}"]],
                    ]]))
                }
                continuation.yield(Data("data: [DONE]\n\n".utf8))
                continuation.finish()
            }
        }
        if request.url.path.hasSuffix("/audio/speech") {
            let input = (request.bodyJSONObject?["input"] as? String) ?? ""
            speechInputs.append(input)
            return AsyncThrowingStream { continuation in
                continuation.yield(Data(count: 4_800))  // one 100 ms PCM16 frame of silence
                continuation.finish()
            }
        }
        return AsyncThrowingStream { $0.finish(throwing: HTTPStreamFailure(status: 404, detail: request.url.path)) }
    }

    private static func sse(_ delta: [String: Any]) -> Data {
        let json = try! JSONSerialization.data(
            withJSONObject: ["choices": [["delta": delta]]],
            options: [.sortedKeys]
        )
        return Data("data: ".utf8) + json + Data("\n\n".utf8)
    }
}

// MARK: Observation-based waiting

/// Suspends until `condition` holds, re-evaluating only when an observed property
/// changes (no polling, no timers).
@MainActor
func e2eWait(_ condition: @MainActor () -> Bool) async {
    while !condition() {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            withObservationTracking {
                _ = condition()
            } onChange: {
                continuation.resume()
            }
        }
    }
}

// MARK: Harness

@MainActor
final class E2EHarness {
    nonisolated static let sessionID = "session-alpha"

    let server: FakeDaemonServer
    let commands: E2ECommandLog
    let http: E2EVoiceTransport
    let service: E2ETappedService
    let clock: VirtualClock
    let debugRoot: URL
    let debugLog: DebugLog
    let voice: VoiceModeController
    let script: AgentRunScript
    private var promptsSeen = 0

    var tap: E2EEventTap { service.tap }

    private init(
        server: FakeDaemonServer,
        commands: E2ECommandLog,
        http: E2EVoiceTransport,
        clock: VirtualClock,
        service: E2ETappedService,
        debugRoot: URL,
        debugLog: DebugLog,
        voice: VoiceModeController,
        script: AgentRunScript
    ) {
        self.server = server
        self.commands = commands
        self.http = http
        self.clock = clock
        self.service = service
        self.debugRoot = debugRoot
        self.debugLog = debugLog
        self.voice = voice
        self.script = script
    }

    /// Connects the real client to the fake daemon, attaches, starts the controller, and
    /// enters Voice Mode with the real F2 provider.
    static func make(digester: (any DigesterProtocol)? = nil) async throws -> E2EHarness {
        let server = try FakeDaemonServer.start()
        let commands = E2ECommandLog()
        server.onCommand = { command, client in
            commands.record(command)
            client.respond(to: command, success: true)
            if command.type == "attach" {
                client.send(["type": "session_snapshot_begin", "activeSessionId": sessionID])
                client.send(["type": "session_snapshot_end", "activeSessionId": sessionID, "lastEventSequence": 0])
            }
        }
        var configuration = DaemonClient.Configuration(socket: .path(server.path))
        configuration.reconnect = false
        let client = DaemonClient(clientId: "test:e2e", configuration: configuration)
        let service = E2ETappedService(inner: client)

        let debugRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("e2e-voice-\(UUID().uuidString)", isDirectory: true)
        let debugLog = DebugLog(root: debugRoot, sessionID: SessionID(sessionID))
        let transport = E2EVoiceTransport()
        let clock = VirtualClock()

        let voice = VoiceModeController(
            sessionID: SessionID(sessionID),
            service: service,
            clock: clock,
            digester: digester,
            debugLog: debugLog,
            makeForeground: { instructions, channel in
                func endpoint(_ path: String) -> F2ServiceEndpoint {
                    F2ServiceEndpoint(
                        baseURL: URL(string: "https://api.example.com/v1")!,
                        model: "test-model",
                        path: path
                    )
                }
                return F2HTTPVoiceProvider(
                    configuration: F2HTTPConfiguration(
                        apiKey: "test-key",
                        stt: endpoint("/audio/transcriptions"),
                        chat: endpoint("/chat/completions"),
                        tts: endpoint("/audio/speech"),
                        ttsVoice: "verse",
                        instructions: instructions
                    ),
                    transport: transport,
                    onEvent: { channel.send($0) },
                    debugLog: debugLog
                )
            }
        )

        await voice.start()
        await service.tap.awaitConsumerStarted()
        try await client.connect()
        _ = try await client.attach(to: sessionID)
        await service.tap.awaitProcessed { $0 == .connected }
        let peer = try #require(server.latestClient())

        await voice.requestVoiceMode(externalSession: false)
        await e2eWait { voice.isVoiceActive }

        let harness = E2EHarness(
            server: server,
            commands: commands,
            http: transport,
            clock: clock,
            service: service,
            debugRoot: debugRoot,
            debugLog: debugLog,
            voice: voice,
            script: AgentRunScript(peer: peer, sessionID: sessionID)
        )
        return harness
    }

    func shutdown() async {
        await voice.shutdown()
        await service.inner.disconnect()
        server.stop()
    }

    // MARK: Steps

    /// The user speaks; the foreground answers with `reply` (a spoken acknowledgement plus
    /// a tool call); returns once the daemon received the resulting prompt command and
    /// the acknowledgement finished playing.
    @discardableResult
    func say(_ transcript: String, reply: E2EChatReply, expectingPrompt: Bool) async -> FakeDaemonServer.ReceivedCommand? {
        http.enqueueChat(reply)
        await voice.submitSimulatedSpeech(transcript)
        var prompt: FakeDaemonServer.ReceivedCommand?
        if expectingPrompt {
            promptsSeen += 1
            prompt = await commands.awaitCommands(type: "prompt", count: promptsSeen).last
        }
        await awaitSpoken(reply.contentChunks.joined())
        return prompt
    }

    /// A foreground answer with no tool call.
    func ask(_ transcript: String, answer: String) async {
        http.enqueueChat(E2EChatReply(contentChunks: [answer]))
        await voice.submitSimulatedSpeech(transcript)
        await awaitSpoken(answer)
    }

    /// The caption shows `text`, playback drained, and the floor is open again.
    func awaitSpoken(_ text: String) async {
        await e2eWait {
            voice.lastAgentCaption == text && voice.floorBadge == .open && voice.activeAgentUtteranceID == nil
        }
    }

    /// Lets the pacing windows (open-floor delay, post-ack quiet window) elapse without
    /// sleeping, so a final that arrives next is granted at once.
    func letPacingWindowsElapse() {
        clock.advance(byMilliseconds: 10_000)
    }

    /// The closing frames of a run: final answer, last `turn_end`, `agent_end`, idle update.
    func finishRun(answer: String) {
        letPacingWindowsElapse()
        script.assistantText(answer)
        script.turnEnd()
        script.agentEnd()
        script.actionUpdate()
    }

    func awaitTurnStarted(nth: Int = 1) async {
        await tap.awaitProcessed(nth: nth) { Self.isTurnStarted($0) }
    }

    func awaitTurnEnded(nth: Int = 1) async {
        await tap.awaitProcessed(nth: nth) { Self.isTurnEnded($0) }
    }

    /// The `n`-th transcript message (tool steps produce two each).
    func awaitTranscriptMessages(_ n: Int) async {
        await tap.awaitProcessed(nth: n) { event in
            if case .transcriptAppended = event { return true }
            return false
        }
    }

    // MARK: Inspection

    var phases: [TaskPhase] { voice.taskBoardEntries.map(\.phase) }

    var turnStartedCount: Int { tap.events.filter(Self.isTurnStarted).count }
    var turnEndedCount: Int { tap.events.filter(Self.isTurnEnded).count }

    /// How each worker turn was classified, in start order.
    var wakeKinds: [String] {
        tap.events.compactMap { event in
            guard case .turnStarted(_, let wake) = event else { return nil }
            switch wake {
            case .userTurn: return "user"
            case .trackedChild(let child): return "child:\(child.rawValue)"
            case .unsolicited: return "unsolicited"
            }
        }
    }

    func finalTexts() -> [String] {
        tap.events.compactMap { event in
            if case .turnEnded(_, let text) = event { return text }
            return nil
        }
    }

    func debugLines() async throws -> [[String: String]] {
        await debugLog.flush()
        let url = debugRoot.appendingPathComponent("sessions/\(Self.sessionID)/debug.jsonl")
        let text = try String(contentsOf: url, encoding: .utf8)
        return try text.split(separator: "\n").map { line in
            try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: String]
        }
    }

    nonisolated static func isTurnStarted(_ event: WorkerEvent) -> Bool {
        if case .turnStarted = event { return true }
        return false
    }

    nonisolated static func isTurnEnded(_ event: WorkerEvent) -> Bool {
        if case .turnEnded = event { return true }
        return false
    }
}

// MARK: - Tests

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct EndToEndVoiceIntegrationTests {
    private let instruction = "Run the synthetic report"
    private let title = "Synthetic report"
    private let answerA = "The synthetic report is ready with three widgets."
    private let answerB = "The second synthetic report is ready with five gadgets."

    // MARK: 1. Multi-tool task, end to end

    @Test func multiToolTaskCompletesOnlyAtAgentEndAndIsSpokenAndRemembered() async throws {
        let h = try await E2EHarness.make(digester: MockDigester())
        let answer = "Report ready: three widgets found.\n```\nwidgets=3\n```"

        let prompt = try #require(await h.say(
            "Please run the synthetic report",
            reply: .startTask(ack: "On it, running the report.", instruction: instruction, title: title),
            expectingPrompt: true
        ))
        #expect(prompt.promptMessage == instruction)
        #expect(h.phases == [.created])

        // The daemon starts ONE run for the prompt (hidden envelope first, no user message).
        h.script.beginRun(envelope: try #require(prompt.hiddenEnvelope) as String)
        await h.awaitTurnStarted()
        #expect(h.phases == [.running])
        #expect(h.wakeKinds == ["user"])

        // Three tool steps: three inner turn_start/turn_end pairs inside the one run.
        for step in 1...3 { h.script.toolStep(resultText: "step \(step) done") }
        await h.awaitTranscriptMessages(6)
        #expect(h.phases == [.running], "inner turn_end frames must not complete the task")
        #expect(h.turnStartedCount == 1)
        #expect(h.turnEndedCount == 0)

        // agent_end completes the task; the final answer is digested and spoken.
        h.finishRun(answer: answer)
        let spoken = "Digested: " + answer
        await h.awaitSpoken(spoken)
        #expect(h.phases == [.completed])
        #expect(h.turnEndedCount == 1)
        #expect(h.finalTexts() == [answer], "the final assistant reply, not a tool-call step")
        #expect(h.http.ttsInputs == ["On it, running the report.", spoken])

        // A follow-up question: the foreground prompt carries the completed result.
        await h.ask("What did it find?", answer: "It found three widgets.")
        let messages = h.http.chatMessages(at: h.http.chatRequestCount - 1)
        let system = try #require(messages.first?["content"] as? String)
        #expect(system.contains("\(title) [completed]"))
        let spokenAnnouncement = messages.contains { ($0["role"] as? String) == "assistant" && ($0["content"] as? String) == spoken }
        #expect(spokenAnnouncement, "the spoken answer is part of the foreground conversation")

        // The flight recorder shows user-woken turns only and the exact TTS input.
        let lines = try await h.debugLines()
        #expect(!lines.contains { ($0["event"] ?? "").contains("unsolicited") })
        #expect(lines.contains { $0["kind"] == "tts.request" && $0["text"] == spoken })
        #expect(h.voice.invariantViolations.isEmpty)
        await h.shutdown()
    }

    // MARK: 2. session_action_update timing variations

    enum LabelTiming: String, CaseIterable, CustomTestStringConvertible {
        case missing
        case truncatedBeforeAgentStart
        case lateAfterAgentStart
        case mismatchedBeforeAgentStart

        var testDescription: String { rawValue }
    }

    @Test(arguments: LabelTiming.allCases)
    func ownPromptIsAUserTurnWhateverTheActionUpdateDoes(timing: LabelTiming) async throws {
        let h = try await E2EHarness.make()
        let longInstruction = instruction + " " + String(repeating: "alpha ", count: 40)
        let prompt = try #require(await h.say(
            "Please run the long synthetic report",
            reply: .startTask(ack: "On it, long one.", instruction: longInstruction, title: title),
            expectingPrompt: true
        ))
        let envelope: String = try #require(prompt.hiddenEnvelope)
        // The daemon label: whitespace collapsed, cut to 160 characters ending in "...".
        let truncatedLabel = String(longInstruction.prefix(157)) + "..."

        switch timing {
        case .missing:
            h.script.beginRun(envelope: envelope)
        case .truncatedBeforeAgentStart:
            h.script.actionUpdate(phase: "preparing", label: truncatedLabel)
            h.script.beginRun(envelope: envelope)
            h.script.actionUpdate(phase: "committing", label: truncatedLabel)
        case .lateAfterAgentStart:
            h.script.agentStart()
            h.script.turnStart()
            h.script.actionUpdate(phase: "committing", label: truncatedLabel)
            h.script.hiddenEnvelope(envelope)
        case .mismatchedBeforeAgentStart:
            h.script.actionUpdate(phase: "preparing", label: "Some unrelated queued action")
            h.script.beginRun(envelope: envelope)
        }
        await h.awaitTurnStarted()
        #expect(h.wakeKinds == ["user"])
        #expect(h.phases == [.running])

        h.script.toolStep()
        h.finishRun(answer: answerA)
        await h.awaitSpoken(answerA)
        #expect(h.phases == [.completed])
        #expect(h.http.ttsInputs.last == answerA)
        #expect(h.voice.invariantViolations.isEmpty)
        await h.shutdown()
    }

    @Test func typedComposerPromptWithoutEnvelopeIsAUserTurn() async throws {
        let h = try await E2EHarness.make()
        await h.voice.submitTypedComposer("Typed synthetic request")
        let prompt = try #require(await h.commands.awaitCommands(type: "prompt", count: 1).last)
        #expect(prompt.hiddenEnvelope == nil)
        #expect(h.phases == [.created])

        // No envelope: the run starts with the visible user message.
        h.script.agentStart()
        h.script.turnStart()
        h.script.userMessage("Typed synthetic request")
        await h.awaitTurnStarted()
        #expect(h.wakeKinds == ["user"])
        #expect(h.phases == [.running])

        h.script.toolStep()
        h.finishRun(answer: answerA)
        await h.awaitSpoken(answerA)
        #expect(h.phases == [.completed])
        await h.shutdown()
    }

    // MARK: 3. Heartbeat and external prompt

    @Test func heartbeatAndExternalPromptNeitherStealNorCompleteAQueuedTask() async throws {
        let h = try await E2EHarness.make()
        let prompt = try #require(await h.say(
            "Please run the synthetic report",
            reply: .startTask(ack: "On it, running the report.", instruction: instruction, title: title),
            expectingPrompt: true
        ))

        // A heartbeat run is admitted first (label before agent_start, visible custom message).
        let heartbeatLabel = "Heartbeat prompt: [heartbeat: */1 * * * * run#0] say PING"
        h.script.actionUpdate(phase: "preparing", label: heartbeatLabel)
        h.script.agentStart()
        h.script.turnStart()
        h.script.visibleCustomMessage("[heartbeat: */1 * * * * run#0]\n\nsay PING", customType: "heartbeat_prompt")
        h.script.actionUpdate(phase: "committing", label: heartbeatLabel)
        h.letPacingWindowsElapse()
        h.script.assistantText("HEARTBEAT-REPLY-SYNTHETIC")
        h.script.turnEnd()
        h.script.agentEnd()
        h.script.actionUpdate()
        await h.awaitTurnEnded(nth: 1)
        #expect(h.wakeKinds == ["unsolicited"])
        #expect(h.phases == [.created], "a heartbeat must not start or complete the queued task")

        // Another client prompts the session (visible user message, no label).
        h.script.agentStart()
        h.script.turnStart()
        h.script.userMessage("Hello from another client")
        h.letPacingWindowsElapse()
        h.script.assistantText("EXTERNAL-REPLY-SYNTHETIC")
        h.script.turnEnd()
        h.script.agentEnd()
        h.script.actionUpdate()
        await h.awaitTurnEnded(nth: 2)
        #expect(h.wakeKinds == ["unsolicited", "unsolicited"])
        #expect(h.phases == [.created])

        // The task's own run still claims the task and completes it.
        h.script.beginRun(envelope: try #require(prompt.hiddenEnvelope) as String)
        await h.awaitTurnStarted(nth: 3)
        #expect(h.wakeKinds == ["unsolicited", "unsolicited", "user"])
        #expect(h.phases == [.running])
        h.script.toolStep()
        h.finishRun(answer: answerA)
        await h.awaitSpoken(answerA)
        #expect(h.phases == [.completed])
        let spokenTexts = h.http.ttsInputs.joined(separator: " | ")
        #expect(!spokenTexts.contains("HEARTBEAT-REPLY-SYNTHETIC"))
        #expect(!spokenTexts.contains("EXTERNAL-REPLY-SYNTHETIC"))
        #expect(h.voice.invariantViolations.isEmpty)
        await h.shutdown()
    }

    // MARK: 4. Tracked child completion

    @Test func trackedChildWakeIsClassifiedAndDoesNotStealAQueuedTask() async throws {
        let h = try await E2EHarness.make()
        let prompt = try #require(await h.say(
            "Please run the synthetic report",
            reply: .startTask(ack: "On it, running the report.", instruction: instruction, title: title),
            expectingPrompt: true
        ))

        h.script.childUpdate(id: "sub-1", sessionName: "synthetic-child", status: "running")
        h.script.childUpdate(id: "sub-1", sessionName: "synthetic-child", status: "done", answerPreview: "CHILD-DONE")
        h.script.actionUpdate(
            phase: "committing",
            label: "[child-exited: no-reply child:synthetic-child] Last assistant text: `CHILD-DONE`"
        )
        h.script.agentStart()
        h.script.turnStart()
        await h.awaitTurnStarted()
        #expect(h.wakeKinds == ["child:sub-1"])
        #expect(h.phases == [.created], "a child wake must not start the queued task")

        let childFinal = "The synthetic child finished its lookup."
        h.finishRun(answer: childFinal)
        await h.awaitSpoken(childFinal)
        #expect(h.phases == [.created], "a child wake must not complete the queued task")

        // The task's own run follows and completes normally.
        h.script.beginRun(envelope: try #require(prompt.hiddenEnvelope) as String)
        await h.awaitTurnStarted(nth: 2)
        #expect(h.wakeKinds == ["child:sub-1", "user"])
        #expect(h.phases == [.running])
        h.script.toolStep()
        h.finishRun(answer: answerA)
        await h.awaitSpoken(answerA)
        #expect(h.phases == [.completed])
        #expect(h.voice.invariantViolations.isEmpty)
        await h.shutdown()
    }

    // MARK: 5. Two queued tasks

    @Test func twoQueuedTasksCompleteAtTheirOwnAgentEndAndSpeakTheirOwnAnswers() async throws {
        let h = try await E2EHarness.make()
        let instructionB = "Run the second synthetic report"

        let promptA = try #require(await h.say(
            "Please run the synthetic report",
            reply: .startTask(ack: "On it, first report.", instruction: instruction, title: title),
            expectingPrompt: true
        ))
        h.script.beginRun(envelope: try #require(promptA.hiddenEnvelope) as String)
        await h.awaitTurnStarted()
        h.script.toolStep()
        h.script.toolStep()

        // While A runs, B is dispatched as a queued follow-up.
        let promptB = try #require(await h.say(
            "Also run the second synthetic report",
            reply: .startTask(ack: "Queued the second one.", instruction: instructionB, title: "Second report"),
            expectingPrompt: true
        ))
        #expect(promptB.streamingBehavior == "followUp")
        h.script.actionUpdate(followUps: [instructionB])
        #expect(h.phases == [.running, .created])

        // A finishes; B stays queued until the daemon admits it.
        h.finishRun(answer: answerA)
        await h.awaitSpoken(answerA)
        #expect(h.phases == [.completed, .created])

        // B is admitted: label before agent_start, then its own multi-tool run.
        h.script.actionUpdate(phase: "preparing", label: instructionB)
        h.script.beginRun(envelope: try #require(promptB.hiddenEnvelope) as String)
        await h.awaitTurnStarted(nth: 2)
        #expect(h.wakeKinds == ["user", "user"])
        #expect(h.phases == [.completed, .running])
        h.script.toolStep()
        h.script.toolStep()
        h.script.toolStep()
        h.finishRun(answer: answerB)
        await h.awaitSpoken(answerB)
        #expect(h.phases == [.completed, .completed])
        #expect(h.http.ttsInputs == [
            "On it, first report.", "Queued the second one.", answerA, answerB,
        ])
        #expect(h.finalTexts() == [answerA, answerB])
        #expect(h.voice.invariantViolations.isEmpty)
        await h.shutdown()
    }

    // MARK: 6. Abort mid-run, then a new task

    @Test func abortMidMultiToolRunThenANewTaskStillCompletesAndSpeaks() async throws {
        let h = try await E2EHarness.make()
        let promptA = try #require(await h.say(
            "Please run the synthetic report",
            reply: .startTask(ack: "On it, running the report.", instruction: instruction, title: title),
            expectingPrompt: true
        ))
        h.script.beginRun(envelope: try #require(promptA.hiddenEnvelope) as String)
        await h.awaitTurnStarted()
        h.script.toolStep()
        h.script.toolStep()
        await h.awaitTranscriptMessages(4)

        // The user cancels: abort_and_clear_queue + resume_queue go to the daemon.
        await h.say("Never mind, cancel that", reply: .cancelTask(ack: "Cancelling it now."), expectingPrompt: false)
        _ = await h.commands.awaitCommands(type: "resume_queue", count: 1)
        #expect(await h.commands.awaitCommands(type: "abort_and_clear_queue", count: 1).count == 1)

        // The daemon ends the aborted run: aborted assistant message, turn_end, agent_end.
        h.script.actionUpdate()
        h.script.abortedAssistantMessage()
        h.script.turnEnd(stopReason: "aborted")
        h.script.agentEnd()
        h.script.actionUpdate()
        await h.awaitTurnEnded()
        #expect(h.phases == [.aborted])
        #expect(h.finalTexts() == [""])

        // A fresh task after the abort is attributed to itself and spoken.
        let promptC = try #require(await h.say(
            "Now run the other synthetic report",
            reply: .startTask(ack: "Starting the new one.", instruction: "Run the other report", title: "Other report"),
            expectingPrompt: true
        ))
        h.script.beginRun(envelope: try #require(promptC.hiddenEnvelope) as String)
        await h.awaitTurnStarted(nth: 2)
        #expect(h.wakeKinds == ["user", "user"])
        #expect(h.phases == [.aborted, .running])
        h.script.toolStep()
        h.script.toolStep()
        h.finishRun(answer: answerB)
        await h.awaitSpoken(answerB)
        #expect(h.phases == [.aborted, .completed])
        #expect(!h.http.ttsInputs.contains(answerA))
        #expect(h.voice.invariantViolations.isEmpty)
        await h.shutdown()
    }

    // MARK: 7. Sentence-1 cut and remainder

    @Test func sentenceCutSendsSentenceOneThenOnlyTheRemainderToTtsAndTheDebugLog() async throws {
        let h = try await E2EHarness.make()
        let sentence = "Alright, I will start the build now."
        let rest = "The page will be up in a minute."
        let full = sentence + " " + rest

        h.http.enqueueChat(.say("Alright, I will s", "tart the build now.", " " + rest))
        await h.voice.submitSimulatedSpeech("Please build the demo page.")
        await h.awaitSpoken(full)

        #expect(h.http.ttsInputs == [sentence, rest])
        let lines = try await h.debugLines()
        let requests = lines.filter { $0["kind"] == "tts.request" }
        #expect(requests.map { $0["piece"] } == ["0", "1"])
        #expect(requests.map { $0["text"] } == [sentence, rest])
        #expect(h.voice.lastAgentCaption == full, "the caption keeps the whole reply")
        await h.shutdown()
    }
}
