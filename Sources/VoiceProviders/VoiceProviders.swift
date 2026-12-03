import CallCore

/// Pluggable foreground voice adapter (requirements A3). Concrete providers
/// (F1 OpenAI-Realtime dialect first) land in M5.
public protocol ForegroundVoiceProvider: Sendable {
    /// Stable identifier of the provider dialect, for example `f1-realtime`.
    var providerID: String { get }
}

public enum VoiceProviders {
    /// F1 (OpenAI-Realtime dialect) is the M5 first voice engine (A3, pc-001);
    /// F2 lands in M7.
    public static let availableProviderIDs: [String] = [OpenAIRealtimeProvider.providerIdentifier]

    /// Scaffold smoke check proving the CallCore dependency links.
    public static func smoke() -> String {
        "voice-providers [\(availableProviderIDs.joined(separator: ", "))] on call-core \(CallCore.version)"
    }
}
