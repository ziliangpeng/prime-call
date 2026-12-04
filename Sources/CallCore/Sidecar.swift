/// The voice sidecar model: JSONL codec and transcript merge (requirements A2, A7;
/// issue #8).
///
/// The daemon transcript stays the single source of truth for session content. The
/// sidecar — one JSONL file per session at a runtime-resolved path — stores only
/// voice-only metadata: per-message delivery state, voice-only small talk, segment
/// boundaries, latency stamps, and user-utterance dispositions.

import Foundation

// MARK: - Records

/// One line of the voice sidecar JSONL file.
public enum VoiceSidecarRecord: Equatable, Sendable, Codable {
    /// Codec version of the record shapes. Bump on any breaking change; decoding
    /// stays permissive so older files keep merging.
    public static let codecVersion = 1

    /// A voice segment opened (A2 unified start path).
    case segmentStart(SegmentStart)
    /// A voice segment closed.
    case segmentEnd(SegmentEnd)
    /// Delivery state of one daemon transcript message.
    case messageDelivery(MessageDelivery)
    /// Foreground-voice-only content that never reaches the daemon transcript
    /// (small talk, call control).
    case voiceOnlyMessage(VoiceOnlyMessage)
    /// How one user voice utterance resolved (I15 audit trail).
    case userUtterance(UserUtterance)
    /// One latency measurement.
    case latencyStamp(LatencyStamp)

    public struct SegmentStart: Equatable, Sendable, Codable {
        /// Why the segment opened — all four reasons share one start path (A2).
        public enum Reason: String, Equatable, Sendable, Codable, CaseIterable {
            case initialEntry
            case reentry
            case rollover
            case reconnect
        }

        public let segmentID: SegmentID
        public let sessionID: SessionID
        public let reason: Reason
        public let startedAt: Timestamp

        public init(segmentID: SegmentID, sessionID: SessionID, reason: Reason, startedAt: Timestamp) {
            self.segmentID = segmentID
            self.sessionID = sessionID
            self.reason = reason
            self.startedAt = startedAt
        }
    }

    public struct SegmentEnd: Equatable, Sendable, Codable {
        public enum Reason: String, Equatable, Sendable, Codable, CaseIterable {
            /// The user left Voice Mode.
            case userExit
            /// The 60-minute rollover closed this segment.
            case rollover
            /// The foreground connection was lost.
            case disconnect
        }

        public let segmentID: SegmentID
        public let reason: Reason
        public let endedAt: Timestamp

        public init(segmentID: SegmentID, reason: Reason, endedAt: Timestamp) {
            self.segmentID = segmentID
            self.reason = reason
            self.endedAt = endedAt
        }
    }

    public struct MessageDelivery: Equatable, Sendable, Codable {
        public let messageID: MessageID
        public let segmentID: SegmentID
        /// The utterance the message was spoken as, if it was spoken.
        public let utteranceID: UtteranceID?
        public let delivery: DeliveryState
        public let at: Timestamp

        public init(
            messageID: MessageID,
            segmentID: SegmentID,
            utteranceID: UtteranceID? = nil,
            delivery: DeliveryState,
            at: Timestamp
        ) {
            self.messageID = messageID
            self.segmentID = segmentID
            self.utteranceID = utteranceID
            self.delivery = delivery
            self.at = at
        }
    }

    public struct VoiceOnlyMessage: Equatable, Sendable, Codable {
        public let segmentID: SegmentID
        public let utteranceID: UtteranceID
        public let kind: UtteranceKind
        public let text: String
        public let at: Timestamp

        public init(
            segmentID: SegmentID,
            utteranceID: UtteranceID,
            kind: UtteranceKind,
            text: String,
            at: Timestamp
        ) {
            self.segmentID = segmentID
            self.utteranceID = utteranceID
            self.kind = kind
            self.text = text
            self.at = at
        }
    }

    public struct UserUtterance: Equatable, Sendable, Codable {
        public let utteranceID: UtteranceID
        public let segmentID: SegmentID
        /// Verbatim speech-to-text transcript, may contain errors.
        public let transcript: String
        public let disposition: UtteranceDisposition
        public let at: Timestamp

