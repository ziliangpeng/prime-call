import Foundation
import Observation

import CallCore
import DaemonKit

/// Connection state of the daemon socket.
public enum DaemonConnectionState: Equatable, Sendable {
    case offline
    case reconnecting
    case connected
}

/// Worker status of the attached session, as shown in the header badge.
public enum WorkerBadge: Equatable, Sendable {
    case idle
    case running
    case needsInput
}

/// The subtle banner above the transcript.
public enum StatusBanner: Equatable, Sendable {
    case needsInput
    case reconnecting
    case offline
    /// A Voice Mode entry failure (for example missing endpoint configuration).
    case voiceError(String)

    public var label: String {
        switch self {
        case .needsInput: return "Needs input"
        case .reconnecting: return "Reconnecting…"
        case .offline: return "Offline"
        case .voiceError(let text): return text
        }
    }
}

/// The Text Mode view model (issue #12): a `@MainActor` projection of one attached
/// Prime Agent session over `TextDaemonService`.
///
/// - Session lifecycle: connect, list sessions, attach / detach / create / switch.
/// - Transcript: live assembly from `transcriptAppended` events (each message streams
///   in as the daemon emits it), deduplicated by message id so a replayed frame can
///   never surface twice (I8 discipline at the UI layer).
/// - Composer (I12): drafts cross to the daemon byte-identical, with no voice
///   envelope. Idle turns send `prompt`; while a turn runs, Return queues a follow-up
///   and ⌘⏎ steers. Stop sends `abort_and_clear_queue` + `resume_queue` (P6).
///
/// The production service is `DaemonClient`; tests inject the scripted fake.
@MainActor @Observable
public final class TextModeViewModel {
    // MARK: - Observable state

    public private(set) var connection: DaemonConnectionState = .offline
    public private(set) var worker: WorkerBadge = .idle
    public private(set) var currentSessionID: String?
    public private(set) var sessions: [DaemonClient.SessionSummary] = []
    public private(set) var transcript: [TranscriptMessage] = []
    /// Follow-ups queued from this client while a turn runs (queue depth drops to 0
    /// once the daemon has delivered them, P6).
    public private(set) var pendingFollowUps: [String] = []
    public private(set) var queueDepth = 0
    /// Live delegated child subagents of the attached session (A4).
    public private(set) var activeChildren: [ChildID] = []
    public private(set) var isStopping = false
    /// True while a `createSession()` create/attach cycle is in flight; gates the
    /// New Session buttons so a double-click never creates two sessions.
    public private(set) var isCreatingSession = false
    public private(set) var lastError: String?
    /// Sessions this app run created itself; everything else is external (P4).
    public private(set) var createdSessionIDs: Set<String> = []

    /// The composer draft. Sent byte-identical (I12).
    public var composerText = ""

    // MARK: - Derived state

    public var isRunning: Bool { worker == .running }

    public var statusBanner: StatusBanner? {
        switch connection {
        case .offline: return .offline
        case .reconnecting: return .reconnecting
        case .connected: return worker == .needsInput ? .needsInput : nil
        }
    }

    public var rows: [TranscriptRow] {
        TranscriptFormatter.rows(from: transcript, streaming: worker == .running)
    }

    /// True when the attached session existed before Prime Call attached to it (P4):
    /// entering Voice Mode on it needs a one-time confirmation.
    public var isCurrentSessionExternal: Bool {
        guard let id = currentSessionID else { return false }
        return !createdSessionIDs.contains(id)
    }

    public var currentSessionTitle: String {
        guard let id = currentSessionID else { return "No session" }
        if let summary = sessions.first(where: { $0.activeSessionId == id }) {
            return SessionSwitcherFilter.displayName(for: summary)
        }
        return id
    }

    // MARK: - Wiring

    private let service: any TextDaemonService
    /// Set by the first `start()` call; guards idempotence.
    @ObservationIgnored private var started = false

    /// `@ObservationIgnored` + `nonisolated(unsafe)`: created and cancelled from
    /// main-actor methods and the deinit; `Task` is Sendable, so cancelling it from
    /// the deinit is safe.
    @ObservationIgnored nonisolated(unsafe) private var eventTask: Task<Void, Never>?

    public init(service: any TextDaemonService) {
        self.service = service
    }

    deinit {
        eventTask?.cancel()
    }

    // MARK: - Lifecycle

    /// Connects and loads the session list, attaching only a preferred session.
    /// With no preferred id nothing is attached: Prime Call never jumps into an
    /// existing session uninvited (the window shows the no-session state until the
    /// user creates or opens one). Idempotent: the window's `.task` may re-run (for
    /// example when the view re-appears), and only the first call connects.
    public func start(preferredSessionID: String? = nil) async {
        guard !started else { return }
        started = true
        do {
            // Subscribe before connecting so the sink exists before any call that
            // can emit events (the attach snapshot).
            subscribeEvents()
            try await service.connect()
            connection = .connected
            await refreshSessions()
            if let preferredSessionID {
                await switchSession(to: preferredSessionID)
            }
        } catch {
            connection = .offline
            lastError = Self.describe(error)
        }
    }

    public func shutdown() async {
        eventTask?.cancel()
        await service.disconnect()
    }

