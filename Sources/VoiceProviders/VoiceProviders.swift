import CallCore

/// Pluggable foreground voice adapter (requirements A3). Concrete providers
/// (F1 OpenAI-Realtime dialect first) land in M5.
public protocol ForegroundVoiceProvider: Sendable {
    /// Stable identifier of the provider dialect, for example `f1-realtime`.
    var providerID: String { get }
}

public enum VoiceProviders {
    /// No concrete providers yet; F1 lands in M5, F2 in M7 (requirements A3).
    public static let availableProviderIDs: [String] = []

    /// Scaffold smoke check proving the CallCore dependency links.
    public static func smoke() -> String {
        "voice-providers [\(availableProviderIDs.joined(separator: ", "))] on call-core \(CallCore.version)"
    }
}
