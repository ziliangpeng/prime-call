import CallCore

/// The `prime-agent.daemon` v7 Unix-socket client (requirements A1, issue #11).
/// Wire framing (`WireFraming`), frame decoding (`DaemonFrames`), the spike-grade
/// blocking client (`DaemonConnection`), and the production actor client
/// (`DaemonClient`, conforming to `CallCore.DaemonClientProtocol`) all live here.
public enum DaemonKit {
    /// Daemon protocol version this client will speak (requirements A1).
    public static let protocolVersion = 7

    /// Smoke check proving the CallCore dependency links.
    public static func smoke() -> String {
        "daemon-kit protocol v\(protocolVersion) on call-core \(CallCore.version)"
    }
}
