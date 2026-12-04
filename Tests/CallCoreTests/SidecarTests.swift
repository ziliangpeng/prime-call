import Testing
import Foundation
@testable import CallCore

// MARK: - Fixtures (synthetic only)

private func sessionID(_ raw: String) -> SessionID { SessionID(raw) }
private func segmentID(_ raw: String) -> SegmentID { SegmentID(raw) }
private func messageID(_ raw: String) -> MessageID { MessageID(raw) }
private func utteranceID(_ raw: String) -> UtteranceID { UtteranceID(raw) }
private func turnID(_ raw: String) -> TurnID { TurnID(raw) }
private func ts(_ ms: Int64) -> Timestamp { Timestamp(millisecondsSinceEpoch: ms) }

private func everyRecordKind() -> [VoiceSidecarRecord] {
    [
        .segmentStart(.init(
            segmentID: segmentID("seg-1"),
            sessionID: sessionID("session-alpha"),
            reason: .initialEntry,
            startedAt: ts(1_000)
        )),
        .segmentEnd(.init(
            segmentID: segmentID("seg-1"),
            reason: .userExit,
            endedAt: ts(90_000)
        )),
        .messageDelivery(.init(
            messageID: messageID("msg-1"),
            segmentID: segmentID("seg-1"),
            utteranceID: utteranceID("utt-1"),
            delivery: .delivered,
            at: ts(2_000)
        )),
        .voiceOnlyMessage(.init(
            segmentID: segmentID("seg-1"),
            utteranceID: utteranceID("utt-2"),
            kind: .smallTalk,
            text: "Hello from a fake session.",
            at: ts(1_500)
        )),
        .userUtterance(.init(
            utteranceID: utteranceID("utt-3"),
            segmentID: segmentID("seg-1"),
            transcript: "Start a build please",
            disposition: .dispatched(turnID: turnID("turn-1")),
            at: ts(1_200)
        )),
        .latencyStamp(.init(
            segmentID: segmentID("seg-1"),
            utteranceID: utteranceID("utt-3"),
            kind: .dispatchToAck,
            milliseconds: 240,
            at: ts(1_400)
        )),
        .latencyStamp(.init(
            segmentID: segmentID("seg-1"),
            utteranceID: utteranceID("utt-4"),
            kind: .speechEndToSTTDone,
            milliseconds: 612,
            at: ts(2_612)
        )),
        .latencyStamp(.init(
            segmentID: segmentID("seg-1"),
            utteranceID: utteranceID("utt-4"),
            kind: .sttDoneToChatDone,
            milliseconds: 890,
            at: ts(3_502)
        )),
        .latencyStamp(.init(
            segmentID: segmentID("seg-1"),
            utteranceID: utteranceID("utt-4"),
            kind: .chatDoneToTTSFirstByte,
            milliseconds: 1_450,
            at: ts(4_952)
        )),
        .latencyStamp(.init(
            segmentID: segmentID("seg-1"),
            utteranceID: utteranceID("utt-4"),
            kind: .ttsFirstByteToFirstFrame,
            milliseconds: 210,
            at: ts(5_162)
        )),
        .latencyStamp(.init(
            segmentID: segmentID("seg-1"),
            utteranceID: utteranceID("utt-4"),
            kind: .speechEndToFirstFrame,
            milliseconds: 3_162,
            at: ts(5_162)
        )),
    ]
}

// MARK: - JSONL codec

@Test func sidecarRoundTripEveryRecordKind() throws {
    let records = everyRecordKind()
    let text = try VoiceSidecar.encodeLines(records)
    let decoded = try VoiceSidecar.decodeLines(text)
    #expect(decoded == records)
}

@Test func sidecarEncodeLineIsCompactSingleLine() throws {
    let record = everyRecordKind()[0]
    let line = try VoiceSidecar.encodeLine(record)
    #expect(!line.contains("\n"))
    #expect(!line.isEmpty)
}

@Test func sidecarEncodingIsDeterministic() throws {
    let record = everyRecordKind()[2]
    #expect(try VoiceSidecar.encodeLine(record) == VoiceSidecar.encodeLine(record))
}

@Test func sidecarDecodeRejectsBlankLine() {
    #expect(throws: VoiceSidecarCodecError.self) {
        _ = try VoiceSidecar.decodeLine("   ")
    }
}