        public init(
            utteranceID: UtteranceID,
            segmentID: SegmentID,
            transcript: String,
            disposition: UtteranceDisposition,
            at: Timestamp
        ) {
            self.utteranceID = utteranceID
            self.segmentID = segmentID
            self.transcript = transcript
            self.disposition = disposition
            self.at = at
        }
    }

    public struct LatencyStamp: Equatable, Sendable, Codable {
        public enum Kind: String, Equatable, Sendable, Codable, CaseIterable {
            case dispatchToAck
            case ackToSpeechStart
            case bargeInToFlush
            case drainToDelivered
            /// Per-stage turn latency (issue #35): speech end (push-to-talk
            /// release / VAD end) to the finalized STT transcript.
            case speechEndToSTTDone
            /// STT transcript to the first streamed chat chunk (issue #35
            /// part 2: the real chat-first-token stamp).
            case sttDoneToChatFirstToken
            /// STT transcript to the completed chat reply.
            case sttDoneToChatDone
            /// Completed chat reply to the first TTS audio. With the
            /// sentence-1 cut (issue #35 part 2) TTS can start before the chat
            /// completes — the stamp is negative then and measures the overlap.
            case chatDoneToTTSFirstByte
            /// First TTS audio to the first sample actually rendered.
            case ttsFirstByteToFirstFrame
            /// Speech end to the first rendered sample — the total perceived
            /// latency of the turn.
            case speechEndToFirstFrame
        }

        public let segmentID: SegmentID
        public let utteranceID: UtteranceID
        public let kind: Kind
        public let milliseconds: Int64
        public let at: Timestamp

        public init(
            segmentID: SegmentID,
            utteranceID: UtteranceID,
            kind: Kind,
            milliseconds: Int64,
            at: Timestamp
        ) {
            self.segmentID = segmentID
            self.utteranceID = utteranceID
            self.kind = kind
            self.milliseconds = milliseconds
            self.at = at
        }
    }
}

// MARK: - Codec

/// A JSONL codec failure. Decoding never throws for unknown ids — only for lines
/// that are not valid JSON or not a sidecar record.
public struct VoiceSidecarCodecError: Error, Equatable, Sendable {
    public enum Problem: String, Equatable, Sendable, Codable {
        case blankLine
        case malformedJSON
        case notASidecarRecord
    }

    public let line: String
    public let problem: Problem

    public init(line: String, problem: Problem) {
        self.line = line
        self.problem = problem
    }
}

/// JSONL codec for `VoiceSidecarRecord`: one compact JSON object per line, keys
/// sorted for deterministic output (flight recorder, `prime-call-probe replay`).
public enum VoiceSidecar {
    /// Encodes one record as a single compact JSON line (no trailing newline).
    public static func encodeLine(_ record: VoiceSidecarRecord) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(record)
        return String(decoding: data, as: UTF8.self)
    }

    /// Decodes one JSONL line into a record.
    public static func decodeLine(_ line: String) throws -> VoiceSidecarRecord {
        let trimmed = line.trimmingWhitespace()
        guard !trimmed.isEmpty else {
            throw VoiceSidecarCodecError(line: line, problem: .blankLine)
        }
        do {
            return try JSONDecoder().decode(VoiceSidecarRecord.self, from: Data(trimmed.utf8))
        } catch is DecodingError {
            throw VoiceSidecarCodecError(line: line, problem: .notASidecarRecord)
        } catch {
            throw VoiceSidecarCodecError(line: line, problem: .malformedJSON)
        }
    }

    /// Encodes records as a JSONL document (newline-terminated unless empty).
    public static func encodeLines(_ records: [VoiceSidecarRecord]) throws -> String {
        guard !records.isEmpty else { return "" }
        return try records.map(encodeLine).joined(separator: "\n") + "\n"
    }

    /// Decodes a whole JSONL document. Blank lines are skipped; every other line
    /// must decode.
    public static func decodeLines(_ text: String) throws -> [VoiceSidecarRecord] {
        var records: [VoiceSidecarRecord] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let candidate = String(line).trimmingWhitespace()
            guard !candidate.isEmpty else { continue }
            records.append(try decodeLine(candidate))
        }
        return records
    }
}

