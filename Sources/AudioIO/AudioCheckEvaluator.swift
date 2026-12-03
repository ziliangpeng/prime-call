import Foundation

/// Audio Check (requirements A6/A7, Live-Call Gate): pure, deterministic
/// evaluator for capture quality. The app feeds quiet baseline frames and
/// frames captured during playback; `evaluate()` computes the noise floor,
/// residual echo rise, peak level, and clipping, and returns a structured
/// verdict with a headphone-vs-speaker recommendation.
///
/// No AVFoundation, no clock, no threads — the in-app helper owns any
/// playback/recording choreography and only forwards PCM16 frames here.
public struct AudioCheckEvaluator: Sendable, Equatable {

    public struct Config: Sendable, Equatable {
        public var sampleRate: Double
        /// Baseline mean RMS above this level (dBFS) fails the check.
        public var maxNoiseFloorDbFS: Double
        /// Clipped samples above this percentage fail the check.
        public var maxClippingPercent: Double
        /// Residual echo rise (playback RMS minus baseline RMS, dB) above
        /// this level means speaker mode is not viable — recommend
        /// headphones (tune against docs/spike-s3-audio.md section 5).
        public var speakerModeMaxEchoRiseDb: Double

        public init(
            sampleRate: Double = 24_000,
            maxNoiseFloorDbFS: Double = -55,
            maxClippingPercent: Double = 0.05,
            speakerModeMaxEchoRiseDb: Double = 10
        ) {
            self.sampleRate = sampleRate
            self.maxNoiseFloorDbFS = maxNoiseFloorDbFS
            self.maxClippingPercent = maxClippingPercent
            self.speakerModeMaxEchoRiseDb = speakerModeMaxEchoRiseDb
        }
    }

    public init(config: Config = .init()) {
        self.config = config
    }

    public let config: Config

    // Accumulators (mean RMS is kept as sum + count, so the struct stays
    // small and deterministic).
    private var baselineRmsSum: Double = 0
    private var baselineFrames: Int = 0
    private var playbackRmsSum: Double = 0
    private var playbackFrames: Int = 0
    private var peakLinear: Double = 0
    private var clippedSamples: Int = 0
    private var totalSamples: Int = 0

    /// One quiet-capture frame (no agent playback). Establishes the noise
    /// floor.
    public mutating func addBaselineFrame(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        baselineRmsSum += AudioMath.rms(samples)
        baselineFrames += 1
        accumulateGlobal(samples)
    }

    /// One frame captured while agent audio is playing. Establishes the
    /// residual echo the VAD/STT path would hear after AEC.
    public mutating func addPlaybackFrame(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        playbackRmsSum += AudioMath.rms(samples)
        playbackFrames += 1
        accumulateGlobal(samples)
    }

    /// Computes the report from everything fed so far. Non-destructive.
    public func evaluate() -> AudioCheckReport {
        let baselineRms = baselineFrames > 0 ? baselineRmsSum / Double(baselineFrames) : 0
        let noiseFloorDb = AudioMath.dbfs(baselineRms)
        let peakDb = AudioMath.dbfs(peakLinear)
        let clippingPercent = totalSamples > 0
            ? Double(clippedSamples) / Double(totalSamples) * 100
            : 0

        var residualEchoDb: Double?
        var echoRiseDb: Double?
        if playbackFrames > 0 {
            let echoRms = playbackRmsSum / Double(playbackFrames)
            residualEchoDb = AudioMath.dbfs(echoRms)
            echoRiseDb = residualEchoDb! - noiseFloorDb
        }

        var findings: [String] = []
        var verdict = AudioCheckReport.Verdict.pass
        var recommendation = AudioCheckReport.PlaybackRecommendation.speakers

        if baselineFrames == 0 {
            findings.append("No baseline frames captured; noise floor unknown.")
            verdict = .warning
        } else if noiseFloorDb > config.maxNoiseFloorDbFS {
            findings.append(
                String(format: "Noise floor %.1f dBFS exceeds %.1f dBFS.", noiseFloorDb, config.maxNoiseFloorDbFS)
            )
            verdict = .warning
        }

        if clippingPercent > config.maxClippingPercent {
            findings.append(
                String(format: "Clipping %.2f%% of samples exceeds %.2f%%.", clippingPercent, config.maxClippingPercent)
            )
            verdict = .warning
        }

        if let rise = echoRiseDb {
            if rise > config.speakerModeMaxEchoRiseDb {
                findings.append(
                    String(
                        format: "Residual echo rises %.1f dB above the noise floor during playback; speaker mode is not viable.",
                        rise
                    )
                )
                recommendation = .headphones
                verdict = .warning
            } else {
                findings.append(
                    String(format: "Residual echo rise %.1f dB during playback (within speaker tolerance).", rise)
                )
            }
        } else if verdict == .pass {
            findings.append("No playback frames captured; echo not measured.")
        }

        return AudioCheckReport(
            verdict: verdict,
            recommendation: recommendation,
            noiseFloorDbFS: noiseFloorDb,
            peakDbFS: peakDb,
            clippingPercent: clippingPercent,
            residualEchoDbFS: residualEchoDb,
            echoRiseDb: echoRiseDb,
            findings: findings
        )
    }

    /// Clears everything fed so far.
    public mutating func reset() {
        baselineRmsSum = 0
        baselineFrames = 0
        playbackRmsSum = 0
        playbackFrames = 0
        peakLinear = 0
        clippedSamples = 0
        totalSamples = 0
    }

    private mutating func accumulateGlobal(_ samples: [Int16]) {
        peakLinear = max(peakLinear, AudioMath.peak(samples))
        clippedSamples += Int((AudioMath.clippingFraction(samples) * Double(samples.count)).rounded())
        totalSamples += samples.count
    }
}

/// Structured result of one Audio Check run (requirements A6/A7): metrics in
/// dBFS / percent, a pass/warning verdict, and a headphone-vs-speaker
/// recommendation.
public struct AudioCheckReport: Sendable, Equatable {
    public enum Verdict: String, Equatable, Sendable {
        case pass
        case warning
    }

    public enum PlaybackRecommendation: String, Equatable, Sendable {
        case headphones
        case speakers
    }

    public var verdict: Verdict
    public var recommendation: PlaybackRecommendation
    /// Mean baseline (quiet capture) RMS, dBFS.
    public var noiseFloorDbFS: Double
    /// Peak absolute sample level across all frames, dBFS.
    public var peakDbFS: Double
    /// Percentage of samples at or beyond ±(1 - 1 LSB) of full scale.
    public var clippingPercent: Double
    /// Mean RMS during playback, dBFS (nil when no playback frames).
    public var residualEchoDbFS: Double?
    /// Residual echo rise over the noise floor, dB (nil when not measured).
    public var echoRiseDb: Double?
    /// Human-readable findings, in evaluation order.
    public var findings: [String]

    public init(
        verdict: Verdict,
        recommendation: PlaybackRecommendation,
        noiseFloorDbFS: Double,
        peakDbFS: Double,
        clippingPercent: Double,
        residualEchoDbFS: Double?,
        echoRiseDb: Double?,
        findings: [String]
    ) {
        self.verdict = verdict
        self.recommendation = recommendation
        self.noiseFloorDbFS = noiseFloorDbFS
        self.peakDbFS = peakDbFS
        self.clippingPercent = clippingPercent
        self.residualEchoDbFS = residualEchoDbFS
        self.echoRiseDb = echoRiseDb
        self.findings = findings
    }
}
