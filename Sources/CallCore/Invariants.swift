import Foundation

/// All 15 architectural invariants (`requirements/architecture.md` A5).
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

/// Optional audio/runtime trace metadata supplied to check audio-plane invariants I1–I4 & I9.
public struct TransitionObservation: Equatable, Sendable {
    public var emittedPlaybackEpochs: [UtteranceID]
    public var activeAudioEpoch: UtteranceID?
    public var localVADOwned: Bool
    public var flushLatencyMilliseconds: Int64?
    public var truncateReportedMilliseconds: Int64?
    public var actualPlayedMilliseconds: Int64?
    public var toolAckLatencyMilliseconds: Int64?

    public init(
        emittedPlaybackEpochs: [UtteranceID] = [],
        activeAudioEpoch: UtteranceID? = nil,
        localVADOwned: Bool = true,
        flushLatencyMilliseconds: Int64? = nil,
        truncateReportedMilliseconds: Int64? = nil,
        actualPlayedMilliseconds: Int64? = nil,
        toolAckLatencyMilliseconds: Int64? = nil
    ) {
        self.emittedPlaybackEpochs = emittedPlaybackEpochs
        self.activeAudioEpoch = activeAudioEpoch
        self.localVADOwned = localVADOwned
        self.flushLatencyMilliseconds = flushLatencyMilliseconds
        self.truncateReportedMilliseconds = truncateReportedMilliseconds
        self.actualPlayedMilliseconds = actualPlayedMilliseconds
        self.toolAckLatencyMilliseconds = toolAckLatencyMilliseconds
    }
}