extension String {
    /// Trims ASCII and Unicode whitespace from both ends without Foundation.
    fileprivate func trimmingWhitespace() -> String {
        var result = Substring(self)
        while let first = result.first, first.isWhitespace {
            result = result.dropFirst()
        }
        while let last = result.last, last.isWhitespace {
            result = result.dropLast()
        }
        return String(result)
    }
}

// MARK: - Merge

/// Voice-only metadata attached to a transcript message during a merge.
public struct VoiceAnnotation: Equatable, Sendable, Codable {
    public let segmentID: SegmentID?
    public let utteranceID: UtteranceID?
    public let delivery: DeliveryState?
    public let disposition: UtteranceDisposition?

    public init(
        segmentID: SegmentID? = nil,
        utteranceID: UtteranceID? = nil,
        delivery: DeliveryState? = nil,
        disposition: UtteranceDisposition? = nil
    ) {
        self.segmentID = segmentID
        self.utteranceID = utteranceID
        self.delivery = delivery
        self.disposition = disposition
    }
}

/// The merged timeline: the daemon transcript enriched with voice-only metadata (A2).
public struct MergedTimeline: Equatable, Sendable, Codable {
    /// One voice segment: a start record paired with its end record, or `nil` when
    /// the segment never closed.
    public struct SegmentSpan: Equatable, Sendable, Codable {
        public let start: VoiceSidecarRecord.SegmentStart
        public let end: VoiceSidecarRecord.SegmentEnd?

        public init(start: VoiceSidecarRecord.SegmentStart, end: VoiceSidecarRecord.SegmentEnd?) {
            self.start = start
            self.end = end
        }
    }

    /// One timeline entry: a daemon transcript message (with its voice annotation,
    /// if any) or voice-only content.
    public enum Entry: Equatable, Sendable, Codable {
        case daemon(TranscriptMessage, annotation: VoiceAnnotation?)
        case voiceOnly(VoiceSidecarRecord.VoiceOnlyMessage)
    }

    /// Voice segments in start order.
    public let segments: [SegmentSpan]
    /// Time-ordered timeline: daemon messages and voice-only content interleaved by
    /// timestamp (daemon first on ties).
    public let entries: [Entry]
    /// All user-utterance records in sidecar order (I15 audit trail).
    public let userUtterances: [VoiceSidecarRecord.UserUtterance]
    /// Sidecar records whose anchor id is missing from the transcript — compacted
    /// away or lost. Merging never throws for them; they are reported here instead.
    public let unmatched: [VoiceSidecarRecord]

    public init(
        segments: [SegmentSpan],
        entries: [Entry],
        userUtterances: [VoiceSidecarRecord.UserUtterance],
        unmatched: [VoiceSidecarRecord]
    ) {
        self.segments = segments
        self.entries = entries
        self.userUtterances = userUtterances
        self.unmatched = unmatched
    }
}

