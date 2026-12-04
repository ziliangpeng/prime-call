/// SpeechQueue pacing and the Grant protocol (requirements A4; issue #9).
///
/// `SpeechQueueScheduler` owns *when* a queued announcement may start speaking and the
/// delivery bookkeeping of the Grant protocol: `nextGrant` hands exactly one
/// announcement to the foreground voice provider -- which must speak it with
/// `tools: none` (A3, I7) -- marks it in flight, and `delivered` is reached ONLY via
/// `playbackDrained` (I4). A confirmed barge-in marks an interrupted durable
/// announcement `partial` and re-offers a concise one-sentence reminder on the next
/// open floor (A4). All timing comes from the `Timestamp`s carried by events -- no
/// wall clock, no sleeps, no AVFoundation, no networking.

// MARK: - Floor timing view

/// The floor region plus the one timing fact pacing needs: when the floor last became
/// open (A2, A4). `VoiceState.floor` stays authoritative; the scheduler mirrors it via
/// `floorChanged`.
public struct FloorState: Equatable, Sendable, Codable {
    public var floor: Floor
    /// When `floor` last became `.open`; `nil` when never observed. An open floor of
    /// unknown age is treated as open long enough to speak.
    public var openedAt: Timestamp?

    public init(floor: Floor = .open, openedAt: Timestamp? = nil) {
        self.floor = floor
        self.openedAt = openedAt
    }

    public var isOpen: Bool {
        if case .open = floor { return true }
        return false
    }
}

// MARK: - Grant protocol types

/// One granted announcement: the foreground provider speaks `text` for `utteranceID`
/// with `tools: none` (A3, I7).
public struct SpeechGrant: Equatable, Sendable, Codable {
    public let utteranceID: UtteranceID
    public let text: String
    public let kind: UtteranceKind
    /// True when this grant re-offers a `partial` (interrupted durable) announcement
    /// as a concise reminder (A4).
    public let isReminder: Bool

    public init(utteranceID: UtteranceID, text: String, kind: UtteranceKind, isReminder: Bool) {
        self.utteranceID = utteranceID
        self.text = text
        self.kind = kind
        self.isReminder = isReminder
    }
}

/// What `enqueue` did to the queue.
public enum EnqueueOutcome: Equatable, Sendable, Codable {
    /// Appended as a new pending announcement.
    case queued
    /// A still-pending milestone of the same task was replaced by this one --
    /// coalesce latest (A4).
    case coalescedMilestone(replaced: UtteranceID)
    /// A durable announcement superseded the task's pending non-durable ones.
    case supersededPending(taskID: TaskID, dropped: [UtteranceID])
}

/// What `interrupt` did to the in-flight announcement.
public enum InterruptOutcome: Equatable, Sendable, Codable {
    /// Durable announcement interrupted mid-playback: marked `partial`; a concise
    /// (at most one sentence) reminder is re-offered on the next open floor (A4).
    case reoffered(utteranceID: UtteranceID, reminderText: String)
    /// Durable announcement interrupted after enough of it played (issue #36):
    /// marked `partial` with NO re-offer — the user heard enough, so the
    /// announcement stays as an audit record (I5) and is never re-granted.
    case interruptedNoReoffer(utteranceID: UtteranceID)
    /// Non-durable announcement interrupted: marked `notSpoken` and dropped from the
    /// queue, still visible in the transcript (I5).
    case notSpoken(utteranceID: UtteranceID)
    /// The utterance was not in the queue.
    case notInQueue
}

// MARK: - Scheduler

/// Paces `SpeechQueue` announcements and runs the Grant protocol (A4).
///
/// Pure value state the reducer owns and feeds event timestamps into. The pacing
/// starting values are PROPOSED (A4) and get tuned in M3.
public struct SpeechQueueScheduler: Equatable, Sendable, Codable {
    // MARK: Pacing constants (A4)

