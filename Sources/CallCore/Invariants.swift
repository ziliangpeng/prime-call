import Foundation

/// All 15 architectural invariants (`requirements/architecture.md` A5).
/// Each checker rule below maps 1:1 onto the A5 definition carrying the same number.
public enum InvariantID: String, Equatable, Sendable, Codable, CaseIterable {
    case i1 = "I1"
    case i2 = "I2"
    case i3 = "I3"
    case i4 = "I4"
    case i5 = "I5"
    case i6 = "I6"
    case i7 = "I7"
    case i8 = "I8"
    case i9 = "I9"
    case i10 = "I10"
    case i11 = "I11"
    case i12 = "I12"
    case i13 = "I13"
    case i14 = "I14"
    case i15 = "I15"
}

/// A single invariant violation detected on a reducer transition.
public struct InvariantViolation: Equatable, Sendable, Codable, CustomStringConvertible {
    public let invariant: InvariantID
    public let message: String

    public init(invariant: InvariantID, message: String) {
        self.invariant = invariant
        self.message = message
    }

    public var description: String {
        "[\(invariant.rawValue)] \(message)"
    }
}

/// Optional audio/runtime trace metadata supplied to check the audio-plane
/// invariants (I1, I2, I3, I9): what the player and provider actually did during
/// this step. Everything here is observed by the runtime, not derived from state.
public struct TransitionObservation: Equatable, Sendable {
    /// Playback epochs that actually emitted audio frames during this step (I1).
    public var emittedPlaybackEpochs: [UtteranceID]
    /// The epoch the atomic player currently accepts frames for (I1).
    public var activeAudioEpoch: UtteranceID?
    /// Whether the foreground provider still had an in-flight response when the step
    /// began (I2).
    public var responseInFlight: Bool
    /// Measured barge-in to playback-flush latency (I3).
    public var flushLatencyMilliseconds: Int64?
    /// Truncate offset the provider reported (I3).
    public var truncateReportedMilliseconds: Int64?
    /// Audio actually played when the truncate was issued (I3).
    public var actualPlayedMilliseconds: Int64?
    /// Foreground tool-call to acknowledgement latency (I9).
    public var toolAckLatencyMilliseconds: Int64?

    public init(
        emittedPlaybackEpochs: [UtteranceID] = [],
        activeAudioEpoch: UtteranceID? = nil,
        responseInFlight: Bool = false,
        flushLatencyMilliseconds: Int64? = nil,
        truncateReportedMilliseconds: Int64? = nil,
        actualPlayedMilliseconds: Int64? = nil,
        toolAckLatencyMilliseconds: Int64? = nil
    ) {
        self.emittedPlaybackEpochs = emittedPlaybackEpochs
        self.activeAudioEpoch = activeAudioEpoch
        self.responseInFlight = responseInFlight
        self.flushLatencyMilliseconds = flushLatencyMilliseconds
        self.truncateReportedMilliseconds = truncateReportedMilliseconds
        self.actualPlayedMilliseconds = actualPlayedMilliseconds
        self.toolAckLatencyMilliseconds = toolAckLatencyMilliseconds
    }
}

/// Executable verifier for the architectural invariants I1-I15
/// (`requirements/architecture.md` A5), checked after every reducer step in tests
/// and debug builds. Every rule maps 1:1 onto the A5 definition with the same
/// number — no renumbering.
public enum InvariantChecker {
    public static let maxFlushLatencyMilliseconds: Int64 = 100
    public static let maxToolAckLatencyMilliseconds: Int64 = 100