extension VoiceSidecar {
    /// Projects the daemon transcript (source of truth) together with the voice
    /// sidecar into one timeline (issue #8).
    ///
    /// Robustness rules:
    /// - Delivery records for message ids absent from the transcript (compacted or
    ///   lost) never throw; they land in `unmatched`.
    /// - A user utterance dispatched to a turn whose transcript message is gone
    ///   lands in `unmatched`.
    /// - Duplicate delivery records for the same message id: the last one wins.
    /// - A `segmentEnd` without a matching start lands in `unmatched`; a start
    ///   without an end closes with `end: nil`.
    public static func merge(
        transcript: [TranscriptMessage],
        sidecar: [VoiceSidecarRecord]
    ) -> MergedTimeline {
        var deliveriesByMessage: [MessageID: VoiceSidecarRecord.MessageDelivery] = [:]
        var dispositionsByTurn: [TurnID: UtteranceDisposition] = [:]
        var voiceOnlyMessages: [VoiceSidecarRecord.VoiceOnlyMessage] = []
        var userUtterances: [VoiceSidecarRecord.UserUtterance] = []
        var pendingStarts: [VoiceSidecarRecord.SegmentStart] = []
        var spans: [MergedTimeline.SegmentSpan] = []
        var matchedEndSegmentIDs: Set<SegmentID> = []

        for record in sidecar {
            switch record {
            case .segmentStart(let start):
                pendingStarts.append(start)
            case .segmentEnd(let end):
                if let index = pendingStarts.firstIndex(where: { $0.segmentID == end.segmentID }) {
                    spans.append(MergedTimeline.SegmentSpan(start: pendingStarts.remove(at: index), end: end))
                    matchedEndSegmentIDs.insert(end.segmentID)
                }
            case .messageDelivery(let delivery):
                deliveriesByMessage[delivery.messageID] = delivery
            case .voiceOnlyMessage(let message):
                voiceOnlyMessages.append(message)
            case .userUtterance(let utterance):
                userUtterances.append(utterance)
                if case .dispatched(let turnID) = utterance.disposition {
                    dispositionsByTurn[turnID] = utterance.disposition
                }
            case .latencyStamp:
                break
            }
        }
        // Segments that never closed (still open, or the end record was lost).
        for start in pendingStarts {
            spans.append(MergedTimeline.SegmentSpan(start: start, end: nil))
        }
        // Report segments in start order (pairing above appends in close order).
        spans = spans
            .enumerated()
            .sorted { lhs, rhs in
                (lhs.element.start.startedAt, lhs.offset) < (rhs.element.start.startedAt, rhs.offset)
            }
            .map(\.element)

        let messagesByID = Dictionary(uniqueKeysWithValues: transcript.map { ($0.id, $0) })
        let messageIDByTurn = transcript.reduce(into: [TurnID: MessageID]()) { map, message in
            if let turnID = message.turnID {
                map[turnID] = message.id
            }
        }

        // Second pass, in sidecar order, to report orphaned anchors deterministically.
        var unmatched: [VoiceSidecarRecord] = []
        for record in sidecar {
            switch record {
            case .segmentEnd(let end) where !matchedEndSegmentIDs.contains(end.segmentID):
                unmatched.append(record)
            case .messageDelivery(let delivery) where messagesByID[delivery.messageID] == nil:
                unmatched.append(record)
            case .userUtterance(let utterance):
                if case .dispatched(let turnID) = utterance.disposition,
                   messageIDByTurn[turnID] == nil {
                    unmatched.append(record)
                }
            default:
                break
            }
        }

        // Build the interleaved timeline: daemon messages and voice-only content,
        // ordered by timestamp; on ties daemon entries come first and keep seq order.
        var staged: [(at: Timestamp, rank: Int, seq: Int64, entry: MergedTimeline.Entry)] = []
        for message in transcript {
            let delivery = deliveriesByMessage[message.id]
            var disposition: UtteranceDisposition?
            if let turnID = message.turnID {
                disposition = dispositionsByTurn[turnID]
            }
            let annotation: VoiceAnnotation?
            if let delivery, let disposition {
                annotation = VoiceAnnotation(
                    segmentID: delivery.segmentID,
                    utteranceID: delivery.utteranceID,
                    delivery: delivery.delivery,
                    disposition: disposition
                )
            } else if let delivery {
                annotation = VoiceAnnotation(
                    segmentID: delivery.segmentID,
                    utteranceID: delivery.utteranceID,
                    delivery: delivery.delivery
                )
            } else if let disposition {
                annotation = VoiceAnnotation(disposition: disposition)
            } else {
                annotation = nil
            }
            staged.append((message.at, 0, message.seq, .daemon(message, annotation: annotation)))
        }
        for message in voiceOnlyMessages {
            staged.append((message.at, 1, 0, .voiceOnly(message)))
        }
        staged.sort { lhs, rhs in
            (lhs.at, lhs.rank, lhs.seq) < (rhs.at, rhs.rank, rhs.seq)
        }

        return MergedTimeline(
            segments: spans,
            entries: staged.map(\.entry),
            userUtterances: userUtterances,
            unmatched: unmatched
        )
    }
}