    /// Open floor >= 700 ms before starting an announcement.
    public static let openFloorDelayMilliseconds: Int64 = 700
    /// Quiet window after a dispatch ack: nothing speaks for 4 s.
    public static let postAckQuietWindowMilliseconds: Int64 = 4_000
    /// >= 12 s spacing between spoken milestones of the same task.
    public static let milestoneSpacingMilliseconds: Int64 = 12_000
    /// Milestone speech TTL: 20 s; an unspoken milestone expires and stays in the UI.
    public static let milestoneTTLMilliseconds: Int64 = 20_000
    /// Liveness speech TTL: 20 s -- below the shortest backoff beat, so a beat never
    /// outlives its relevance.
    public static let livenessTTLMilliseconds: Int64 = 20_000
    /// Liveness backoff while running: 25 s -> 60 s -> 120 s.
    public static let livenessBackoffMilliseconds: [Int64] = [25_000, 60_000, 120_000]
    /// Max consecutive liveness beats without new content.
    public static let maxConsecutiveLivenessBeats = 2

    // MARK: State

    /// Mirror of the floor region, with the open-floor timing anchor.
    public private(set) var floorState = FloorState()
    /// The announcement currently granted to the provider, if any.
    public private(set) var inFlight: UtteranceID?
    /// When a daemon dispatch was last acknowledged (quiet-window anchor).
    public private(set) var lastDispatchAckAt: Timestamp?
    /// Last spoken milestone per task (spacing anchor, A4).
    public private(set) var lastMilestoneSpokenAt: [TaskID: Timestamp] = [:]
    /// Last spoken milestone with no task (shared spacing slot).
    public private(set) var lastUnscopedMilestoneAt: Timestamp?
    /// Concise reminder text per interrupted durable announcement.
    public private(set) var reminders: [UtteranceID: String] = [:]
    /// Position in the liveness backoff ramp (advances per beat, clamped at 120 s).
    public private(set) var livenessBeatIndex = 0
    /// Consecutive liveness beats without new content.
    public private(set) var consecutiveLivenessBeats = 0
    /// When real content (milestone, final, error) last arrived.
    public private(set) var lastContentAt: Timestamp?
    /// Speak attempts per announcement id (issue #34); reset when an id
    /// exhausts its budget (the announcement stays `.notSpoken`).
    public private(set) var speakAttempts: [UtteranceID: Int] = [:]

    public init() {}

    // MARK: Floor and anchors

    /// The reducer reports every floor transition here (A2). Re-becoming open re-arms
    /// the open-floor delay; staying open keeps the existing anchor.
    public mutating func floorChanged(to floor: Floor, at now: Timestamp) {
        let wasOpen = floorState.isOpen
        floorState.floor = floor
        if floorState.isOpen, !wasOpen || floorState.openedAt == nil {
            floorState.openedAt = now
        }
    }

    /// A daemon dispatch was acknowledged; announcements stay quiet for the 4 s
    /// window (A4).
    public mutating func markDispatchAcknowledged(at now: Timestamp) {
        lastDispatchAckAt = now
    }

    // MARK: Liveness backoff (A4)

    /// New real content arrived: resets the consecutive-beat cap. The backoff ramp
    /// keeps its position -- the "still working" cadence stays slow on long-running
    /// tasks even when milestones interleave.
    public mutating func noteNewContent(at now: Timestamp) {
        consecutiveLivenessBeats = 0
        lastContentAt = now
    }

    /// Records that a liveness beat was emitted.
    public mutating func recordLivenessBeat() {
        livenessBeatIndex += 1
        consecutiveLivenessBeats += 1
    }

    /// Interval in milliseconds until the next liveness beat, or `nil` once
    /// `maxConsecutiveLivenessBeats` beats passed without new content (A4:
    /// 25 s -> 60 s -> 120 s).
    public func nextLivenessInterval() -> Int64? {
        guard consecutiveLivenessBeats < Self.maxConsecutiveLivenessBeats else { return nil }
        let backoff = Self.livenessBackoffMilliseconds
        return backoff[min(livenessBeatIndex, backoff.count - 1)]
    }

    // MARK: Enqueue