@Test func sidecarDecodeRejectsGarbage() {
    #expect(throws: VoiceSidecarCodecError.self) {
        _ = try VoiceSidecar.decodeLine("this is not json")
    }
}

@Test func sidecarDecodeRejectsValidJSONThatIsNotARecord() {
    #expect(throws: VoiceSidecarCodecError.self) {
        _ = try VoiceSidecar.decodeLine(#"{"unrelated": true}"#)
    }
}

@Test func sidecarDecodeLinesSkipsBlankLines() throws {
    let records = everyRecordKind()
    let text = try VoiceSidecar.encodeLines(records)
    let padded = "\n\n" + text + "\n"
    let decoded = try VoiceSidecar.decodeLines(padded)
    #expect(decoded == records)
}

@Test func sidecarEmptyEncodeIsEmpty() throws {
    #expect(try VoiceSidecar.encodeLines([]) == "")
    #expect(try VoiceSidecar.decodeLines("") == [])
}

// MARK: - Merge: delivery annotations

@Test func mergeAnnotatesDeliveredMessage() {
    let transcript = [
        TranscriptMessage(
            id: messageID("msg-1"), seq: 1, role: .assistant,
            text: "Done.", taskID: nil, turnID: turnID("turn-1"), at: ts(2_000)
        ),
    ]
    let sidecar: [VoiceSidecarRecord] = [
        .messageDelivery(.init(
            messageID: messageID("msg-1"), segmentID: segmentID("seg-1"),
            utteranceID: utteranceID("utt-1"), delivery: .delivered, at: ts(2_500)
        )),
    ]
    let timeline = VoiceSidecar.merge(transcript: transcript, sidecar: sidecar)
    #expect(timeline.entries.count == 1)
    guard case let .daemon(message, annotation) = timeline.entries[0] else {
        Issue.record("expected a daemon entry")
        return
    }
    #expect(message.id == messageID("msg-1"))
    #expect(annotation?.delivery == .delivered)
    #expect(annotation?.segmentID == segmentID("seg-1"))
    #expect(annotation?.utteranceID == utteranceID("utt-1"))
    #expect(timeline.unmatched.isEmpty)
}

@Test func mergeMessageWithoutSidecarHasNoAnnotation() {
    let transcript = [
        TranscriptMessage(
            id: messageID("msg-1"), seq: 1, role: .assistant,
            text: "Done.", taskID: nil, turnID: nil, at: ts(2_000)
        ),
    ]
    let timeline = VoiceSidecar.merge(transcript: transcript, sidecar: [])
    #expect(timeline.entries.count == 1)
    guard case let .daemon(_, annotation) = timeline.entries[0] else {
        Issue.record("expected a daemon entry")
        return
    }
    #expect(annotation == nil)
    #expect(timeline.unmatched.isEmpty)
}

@Test func mergeLastDeliveryRecordWins() {
    let transcript = [
        TranscriptMessage(
            id: messageID("msg-1"), seq: 1, role: .assistant,
            text: "Done.", taskID: nil, turnID: nil, at: ts(2_000)
        ),
    ]
    let sidecar: [VoiceSidecarRecord] = [
        .messageDelivery(.init(
            messageID: messageID("msg-1"), segmentID: segmentID("seg-1"),
            utteranceID: utteranceID("utt-1"), delivery: .dispatched, at: ts(2_100)
        )),
        .messageDelivery(.init(
            messageID: messageID("msg-1"), segmentID: segmentID("seg-1"),
            utteranceID: utteranceID("utt-1"), delivery: .delivered, at: ts(2_500)
        )),
    ]
    let timeline = VoiceSidecar.merge(transcript: transcript, sidecar: sidecar)
    guard case let .daemon(_, annotation) = timeline.entries[0] else {
        Issue.record("expected a daemon entry")
        return
    }
    #expect(annotation?.delivery == .delivered)
}

// MARK: - Merge: orphaned / compacted ids