    public func refreshSessions() async {
        do {
            sessions = try await service.listSessions(includeAll: true)
        } catch {
            lastError = Self.describe(error)
        }
    }

    // MARK: - Session switching

    /// Detaches the current session (a failed detach does not block the switch; the
    /// attach surfaces the real connection state) and attaches `sessionID`.
    ///
    /// The session state resets *before* attaching so the attach snapshot streams
    /// into a clean transcript instead of racing the reset.
    public func switchSession(to sessionID: String) async {
        guard sessionID != currentSessionID else { return }
        if currentSessionID != nil {
            try? await service.detach()
        }
        resetSessionState()
        do {
            _ = try await service.attach(to: sessionID)
            currentSessionID = sessionID
            lastError = nil
        } catch {
            lastError = Self.describe(error)
        }
    }

    /// Creates a new session and switches to it. A call while a create is already
    /// in flight is a no-op, so rapid double-clicks create exactly one session.
    public func createSession(cwd: String? = nil, provider: String? = nil, model: String? = nil) async {
        guard !isCreatingSession else { return }
        isCreatingSession = true
        defer { isCreatingSession = false }
        let created: DaemonClient.CreatedSession
        do {
            created = try await service.createSession(cwd: cwd, provider: provider, model: model)
            createdSessionIDs.insert(created.activeSessionId)
        } catch {
            lastError = Self.describe(error)
            return
        }
        await refreshSessions()
        if currentSessionID != nil {
            try? await service.detach()
        }
        resetSessionState()
        do {
            _ = try await service.attach(to: created.activeSessionId)
            currentSessionID = created.activeSessionId
            lastError = nil
        } catch {
            lastError = Self.describe(error)
        }
    }

    private func resetSessionState() {
        transcript = []
        pendingFollowUps = []
        queueDepth = 0
        activeChildren = []
        worker = .idle
        isStopping = false
    }

    // MARK: - Composer (I12: byte-identical plain text, no envelope)

    /// Sends the composer draft: a new prompt while idle, a queued follow-up while a
    /// turn runs. A send failure keeps the draft so nothing is silently lost.
    public func send() async {
        let text = composerText
        guard !text.isEmpty else { return }
        do {
            switch worker {
            case .idle, .needsInput:
                _ = try await service.prompt(text, asFollowUp: false, hiddenContext: nil)
            case .running:
                _ = try await service.prompt(text, asFollowUp: true, hiddenContext: nil)
                pendingFollowUps.append(text)
            }
            composerText = ""
            lastError = nil
        } catch {
            lastError = Self.describe(error)
        }
    }

    /// ⌘⏎ while running: redirects the worker now (S1: committed as a genuine user
    /// message at the next turn boundary).
    public func steer() async {
        let text = composerText
        guard !text.isEmpty, worker == .running else { return }
        do {
            _ = try await service.steer(text)
            composerText = ""
            lastError = nil
        } catch {
            lastError = Self.describe(error)
        }
    }

    /// Stop Worker (P6): `abort_and_clear_queue` + `resume_queue`, then the queued
    /// display drops. No-op when nothing runs and nothing is queued.
    public func stopWorker() async {
        guard worker == .running || queueDepth > 0 else { return }
        isStopping = true
        do {
            try await service.stop()
            pendingFollowUps = []
            lastError = nil
        } catch {
            isStopping = false
            lastError = Self.describe(error)
        }
    }

    // MARK: - Event intake

    private func subscribeEvents() {
        guard eventTask == nil else { return }
        eventTask = Task { [weak self] in
            guard let service = self?.service else { return }
            let stream = await service.events()
            for await event in stream {
                guard let self else { break }
                self.handle(event)
            }
        }
    }

    private func handle(_ event: WorkerEvent) {
        switch event {
        case .connected:
            connection = .connected
        case .disconnected:
            connection = .offline
            isStopping = false
        case .reconnecting:
            connection = .reconnecting
        case .transcriptAppended(let message):
            appendTranscript(message)
        case .turnStarted:
            worker = .running
            isStopping = false
        case .turnEnded(_, let finalText):
            // The needs-user heuristic (A2): the final line of the worker's output
            // ends with a question mark, ASCII or full-width.
            worker = SessionState.needsUserHint(finalText: finalText) ? .needsInput : .idle
            isStopping = false
        case .queueDepth(let depth):
            queueDepth = depth
            if depth == 0 {
                pendingFollowUps = []
            }
        case .childSpawned(let childID, _):
            if !activeChildren.contains(childID) {
                activeChildren.append(childID)
            }
        case .childCompleted(let childID):
            activeChildren.removeAll { $0 == childID }
        case .stalled, .childProgress:
            break
        }
    }

    /// Appends one transcript message; a repeated message id replaces in place instead
    /// of surfacing twice (I8 discipline at the UI layer).
    private func appendTranscript(_ message: TranscriptMessage) {
        if let index = transcript.firstIndex(where: { $0.id == message.id }) {
            transcript[index] = message
        } else {
            transcript.append(message)
        }
    }

    private static func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let text = localized.errorDescription {
            return text
        }
        return String(describing: error)
    }
}
