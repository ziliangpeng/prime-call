import CallCore

/// Pluggable foreground voice adapter (requirements A3). Concrete providers
/// (F1 OpenAI-Realtime dialect first) land in M5.
public protocol ForegroundVoiceProvider: Sendable {
    /// Stable identifier of the provider dialect, for example `f1-realtime`.
    var providerID: String { get }
}

/// A foreground voice whose user turns can be cancelled outright (issue #34):
/// a push-to-talk press always cancels the in-flight turn — whatever its
/// stage (STT, chat, or TTS) — so a stale reply can never play over the user.
/// The provider cancels the turn's task (which cancels its URLSession
/// requests), closes its conversation history synchronously (missing `tool`
/// results are appended, so no `tool_calls` message is ever left dangling),
/// and emits the cancelled turn's `turnFinished` exactly once.
public protocol CancellableForegroundVoice: ForegroundVoiceProtocol {
    /// Cancels the in-flight user turn at once. A no-op when no turn is in
    /// flight.
    func cancelCurrentTurn() async
}

extension F2HTTPVoiceProvider: CancellableForegroundVoice {}
extension TextForegroundProvider: CancellableForegroundVoice {}
extension OpenAIRealtimeProvider: CancellableForegroundVoice {}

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
