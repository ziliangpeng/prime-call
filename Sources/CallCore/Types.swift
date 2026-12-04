/// Pure-Swift domain types for Prime Call (requirements A1–A3; issue #8).
///
/// Everything here is an immutable-friendly value type: `Sendable`, `Equatable`, and
/// `Codable`, so reducer state can be snapshotted by the flight recorder and replayed
/// from JSONL scenarios. Time appears only as `Timestamp` values produced by an
/// injected `ClockProtocol` (A1) — this module never reads the wall clock, touches
/// AVFoundation, or opens a network connection.

// MARK: - Identifiers

/// A distinct identifier kind, so task ids, utterance ids, turn ids, etc. cannot be
/// mixed up by accident.
public protocol CallIDTag: Sendable {
    /// Short human-readable label used in debug descriptions.
    static var label: String { get }
}

/// A strongly-typed identifier backed by a string.
public struct CallID<Tag: CallIDTag>: Sendable, Hashable, Comparable, Codable, CustomStringConvertible {
    /// The raw identifier string as used on the wire.
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var description: String {
        "\(Tag.label):\(rawValue)"
    }

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum SessionIDTag: CallIDTag { public static let label = "session" }
public enum SegmentIDTag: CallIDTag { public static let label = "segment" }
public enum TaskIDTag: CallIDTag { public static let label = "task" }
public enum ChildIDTag: CallIDTag { public static let label = "child" }
public enum UtteranceIDTag: CallIDTag { public static let label = "utterance" }
public enum TurnIDTag: CallIDTag { public static let label = "turn" }
public enum MessageIDTag: CallIDTag { public static let label = "message" }

/// A Prime Agent session id.
public typealias SessionID = CallID<SessionIDTag>
/// One voice segment (initial entry, re-entry, rollover, or reconnect; A2).
public typealias SegmentID = CallID<SegmentIDTag>
/// A background task tracked by `SessionCore`.
public typealias TaskID = CallID<TaskIDTag>
/// A delegated child subagent tracked by `SessionCore` (A4).
public typealias ChildID = CallID<ChildIDTag>
/// One user or agent utterance inside a voice segment.
public typealias UtteranceID = CallID<UtteranceIDTag>
/// One worker turn (daemon conversation turn).
public typealias TurnID = CallID<TurnIDTag>
/// One message of the daemon transcript.
public typealias MessageID = CallID<MessageIDTag>

// MARK: - Time

/// A deterministic point in time. Produced only by an injected `ClockProtocol` (A1);
/// the core never reads the wall clock itself, so tests replay time exactly.
public struct Timestamp: Sendable, Hashable, Comparable, Codable {
    /// Milliseconds since the Unix epoch.
    public let millisecondsSinceEpoch: Int64

    public init(millisecondsSinceEpoch: Int64) {
        self.millisecondsSinceEpoch = millisecondsSinceEpoch
    }

    /// The epoch origin used by virtual clocks in tests and fixtures.
    public static let zero = Timestamp(millisecondsSinceEpoch: 0)

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.millisecondsSinceEpoch < rhs.millisecondsSinceEpoch
    }

    /// Returns this timestamp shifted by `milliseconds`.
    public func adding(_ milliseconds: Int64) -> Timestamp {
        Timestamp(millisecondsSinceEpoch: millisecondsSinceEpoch + milliseconds)
    }

    /// Milliseconds from `self` to `other` (positive when `other` is later).
    public func milliseconds(until other: Timestamp) -> Int64 {
        other.millisecondsSinceEpoch - millisecondsSinceEpoch
    }
}

// MARK: - Mode

/// Top-level mode region (A2): `Text -> EnteringVoice -> Voice -> ExitingVoice -> Text`.
/// It lives on `SessionState` because it also covers both text-mode end states;
/// `VoiceState` exists only while the mode is inside a voice segment.
public enum Mode: Equatable, Sendable, Hashable, Codable {
    case text
    case enteringVoice
    case voice(segmentID: SegmentID)
    case exitingVoice
}

// MARK: - SessionCore