/// Executable verifier for invariants I1–I15 checked after every reducer step.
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

        // I1: No audio from a cancelled/old utterance ever plays after flush (epoch match).
        if let activeEpoch = observation.activeAudioEpoch {
            for played in observation.emittedPlaybackEpochs where played != activeEpoch {
                violations.append(.init(
                    invariant: .i1,
                    message: "Played audio from stale epoch \(played) while active epoch is \(activeEpoch)"
                ))
            }
        }

        // I2: Floor arbitration / VAD ownership stays local (no server-side VAD takeover).
        if !observation.localVADOwned {
            violations.append(.init(
                invariant: .i2,
                message: "Audio/floor arbitration ownership left local controller"
            ))
        }

        // I3: Hard barge-in flushes playback within budget (<= 100 ms) and emits flush + truncate when speaking.
        if case .audio(.bargeInConfirmed) = event.event {
            if case .agent(let uttID, _) = previous.voice?.floor {
                let hasFlush = effects.contains(.flushPlayback(utteranceID: uttID))
                let hasTruncate = effects.contains(.truncate(utteranceID: uttID))
                if !hasFlush || !hasTruncate {
                    violations.append(.init(
                        invariant: .i3,
                        message: "bargeInConfirmed during agent speech \(uttID) must emit flushPlayback and truncate"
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

        // I4: Truncate timestamp matches actual played audio (not buffered/sent audio).
        if let reported = observation.truncateReportedMilliseconds,
           let actual = observation.actualPlayedMilliseconds,
           reported != actual {
            violations.append(.init(
                invariant: .i4,
                message: "Truncate reported \(reported) ms != actual played \(actual) ms"
            ))
        }

        // I5: Single Floor owner & VoiceState existence strictly matches Mode.
        switch next.session.mode {
        case .voice(let segID):
            if next.voice == nil {
                violations.append(.init(invariant: .i5, message: "Mode is .voice(\(segID)) but VoiceState is nil"))
            } else if next.voice?.segmentID != segID {
                violations.append(.init(invariant: .i5, message: "VoiceState segmentID mismatch with Mode"))
            }
        case .text, .enteringVoice, .exitingVoice:
            if next.voice != nil {
                violations.append(.init(invariant: .i5, message: "Mode is \(next.session.mode) but VoiceState is non-nil"))
            }
        }
        let speakEffects = effects.filter { if case .speak = $0 { return true }; return false }
        if speakEffects.count > 1 {
            violations.append(.init(invariant: .i5, message: "Multiple concurrent .speak effects emitted in one step"))
        }

        // I6: 1.2s settle window voids held dispatch if user resumes speaking before settle fires.
        if case .audio(.speechOnset) = event.event, previous.voice?.heldDispatch != nil {
            if next.voice?.heldDispatch != nil {
                violations.append(.init(invariant: .i6, message: "speechOnset did not void pending heldDispatch"))
            }
            let dispatchedWorker = effects.contains { if case .daemonCommand = $0 { return true }; return false }
            if dispatchedWorker {
                violations.append(.init(invariant: .i6, message: "speechOnset dispatched worker command instead of voiding heldDispatch"))
            }
        }

        // I7: Every daemon command carries a non-empty provenance turnID.
        for eff in effects {
            if case .daemonCommand(let turnID, _) = eff, turnID.rawValue.isEmpty {
                violations.append(.init(invariant: .i7, message: "daemonCommand emitted with empty provenance turnID"))
            }
        }

        // I8: Duplicate transcript sequence replay never creates duplicate announcements:
        // replay idempotency is proven in reducer tests; here the queue must never hold
        // two announcements with the same utteranceID.
        if let q = next.voice?.speechQueue.announcements {
            let ids = q.map(\.id)
            if Set(ids).count != ids.count {
                violations.append(.init(invariant: .i8, message: "Duplicate utteranceIDs in SpeechQueue"))
            }
        }

        // I9: Tool calls return immediately (<= 100 ms); toolCall never blocks waiting for worker completion.
        if let ackMs = observation.toolAckLatencyMilliseconds, ackMs > maxToolAckLatencyMilliseconds {
            violations.append(.init(invariant: .i9, message: "Tool ack latency \(ackMs) ms exceeded \(maxToolAckLatencyMilliseconds) ms"))
        }

        // I10: Announcement marked .delivered ONLY on audio(.playbackDrained).
        let isPlaybackDrained: Bool
        if case .audio(.playbackDrained) = event.event { isPlaybackDrained = true } else { isPlaybackDrained = false }
        if !isPlaybackDrained, let prevQ = previous.voice?.speechQueue.announcements, let nextQ = next.voice?.speechQueue.announcements {
            let prevDelivered = Set(prevQ.filter { $0.delivery == .delivered }.map(\.id))
            let newlyDelivered = nextQ.filter { $0.delivery == .delivered && !prevDelivered.contains($0.id) }
            if !newlyDelivered.isEmpty {
                violations.append(.init(invariant: .i10, message: "Announcement marked .delivered without playbackDrained event"))
            }
        }

        // I11: Every .speak effect must have a matching .setPlaybackEpoch in the same step (tools: none announcement path).
        for eff in effects {
            if case .speak(let uttID, _, _) = eff {
                if !effects.contains(.setPlaybackEpoch(utteranceID: uttID)) {
                    violations.append(.init(invariant: .i11, message: "speak(\(uttID)) emitted without matching setPlaybackEpoch"))
                }
            }
        }

        // I12: Typed composer input NEVER triggers foreground effects (even in Voice Mode).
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
                violations.append(.init(invariant: .i12, message: "Typed composerSubmitted emitted foreground voice effect"))
            }
        }

        // I13: Exiting Voice Mode NEVER aborts/stops the Background Agent (emits zero .abort daemon commands).
        if case .ui(.textModeRequested) = event.event {
            let abortedWorker = effects.contains { eff in
                if case .daemonCommand(_, .abort) = eff { return true }
                return false
            }
            if abortedWorker {
                violations.append(.init(invariant: .i13, message: "textModeRequested emitted daemon .abort command"))
            }
        }

        // I14: Exiting Voice Mode with a heldDispatch flushes it (never silently drops).
        if case .ui(.textModeRequested) = event.event, previous.voice?.heldDispatch != nil {
            let emittedDaemonCmd = effects.contains { if case .daemonCommand = $0 { return true }; return false }
            if !emittedDaemonCmd {
                violations.append(.init(invariant: .i14, message: "textModeRequested dropped heldDispatch without dispatching"))
            }
        }

        // I15: Every finalized userUtterance sidecar record has an explicit disposition (dispatched / foregroundAnswered / composerDraft) and non-empty utteranceID.
        for eff in effects {
            if case .sidecarAppend(.userUtterance(let rec)) = eff {
                if rec.utteranceID.rawValue.isEmpty {
                    violations.append(.init(invariant: .i15, message: "userUtterance sidecar record has empty utteranceID"))
                }
                if case .dispatched(let tid) = rec.disposition, tid.rawValue.isEmpty {
                    violations.append(.init(invariant: .i15, message: "userUtterance dispatched disposition has empty turnID"))
                }
            }
        }

        return violations
    }
}
