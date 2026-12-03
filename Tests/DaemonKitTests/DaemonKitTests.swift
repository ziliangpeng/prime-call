import Testing
import Foundation

import DaemonKit

// MARK: - Scaffold smoke

@Test func smokeLinksCallCore() {
    #expect(DaemonKit.protocolVersion == 7)
    #expect(DaemonKit.smoke().contains("call-core"))
}

// MARK: - JSONL framing (verified S1: multiple frames per read, frames spanning reads)

@Test func lineBufferSplitsMultipleFramesInOneRead() {
    var buffer = JSONLineBuffer()
    let lines = buffer.feed(Data("{\"type\":\"a\"}\n{\"type\":\"b\"}\n{\"type\":\"c\"}\n".utf8))
    #expect(lines.map { String(decoding: $0, as: UTF8.self) } == ["{\"type\":\"a\"}", "{\"type\":\"b\"}", "{\"type\":\"c\"}"])
    #expect(buffer.takeIncomplete() == nil)
}

@Test func lineBufferHoldsPartialFramesAcrossReads() {
    var buffer = JSONLineBuffer()
    #expect(buffer.feed(Data("{\"type\":\"resp".utf8)).isEmpty)
    #expect(buffer.feed(Data("onse\",\"id\":\"c1\"}".utf8)).isEmpty)
    let lines = buffer.feed(Data("\n".utf8))
    #expect(lines.map { String(decoding: $0, as: UTF8.self) } == ["{\"type\":\"response\",\"id\":\"c1\"}"])
}

@Test func lineBufferSplitsUtf8MultibyteAcrossReads() {
    var buffer = JSONLineBuffer()
    let payload = "{\"message\":\"你好，世界\"}"
    let bytes = Array((payload + "\n").utf8)
    #expect(buffer.feed(Data(bytes[0..<9])).isEmpty)
    #expect(buffer.feed(Data(bytes[9..<20])).isEmpty)
    let lines = buffer.feed(Data(bytes[20...]))
    #expect(lines.map { String(decoding: $0, as: UTF8.self) } == [payload])
}

@Test func lineBufferStripsCarriageReturnsAndDropsEmptyLines() {
    var buffer = JSONLineBuffer()
    let lines = buffer.feed(Data("{\"a\":1}\r\n\r\n{\"b\":2}\r\n".utf8))
    #expect(lines.map { String(decoding: $0, as: UTF8.self) } == ["{\"a\":1}", "{\"b\":2}"])
    #expect(buffer.takeIncomplete() == nil)
}

@Test func lineBufferExposesUnterminatedTail() {
    var buffer = JSONLineBuffer()
    _ = buffer.feed(Data("{\"done\":1}\n{\"part".utf8))
    let tail = buffer.takeIncomplete()
    #expect(tail.map { String(decoding: $0, as: UTF8.self) } == "{\"part")
    #expect(buffer.takeIncomplete() == nil)
}

// MARK: - Command envelopes

@Test func commandEnvelopeEncodesDeterministicJsonl() throws {
    let line = try CommandEnvelope.line(
        id: "cmd_1",
        clientId: "prime-call-probe:spike-a",
        command: ["type": "steer", "activeSessionId": "session-alpha", "message": "Include the word PINEAPPLE."]
    )
    let expected = """
    {"clientId":"prime-call-probe:spike-a","command":{"activeSessionId":"session-alpha","message":"Include the word PINEAPPLE.","type":"steer"},"id":"cmd_1","protocol":{"name":"prime-agent.daemon","version":7},"type":"command"}
    """
    #expect(line == expected + "\n")
}

// MARK: - Verified S1 frame shapes

private func parse(_ text: String) -> JSONDictionary {
    // Multi-line fixtures are written indented; JSONSerialization rejects leading
    // whitespace inside objects, so normalize each line first.
    let normalized = text.split(separator: "\n", omittingEmptySubsequences: true)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .joined(separator: " ")
    guard let object = JSONText.parseObject(Data(normalized.utf8)) else {
        Issue.record("fixture is not valid JSON: \(normalized)")
        return [:]
    }
    return object
}

@Test func decodesDaemonHello() {
    let hello = DaemonHello.decode(parse("""
    {"type":"daemon_hello","protocol":{"name":"prime-agent.daemon","version":7},
     "schemaId":"protocol-7-schema-30-example","appVersion":"0.10.2",
     "serverCapabilities":["attach_snapshot","chunked_snapshot","abort_and_send_queued"]}
    """))
    #expect(hello != nil)
    #expect(hello?.protocolName == "prime-agent.daemon")
    #expect(hello?.protocolVersion == 7)
    #expect(hello?.appVersion == "0.10.2")
}

@Test func decodesResponseSuccessAndRefusal() {
    let ok = DaemonResponse.decode(parse(
        #"{"type":"response","id":"cmd_1","command":"get_queue","success":true,"data":{"followUp":[],"steering":[]}}"#
    ))
    #expect(ok?.success == true)
    #expect(ok?.commandType == "get_queue")
    #expect(QueueState.decode(ok?.data)?.isEmpty == true)

    let refused = DaemonResponse.decode(parse(
        #"{"type":"response","id":"cmd_2","command":"prompt","success":false,"error":"Cannot admit a session action while queued session input is suspended."}"#
    ))
    #expect(refused?.success == false)
    #expect(refused?.error?.contains("suspended") == true)
}

