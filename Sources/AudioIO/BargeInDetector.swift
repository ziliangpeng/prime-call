import Foundation

/// Two-stage barge-in detector (requirements A6): never a raw RMS gate, but
/// sustained-speech stages with echo-aware thresholds.
///
/// - Stage 1 `bargeInTentative`: the user has spoken for `tentativeMs` while
///   the agent is speaking — the caller ducks playback (−12 dB).
/// - Stage 2 `bargeInConfirmed`: speech is sustained to `confirmedMs` — the
///   caller flushes and cancels playback (I3).
///
/// Transient pops and clicks (loud runs shorter than `tentativeMs`) are
/// ignored. A speech drop-back between the two stages cancels the tentative
/// duck (`tentativeCancelled`) without ever emitting a false interrupt. While
/// the agent is not speaking the detector is disarmed and stays silent.
///
/// Pure and deterministic: the caller feeds 24 kHz mono PCM16 frames in
/// capture order. Thresholds must sit above the measured residual echo floor
/// (docs/spike-s3-audio.md section 5); the two stock profiles follow the
/// provisional table in section 6 (headphones 80/150 ms, speakers 120/300 ms).
public struct BargeInDetector: Sendable, Equatable {

    public enum Stage: Equatable, Sendable {
        /// Disarmed or waiting for sustained onset speech.
        case idle
        /// Tentative barge-in active (duck); not yet confirmed.
        case tentative
        /// Confirmed barge-in; latches until `reset()` (the caller flushes).
        case confirmed
    }

    public enum Output: Equatable, Sendable {
        /// Sustained speech reached `tentativeMs` — duck playback.
        case bargeInTentative
        /// Sustained speech reached `confirmedMs` — flush and cancel (I3).
        case bargeInConfirmed
        /// Speech dropped back between the stages — release the duck; no
        /// interrupt is emitted.
        case tentativeCancelled
    }

    public struct Profile: Sendable, Equatable {
        public var sampleRate: Double
        /// RMS level (linear, full scale = 1) counting as speech. Must stay
        /// above the post-AEC residual echo floor while the agent speaks.
        public var speechThreshold: Double
        /// Falling threshold so speech does not flicker on level dips.
        public var continuationThreshold: Double
        /// Sustained speech needed for the tentative stage.
        public var tentativeMs: Double
        /// Sustained speech needed for the confirmed stage.
        public var confirmedMs: Double
        /// Silence tolerated inside the tentative stage before it is
        /// cancelled (inter-word dips).
        public var dropGraceMs: Double

        public init(
            sampleRate: Double = 24_000,
            speechThreshold: Double = 0.012,
            continuationThreshold: Double = 0.006,
            tentativeMs: Double,
            confirmedMs: Double,
            dropGraceMs: Double = 30
        ) {
            self.sampleRate = sampleRate
            self.speechThreshold = speechThreshold
            self.continuationThreshold = continuationThreshold
            self.tentativeMs = tentativeMs
            self.confirmedMs = confirmedMs
            self.dropGraceMs = dropGraceMs
        }

        /// Headphones: residual echo is tiny, so barge-in can be fast
        /// (80 ms tentative / 150 ms confirmed; A6, spike table section 6).
        public static let headphones = Profile(tentativeMs: 80, confirmedMs: 150)

        /// Speakers: thresholds must clear the measured residual echo floor
        /// (120 ms / 300 ms; A6, spike table section 6).
        public static let speakers = Profile(tentativeMs: 120, confirmedMs: 300)
    }

    public let profile: Profile
    public private(set) var stage: Stage = .idle

    /// Milliseconds of sustained speech since the run began (carries across
    /// the idle → tentative transition).
    private var speechRunMs: Double = 0
    /// Milliseconds of consecutive silence inside the tentative stage.
    private var dropRunMs: Double = 0

    public init(profile: Profile = .headphones) {
        self.profile = profile
    }

    /// Processes one captured frame while the agent-speaking state is
    /// `agentSpeaking`, returning the stage transitions it caused (usually
    /// empty).
    public mutating func process(_ frame: [Int16], agentSpeaking: Bool) -> [Output] {
        guard !frame.isEmpty else { return [] }

        // Disarmed: the agent is not speaking, so there is nothing to
        // barge into. A pending tentative duck is released; a confirmed
        // barge-in latches until the caller resets (it owns the flush).
        guard agentSpeaking else {
            if stage == .tentative {
                stage = .idle
                speechRunMs = 0
                dropRunMs = 0
                return [.tentativeCancelled]
            }
            speechRunMs = 0
            dropRunMs = 0
            return []
        }

        let level = AudioMath.rms(frame)
        let durationMs = AudioMath.milliseconds(
            sampleCount: frame.count, sampleRate: profile.sampleRate
        )
        let isSpeech = level >= currentThreshold

        switch stage {
        case .idle:
            if isSpeech {
                speechRunMs += durationMs
                if speechRunMs >= profile.tentativeMs {
                    stage = .tentative
                    dropRunMs = 0
                    return [.bargeInTentative]
                }
            } else {
                // Transient pop/click: the loud run died before tentative.
                speechRunMs = 0
            }

        case .tentative:
            if isSpeech {
                speechRunMs += durationMs
                dropRunMs = 0
                if speechRunMs >= profile.confirmedMs {
                    stage = .confirmed
                    return [.bargeInConfirmed]
                }
            } else {
                dropRunMs += durationMs
                if dropRunMs >= profile.dropGraceMs {
                    // Drop-back before confirmation: release the duck, no
                    // false interrupt.
                    stage = .idle
                    speechRunMs = 0
                    dropRunMs = 0
                    return [.tentativeCancelled]
                }
            }

        case .confirmed:
            break // Latched; the caller flushes and resets.
        }
        return []
    }

    /// Returns to the idle state (e.g. on speech end or after the caller has
    /// flushed playback) without emitting anything.
    public mutating func reset() {
        stage = .idle
        speechRunMs = 0
        dropRunMs = 0
    }

    /// Threshold for the current stage: rising from idle, falling once
    /// speech is established (hysteresis).
    private var currentThreshold: Double {
        stage == .idle ? profile.speechThreshold : profile.continuationThreshold
    }
}