@Test func mergeOrphanedDeliveryGoesToUnmatchedWithoutError() {
    // The transcript was compacted: msg-9 is gone but the sidecar still references it.
    let transcript = [
        TranscriptMessage(
            id: messageID("msg-1"), seq: 1, role: .assistant,
            text: "Done.", taskID: nil, turnID: nil, at: ts(2_000)
        ),
    ]
    let sidecar: [VoiceSidecarRecord] = [
        .messageDelivery(.init(
            messageID: messageID("msg-9"), segmentID: segmentID("seg-1"),
            utteranceID: utteranceID("utt-9"), delivery: .delivered, at: ts(9_000)
        )),
    ]
    let timeline = VoiceSidecar.merge(transcript: transcript, sidecar: sidecar)
    #expect(timeline.entries.count == 1)
    #expect(timeline.unmatched == [.messageDelivery(.init(
        messageID: messageID("msg-9"), segmentID: segmentID("seg-1"),
        utteranceID: utteranceID("utt-9"), delivery: .delivered, at: ts(9_000)
    ))])
}

@Test func mergeCompactedUserUtteranceGoesToUnmatched() {
    // A dispatched utterance whose turn's transcript message was compacted away.
    let transcript = [
        TranscriptMessage(
            id: messageID("msg-1"), seq: 1, role: .assistant,
            text: "Done.", taskID: nil, turnID: turnID("turn-1"), at: ts(2_000)
        ),
    ]
    let orphan = VoiceSidecarRecord.UserUtterance(
        utteranceID: utteranceID("utt-5"), segmentID: segmentID("seg-1"),
        transcript: "Check the logs", disposition: .dispatched(turnID: turnID("turn-5")), at: ts(5_000)
    )
    let timeline = VoiceSidecar.merge(transcript: transcript, sidecar: [.userUtterance(orphan)])
    #expect(timeline.entries.count == 1)
    #expect(timeline.unmatched == [.userUtterance(orphan)])
    // The I15 audit trail still keeps the utterance itself.
    #expect(timeline.userUtterances == [orphan])
}

@Test func mergeAttachesDispositionToMatchingTurn() {
    let transcript = [
        TranscriptMessage(
            id: messageID("msg-1"), seq: 1, role: .user,
            text: "Start a build please", taskID: nil, turnID: turnID("turn-1"), at: ts(1_000)
        ),
    ]
    let sidecar: [VoiceSidecarRecord] = [
        .userUtterance(.init(
            utteranceID: utteranceID("utt-1"), segmentID: segmentID("seg-1"),
            transcript: "Start a build please",
            disposition: .dispatched(turnID: turnID("turn-1")), at: ts(1_000)
        )),
    ]
    let timeline = VoiceSidecar.merge(transcript: transcript, sidecar: sidecar)
    guard case let .daemon(_, annotation) = timeline.entries[0] else {
        Issue.record("expected a daemon entry")
        return
    }
    #expect(annotation?.disposition == .dispatched(turnID: turnID("turn-1")))
    #expect(timeline.unmatched.isEmpty)
}

// MARK: - Merge: segments

@Test func mergePairsSegmentStartAndEnd() {
    let sidecar: [VoiceSidecarRecord] = [
        .segmentStart(.init(
            segmentID: segmentID("seg-1"), sessionID: sessionID("session-alpha"),
            reason: .initialEntry, startedAt: ts(1_000)
        )),
        .segmentEnd(.init(segmentID: segmentID("seg-1"), reason: .userExit, endedAt: ts(9_000))),
    ]
    let timeline = VoiceSidecar.merge(transcript: [], sidecar: sidecar)
    #expect(timeline.segments.count == 1)
    #expect(timeline.segments[0].start.segmentID == segmentID("seg-1"))
    #expect(timeline.segments[0].end?.reason == .userExit)
    #expect(timeline.unmatched.isEmpty)
}

@Test func mergeOpenSegmentHasNoEnd() {
    let sidecar: [VoiceSidecarRecord] = [
        .segmentStart(.init(
            segmentID: segmentID("seg-1"), sessionID: sessionID("session-alpha"),
            reason: .reentry, startedAt: ts(1_000)
        )),
    ]
    let timeline = VoiceSidecar.merge(transcript: [], sidecar: sidecar)
    #expect(timeline.segments.count == 1)
    #expect(timeline.segments[0].end == nil)
}

@Test func mergeOrphanSegmentEndGoesToUnmatched() {
    let orphanEnd = VoiceSidecarRecord.SegmentEnd(
        segmentID: segmentID("seg-9"), reason: .disconnect, endedAt: ts(9_000)
    )
    let timeline = VoiceSidecar.merge(transcript: [], sidecar: [.segmentEnd(orphanEnd)])
    #expect(timeline.segments.isEmpty)
    #expect(timeline.unmatched == [.segmentEnd(orphanEnd)])
}

