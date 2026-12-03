import Testing
import Foundation
import VoiceProviders

/// Synthetic WebSocket dialect frame parsing tests for Spike S2 (issue #3):
/// beta + GA event-name shapes, soft-error classification, and >1 MiB frames.

private func data(_ string: String) -> Data {
    Data(string.utf8)
}

// MARK: Event shapes

@Test func betaAudioDeltaParses() {
    let frame = """
    {"type":"response.audio.delta","response_id":"resp_1","item_id":"item_1",\
    "output_index":0,"content_index":0,"delta":"AAAA"}
    """
    let event = RealtimeDialect.parseEvent(data(frame))!
    #expect(event.kind == .responseAudioDelta)
    #expect(event.wireName == "response.audio.delta")
    #expect(event.dialect == .beta)
    #expect(event.responseID == "resp_1")
    #expect(event.itemID == "item_1")
    #expect(event.outputIndex == 0)
    #expect(event.contentIndex == 0)
    #expect(event.audioBase64 == "AAAA")
    #expect(event.transcriptDelta == nil)
}

@Test func gaAudioDeltaParses() {
    let frame = """
    {"type":"response.output_audio.delta","response_id":"resp_2","item_id":"item_2",\
    "output_index":1,"content_index":0,"delta":"BBBB"}
    """
    let event = RealtimeDialect.parseEvent(data(frame))!
    #expect(event.kind == .responseAudioDelta)
    #expect(event.wireName == "response.output_audio.delta")
    #expect(event.dialect == .ga)
    #expect(event.audioBase64 == "BBBB")
}

@Test func betaTranscriptDeltaParses() {
    let frame = """
    {"type":"response.audio_transcript.delta","response_id":"resp_3","item_id":"item_3",\
    "output_index":0,"content_index":0,"delta":"Hello "}
    """
    let event = RealtimeDialect.parseEvent(data(frame))!
    #expect(event.kind == .responseAudioTranscriptDelta)
    #expect(event.dialect == .beta)
    #expect(event.transcriptDelta == "Hello ")
    #expect(event.audioBase64 == nil)
}

@Test func gaTranscriptDeltaParses() {
    let frame = """
    {"type":"response.output_audio_transcript.delta","item_id":"item_4","delta":"world"}
    """
    let event = RealtimeDialect.parseEvent(data(frame))!
    #expect(event.kind == .responseAudioTranscriptDelta)
    #expect(event.dialect == .ga)
    #expect(event.transcriptDelta == "world")
}

@Test func responseLifecycleEventsParse() {
    let created = RealtimeDialect.parseEvent(data(
        #"{"type":"response.created","response":{"id":"resp_9","status":"in_progress"}}"#
    ))!
    #expect(created.kind == .responseCreated)
    #expect(created.responseID == "resp_9")
    #expect(created.responseStatus == "in_progress")

    let done = RealtimeDialect.parseEvent(data(
        #"{"type":"response.done","response":{"id":"resp_9","status":"cancelled","output":[{"type":"message"}]}}"#
    ))!
    #expect(done.kind == .responseDone)
    #expect(done.responseStatus == "cancelled")
    #expect(done.outputItemTypes == ["message"])
}

@Test func conversationItemEventsParse() {
    let created = RealtimeDialect.parseEvent(data(
        #"{"type":"conversation.item.created","item":{"id":"item_5","type":"message","role":"system"}}"#
    ))!
    #expect(created.kind == .conversationItemCreated)
    #expect(created.itemID == "item_5")
    #expect(created.itemRole == "system")

    // GPT-Realtime-2.x endpoints ack item creation with `conversation.item.added`.
    let added = RealtimeDialect.parseEvent(data(
        #"{"type":"conversation.item.added","item":{"id":"item_5b","type":"message","role":"user"}}"#
    ))!
    #expect(added.kind == .conversationItemCreated)
    #expect(added.wireName == "conversation.item.added")
    #expect(added.itemID == "item_5b")
    #expect(added.itemRole == "user")

    let truncated = RealtimeDialect.parseEvent(data(
        #"{"type":"conversation.item.truncated","item_id":"item_6","content_index":0,"audio_end_ms":1234}"#
    ))!
    #expect(truncated.kind == .conversationItemTruncated)
    #expect(truncated.itemID == "item_6")
    #expect(truncated.contentIndex == 0)

    let deleted = RealtimeDialect.parseEvent(data(
        #"{"type":"conversation.item.deleted","item":{"id":"item_7"}}"#
    ))!
    #expect(deleted.kind == .conversationItemDeleted)
    #expect(deleted.itemID == "item_7")
}

