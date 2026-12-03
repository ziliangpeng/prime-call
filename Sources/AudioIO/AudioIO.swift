import CallCore

/// Real-time audio pipeline primitives (requirements A6). Landed with the
/// S3 spike (issue #4): `EpochPlayer` (lock-free SPSC ring buffer with atomic
/// epoch playback), `PCMConverter` (24 kHz mono Int16 capture format), and
/// `ManualRenderHarness` (hardware-free offline rendering). The production
/// engine — single `AVAudioEngine`, VoiceProcessingIO, route-change rebuild,
/// two-stage barge-in — lands with M4 (issue for AudioIO). This module is the
/// only one that will ever be allowed to import AVFoundation.
public enum AudioIO {
    /// Flips to true once the pipeline from requirements A6 is implemented.
    public static let pipelineReady = false

    /// Scaffold smoke check proving the CallCore dependency links.
    public static func smoke() -> String {
        "audio-io pipeline-ready=\(pipelineReady) on call-core \(CallCore.version)"
    }
}
