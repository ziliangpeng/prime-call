import Foundation

/// Local energy voice-activity detector (requirements A6, baseline
/// endpointing): RMS threshold with onset hysteresis, a hangover window that
/// bridges brief inter-word pauses, and clean speech-end detection.
///
/// Pure and deterministic: no AVFoundation, no clock, no threads. The caller
/// feeds 24 kHz mono PCM16 frames in capture order (any frame size) and
/// receives the normalized `LocalVAD.Output` transitions; audio is streamed
/// only between onset and end (A6).
public struct LocalVAD: Sendable, Equatable {

    /// Per-frame speech/silence decision for the most recently processed
    /// frame.
    public enum Decision: String, Equatable, Sendable {
        case speech
        case silence
    }

    /// Normalized transitions, mapped 1:1 onto `CallCore.AudioEvent`.
    public enum Output: Equatable, Sendable {
        case speechOnset
        case speechEnded
    }

    public enum Phase: Equatable, Sendable {
        /// Waiting for sustained speech above the onset threshold.
        case idle
        /// Speech active; hangover bridges gaps below the continuation
        /// threshold.
        case speaking
    }

    public struct Config: Sendable, Equatable {
        /// Capture rate of the fed frames (the voice pipeline target, A6).
        public var sampleRate: Double
        /// RMS level (linear, full scale = 1) that counts as speech while
        /// idle. Rising threshold — higher than `continuationThreshold`
        /// (onset hysteresis).
        public var onsetThreshold: Double
        /// RMS level that counts as speech while already speaking. Falling
        /// threshold — lower, so speech does not flicker on level dips.
        public var continuationThreshold: Double
        /// Sustained speech duration needed before `speechOnset` fires.
        public var onsetMs: Double
        /// Silence duration tolerated inside speech before `speechEnded`
        /// fires (A6 baseline: 600 ms).
        public var hangoverMs: Double

        public init(
            sampleRate: Double = 24_000,
            onsetThreshold: Double = 0.010,
            continuationThreshold: Double = 0.006,
            onsetMs: Double = 30,
            hangoverMs: Double = 600
        ) {
            self.sampleRate = sampleRate
            self.onsetThreshold = onsetThreshold
            self.continuationThreshold = continuationThreshold
            self.onsetMs = onsetMs
            self.hangoverMs = hangoverMs
        }
    }

    public let config: Config
    public private(set) var phase: Phase = .idle
    public private(set) var lastDecision: Decision?

    /// Milliseconds of consecutive speech in the idle phase (onset run).
    private var onsetRunMs: Double = 0
    /// Milliseconds of consecutive silence in the speaking phase (hangover).
    private var hangoverRunMs: Double = 0

    public init(config: Config = .init()) {
        self.config = config
    }

    public var isSpeechActive: Bool { phase == .speaking }

    /// Processes one frame and returns the transitions it caused (usually
    /// empty).
    public mutating func process(_ frame: [Int16]) -> [Output] {
        guard !frame.isEmpty else { return [] }
        let level = AudioMath.rms(frame)
        let durationMs = AudioMath.milliseconds(
            sampleCount: frame.count, sampleRate: config.sampleRate
        )

        switch phase {
        case .idle:
            if level >= config.onsetThreshold {
                onsetRunMs += durationMs
                lastDecision = .speech
                if onsetRunMs >= config.onsetMs {
                    phase = .speaking
                    hangoverRunMs = 0
                    return [.speechOnset]
                }
            } else {
                onsetRunMs = 0
                lastDecision = .silence
            }

        case .speaking:
            if level >= config.continuationThreshold {
                hangoverRunMs = 0
                lastDecision = .speech
            } else {
                hangoverRunMs += durationMs
                lastDecision = .silence
                if hangoverRunMs >= config.hangoverMs {
                    phase = .idle
                    onsetRunMs = 0
                    hangoverRunMs = 0
                    return [.speechEnded]
                }
            }
        }
        return []
    }

    /// Returns to the initial state without emitting anything.
    public mutating func reset() {
        phase = .idle
        onsetRunMs = 0
        hangoverRunMs = 0
        lastDecision = nil
    }
}