    /// Enqueues one announcement, assigning its speech TTL by kind (A4). Milestones
    /// coalesce: a still-pending milestone of the same task is replaced by this one
    /// (latest wins). A durable announcement supersedes the task's pending
    /// non-durable announcements. Real content resets the liveness cadence.
    @discardableResult
    public mutating func enqueue(
        id: UtteranceID,
        kind: UtteranceKind,
        text: String,
        taskID: TaskID?,
        asOfSeq: Int64,
        now: Timestamp,
        into queue: inout SpeechQueue
    ) -> EnqueueOutcome {
        let expiresAt: Timestamp?
        switch kind {
        case .final, .error, .orientation, .smallTalk:
            expiresAt = nil
        case .milestone:
            expiresAt = now.adding(Self.milestoneTTLMilliseconds)
        case .liveness:
            expiresAt = now.adding(Self.livenessTTLMilliseconds)
        }

        if kind == .milestone || kind == .final || kind == .error {
            noteNewContent(at: now)
        }

        let announcement = Announcement(
            id: id,
            taskID: taskID,
            kind: kind,
            text: text,
            asOfSeq: asOfSeq,
            createdAt: now,
            expiresAt: expiresAt
        )

        switch kind {
        case .milestone:
            if let index = queue.announcements.firstIndex(where: {
                $0.kind == .milestone && $0.taskID == taskID && $0.delivery == .pending
            }) {
                let replaced = queue.announcements[index].id
                queue.announcements[index] = announcement
                return .coalescedMilestone(replaced: replaced)
            }
            queue.announcements.append(announcement)
            return .queued

        case .final, .error:
            if let taskID {
                let isSuperseded: (Announcement) -> Bool = {
                    $0.taskID == taskID && !$0.isDurable && $0.delivery == .pending
                }
                let dropped = queue.announcements.filter(isSuperseded).map(\.id)
                if !dropped.isEmpty {
                    queue.announcements.removeAll(where: isSuperseded)
                    queue.announcements.append(announcement)
                    return .supersededPending(taskID: taskID, dropped: dropped)
                }
            }
            queue.announcements.append(announcement)
            return .queued

        case .liveness, .orientation, .smallTalk:
            queue.announcements.append(announcement)
            return .queued
        }
    }

    // MARK: Grant protocol

    /// Returns the next announcement the provider may speak (with `tools: none`),
    /// marking it in flight, or `nil` when pacing holds everything back (A4):
    /// open-floor delay, post-ack quiet window, per-task milestone spacing, an
    /// announcement already in flight, or a closed floor. Interrupted durables
    /// (`partial`) re-offer their concise reminder first.
    @discardableResult
    public mutating func nextGrant(queue: inout SpeechQueue, now: Timestamp) -> SpeechGrant? {
        guard inFlight == nil else { return nil }

        // Drop pending non-durable announcements whose speech TTL elapsed (A4).
        _ = sweepExpired(queue: &queue, now: now)

        guard floorState.isOpen else { return nil }
        if let openedAt = floorState.openedAt {
            guard now >= openedAt.adding(Self.openFloorDelayMilliseconds) else { return nil }
        }
        if let ackAt = lastDispatchAckAt {
            guard now >= ackAt.adding(Self.postAckQuietWindowMilliseconds) else { return nil }
        }

        // Interrupted durables re-offer first (A4) — but only those with a
        // reminder: one interrupted after enough playback (issue #36) stays
        // `partial` as an audit record and is never re-granted.
        if let index = queue.announcements.firstIndex(where: {
            $0.delivery == .partial && reminders[$0.id] != nil
        }) {
            return grant(at: index, queue: &queue, now: now)
        }

        // First eligible announcement in speak order: durable news always qualifies;
        // milestones additionally need their per-task spacing to have elapsed.
        for index in queue.announcements.indices {
            let announcement = queue.announcements[index]
            guard announcement.delivery == .pending else { continue }
            if announcement.kind == .milestone, !milestoneSpacingElapsed(for: announcement.taskID, now: now) {
                continue
            }
            return grant(at: index, queue: &queue, now: now)
        }
        return nil
    }

