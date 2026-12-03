import CallCore

/// Placeholder for the `prime-agent.daemon` v7 Unix-socket client (requirements A1).
/// Framing and Markdown block parsing land in issue #2.
public enum DaemonKit {
    /// Daemon protocol version this client will speak (requirements A1).
    public static let protocolVersion = 7

    /// Scaffold smoke check proving the CallCore dependency links.
    public static func smoke() -> String {
        "daemon-kit protocol v\(protocolVersion) on call-core \(CallCore.version)"
    }
}