    public static func check(
        previous: CallState,
        event: TimestampedEvent,
        next: CallState,
        effects: [CallEffect],
        observation: TransitionObservation = TransitionObservation()
    ) -> [InvariantViolation] {
        var violations: [InvariantViolation] = []
        let speaks: [(utteranceID: UtteranceID, kind: UtteranceKind)] = effects.compactMap {
            if case .speak(let utteranceID, _, let kind) = $0 { return (utteranceID, kind) }
            return nil
        }
        let daemonCommands = effects.filter { eff in
            if case .daemonCommand = eff { return true }
            return false
        }
        let segmentEnded = effects.contains { eff in
            if case .sidecarAppend(.segmentEnd) = eff { return true }
            return false
        }
        var drainedUtterance: UtteranceID?
        if case .audio(.playbackDrained(let utteranceID)) = event.event {
            drainedUtterance = utteranceID
        }

        // I1: Single speaker — the player accepts frames only for the utterance that
        // owns the floor; audio from a cancelled or older utterance never plays.
        if let activeEpoch = observation.activeAudioEpoch {
            for played in observation.emittedPlaybackEpochs where played != activeEpoch {
                violations.append(.init(
                    invariant: .i1,
                    message: "Played audio from stale epoch \(played) while active epoch is \(activeEpoch)"
                ))
            }
        }

        // I2: Single in-flight response — .speak is emitted only when no response is
        // in flight and the Floor is Thinking/Open; at most one grant per step.
        if !speaks.isEmpty {
            if observation.responseInFlight {
                violations.append(.init(
                    invariant: .i2,
                    message: ".speak emitted while another response was still in flight"
                ))
            }
            if let previousFloor = previous.voice?.floor {
                switch previousFloor {
                case .open, .thinking:
                    break
                default:
                    violations.append(.init(
                        invariant: .i2,
                        message: ".speak emitted while floor was \(previousFloor), not open/thinking"
                    ))
                }
            }
            if speaks.count > 1 {
                violations.append(.init(
                    invariant: .i2,
                    message: "Multiple .speak effects emitted in one step"
                ))
            }
        }

        // I3: Clean interrupt — after confirmed speech, no frame of an older
        // utterance plays: a confirmed barge-in during agent speech must flush
        // playback and truncate the provider response within the 100 ms budget, and
        // the truncate offset must report actually played audio, not buffered audio.
        if case .audio(.bargeInConfirmed) = event.event {
            if case .agent(let utteranceID, _) = previous.voice?.floor {
                let hasFlush = effects.contains(.flushPlayback(utteranceID: utteranceID))
                let hasTruncate = effects.contains(.truncate(utteranceID: utteranceID))
                if !hasFlush || !hasTruncate {
                    violations.append(.init(
                        invariant: .i3,
                        message: "bargeInConfirmed during agent speech \(utteranceID) must emit flushPlayback and truncate"
                    ))
                }
            }
            if let flushMs = observation.flushLatencyMilliseconds, flushMs > maxFlushLatencyMilliseconds {
                violations.append(.init(
                    invariant: .i3,
                    message: "Flush latency \(flushMs) ms exceeded \(maxFlushLatencyMilliseconds) ms budget"
                ))
            }
        }
        if let reported = observation.truncateReportedMilliseconds,
           let actual = observation.actualPlayedMilliseconds,
           reported != actual {
            violations.append(.init(
                invariant: .i3,
                message: "Truncate reported \(reported) ms != actual played \(actual) ms"
            ))
        }

        // I4: Heard = delivered — an announcement reaches .delivered only on
        // audio(.playbackDrained) for that utterance, never on utt_generated or any
        // other event.
        if let previousQueue = previous.voice?.speechQueue.announcements,
           let nextQueue = next.voice?.speechQueue.announcements {
            let previousDelivered = Set(previousQueue.filter { $0.delivery == .delivered }.map(\.id))
            let newlyDelivered = nextQueue
                .filter { $0.delivery == .delivered && !previousDelivered.contains($0.id) }
                .map(\.id)
            for utteranceID in newlyDelivered where drainedUtterance != utteranceID {
                violations.append(.init(
                    invariant: .i4,
                    message: "Announcement \(utteranceID) marked .delivered without playbackDrained for it"
                ))
            }
        }

        // I5: No silent loss of finals — every final/error announcement ends as
        // delivered, partial + re-offer, or not spoken and visible in the transcript.
        // A durable announcement may leave the pending queue only by draining
        // (delivered) or by the voice segment ending (not spoken; the daemon
        // transcript remains the source of truth).
        if let previousQueue = previous.voice?.speechQueue.announcements {
            let nextIDs = Set(next.voice?.speechQueue.announcements.map(\.id) ?? [])
            for announcement in previousQueue where announcement.isDurable && !nextIDs.contains(announcement.id) {
                if drainedUtterance != announcement.id && !segmentEnded {
                    violations.append(.init(
                        invariant: .i5,
                        message: "Durable announcement \(announcement.id) left the speech queue without draining or a segment end"
                    ))
                }
            }
        }

        // I6: Causal ordering — per task, announcements follow the transcript
        // watermark (asOfSeq is monotonic per task), and nothing is spoken for a
        // task after abort.
        let taskPhases = Dictionary(uniqueKeysWithValues: next.session.tasks.map { ($0.id, $0.phase) })
        for speak in speaks {
            if let announcement = next.voice?.speechQueue.announcements.first(where: { $0.id == speak.utteranceID }),
               let taskID = announcement.taskID,
               let phase = taskPhases[taskID],
               phase == .aborted || phase == .failed {
                violations.append(.init(
                    invariant: .i6,
                    message: "Announcement \(speak.utteranceID) spoken for \(phase) task \(taskID)"
                ))
            }
        }
        if let previousQueue = previous.voice?.speechQueue.announcements {
            let previousIDs = Set(previousQueue.map(\.id))
            var previousMaxSeq: [TaskID: Int64] = [:]
            for announcement in previousQueue {
                guard let taskID = announcement.taskID else { continue }
                previousMaxSeq[taskID] = max(previousMaxSeq[taskID] ?? Int64.min, announcement.asOfSeq)
            }
            for announcement in next.voice?.speechQueue.announcements ?? [] where !previousIDs.contains(announcement.id) {
                guard let taskID = announcement.taskID, let previousMax = previousMaxSeq[taskID] else { continue }
                if announcement.asOfSeq < previousMax {
                    violations.append(.init(
                        invariant: .i6,
                        message: "Announcement \(announcement.id) watermark \(announcement.asOfSeq) is older than task \(taskID) watermark \(previousMax)"
                    ))
                }
            }
        }

        // I7: User provenance — every VoiceCore -> Worker command traces to a user
        // turn or UI action (non-empty turnID; the reducer stamps every command).
        for eff in effects {
            if case .daemonCommand(let turnID, _) = eff, turnID.rawValue.isEmpty {
                violations.append(.init(
                    invariant: .i7,
                    message: "daemonCommand emitted with empty provenance turnID"
                ))
            }
        }

        // I8: Reconnect idempotency — replaying any prefix of daemon events never
        // creates duplicate announcements: the queue never holds two announcements
        // with the same utteranceID, nor two news announcements (final / error /
        // milestone) with identical task, kind, text, and transcript watermark.
        if let queue = next.voice?.speechQueue.announcements {
            let ids = queue.map(\.id)
            if Set(ids).count != ids.count {
                violations.append(.init(
                    invariant: .i8,
                    message: "Duplicate utteranceIDs in SpeechQueue"
                ))
            }
            var seenContent: Set<String> = []
            for announcement in queue where announcement.kind == .final || announcement.kind == .error || announcement.kind == .milestone {
                let key = "\(announcement.taskID?.rawValue ?? "")|\(announcement.kind.rawValue)|\(announcement.text)|\(announcement.asOfSeq)"
                if !seenContent.insert(key).inserted {
                    violations.append(.init(
                        invariant: .i8,
                        message: "Duplicate announcement content in SpeechQueue: \(key)"
                    ))
                }
            }
        }

        // I9: Non-blocking tools — no foreground tool result waits on the Background
        // Agent; acknowledgement stays inside the 100 ms budget.
        if let ackMs = observation.toolAckLatencyMilliseconds, ackMs > maxToolAckLatencyMilliseconds {
            violations.append(.init(
                invariant: .i9,
                message: "Tool ack latency \(ackMs) ms exceeded \(maxToolAckLatencyMilliseconds) ms"
            ))
        }

        // I10: Settle window — a held dispatch is voided by user speech inside the
        // 1.2 s window, never dispatched.
        let isUserSpeech: Bool
        switch event.event {
        case .audio(.speechOnset), .audio(.bargeInConfirmed), .ui(.pushToTalkPressed):
            isUserSpeech = true
        default:
            isUserSpeech = false
        }
        if isUserSpeech, previous.voice?.heldDispatch != nil {
            if next.voice?.heldDispatch != nil {
                violations.append(.init(
                    invariant: .i10,
                    message: "User speech inside the settle window did not void the heldDispatch"
                ))
            }
            if !daemonCommands.isEmpty {
                violations.append(.init(
                    invariant: .i10,
                    message: "User speech inside the settle window dispatched a worker command instead of voiding heldDispatch"
                ))
            }
        }

        // I11: Quiet Text Mode — while the mode is .text there is zero mic capture,
        // zero foreground socket, and zero speech.
        if case .text = next.session.mode {
            for eff in effects {
                switch eff {
                case .startCapture, .foregroundStart, .speak:
                    violations.append(.init(
                        invariant: .i11,
                        message: "Effect emitted while in Text Mode: \(String(describing: eff))"
                    ))
                default:
                    break
                }
            }
        }

        // I12: Pure typed input — composer messages are sent byte-identical in both
        // modes with no voice envelope: a composerSubmitted never emits foreground
        // voice effects, and the daemon command it dispatches carries no envelope.
        if case .ui(.composerSubmitted) = event.event {
            let touchesForeground = effects.contains { eff in
                switch eff {
                case .foregroundStart, .foregroundStop, .speak, .truncate:
                    return true
                default:
                    return false
                }
            }
            if touchesForeground {
                violations.append(.init(
                    invariant: .i12,
                    message: "Typed composerSubmitted emitted foreground voice effect"
                ))
            }
            for eff in daemonCommands {
                if case .daemonCommand(_, let command) = eff {
                    let envelope: String?
                    switch command {
                    case .prompt(_, let hidden), .followUp(_, let hidden), .steer(_, let hidden):
                        envelope = hidden
                    case .abort:
                        envelope = nil
                    }
                    if envelope != nil {
                        violations.append(.init(
                            invariant: .i12,
                            message: "Typed composerSubmitted dispatched a daemon command with a voice envelope"
                        ))
                    }
                }
            }
        }

        // I13: Clean mode switch — entering or exiting Voice Mode emits no worker
        // command, except flushing a held dispatch on the way out.
        switch event.event {
        case .ui(.voiceModeRequested):
            if !daemonCommands.isEmpty {
                violations.append(.init(
                    invariant: .i13,
                    message: "voiceModeRequested emitted a worker command"
                ))
            }
        case .ui(.textModeRequested), .foreground(.disconnected):
            let flushingHeldDispatch = previous.voice?.heldDispatch != nil
            if !flushingHeldDispatch, !daemonCommands.isEmpty {
                violations.append(.init(
                    invariant: .i13,
                    message: "Voice Mode exit emitted a worker command without a held dispatch to flush"
                ))
            }
            if flushingHeldDispatch, daemonCommands.count > 1 {
                violations.append(.init(
                    invariant: .i13,
                    message: "Voice Mode exit emitted multiple worker commands while flushing one held dispatch"
                ))
            }
        default:
            break
        }

        // I14: History stays history — nothing that finished before the current
        // voice segment is spoken (the orientation line excepted): a spoken
        // announcement's transcript watermark must be at or after the segment's
        // start watermark.
        for speak in speaks where speak.kind != .orientation {
            if let announcement = next.voice?.speechQueue.announcements.first(where: { $0.id == speak.utteranceID }),
               let startSeq = next.voice?.startSeq,
               announcement.asOfSeq < startSeq {
                violations.append(.init(
                    invariant: .i14,
                    message: "Announcement \(speak.utteranceID) watermark \(announcement.asOfSeq) predates segment start watermark \(startSeq)"
                ))
            }
        }

        // I15: No lost utterances — every finalized user voice utterance ends as
        // dispatched, foreground-answered (recorded in the sidecar), or a composer
        // draft: each userUtterance sidecar record carries an explicit disposition
        // and non-empty ids.
        for eff in effects {
            if case .sidecarAppend(.userUtterance(let record)) = eff {
                if record.utteranceID.rawValue.isEmpty {
                    violations.append(.init(
                        invariant: .i15,
                        message: "userUtterance sidecar record has empty utteranceID"
                    ))
                }
                if case .dispatched(let turnID) = record.disposition, turnID.rawValue.isEmpty {
                    violations.append(.init(
                        invariant: .i15,
                        message: "userUtterance dispatched disposition has empty turnID"
                    ))
                }
            }
        }

        return violations
    }
}
