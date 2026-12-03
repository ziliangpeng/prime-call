import CallCore

/// Pluggable foreground voice adapter (requirements A3). Concrete providers
/// (F1 OpenAI-Realtime dialect first) land in M5.
public protocol ForegroundVoiceProvider: Sendable {
    /// Stable identifier of the provider dialect, for example `f1-realtime`.
    var providerID: String { get }
}

public enum VoiceProviders {
    /// Registered voice engines (A3, pc-001): F1 (OpenAI-Realtime dialect) is the
    /// M5 first voice engine; the M3 typed-as-speech text-LLM engine (issue #13)
    /// runs Voice Mode without audio hardware; F2 (pure HTTP STT + chat + TTS,
    /// issue #18) serves OpenAI-compatible endpoints without a Realtime dialect.
    /// All three run the same `ForegroundVoiceProtocol` seam, so the coordinator
    /// switches engines with zero `CallCore` changes.
    public static let availableProviderIDs: [String] = [
        OpenAIRealtimeProvider.providerIdentifier,
        TextForegroundProvider.providerIdentifier,
        F2HTTPVoiceProvider.providerIdentifier,
    ]

    /// Scaffold smoke check proving the CallCore dependency links.
    public static func smoke() -> String {
        "voice-providers [\(availableProviderIDs.joined(separator: ", "))] on call-core \(CallCore.version)"
    }
}