    private mutating func grant(at index: Int, queue: inout SpeechQueue, now: Timestamp) -> SpeechGrant {
        var announcement = queue.announcements[index]
        let isReminder = announcement.delivery == .partial
        let text = isReminder ? (reminders[announcement.id] ?? announcement.text) : announcement.text
        announcement.delivery = .dispatched
        queue.announcements[index] = announcement
        inFlight = announcement.id
        if announcement.kind == .milestone {
            recordMilestoneSpoken(taskID: announcement.taskID, at: now)
        }
        return SpeechGrant(
            utteranceID: announcement.id,
            text: text,
            kind: announcement.kind,
            isReminder: isReminder
        )
    }

    /// I4: `delivered` is set ONLY here -- never on `utt_generated`. The delivered
    /// announcement leaves the pending queue.
    @discardableResult
    public mutating func playbackDrained(
        utteranceID: UtteranceID,
        queue: inout SpeechQueue
    ) -> Announcement? {
        guard let index = queue.announcements.firstIndex(where: { $0.id == utteranceID }) else {
            if inFlight == utteranceID { inFlight = nil }
            return nil
        }
        var announcement = queue.announcements[index]
        guard announcement.delivery == .dispatched || announcement.delivery == .partial else {
            return nil
        }
        announcement.delivery = .delivered
        queue.announcements.remove(at: index)
        if inFlight == utteranceID { inFlight = nil }
        reminders[utteranceID] = nil
        return announcement
    }

    /// A confirmed barge-in or push-to-talk press interrupted playback of
    /// `utteranceID` (A4, I3). Durable announcements become `partial` and re-offer
    /// a concise reminder on the next open floor; non-durable ones become
    /// `notSpoken` and drop from the queue. `playedMilliseconds` is how much of
    /// the announcement's audio had actually played at interrupt time: an
    /// explicit interrupt after more than `reofferPlayedThresholdMilliseconds`
    /// of a durable announcement marks it `partial` with NO re-offer — the user
    /// heard enough (issue #36).
    @discardableResult
    public mutating func interrupt(
        utteranceID: UtteranceID,
        queue: inout SpeechQueue,
        playedMilliseconds: Int64? = nil
    ) -> InterruptOutcome {
        guard let index = queue.announcements.firstIndex(where: { $0.id == utteranceID }) else {
            if inFlight == utteranceID { inFlight = nil }
            return .notInQueue
        }
        if inFlight == utteranceID { inFlight = nil }
        var announcement = queue.announcements[index]
        if announcement.isDurable {
            announcement.delivery = .partial
            if let playedMilliseconds, playedMilliseconds > Self.reofferPlayedThresholdMilliseconds {
                // Enough played: no re-offer, ever (a stale reminder of an
                // earlier interrupt goes too).
                reminders[utteranceID] = nil
                queue.announcements[index] = announcement
                return .interruptedNoReoffer(utteranceID: utteranceID)
            }
            let reminder = Self.firstSentence(of: reminders[utteranceID] ?? announcement.text)
            reminders[utteranceID] = reminder
            queue.announcements[index] = announcement
            return .reoffered(utteranceID: utteranceID, reminderText: reminder)
        }
        announcement.delivery = .notSpoken
        queue.announcements.remove(at: index)
        return .notSpoken(utteranceID: utteranceID)
    }

    // MARK: Speak failure (issue #34)

    /// Outcome of a failed announcement `speak` (issue #34).
    public enum SpeakFailedOutcome: Equatable, Sendable, Codable {
        /// Durable announcement re-queued as pending for another attempt.
        case requeued(utteranceID: UtteranceID, attempts: Int)
        /// Durable announcement exhausted its speak attempts: kept in the
        /// queue as `.notSpoken` (I5: visible audit record, never silently
        /// dropped), no longer eligible for grants.
        case notSpoken(utteranceID: UtteranceID, attempts: Int)
        /// The utterance was not in the queue (already delivered, expired,
        /// or interrupted) — nothing to recover.
        case notInQueue
    }

    /// Max attempts per durable announcement before `notSpoken` (issue #34:
    /// 1 initial + 2 retries).
    public static let maxSpeakAttempts = 3

