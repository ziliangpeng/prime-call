import Foundation

import CallCore
import DaemonKit

@testable import PrimeCall

/// A scripted failure for the fake service.
struct FakeServiceError: Error, Equatable {
    let what: String
}

/// A scriptable in-memory `TextDaemonService` for deterministic `TextModeViewModel`
/// tests (issue #12).
///
/// Every command is recorded; the session list and attach snapshot are settable; and
/// `prompt(asFollowUp:)` / `stop()` auto-emit the queue/turn events the real daemon
/// sends (S1: a queued follow-up immediately emits `session_action_update`, and every
/// abort ends the turn and clears the queue).
actor FakeTextDaemon: TextDaemonService {
    // MARK: - Scriptable behavior

    var sessions: [DaemonClient.SessionSummary] = []
    /// Emitted as `transcriptAppended` when a session is attached (the attach snapshot).
    var snapshotMessages: [TranscriptMessage] = []
    var failConnect = false
    var failPrompt = false
    var failStop = false
    var failCreate = false

    // MARK: - Recorded calls

    struct PromptCall: Equatable {
        let text: String
        let asFollowUp: Bool
    }

    struct CreateCall: Equatable {
        let cwd: String?
        let provider: String?
        let model: String?
    }

    private(set) var connectCount = 0
    private(set) var disconnectCount = 0
    private(set) var listCount = 0
    private(set) var promptCalls: [PromptCall] = []
    /// The hidden context of each recorded prompt call, in the same order (`nil`
    /// proves a typed message carried no voice envelope, I12).
    private(set) var promptHiddenContexts: [DaemonClient.HiddenCustomMessage?] = []
    private(set) var steerCalls: [String] = []
    /// The hidden custom message appended before each steer, when one was
    /// carried (issue #36: the voice envelope of a voice-origin steer).
    private(set) var appendedCustomMessages: [DaemonClient.HiddenCustomMessage] = []
    private(set) var stopCount = 0
    private(set) var attachCalls: [String] = []
    private(set) var detachCount = 0
    private(set) var createCalls: [CreateCall] = []

    // MARK: - Event fan-out

    private var continuations: [UUID: AsyncStream<WorkerEvent>.Continuation] = [:]
    private var nextSeq: Int64 = 1000
    private var followUpsQueued = 0
    private(set) var attachedSession: String?
    private var createdCount = 0

    // MARK: - Script setters (clearer at call sites than awaited property writes)

    func setSessions(_ value: [DaemonClient.SessionSummary]) { sessions = value }
    func setSnapshotMessages(_ value: [TranscriptMessage]) { snapshotMessages = value }
    func setFailConnect(_ value: Bool) { failConnect = value }
    func setFailPrompt(_ value: Bool) { failPrompt = value }
    func setFailStop(_ value: Bool) { failStop = value }
    func setFailCreate(_ value: Bool) { failCreate = value }

    /// Emits an event to every subscriber.
    func emit(_ event: WorkerEvent) {
        for continuation in continuations.values {
            continuation.yield(event)
        }
    }

    /// Emits a completed transcript message with a fresh id and sequence.
    @discardableResult
    func emitMessage(
        id: String? = nil,
        role: TranscriptRole,
        text: String,
        timestamp: Timestamp = Timestamp(millisecondsSinceEpoch: 0)
    ) -> TranscriptMessage {
        nextSeq += 1
        let message = TranscriptMessage(
            id: MessageID(id ?? "m\(nextSeq)"),
            seq: nextSeq,
            role: role,
            text: text,
            at: timestamp
        )
        emit(.transcriptAppended(message))
        return message
    }

    /// Emits a full turn: turn start, messages, turn end with the final text.
    func emitTurn(messages: [(role: TranscriptRole, text: String)], finalText: String) {
        emit(.turnStarted(turnID: TurnID("turn-\(nextSeq)"), wokenBy: .unsolicited(trigger: "test")))
        for message in messages {
            _ = emitMessage(role: message.role, text: message.text)
        }
        emit(.turnEnded(turnID: TurnID("turn-\(nextSeq)"), finalText: finalText))
    }

    // MARK: - TextDaemonService

    func connect() async throws {
        connectCount += 1
        if failConnect {
            throw FakeServiceError(what: "connect")
        }
    }

    func disconnect() async {
        disconnectCount += 1
    }

    func listSessions(includeAll: Bool) async throws -> [DaemonClient.SessionSummary] {
        listCount += 1
        return sessions
    }

    func createSession(cwd: String?, provider: String?, model: String?) async throws -> DaemonClient.CreatedSession {
        createCalls.append(CreateCall(cwd: cwd, provider: provider, model: model))
        if failCreate {
            throw FakeServiceError(what: "create")
        }
        createdCount += 1
        let id = "session-created-\(createdCount)"
        sessions.insert(
            DaemonClient.SessionSummary(activeSessionId: id, sessionName: "created-\(createdCount)"),
            at: 0
        )
        return DaemonClient.CreatedSession(activeSessionId: id, sessionFile: nil)
    }

    func attach(to sessionID: String) async throws -> DaemonClient.AttachResult {
        attachCalls.append(sessionID)
        attachedSession = sessionID
        for message in snapshotMessages {
            emit(.transcriptAppended(message))
        }
        return DaemonClient.AttachResult(sessionID: sessionID, lastEventSequence: 42)
    }

    func detach() async throws {
        detachCount += 1
        attachedSession = nil
    }

    func prompt(
        _ text: String,
        asFollowUp: Bool,
        hiddenContext: DaemonClient.HiddenCustomMessage?
    ) async throws -> DaemonResponse {
        if failPrompt {
            throw FakeServiceError(what: "prompt")
        }
        promptCalls.append(PromptCall(text: text, asFollowUp: asFollowUp))
        promptHiddenContexts.append(hiddenContext)
        if asFollowUp {
            // S1: a queued follow-up immediately emits a session_action_update.
            followUpsQueued += 1
            emit(.queueDepth(depth: followUpsQueued))
        }
        return Self.successResponse("prompt")
    }

    func steer(_ text: String) async throws -> DaemonResponse {
        steerCalls.append(text)
        return Self.successResponse("steer")
    }

    func appendCustomMessage(_ message: DaemonClient.HiddenCustomMessage) async throws {
        // Records only: a hidden custom message is display: false and starts
        // no daemon turn (S1), so the fake emits nothing (issue #36 review N4).
        appendedCustomMessages.append(message)
    }

    func stop() async throws {
        if failStop {
            throw FakeServiceError(what: "stop")
        }
        stopCount += 1
        followUpsQueued = 0
        // P6/S1: the aborted turn ends and the queue is dropped.
        emit(.queueDepth(depth: 0))
        emit(.turnEnded(turnID: TurnID("turn-stopped"), finalText: ""))
    }

    func events() async -> AsyncStream<WorkerEvent> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .unbounded) { continuation in
            // The build closure runs synchronously inside this actor method, so the
            // sink is registered before events() returns — nothing emitted by a later
            // call (for example the attach snapshot) can be missed.
            self.addSink(id, continuation: continuation)
            continuation.onTermination = { _ in
                Task { await self.removeSink(id) }
            }
        }
    }

    /// A success response built through the public decoder (`DaemonResponse` has no
    /// public initializer).
    private static func successResponse(_ command: String) -> DaemonResponse {
        guard let response = DaemonResponse.decode([
            "type": "response",
            "id": "resp",
            "command": command,
            "success": true,
        ]) else {
            fatalError("scripted success response failed to decode")
        }
        return response
    }

    private func addSink(_ id: UUID, continuation: AsyncStream<WorkerEvent>.Continuation) {
        continuations[id] = continuation
    }

    private func removeSink(_ id: UUID) {
        continuations.removeValue(forKey: id)
    }
}

// MARK: - Test helpers

/// Polls a main-actor condition until it holds or the timeout elapses.
@discardableResult
func waitUntil(
    timeout: TimeInterval = 2,
    _ condition: @escaping @MainActor () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// A synthetic transcript message for fixture assembly.
func fixtureMessage(
    id: String,
    seq: Int64,
    role: TranscriptRole,
    text: String
) -> TranscriptMessage {
    TranscriptMessage(
        id: MessageID(id),
        seq: seq,
        role: role,
        text: text,
        at: Timestamp(millisecondsSinceEpoch: 0)
    )
}