/// `SessionCore` worker region (A2): state of the Background Agent the session is
/// attached to.
public enum WorkerState: String, Equatable, Sendable, Codable, CaseIterable {
    case offline
    case starting
    case idle
    case running
    case steerPending
    case aborting
    case stalled
    case reconnecting
}

/// Why a worker turn woke (A4): a tracked child's progress or completion is a task
/// milestone or final and is spoken normally; unrelated self-woken turns (for example
/// standing heartbeats) are `unsolicited` and surface in the timeline and pill only.
public enum WakeReason: Equatable, Sendable, Codable {
    case userTurn(turnID: TurnID)
    case trackedChild(childID: ChildID)
    case unsolicited(trigger: String)
}

/// Where a task came from: spoken inside a voice segment, typed in the composer, or
/// created outside Prime Call entirely (A2).
public enum TaskOrigin: Equatable, Sendable, Codable {
    case voice(segmentID: SegmentID)
    case typed
    case external
}

/// Lifecycle phase of a background task.
public enum TaskPhase: String, Equatable, Sendable, Codable, CaseIterable {
    case created
    case running
    case completed
    case aborted
    case failed
}

/// A background task tracked by `SessionCore`, derived from the daemon transcript (A2).
public struct AgentTask: Equatable, Sendable, Codable {
    public let id: TaskID
    public var title: String
    public var instruction: String
    public var origin: TaskOrigin
    public var phase: TaskPhase
    public var createdAt: Timestamp

    public init(
        id: TaskID,
        title: String,
        instruction: String,
        origin: TaskOrigin,
        phase: TaskPhase = .created,
        createdAt: Timestamp
    ) {
        self.id = id
        self.title = title
        self.instruction = instruction
        self.origin = origin
        self.phase = phase
        self.createdAt = createdAt
    }
}

/// A delegated child subagent tracked by `SessionCore` (A4): its progress and
/// completion wakeups count as task milestones, not unsolicited turns.
public struct TrackedChild: Equatable, Sendable, Codable {
    public let childID: ChildID
    /// The task this child was spawned for, when known.
    public let taskID: TaskID?
    public let spawnedAt: Timestamp

    public init(childID: ChildID, taskID: TaskID? = nil, spawnedAt: Timestamp) {
        self.childID = childID
        self.taskID = taskID
        self.spawnedAt = spawnedAt
    }
}

/// Queue/steer tracking (A2): follow-ups queued while the worker runs, and the text
/// of a steer that is in flight.
public struct QueueSteerState: Equatable, Sendable, Codable {
    /// Instructions queued while the worker was already running (sent as follow-ups).
    public var queuedFollowUps: [String] = []
    /// The steer text currently in flight, if any.
    public var pendingSteer: String?

    public init(queuedFollowUps: [String] = [], pendingSteer: String? = nil) {
        self.queuedFollowUps = queuedFollowUps
        self.pendingSteer = pendingSteer
    }
}

/// `SessionCore` — lives whenever a session is open, in Text or Voice mode (A2).
public struct SessionState: Equatable, Sendable, Codable {
    public var mode: Mode = .text
    public var worker: WorkerState = .offline
    /// Tasks in creation order.
    public var tasks: [AgentTask] = []
    /// Delegated child subagents currently tracked (A4).
    public var trackedChildren: [TrackedChild] = []
    public var queueSteer = QueueSteerState()
    /// The worker's latest output appears to ask the user something (heuristic below).
    public var needsUser = false

    public init(
        mode: Mode = .text,
        worker: WorkerState = .offline,
        tasks: [AgentTask] = [],
        trackedChildren: [TrackedChild] = [],
        queueSteer: QueueSteerState = QueueSteerState(),
        needsUser: Bool = false
    ) {
        self.mode = mode
        self.worker = worker
        self.tasks = tasks
        self.trackedChildren = trackedChildren
        self.queueSteer = queueSteer
        self.needsUser = needsUser
    }