@Test func mergeKeepsSegmentOrder() {
    let sidecar: [VoiceSidecarRecord] = [
        .segmentStart(.init(
            segmentID: segmentID("seg-1"), sessionID: sessionID("session-alpha"),
            reason: .initialEntry, startedAt: ts(1_000)
        )),
        .segmentStart(.init(
            segmentID: segmentID("seg-2"), sessionID: sessionID("session-alpha"),
            reason: .reentry, startedAt: ts(5_000)
        )),
        .segmentEnd(.init(segmentID: segmentID("seg-2"), reason: .userExit, endedAt: ts(6_000))),
        .segmentEnd(.init(segmentID: segmentID("seg-1"), reason: .rollover, endedAt: ts(9_000))),
    ]
    let timeline = VoiceSidecar.merge(transcript: [], sidecar: sidecar)
    #expect(timeline.segments.map(\.start.segmentID) == [segmentID("seg-1"), segmentID("seg-2")])
    #expect(timeline.segments[0].end?.reason == .rollover)
    #expect(timeline.segments[1].end?.reason == .userExit)
}

// MARK: - Merge: timeline interleaving

@Test func mergeInterleavesVoiceOnlyContentByTime() {
    let transcript = [
        TranscriptMessage(
            id: messageID("msg-1"), seq: 1, role: .user,
            text: "Hi", taskID: nil, turnID: nil, at: ts(1_000)
        ),
        TranscriptMessage(
            id: messageID("msg-2"), seq: 2, role: .assistant,
            text: "Done.", taskID: nil, turnID: nil, at: ts(5_000)
        ),
    ]
    let smallTalk = VoiceSidecarRecord.VoiceOnlyMessage(
        segmentID: segmentID("seg-1"), utteranceID: utteranceID("utt-2"),
        kind: .smallTalk, text: "Hello from a fake session.", at: ts(3_000)
    )
    let timeline = VoiceSidecar.merge(transcript: transcript, sidecar: [.voiceOnlyMessage(smallTalk)])
    #expect(timeline.entries.count == 3)
    guard case .daemon(let first, _) = timeline.entries[0],
          case .voiceOnly(let middle) = timeline.entries[1],
          case .daemon(let last, _) = timeline.entries[2] else {
        Issue.record("unexpected entry order")
        return
    }
    #expect(first.id == messageID("msg-1"))
    #expect(middle.text == smallTalk.text)
    #expect(last.id == messageID("msg-2"))
}

@Test func mergeDaemonWinsTimestampTies() {
    let transcript = [
        TranscriptMessage(
            id: messageID("msg-1"), seq: 1, role: .assistant,
            text: "Done.", taskID: nil, turnID: nil, at: ts(3_000)
        ),
    ]
    let sidecar: [VoiceSidecarRecord] = [
        .voiceOnlyMessage(.init(
            segmentID: segmentID("seg-1"), utteranceID: utteranceID("utt-1"),
            kind: .smallTalk, text: "Small talk", at: ts(3_000)
        )),
    ]
    let timeline = VoiceSidecar.merge(transcript: transcript, sidecar: sidecar)
    guard case .daemon = timeline.entries[0] else {
        Issue.record("daemon entry must come first on timestamp ties")
        return
    }
}

@Test func mergeEmptyInputsProduceEmptyTimeline() {
    let timeline = VoiceSidecar.merge(transcript: [], sidecar: [])
    #expect(timeline.segments.isEmpty)
    #expect(timeline.entries.isEmpty)
    #expect(timeline.userUtterances.isEmpty)
    #expect(timeline.unmatched.isEmpty)
}

@Test func mergeIgnoresLatencyStamps() {
    let timeline = VoiceSidecar.merge(transcript: [], sidecar: [
        .latencyStamp(.init(
            segmentID: segmentID("seg-1"), utteranceID: utteranceID("utt-1"),
            kind: .bargeInToFlush, milliseconds: 90, at: ts(1_000)
        )),
    ])
    #expect(timeline.entries.isEmpty)
    #expect(timeline.unmatched.isEmpty)
}
