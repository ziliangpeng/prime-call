import Foundation

import DaemonKit

/// Scripts one connected client's view of a real `prime-agent.daemon` v7 session:
/// the exact frame shapes and ordering a live daemon produces (verified against a
/// real daemon; all values here are synthetic).
///
/// One prompt is ONE outer run, `agent_start` ... `agent_end`, that contains one
/// `turn_start`/`turn_end` pair per model step (a tool loop is several steps):
///
///     agent_start, turn_start, message(custom envelope | user), message(assistant, toolUse),
///     tool_execution_*, message(toolResult), turn_end, turn_start, ... ,
///     message(assistant, stop), turn_end, agent_end
///
/// Every frame carries an increasing `meta.sequence`, like the live daemon.
public final class AgentRunScript: @unchecked Sendable {
    public let sessionID: String
    private let peer: FakeDaemonServer.Client
    private let lock = NSLock()
    private var sequence = 0
    private var toolCallCount = 0
    private var clockMilliseconds = 1_797_000_000_000

    public init(peer: FakeDaemonServer.Client, sessionID: String = "session-alpha") {
        self.peer = peer
        self.sessionID = sessionID
    }

    private func nextSequenceAndTime() -> (sequence: Int, time: Int) {
        lock.lock()
        defer { lock.unlock() }
        sequence += 1
        clockMilliseconds += 5
        return (sequence, clockMilliseconds)
    }

    /// Sends one `session_event` frame wrapping `event`.
    public func send(_ event: JSONDictionary) {
        let stamp = nextSequenceAndTime()
        peer.send(FakeDaemonServer.sessionEvent(activeSessionId: sessionID, sequence: stamp.sequence, event: event))
    }

    private func now() -> Int { nextSequenceAndTime().time }

    // MARK: Run lifecycle

    public func agentStart() { send(["type": "agent_start"]) }
    public func turnStart() { send(["type": "turn_start"]) }

    /// `turn_end` carries the step's assistant message (`stopReason` `toolUse` for a
    /// tool step, `stop` for the last one) and the step's tool results.
    public func turnEnd(stopReason: String = "stop", toolResults: [JSONDictionary] = []) {
        send([
            "type": "turn_end",
            "message": [
                "role": "assistant", "content": [] as [Any], "stopReason": stopReason,
            ] as JSONDictionary,
            "toolResults": toolResults,
        ])
    }

    public func agentEnd() { send(["type": "agent_end", "messages": [] as [Any]]) }

    // MARK: Messages

    private func message(_ message: JSONDictionary) {
        send(["type": "message_start", "message": message])
        send(["type": "message_end", "message": message])
    }

    /// The hidden voice envelope a `prompt` carries as `customMessage` (`display: false`):
    /// for a prompt sent with one, this is the run's FIRST message and no user message follows.
    public func hiddenEnvelope(_ content: String, customType: String = "prime_call_voice_envelope") {
        message([
            "role": "custom", "customType": customType, "display": false,
            "content": content, "timestamp": now(),
        ])
    }

    /// A visible custom message, for example a heartbeat prompt.
    public func visibleCustomMessage(_ content: String, customType: String) {
        message([
            "role": "custom", "customType": customType, "display": true,
            "content": content, "timestamp": now(),
        ])
    }

    /// The visible user message of a prompt sent WITHOUT a hidden envelope.
    public func userMessage(_ text: String) {
        message([
            "role": "user",
            "content": [["type": "text", "text": text]],
            "timestamp": now(),
        ])
    }

    /// One model step that calls a tool: assistant `toolUse` message (no visible text),
    /// the tool execution, the `toolResult` message, then the step's `turn_end` and the
    /// next step's `turn_start`.
    public func toolStep(name: String = "bash", resultText: String = "ok") {
        lock.lock()
        toolCallCount += 1
        let callID = "call_\(toolCallCount)"
        lock.unlock()
        message([
            "role": "assistant",
            "content": [
                ["type": "thinking", "thinking": "synthetic reasoning"],
                ["type": "toolCall", "id": callID, "name": name, "arguments": ["command": "echo ok"]],
            ],
            "stopReason": "toolUse",
            "timestamp": now(),
        ])
        send(["type": "tool_execution_start", "toolCallId": callID, "toolName": name, "args": [:] as JSONDictionary])
        send(["type": "tool_execution_end", "toolCallId": callID, "toolName": name, "isError": false])
        let result: JSONDictionary = [
            "role": "toolResult", "toolCallId": callID, "toolName": name,
            "content": [["type": "text", "text": resultText]],
            "isError": false, "timestamp": now(),
        ]
        message(result)
        turnEnd(stopReason: "toolUse", toolResults: [result])
        turnStart()
    }

    /// The final assistant reply of a run (`stopReason: stop`).
    public func assistantText(_ text: String, stopReason: String = "stop") {
        message([
            "role": "assistant",
            "content": [["type": "text", "text": text]],
            "stopReason": stopReason,
            "timestamp": now(),
        ])
    }

    /// The assistant message of an aborted run: thinking only, no text.
    public func abortedAssistantMessage() {
        message([
            "role": "assistant",
            "content": [["type": "thinking", "thinking": ""]],
            "stopReason": "aborted",
            "timestamp": now(),
        ])
    }

    // MARK: Action updates and children

    /// `session_action_update`. `label`/`phase` describe the admitted action
    /// (`active`); omit both for the idle update that follows a run.
    public func actionUpdate(
        followUps: [String] = [],
        phase: String? = nil,
        label: String? = nil
    ) {
        var actions: JSONDictionary = [
            "queuedCount": followUps.count,
            "steering": [] as [String],
            "followUps": followUps,
        ]
        if let label, let phase {
            actions["active"] = ["kind": "turn", "phase": phase, "label": label]
        }
        send(["type": "session_action_update", "actions": actions])
    }

    public func childUpdate(id: String, sessionName: String, status: String, answerPreview: String? = nil) {
        send(FakeDaemonServer.rlmChildUpdate(
            id: id, sessionName: sessionName, status: status, answerPreview: answerPreview
        ))
    }

    // MARK: Whole-run conveniences

    /// The first frames of a run for an own prompt carrying `envelope`:
    /// `agent_start`, `turn_start`, the hidden envelope.
    public func beginRun(envelope: String?, userText: String? = nil) {
        agentStart()
        turnStart()
        if let envelope { hiddenEnvelope(envelope) }
        if let userText { userMessage(userText) }
    }

    /// The remaining frames of a run: `toolSteps` tool loops, the final answer, and the
    /// closing `turn_end`, `agent_end`, idle action update.
    public func finishRun(answer: String, toolSteps: Int = 3) {
        for step in 1...max(toolSteps, 1) where toolSteps > 0 {
            toolStep(resultText: "step \(step) done")
        }
        assistantText(answer)
        turnEnd()
        agentEnd()
        actionUpdate()
    }
}