    /// The `needsUser` heuristic (A2): the final line of the worker's output ends with
    /// a question mark, ASCII or full-width.
    public static func needsUserHint(finalText: String) -> Bool {
        let lines = finalText.split(separator: "\n", omittingEmptySubsequences: true)
        guard var lastLine = lines.last else { return false }
        while let last = lastLine.last, last.isWhitespace {
            lastLine = lastLine.dropLast()
        }
        return lastLine.hasSuffix("?") || lastLine.hasSuffix("？")
    }
}

// MARK: - VoiceCore

/// Kind of an agent utterance. Pacing rules key off these (A4).
public enum UtteranceKind: String, Equatable, Sendable, Codable, CaseIterable {
    /// The one-time catch-up line spoken at segment start (I14 exception).
    case orientation
    /// Call control and small talk answered by the foreground voice itself.
    case smallTalk
    /// Tracked-child or queue progress for a running task.
    case milestone
    /// "Still working" liveness beats while a task runs.
    case liveness
    /// Durable task completion text. Never expires (A4).
    case final
    /// Durable task failure text. Never expires (A4).
    case error
}

/// Floor region (A2): who owns the single speaking slot.
public enum Floor: Equatable, Sendable, Codable {
    case open
    case user
    case thinking
    case agent(utteranceID: UtteranceID, kind: UtteranceKind)
    case draining
}

/// Delivery state of an announcement (A4, I4, I5). `delivered` is reached only via
/// `playbackDrained` for that utterance — never via `utt_generated`.
public enum DeliveryState: Equatable, Sendable, Codable {
    /// Created, waiting for its turn in the queue.
    case pending
    /// Sent to the foreground voice provider.
    case dispatched
    /// Playback drained. The only terminal "heard" state (I4).
    case delivered
    /// Interrupted mid-playback; a durable announcement is re-offered (A4).
    case partial
    /// Voided — for example a held dispatch superseded by user speech inside the
    /// settle window (I10).
    case superseded
    /// Explicitly not spoken, but visible in the transcript (I5).
    case notSpoken
    /// Liveness beat whose speech TTL elapsed.
    case expired
}

/// One agent announcement, from creation to delivery (A4).
public struct Announcement: Equatable, Sendable, Codable {
    public let id: UtteranceID
    /// The task this announcement belongs to, if any.
    public let taskID: TaskID?
    public let kind: UtteranceKind
    public let text: String
    /// Transcript watermark this announcement is based on; announcements for a task
    /// follow `asOfSeq` and nothing is spoken after `abort` (I6).
    public let asOfSeq: Int64
    public let createdAt: Timestamp
    /// Speech TTL. `nil` for durable kinds (`final`, `error`) — they never expire (A4).
    public let expiresAt: Timestamp?
    public var delivery: DeliveryState

    public init(
        id: UtteranceID,
        taskID: TaskID? = nil,
        kind: UtteranceKind,
        text: String,
        asOfSeq: Int64,
        createdAt: Timestamp,
        expiresAt: Timestamp? = nil,
        delivery: DeliveryState = .pending
    ) {
        self.id = id
        self.taskID = taskID
        self.kind = kind
        self.text = text
        self.asOfSeq = asOfSeq
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.delivery = delivery
    }

    /// Durable announcements never expire (A4).
    public var isDurable: Bool {
        kind == .final || kind == .error
    }
}

/// The pending announcement queue, in speak order (A4 pacing).
public struct SpeechQueue: Equatable, Sendable, Codable {
    public var announcements: [Announcement] = []

    public init(announcements: [Announcement] = []) {
        self.announcements = announcements
    }

    /// Durable (`final` / `error`) announcements, which pacing may delay but never drop.
    public var durable: [Announcement] {
        announcements.filter(\.isDurable)
    }
}

/// How a user voice utterance resolved (I15): dispatched to the Background Agent,
/// answered by the foreground voice itself, or parked as a composer draft.
public enum UtteranceDisposition: Equatable, Sendable, Codable {
    case dispatched(turnID: TurnID)
    case foregroundAnswered
    case composerDraft
}

