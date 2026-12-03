import CallCore

/// Placeholder for the real-time audio pipeline (requirements A6): single
/// `AVAudioEngine`, lock-free SPSC ring buffer, atomic epoch playback, and
/// two-stage barge-in. All of that lands with issue #3; this module is the
/// only one that will ever be allowed to import AVFoundation.
public enum AudioIO {
    /// Flips to true once the pipeline from requirements A6 is implemented.
    public static let pipelineReady = false

    /// Scaffold smoke check proving the CallCore dependency links.
    public static func smoke() -> String {
        "audio-io pipeline-ready=\(pipelineReady) on call-core \(CallCore.version)"
    }
}
