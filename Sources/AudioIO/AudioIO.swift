import CallCore

/// Real-time audio pipeline primitives (requirements A6). Landed with the
/// S3 spike (issue #4): `EpochPlayer` (lock-free SPSC ring buffer with atomic
/// epoch playback), `PCMConverter` (24 kHz mono Int16 capture format), and
/// `ManualRenderHarness` (hardware-free offline rendering). The production
/// engine landed with M4 (issue #14): `AudioPipeline` — a single
/// `AVAudioEngine` with VoiceProcessingIO, route-change rebuild, local VAD,
/// two-stage barge-in, and the Audio Check evaluator. This module is the
/// only one that will ever be allowed to import AVFoundation.
public enum AudioIO {
    /// Flips to true once the pipeline from requirements A6 is implemented.
    public static let pipelineReady = true
    /// Scaffold smoke check proving the CallCore dependency links.
    public static func smoke() -> String {
        "audio-io pipeline-ready=\(pipelineReady) on call-core \(CallCore.version)"
    }
}