    /// Re-offer threshold for an interrupted durable announcement (issue #36):
    /// an explicit push-to-talk interrupt that lands after more than this much
    /// audio actually played means the user heard enough — the announcement is
    /// marked `partial` and never re-offered. Below it (or with no playback
    /// side to ask), the concise reminder is re-offered as before (A4).
    public static let reofferPlayedThresholdMilliseconds: Int64 = 1_000

    /// A granted announcement's `speak` call failed (issue #34): clears the
    /// in-flight grant. A durable announcement goes back to `.pending`
    /// (full text, not the interrupted-reminder path) until
    /// `maxSpeakAttempts` total attempts, then stays as a `.notSpoken`
    /// audit record in the queue (I5); a non-durable one becomes
    /// `.notSpoken` at once. A later announcement can still be granted
    /// (`inFlight` is always cleared here).
    @discardableResult
    public mutating func speakFailed(
        utteranceID: UtteranceID,
        queue: inout SpeechQueue
    ) -> SpeakFailedOutcome {
        if inFlight == utteranceID { inFlight = nil }
        guard let index = queue.announcements.firstIndex(where: { $0.id == utteranceID }) else {
            return .notInQueue
        }
        var announcement = queue.announcements[index]
        let attempts = speakAttempts[utteranceID, default: 0] + 1
        speakAttempts[utteranceID] = attempts
        defer { if attempts >= Self.maxSpeakAttempts { speakAttempts[utteranceID] = nil } }
        if announcement.isDurable, attempts < Self.maxSpeakAttempts {
            announcement.delivery = .pending
            queue.announcements[index] = announcement
            return .requeued(utteranceID: utteranceID, attempts: attempts)
        }
        announcement.delivery = .notSpoken
        queue.announcements[index] = announcement
        return .notSpoken(utteranceID: utteranceID, attempts: attempts)
    }

    // MARK: TTL

    /// Marks pending non-durable announcements whose speech TTL elapsed as `expired`
    /// and drops them from the queue (A4). Returns the expired announcements, in
    /// queue order. Durable announcements never expire.
    @discardableResult
    public mutating func sweepExpired(queue: inout SpeechQueue, now: Timestamp) -> [Announcement] {
        var expired: [Announcement] = []
        queue.announcements = queue.announcements.compactMap { announcement in
            guard announcement.delivery == .pending, let expiresAt = announcement.expiresAt else {
                return announcement
            }
            guard now >= expiresAt else { return announcement }
            var done = announcement
            done.delivery = .expired
            expired.append(done)
            return nil
        }
        return expired
    }

    // MARK: Spacing

    private func milestoneSpacingElapsed(for taskID: TaskID?, now: Timestamp) -> Bool {
        let lastSpokenAt: Timestamp?
        if let taskID {
            lastSpokenAt = lastMilestoneSpokenAt[taskID]
        } else {
            lastSpokenAt = lastUnscopedMilestoneAt
        }
        guard let lastSpokenAt else { return true }
        return now >= lastSpokenAt.adding(Self.milestoneSpacingMilliseconds)
    }

    private mutating func recordMilestoneSpoken(taskID: TaskID?, at now: Timestamp) {
        if let taskID {
            lastMilestoneSpokenAt[taskID] = now
        } else {
            lastUnscopedMilestoneAt = now
        }
    }

    // MARK: Reminder budget

    /// The concise reminder budget (A4): at most one sentence. Sentence terminators
    /// include the CJK forms; a line break also ends the sentence.
    static func firstSentence(of text: String) -> String {
        let terminators: Set<Character> = [".", "!", "?", ";", "\n", "\u{3002}", "\u{FF01}", "\u{FF1F}", "\u{FF1B}"]
        var sentence = ""
        for character in text {
            if character.isWhitespace, sentence.isEmpty { continue }
            sentence.append(character)
            if terminators.contains(character) { break }
        }
        return trimmed(sentence)
    }

    /// Trims leading and trailing whitespace without Foundation.
    private static func trimmed(_ text: String) -> String {
        var result = text
        while let first = result.first, first.isWhitespace { result.removeFirst() }
        while let last = result.last, last.isWhitespace { result.removeLast() }
        return result
    }
}
