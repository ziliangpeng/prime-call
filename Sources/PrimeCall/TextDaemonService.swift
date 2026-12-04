import Foundation

import CallCore
import DaemonKit

/// The typed daemon surface the Text Mode UI depends on (issue #12, requirements A1).
///
/// `CallCore.DaemonClientProtocol` is the core's minimal connect/disconnect/send seam;
/// the single-session window needs `DaemonClient`'s typed session and turn vocabulary
/// (list, create, attach/detach, prompt, steer, stop). This protocol mirrors those
/// method signatures exactly, so the production actor conforms as-is and tests inject
/// a scripted fake — no wrapper duplication between the protocol and the client.
public protocol TextDaemonService: Sendable {
    func connect() async throws
    func disconnect() async

    func listSessions(includeAll: Bool) async throws -> [DaemonClient.SessionSummary]
    func createSession(
        cwd: String?,
        provider: String?,
        model: String?
    ) async throws -> DaemonClient.CreatedSession
    func attach(to sessionID: String) async throws -> DaemonClient.AttachResult
    func detach() async throws

    func prompt(
        _ text: String,
        asFollowUp: Bool,
        hiddenContext: DaemonClient.HiddenCustomMessage?
    ) async throws -> DaemonResponse
    func steer(_ text: String) async throws -> DaemonResponse
    /// Appends a hidden (`display: false`) custom message to the session
    /// transcript (issue #36): the delivery path for a voice-origin steer's
    /// envelope, which the `steer` command itself cannot carry.
    func appendCustomMessage(_ message: DaemonClient.HiddenCustomMessage) async throws
    /// Stop Worker (P6): `abort_and_clear_queue` + `resume_queue`.
    func stop() async throws

    /// Normalized worker events; independent stream per call.
    func events() async -> AsyncStream<WorkerEvent>
}

/// The production client conforms without adapters: every requirement matches a
/// `DaemonClient` method (default arguments on the actor are not part of conformance).
extension DaemonClient: TextDaemonService {}
