/// Worker-event distillation (requirements A2, A4; issue #9).
///
/// `WorkerDistiller` classifies normalized `WorkerEvent`s into at most one distilled
/// announcement per event. It is the single place that decides what worker activity is
/// *speakable* in Voice Mode: a parent turn woken by a tracked child's progress or
/// completion is a task milestone or final and is spoken normally, while unrelated
/// self-woken turns (for example standing heartbeats) are `unsolicited` -- recorded in
/// the transcript, timeline, and pill badge, but suppressed in Voice Mode. Everything
/// here is pure: timestamps arrive with the events, and this file never reads the wall
/// clock, touches AVFoundation, or opens a network connection.

// MARK: - Distilled classification

/// What one worker event distilled into (A4).
public enum DistilledKind: String, Equatable, Sendable, Codable, CaseIterable {
    /// Durable task completion text. Never expires (A4).
    case final
    /// Durable task failure or connection-loss text. Never expires (A4).
    case error
    /// Tracked-child or queue progress for a running task.
    case milestone
    /// A "still working" status beat.
    case liveness
    /// An unrelated self-woken turn (for example a standing heartbeat). Suppressed in
    /// Voice Mode; recorded in transcript, timeline, and pill badge (A4).
    case unsolicited
}

public extension DistilledKind {
    /// The queue utterance kind this distillation paces as. `nil` for `unsolicited`:
    /// it is never enqueued for speech.
    var utteranceKind: UtteranceKind? {
        switch self {
        case .final: .final
        case .error: .error
        case .milestone: .milestone
        case .liveness: .liveness
        case .unsolicited: nil
        }
    }

    /// Durable distillations never expire; pacing may delay but never drop them (A4).
    var isDurable: Bool {
        self == .final || self == .error
    }
}

/// One distilled worker announcement, before it becomes a queued `Announcement`.
public struct DistilledAnnouncement: Equatable, Sendable, Codable {
    public let kind: DistilledKind
    public let text: String
    /// The task this announcement belongs to, when known.
    public let taskID: TaskID?
    /// The worker turn this announcement came from, when known.
    public let turnID: TurnID?
    /// Transcript watermark: announcements follow `asOfSeq` (A4, I6).
    public let asOfSeq: Int64
    /// The announcement appears to ask the user something (A2 heuristic).
    public let needsUser: Bool

    public init(
        kind: DistilledKind,
        text: String,
        taskID: TaskID? = nil,
        turnID: TurnID? = nil,
        asOfSeq: Int64,
        needsUser: Bool
    ) {
        self.kind = kind
        self.text = text
        self.taskID = taskID
        self.turnID = turnID
        self.asOfSeq = asOfSeq
        self.needsUser = needsUser
    }
}

/// The result of distilling one `WorkerEvent`.
public enum Distillation: Equatable, Sendable, Codable {
    /// Nothing to announce.
    case nothing
    /// A speakable announcement (`final`, `error`, `milestone`, or `liveness`).
    case speakable(DistilledAnnouncement)
    /// An unsolicited turn (A4): suppressed in Voice Mode -- spoken only at `chatty`
    /// verbosity -- and recorded in transcript, timeline, and pill badge. `text` is
    /// empty when the turn merely started and carries the turn's final text when it
    /// ended.
    case unsolicited(trigger: String, text: String)
}

// MARK: - Distiller

/// Classifies `WorkerEvent`s into distilled announcements (A4).
///
/// The distiller is reducer-owned state: it remembers each turn's wake reason, its
/// task attribution (learned from transcript messages), the children that reported
/// completion, and the transcript watermark, so `turnEnded` classifies
/// deterministically. It stays a pure value type -- no clocks, no I/O.
public struct WorkerDistiller: Equatable, Sendable, Codable {
    /// Wake reason of every open worker turn.
    public private(set) var turnWakeReasons: [TurnID: WakeReason] = [:]
    /// Task attribution of every open worker turn, learned from transcript messages.
    public private(set) var turnTaskIDs: [TurnID: TaskID] = [:]
    /// Children that reported completion.
    public private(set) var completedChildren: Set<ChildID> = []
    /// Worker turns whose `turnEnded` was already distilled. A reconnect replays
    /// daemon events; a replayed `turnEnded` must never distill a second
    /// announcement (I8).
    public private(set) var endedTurns: Set<TurnID> = []
    /// Highest transcript sequence number seen.
    public private(set) var latestSeq: Int64 = 0

    /// The fixed connection-loss announcement prefix (issue #35): also the
    /// marker `Announcement.isCannedText` keys on, so the locally generated
    /// line never goes through the digester.
    public static let connectionLossText = "Lost connection to the worker"

    public init() {}

    /// The `needsUser` heuristic (A2): the final line of the worker's output ends with
    /// `?` or the full-width equivalent, or carries an explicit question indicator
    /// (a `Question:` / marker line).
    public static func needsUserHint(finalText: String) -> Bool {
        if SessionState.needsUserHint(finalText: finalText) { return true }
        let lines = finalText.split(separator: "\n", omittingEmptySubsequences: true)
        guard let lastLine = lines.last else { return false }
        let marker = trimmed(lastLine).lowercased()
        return marker.hasPrefix("question:")
    }

    /// Whether a `trackedChild` wake is speakable (A4): the child matches a tracked
    /// child, or children are tracked at all. The wake reason itself comes from the
    /// daemon's child tracking, so a child wake with no tracked children anywhere is
    /// the unsolicited fallback.
    public static func isTracked(childID: ChildID, session: SessionState) -> Bool {
        if session.trackedChildren.contains(where: { $0.childID == childID }) { return true }
        return !session.trackedChildren.isEmpty
    }