/// Links region: provenance of each user voice utterance in this segment (I7, I15).
public struct UtteranceLink: Equatable, Sendable, Codable {
    public let utteranceID: UtteranceID
    public let segmentID: SegmentID
    /// Verbatim speech-to-text transcript, may contain errors.
    public var transcript: String
    public var disposition: UtteranceDisposition

    public init(
        utteranceID: UtteranceID,
        segmentID: SegmentID,
        transcript: String,
        disposition: UtteranceDisposition
    ) {
        self.utteranceID = utteranceID
        self.segmentID = segmentID
        self.transcript = transcript
        self.disposition = disposition
    }
}

/// All user-utterance links of the current segment.
public struct Links: Equatable, Sendable, Codable {
    public var utterances: [UtteranceLink] = []

    public init(utterances: [UtteranceLink] = []) {
        self.utterances = utterances
    }

    public func link(for utteranceID: UtteranceID) -> UtteranceLink? {
        utterances.first { $0.utteranceID == utteranceID }
    }
}

/// One compact entry of the TaskBoard handed to the foreground voice (A2).
public struct TaskBoardEntry: Equatable, Sendable, Codable {
    public let taskID: TaskID
    public let title: String
    /// Compact current-state summary, ≤ the per-task budget.
    public let summary: String
    public let phase: TaskPhase

    public init(taskID: TaskID, title: String, summary: String, phase: TaskPhase) {
        self.taskID = taskID
        self.title = title
        self.summary = summary
        self.phase = phase
    }
}

/// Compact TaskBoard (A2): the deterministic `< 50 ms` catch-up board rebuilt from
/// `SessionCore` at every segment (re)start — initial entry, re-entry, 60-minute
/// rollover, and foreground reconnect all use the same path.
public struct TaskBoard: Equatable, Sendable, Codable {
    /// Hard per-task summary budget: ~300 tokens at ~4 characters per token.
    public static let maxEntryCharacters = 1_200

    public var entries: [TaskBoardEntry]

    public init(entries: [TaskBoardEntry] = []) {
        self.entries = entries.map(Self.compacted)
    }

    /// Truncates a summary to the per-task budget, marking the cut with an ellipsis.
    public static func compacted(_ entry: TaskBoardEntry) -> TaskBoardEntry {
        guard entry.summary.count > maxEntryCharacters else { return entry }
        let cut = entry.summary.prefix(maxEntryCharacters - 3)
        return TaskBoardEntry(
            taskID: entry.taskID,
            title: entry.title,
            summary: "\(cut)...",
            phase: entry.phase
        )
    }
}

/// A foreground tool dispatch held for the settle window (A4, I10). Only
/// `start_task` and `update_task` are ever held — `cancel_task` dispatches
/// immediately. `updateTask` carries an explicit target task id when the model
/// gave one or a running/created task existed at hold time; `nil` otherwise —
/// the idle path creates its task at dispatch time, so no task id is burned on
/// a hold that may still be voided (issue #36).
public enum DispatchRequest: Equatable, Sendable, Codable {
    case startTask(instruction: String, title: String?)
    case updateTask(taskID: TaskID?, instruction: String)
}

/// One dispatched daemon turn awaiting its `turnStarted` (issue #36): the
/// reducer's provenance `turnID` and the task the turn was dispatched for, in
/// dispatch order. Popped (FIFO) by `turnStarted(wokenBy: .userTurn)` to
/// attribute the daemon's turn to its task.
public struct DispatchedTurnTask: Equatable, Sendable, Codable {
    public let turnID: TurnID
    public let taskID: TaskID?

    public init(turnID: TurnID, taskID: TaskID?) {
        self.turnID = turnID
        self.taskID = taskID
    }
}

/// The held-dispatch slot of `VoiceCore` (A4): at most one held dispatch at a time.
/// If the user resumes speaking inside the settle window, the dispatch is voided
/// (`superseded`).
public struct HeldDispatch: Equatable, Sendable, Codable {
    /// Default settle window length (A4): 1.2 s.
    public static let settleWindowMilliseconds: Int64 = 1_200

