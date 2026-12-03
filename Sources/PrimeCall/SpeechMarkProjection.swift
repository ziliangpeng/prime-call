import Foundation

import CallCore

/// One lightweight badge for the transcript timeline (issue #17 Part 1): segment
/// boundaries, user utterances, and voice-only content, projected from the voice
/// sidecar without the full merge machinery.
public struct TimelineSpeechMark: Equatable, Sendable, Identifiable {
    public enum Kind: Equatable, Sendable {
        case segmentStart(reason: VoiceSidecarRecord.SegmentStart.Reason)
        case segmentEnd(reason: VoiceSidecarRecord.SegmentEnd.Reason)
        case userUtterance(transcript: String, disposition: UtteranceDisposition)
        case voiceOnlyMessage(kind: UtteranceKind, text: String)
    }

    public let id: String
    public let segmentID: SegmentID?
    public let utteranceID: UtteranceID?
    public let at: Timestamp
    public let kind: Kind

    public init(
        id: String,
        segmentID: SegmentID?,
        utteranceID: UtteranceID?,
        at: Timestamp,
        kind: Kind
    ) {
        self.id = id
        self.segmentID = segmentID
        self.utteranceID = utteranceID
        self.at = at
        self.kind = kind
    }
}

/// Projects voice-sidecar records into timeline speech marks (issue #17 Part 1).
///
/// Pure and total: latency stamps and delivery records never become marks (they
/// attach to other surfaces), and unknown record shapes cannot appear — the input
/// is already decoded. Marks come back ordered by timestamp, stable in sidecar
/// order on ties.
public enum SpeechMarkProjection {
    public static func project(_ records: [VoiceSidecarRecord]) -> [TimelineSpeechMark] {
        var staged: [(at: Timestamp, order: Int, mark: TimelineSpeechMark)] = []
        for (order, record) in records.enumerated() {
            switch record {
            case .segmentStart(let start):
                staged.append((start.startedAt, order, TimelineSpeechMark(
                    id: "mark-\(order)",
                    segmentID: start.segmentID,
                    utteranceID: nil,
                    at: start.startedAt,
                    kind: .segmentStart(reason: start.reason)
                )))
            case .segmentEnd(let end):
                staged.append((end.endedAt, order, TimelineSpeechMark(
                    id: "mark-\(order)",
                    segmentID: end.segmentID,
                    utteranceID: nil,
                    at: end.endedAt,
                    kind: .segmentEnd(reason: end.reason)
                )))
            case .userUtterance(let utterance):
                staged.append((utterance.at, order, TimelineSpeechMark(
                    id: "mark-\(order)",
                    segmentID: utterance.segmentID,
                    utteranceID: utterance.utteranceID,
                    at: utterance.at,
                    kind: .userUtterance(transcript: utterance.transcript, disposition: utterance.disposition)
                )))
            case .voiceOnlyMessage(let message):
                staged.append((message.at, order, TimelineSpeechMark(
                    id: "mark-\(order)",
                    segmentID: message.segmentID,
                    utteranceID: message.utteranceID,
                    at: message.at,
                    kind: .voiceOnlyMessage(kind: message.kind, text: message.text)
                )))
            case .messageDelivery, .latencyStamp:
                continue
            }
        }
        return staged
            .sorted { lhs, rhs in (lhs.at, lhs.order) < (rhs.at, rhs.order) }
            .map(\.mark)
    }
}