    /// Records the reducer's task attribution for one worker turn (issue #36):
    /// announcements distilled from that turn carry this task id. A `nil`
    /// taskID clears nothing — an attribution already learned from transcript
    /// messages wins.
    public mutating func attribute(turnID: TurnID, taskID: TaskID?) {
        guard let taskID else { return }
        turnTaskIDs[turnID] = taskID
    }

    /// Distills one worker event. `session` is the `SessionCore` state the event
    /// arrived into.
    @discardableResult
    public mutating func distill(_ event: WorkerEvent, session: SessionState) -> Distillation {
        switch event {
        case .connected, .queueDepth:
            return .nothing

        case .transcriptAppended(let message):
            latestSeq = max(latestSeq, message.seq)
            if let taskID = message.taskID, let turnID = message.turnID {
                turnTaskIDs[turnID] = taskID
            }
            return .nothing

        case .turnStarted(let turnID, let wokenBy):
            turnWakeReasons[turnID] = wokenBy
            if case .unsolicited(let trigger) = wokenBy {
                return .unsolicited(trigger: trigger, text: "")
            }
            return .nothing

        case .turnEnded(let turnID, let finalText):
            return distillTurnEnded(turnID: turnID, finalText: finalText, session: session)

        case .childSpawned, .childProgress:
            // Tracking only: the reducer records the child; the speakable milestone
            // text arrives with the parent turn that the child wake starts.
            return .nothing

        case .childCompleted(let childID):
            completedChildren.insert(childID)
            return .nothing

        case .stalled:
            return .speakable(DistilledAnnouncement(
                kind: .liveness,
                text: "The worker appears stalled; recovering.",
                asOfSeq: latestSeq,
                needsUser: false
            ))

        case .reconnecting:
            return .speakable(DistilledAnnouncement(
                kind: .liveness,
                text: "Reconnecting to the worker.",
                asOfSeq: latestSeq,
                needsUser: false
            ))

        case .disconnected(let reason):
            var text = Self.connectionLossText
            if let reason {
                text += ": " + reason
            }
            text += "."
            return .speakable(DistilledAnnouncement(
                kind: .error,
                text: text,
                asOfSeq: latestSeq,
                needsUser: false
            ))
        }
    }

    /// Classifies one `turnEnded`, using the wake reason recorded at `turnStarted`.
    /// Idempotent (I8): a replayed `turnEnded` for an already-distilled turn
    /// distills to nothing.
    private mutating func distillTurnEnded(
        turnID: TurnID,
        finalText: String,
        session: SessionState
    ) -> Distillation {
        guard !endedTurns.contains(turnID) else { return .nothing }
        endedTurns.insert(turnID)
        let wake = turnWakeReasons.removeValue(forKey: turnID)
        let taskID = turnTaskIDs.removeValue(forKey: turnID)
        let needsUser = Self.needsUserHint(finalText: finalText)
        let text = Self.trimmed(finalText)
        // Whether the attributed task is still open (issue #36): with an
        // attribution, only THAT task's phase counts — a queued follow-up task
        // must not demote the finished task's final to a milestone. Without
        // one, any open task keeps the old "still running" heuristic.
        let taskStillRunning: Bool
        if let taskID {
            if let phase = session.tasks.first(where: { $0.id == taskID })?.phase {
                taskStillRunning = phase == .created || phase == .running
            } else {
                taskStillRunning = false
            }
        } else {
            taskStillRunning = session.tasks.contains { $0.phase == .created || $0.phase == .running }
        }

        switch wake {
        case .unsolicited(let trigger):
            return .unsolicited(trigger: trigger, text: finalText)

        case .trackedChild(let childID):
            // A child this distiller saw complete is tracked by definition: the reducer
            // retires it from `SessionCore.trackedChildren` on childCompleted, but its
            // completion wake is exactly the milestone/final A4 wants spoken (A4).
            guard Self.isTracked(childID: childID, session: session) || completedChildren.contains(childID) else {
                return .unsolicited(trigger: "child:" + childID.rawValue, text: finalText)
            }
            guard !text.isEmpty else { return .nothing }
            // The child finished, or nothing is left running: this wake is the task's
            // final word. Otherwise it is progress (A4).
            let kind: DistilledKind = (completedChildren.contains(childID) || !taskStillRunning)
                ? .final
                : .milestone
            let childTaskID = taskID
                ?? session.trackedChildren.first(where: { $0.childID == childID })?.taskID
            return .speakable(DistilledAnnouncement(
                kind: kind,
                text: text,
                taskID: childTaskID,
                turnID: turnID,
                asOfSeq: latestSeq,
                needsUser: needsUser
            ))

        case .userTurn, nil:
            // A user-initiated turn -- or one whose start the distiller never saw --
            // is always speakable: durable `final` when it answers the user or ends
            // the work, otherwise a progress `milestone`.
            guard !text.isEmpty else { return .nothing }
            let kind: DistilledKind = (needsUser || !taskStillRunning) ? .final : .milestone
            return .speakable(DistilledAnnouncement(
                kind: kind,
                text: text,
                taskID: taskID,
                turnID: turnID,
                asOfSeq: latestSeq,
                needsUser: needsUser
            ))
        }
    }

    /// Trims leading and trailing whitespace without Foundation.
    private static func trimmed(_ text: some StringProtocol) -> String {
        var result = String(text)
        while let first = result.first, first.isWhitespace { result.removeFirst() }
        while let last = result.last, last.isWhitespace { result.removeLast() }
        return result
    }
}