@Test func sessionEventsParse() {
    let session = RealtimeDialect.parseEvent(data(
        #"{"type":"session.created","session":{"id":"sess_1"}}"#
    ))!
    #expect(session.kind == .sessionCreated)
    #expect(session.sessionID == "sess_1")

    let updated = RealtimeDialect.parseEvent(data(#"{"type":"session.updated"}"#))!
    #expect(updated.kind == .sessionUpdated)
    #expect(updated.dialect == nil)
}

@Test func errorEventParses() {
    let event = RealtimeDialect.parseEvent(data(
        #"{"type":"error","error":{"type":"invalid_request_error","code":"some_code","message":"boom"}}"#
    ))!
    #expect(event.kind == .error)
    #expect(event.errorType == "invalid_request_error")
    #expect(event.errorCode == "some_code")
    #expect(event.errorMessage == "boom")
}

@Test func unknownEventNameKeepsWireName() {
    let event = RealtimeDialect.parseEvent(data(#"{"type":"rate_limits.updated"}"#))!
    #expect(event.kind == .unknown)
    #expect(event.wireName == "rate_limits.updated")
}

@Test func nonEventFrameReturnsNil() {
    #expect(RealtimeDialect.parseEvent(data(#"{"no_type":true}"#)) == nil)
    #expect(RealtimeDialect.parseEvent(data("not json at all")) == nil)
    #expect(RealtimeDialect.parseEvent(data(#""#)) == nil)
}

// MARK: >1 MiB frames

@Test func oversizedFrameParses() {
    // A single audio-delta frame larger than 1 MiB (several seconds of PCM16
    // base64) must still parse without truncation or failure.
    let pcmBytes = 800_000 // base64 expands it to ~1.07 MiB of frame text
    let payload = Data(count: pcmBytes).base64EncodedString()
    #expect(payload.utf8.count > 1_048_576)
    let frame = #"{"type":"response.output_audio.delta","response_id":"resp_big","item_id":"item_big","delta":"\#(payload)"}"#
    #expect(frame.utf8.count > 1_048_576)

    let event = RealtimeDialect.parseEvent(data(frame))!
    #expect(event.kind == .responseAudioDelta)
    #expect(event.dialect == .ga)
    let decoded = Data(base64Encoded: event.audioBase64!)!
    #expect(decoded.count == pcmBytes)
}

// MARK: Soft-error classification

@Test func benignSoftErrorsClassified() {
    for code in RealtimeDialect.benignSoftErrorCodes {
        let classification = RealtimeDialect.classifyError(code: code, type: "invalid_request_error", message: "m")
        #expect(classification.severity == .benign, "code \(code) should be benign")
    }
    #expect(RealtimeDialect.benignSoftErrorCodes.contains("input_audio_buffer_commit_empty"))
}

@Test func softErrorCausesMapped() {
    let cancelIdle = RealtimeDialect.classifyError(
        code: "response_cancel_not_active", type: "invalid_request_error", message: "no active response")
    #expect(cancelIdle.cause == .cancelWithoutActiveResponse)

    let createActive = RealtimeDialect.classifyError(
        code: "conversation_already_has_active_response", type: "invalid_request_error", message: "already")
    #expect(createActive.cause == .responseAlreadyActive)

    let emptyCommit = RealtimeDialect.classifyError(
        code: "input_audio_buffer_commit_empty", type: "invalid_request_error", message: "buffer too small")
    #expect(emptyCommit.cause == .emptyInputCommit)
}

@Test func unknownAndFatalErrorsClassified() {
    let unknown = RealtimeDialect.classifyError(code: "brand_new_code", type: "server_error", message: "?")
    #expect(unknown.severity == .unknown)
    #expect(unknown.cause == .other)

    let rateLimit = RealtimeDialect.classifyError(code: "rate_limit", type: "rate_limit_error", message: "slow down")
    #expect(rateLimit.severity == .fatal)
    #expect(rateLimit.cause == .rateLimit)

    let quota = RealtimeDialect.classifyError(code: nil, type: nil, message: "You exceeded your quota")
    #expect(quota.severity == .fatal)
}

@Test func errorEventClassification() {
    let event = RealtimeDialect.parseEvent(data(
        #"{"type":"error","error":{"type":"invalid_request_error","code":"conversation_already_has_active_response","message":"A response is already in progress."}}"#
    ))!
    let classification = RealtimeDialect.classifyError(event)
    #expect(classification.severity == .benign)
    #expect(classification.cause == .responseAlreadyActive)
}

// MARK: Function calls (F1 provider, issue #15)

@Test func functionCallFromOutputItemDoneParses() {
    let event = RealtimeDialect.parseEvent(data(
        #"{"type":"response.output_item.done","response_id":"resp_1","output_index":0,"item":{"id":"item_fc","type":"function_call","call_id":"call_1","name":"start_task","arguments":"{\"instruction\":\"deploy\"}"}}"#
    ))!
    #expect(event.kind == .responseOutputItemDone)
    #expect(event.itemType == "function_call")
    #expect(event.itemName == "start_task")
    #expect(event.itemArguments == "{\"instruction\":\"deploy\"}")
    #expect(event.itemCallID == "call_1")
    #expect(event.functionCalls.count == 1)
    #expect(event.functionCalls.first == RealtimeFunctionCall(
        name: "start_task",
        arguments: "{\"instruction\":\"deploy\"}",
        callID: "call_1",
        itemID: "item_fc"
    ))
}

@Test func functionCallsFromResponseDoneOutputParse() {
    let event = RealtimeDialect.parseEvent(data(
        #"{"type":"response.done","response":{"id":"resp_2","status":"completed","output":[{"type":"message"},{"type":"function_call","call_id":"call_2","name":"get_status","arguments":"{}"}]}}"#
    ))!
    #expect(event.kind == .responseDone)
    #expect(event.outputItemTypes == ["message", "function_call"])
    #expect(event.functionCalls.count == 1)
    #expect(event.functionCalls.first?.name == "get_status")
    #expect(event.functionCalls.first?.callID == "call_2")
}

@Test func duplicateFunctionCallsAreDeduplicated() {
    let event = RealtimeDialect.parseEvent(data(
        #"{"type":"response.done","response":{"id":"resp_3","status":"completed","output":[{"type":"function_call","id":"item_x","call_id":"call_3","name":"cancel_task","arguments":"{}"}]}}"#
    ))!
    #expect(event.functionCalls.count == 1)
}

@Test func nonFunctionItemsCarryNoFunctionCalls() {
    let event = RealtimeDialect.parseEvent(data(
        #"{"type":"response.output_item.done","item":{"id":"item_m","type":"message","role":"assistant"}}"#
    ))!
    #expect(event.itemType == "message")
    #expect(event.itemName == nil)
    #expect(event.functionCalls.isEmpty)
}