    public let request: DispatchRequest
    /// User provenance (I7): the turn this dispatch traces back to.
    public let turnID: TurnID
    /// The verbatim speech-to-text transcript of the utterance that produced
    /// this dispatch (issue #36): the `Heard:` line of the voice envelope sent
    /// with the daemon command. Empty when there is no transcript (F1 spoken
    /// turns today).
    public let transcript: String
    public let heldAt: Timestamp
    /// The settle window this dispatch waits out (issue #35): zero in
    /// push-to-talk, `settleWindowMilliseconds` in hands-free.
    public let settleWindowMilliseconds: Int64

    public init(
        request: DispatchRequest,
        turnID: TurnID,
        transcript: String = "",
        heldAt: Timestamp,
        settleWindowMilliseconds: Int64 = HeldDispatch.settleWindowMilliseconds
    ) {
        self.request = request
        self.turnID = turnID
        self.transcript = transcript
        self.heldAt = heldAt
        self.settleWindowMilliseconds = settleWindowMilliseconds
    }

    /// True once the settle window has fully elapsed at `now`.
    public func isSettled(at now: Timestamp) -> Bool {
        heldAt.milliseconds(until: now) >= settleWindowMilliseconds
    }
}

/// `VoiceCore` — lives only inside an active voice segment (A2).
public struct VoiceState: Equatable, Sendable, Codable {
    public let segmentID: SegmentID
    public var floor: Floor = .open
    public var speechQueue = SpeechQueue()
    public var links = Links()
    public var taskBoard = TaskBoard()
    /// Held-dispatch slot (A4); `nil` when nothing is being held.
    public var heldDispatch: HeldDispatch?
    /// Transcript watermark at segment start (I14): announcements whose `asOfSeq`
    /// is below this predates the segment — history, never spoken (orientation
    /// excepted).
    public var startSeq: Int64 = 0

    public init(
        segmentID: SegmentID,
        floor: Floor = .open,
        speechQueue: SpeechQueue = SpeechQueue(),
        links: Links = Links(),
        taskBoard: TaskBoard = TaskBoard(),
        heldDispatch: HeldDispatch? = nil,
        startSeq: Int64 = 0
    ) {
        self.segmentID = segmentID
        self.floor = floor
        self.speechQueue = speechQueue
        self.links = links
        self.taskBoard = taskBoard
        self.heldDispatch = heldDispatch
        self.startSeq = startSeq
    }
}

// MARK: - Transcript

/// Role of a transcript message.
public enum TranscriptRole: String, Equatable, Sendable, Codable {
    case user
    case assistant
    case system
    case tool
}

/// One message of the daemon transcript — the single source of truth for session
/// content (A2). `DaemonKit` normalizes the raw daemon stream onto this shape.
public struct TranscriptMessage: Equatable, Sendable, Codable {
    public let id: MessageID
    /// Monotonic transcript sequence number.
    public let seq: Int64
    public let role: TranscriptRole
    public let text: String
    /// The task this message belongs to, when known.
    public let taskID: TaskID?
    /// The worker turn this message was part of, when known. Links user voice
    /// utterances (sidecar) to their dispatched transcript message.
    public let turnID: TurnID?
    public let at: Timestamp

    public init(
        id: MessageID,
        seq: Int64,
        role: TranscriptRole,
        text: String,
        taskID: TaskID? = nil,
        turnID: TurnID? = nil,
        at: Timestamp
    ) {
        self.id = id
        self.seq = seq
        self.role = role
        self.text = text
        self.taskID = taskID
        self.turnID = turnID
        self.at = at
    }
}

// MARK: - Whole-model state

/// The full state passed to the pure reducer `(State, Event) -> (State, [Effect])`
/// (A2). The reducer itself lands in the next issue; this is its data model.
public struct CallState: Equatable, Sendable, Codable {
    public var session = SessionState()
    /// Non-`nil` only while a voice segment is active.
    public var voice: VoiceState?

    public init(session: SessionState = SessionState(), voice: VoiceState? = nil) {
        self.session = session
        self.voice = voice
    }
}