@Test func decodesAbortedAssistantMessage() {
    let message = WireTranscriptMessage.decode(parse(
        #"{"role":"assistant","content":[{"type":"text","text":""}],"stopReason":"aborted","errorMessage":"Request was aborted","timestamp":1796283593742}"#
    ))
    #expect(message.role == "assistant")
    #expect(message.stopReason == "aborted")
    #expect(message.textContent == "")
}

@Test func assistantTextContentExtractsTextBlocksOnly() {
    let message = WireTranscriptMessage.decode(parse(
        #"{"role":"assistant","content":[{"type":"thinking","thinking":"internal reasoning"},{"type":"text","text":"MAIN-DONE"}],"stopReason":"stop"}"#
    ))
    #expect(message.textContent == "MAIN-DONE")
}

@Test func hiddenCustomMessageIsFlagged() {
    let hidden = WireTranscriptMessage.decode(parse(
        #"{"role":"custom","customType":"prime_call_probe_marker","display":false,"content":"Probe marker: the secret word is ALPHA.","timestamp":1796283067689}"#
    ))
    #expect(hidden.isCustom)
    #expect(hidden.isHiddenCustom)
    #expect(hidden.textContent?.contains("ALPHA") == true)

    let shown = WireTranscriptMessage.decode(parse(
        #"{"role":"custom","customType":"async_bash_completion","display":true,"content":"[bash-done pid: 321 exit:0]","details":{"pid":321,"exitCode":0}}"#
    ))
    #expect(shown.isHiddenCustom == false)
}

@Test func decodesRlmChildUpdateRunningAndDone() {
    let running = RLMChildUpdate.decode(parse(
        #"{"type":"rlm_child_update","child":{"id":"sub-1a2b3c4d","activeSessionId":"child-alpha","sessionName":"s1-probe-child","label":"Reply with exactly: CHILD-DONE.","status":"running","durationMs":0,"model":"example-provider/example-model"}}"#
    ))
    #expect(running?.status == "running")
    #expect(running?.childId == "sub-1a2b3c4d")
    #expect(running?.answerPreview == nil)

    let done = RLMChildUpdate.decode(parse(
        #"{"type":"rlm_child_update","child":{"id":"sub-1a2b3c4d","sessionName":"s1-probe-child","status":"done","durationMs":3111,"answerPreview":"CHILD-DONE"}}"#
    ))
    #expect(done?.status == "done")
    #expect(done?.answerPreview == "CHILD-DONE")
}

@Test func frameRecordClassifiesSideQuestionEventAsBareFrame() {
    let record = FrameRecord(
        receivedAt: Date(),
        raw: parse(
            #"{"type":"side_question_event","activeSessionId":"session-alpha","event":{"id":"sq-alpha","question":"what color is a clear daytime sky?","answer":"blue","status":"complete"}}"#
        ),
        rawLine: ""
    )
    // The event payload has no inner `type`; the frame's own type wins.
    #expect(record.frameType == "side_question_event")
    let update = SideQuestionUpdate.decode(record)
    #expect(update?.id == "sq-alpha")
    #expect(update?.answer == "blue")
    #expect(update?.status == "complete")
}

@Test func decodesSessionActionUpdateQueueAndActiveTurn() {
    let record = FrameRecord(
        receivedAt: Date(),
        raw: parse(
            #"{"type":"session_event","activeSessionId":"session-alpha","event":{"type":"session_action_update","actions":{"queuedCount":1,"steering":["Steering update: include PINEAPPLE."],"followUps":[],"active":{"kind":"turn","phase":"committing","label":"Steering update: include PINEAPPLE."}}}}"#
        ),
        rawLine: ""
    )
    let update = SessionActionUpdate.fromFrame(record)
    #expect(update?.queuedCount == 1)
    #expect(update?.steering == ["Steering update: include PINEAPPLE."])
    #expect(update?.followUps.isEmpty == true)
    #expect(update?.activeKind == "turn")
    #expect(update?.activePhase == "committing")

    let wake = SessionActionUpdate.decode(parse(
        #"{"type":"session_action_update","actions":{"queuedCount":0,"steering":[],"followUps":[],"active":{"kind":"turn","phase":"committing","label":"[child-exited: no-reply child:s1-probe-child] Last assistant text: `CHILD-DONE`"}}}"#
    ))
    #expect(wake?.activeLabel?.hasPrefix("[child-exited:") == true)
}

@Test func decodesChildAgentMessageWake() {
    let record = FrameRecord(
        receivedAt: Date(),
        raw: parse(
            #"{"type":"session_event","activeSessionId":"session-alpha","event":{"type":"message_end","message":{"role":"custom","customType":"agent_message","content":"[agent-message from child:s1-probe-child-2]\n\nCHILD-TWO finished","details":{"senderRole":"child"},"timestamp":1796284800000}}}"#
        ),
        rawLine: ""
    )
    let message = record.sessionEvent.flatMap { WireTranscriptMessage.fromEvent($0) }
    #expect(message?.customType == "agent_message")
    let senderRole = message?.details?["senderRole"] as? String
    #expect(senderRole == "child")
    #expect(message?.textContent?.contains("CHILD-TWO") == true)
}

@Test func queueStateDecodesPurgedEcho() {
    // clear_queue / abort_and_clear_queue echo the purged items in their data.
    let purged = QueueState.decode(parse(
        #"{"followUp":["This is a queued follow-up."],"steering":["Background command finished: [bash-done pid: 321 exit:-15]"]}"#
    ) as JSONDictionary as Any)
    #expect(purged?.followUps == ["This is a queued follow-up."])
    #expect(purged?.steering.first?.contains("bash-done") == true)
    #expect(purged?.isEmpty == false)
}
