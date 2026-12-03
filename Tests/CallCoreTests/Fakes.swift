import Foundation
@testable import CallCore

// MARK: - Virtual clock & deterministic timer queue (issue #10)
//
// `VirtualClock` itself lives in `CallCore` (`Protocols.swift`): a monotonic
// integer-millisecond clock that only moves when a test advances it. This file adds
// the deterministic timer queue that turns the reducer's `.scheduleTimer` /
// `.cancelTimer` effects back into `TimerEvent`s at their exact virtual due times,
// so scenario replay and the fuzz harness never sleep and never read the wall clock.

/// A deterministic queue of reducer-requested timers.
///
/// `apply(_:)` ingests the effects of one reducer step; `dueTimers(at:)` hands back
/// the `TimerEvent`s whose virtual fire time has passed, in `(fireAt, scheduling
/// order)` order. One-shot requests (`fireAt`) leave the queue when they fire;
/// recurring requests (`everyMilliseconds`) stay armed and fire on every drain once
/// due. Cancelling removes every pending request of that kind, matching the
/// reducer's `cancelTimer` semantics.
struct VirtualTimerQueue: Equatable {
    private struct Pending: Equatable {
        let request: TimerRequest
        let sequence: Int
    }

    private var pending: [Pending] = []
    private var nextSequence = 0
    private(set) var firedCount = 0

    mutating func apply(_ effects: [CallEffect]) {
        for effect in effects {
            switch effect {
            case .scheduleTimer(let request):
                schedule(request)
            case .cancelTimer(let kind):
                pending.removeAll { $0.request.kind == kind }
            default:
                break
            }
        }
    }

    /// Arms a timer directly (used by the runtime for the first liveness beat, which
    /// the coordinator contract arms when a worker turn starts).
    mutating func schedule(_ request: TimerRequest) {
        pending.append(Pending(request: request, sequence: nextSequence))
        nextSequence += 1
    }

    /// True when a request of `kind` is armed.
    func isArmed(kind: TimerKind) -> Bool {
        pending.contains { $0.request.kind == kind }
    }

    /// The earliest fire time at or before `now` among armed one-shot timers,
    /// or `nil` when none is due. Lets a driver honor virtual-time order: a
    /// reactive event scheduled earlier than the earliest due timer is
    /// delivered first (its step may cancel or re-arm the timer).
    func earliestDue(at now: Timestamp) -> Timestamp? {
        pending.compactMap { $0.request.fireAt }.filter { $0 <= now }.min()
    }

    /// All timers due at or before `now`, in `(fireAt, scheduling order)` order.
    mutating func dueTimers(at now: Timestamp) -> [TimestampedEvent] {
        var ready: [Pending] = []
        var kept: [Pending] = []
        for entry in pending {
            if let fireAt = entry.request.fireAt, fireAt <= now {
                ready.append(entry)
            } else if entry.request.fireAt == nil, let every = entry.request.everyMilliseconds, every > 0 {
                // Recurring request with no anchor yet: due immediately, stays armed.
                ready.append(entry)
                kept.append(entry)
            } else {
                kept.append(entry)
            }
        }
        pending = kept
        firedCount += ready.count
        return ready
            .sorted {
                ($0.request.fireAt ?? now, $0.sequence) < ($1.request.fireAt ?? now, $1.sequence)
            }
            .map { entry in
                TimestampedEvent(
                    at: entry.request.fireAt ?? now,
                    event: .timer(Self.event(for: entry.request))
                )
            }
    }

    private static func event(for request: TimerRequest) -> TimerEvent {
        switch request.kind {
        case .settleWindow: .settleWindowElapsed
        case .speechTTL: .speechTTLExpired(utteranceID: request.utteranceID ?? UtteranceID("unknown"))
        case .livenessBeat: .livenessBeat
        case .quietWindow: .quietWindowElapsed
        case .openFloor: .openFloorElapsed
        case .rollover: .rolloverDue(segmentID: request.segmentID ?? SegmentID("unknown"))
        case .floorStuck: .floorStuckElapsed(utteranceID: request.utteranceID)
        }
    }
}

// MARK: - FakeDaemon

/// One daemon command the coordinator issued, with its user provenance (I7).
struct RecordedDaemonCommand: Equatable {
    let turnID: TurnID
    let command: DaemonCommand
}

/// Scriptable `DaemonClientProtocol` fake (issue #10).
///
/// Records every command with its provenance `turnID` (the coordinator path uses
/// `record(turnID:command:)`; the plain protocol `send` records with an explicit
/// `protocol-send` provenance so unattributed sends are visible) and hands scripted
/// `WorkerEvent`s back to the runtime through a FIFO: `rlm_child` spawn / progress /
/// completion wakeups, disconnect/reconnect sequences, and hidden `display: false`
/// transcript messages.
final class FakeDaemon: DaemonClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var commandsStorage: [RecordedDaemonCommand] = []
    private var scriptedStorage: [WorkerEvent] = []
    private var connectAttemptsStorage = 0
    private var disconnectCountStorage = 0

    /// When set, `connect()` throws this error (scripted daemon outage).
    var connectError: FakeDaemonError?

    /// Optional scripted replies: invoked for every recorded command; the returned
    /// events are appended to the scripted FIFO.
    var onCommand: ((RecordedDaemonCommand) -> [WorkerEvent])?

    // MARK: DaemonClientProtocol

    func connect() async throws {
        try connectSync()
    }

    func disconnect() async {
        disconnectSync()
    }

    private func connectSync() throws {
        lock.lock()
        defer { lock.unlock() }
        connectAttemptsStorage += 1
        if let error = connectError { throw error }
    }

    private func disconnectSync() {
        lock.lock()
        defer { lock.unlock() }
        disconnectCountStorage += 1
    }

    func send(_ command: DaemonCommand) async throws {
        record(turnID: TurnID("protocol-send"), command: command)
    }

    // MARK: Recording & scripting

    /// The coordinator path: records the command with its user-provenance turnID
    /// (I7) and appends any scripted reply events.
    func record(turnID: TurnID, command: DaemonCommand) {
        lock.lock()
        defer { lock.unlock() }
        let entry = RecordedDaemonCommand(turnID: turnID, command: command)
        commandsStorage.append(entry)
        scriptedStorage.append(contentsOf: onCommand?(entry) ?? [])
    }

    /// Queues scripted worker events for the runtime to drain.
    func enqueueScripted(_ events: [WorkerEvent]) {
        lock.lock()
        defer { lock.unlock() }
        scriptedStorage.append(contentsOf: events)
    }

    /// Drains all scripted worker events, in scripting order.
    func dequeueScriptedEvents() -> [WorkerEvent] {
        lock.lock()
        defer { lock.unlock() }
        let events = scriptedStorage
        scriptedStorage.removeAll()
        return events
    }

    // MARK: Snapshots

    func snapshotCommands() -> [RecordedDaemonCommand] {
        lock.lock()
        defer { lock.unlock() }
        return commandsStorage
    }

    var connectAttempts: Int {
        lock.lock()
        defer { lock.unlock() }
        return connectAttemptsStorage
    }

    var disconnectCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return disconnectCountStorage
    }
}

/// Scripted daemon failures.
struct FakeDaemonError: Error, Equatable {
    let message: String
}

// MARK: - FakeDaemonScript: synthetic worker-event batches

/// Factories for realistic synthetic `WorkerEvent` batches (all data is synthetic).
enum FakeDaemonScript {
    /// A tracked `rlm_child` lifecycle: spawn, two progress wakeups, completion.
    static func childLifecycle(
        childID: String,
        taskID: String?,
        at: Timestamp
    ) -> [WorkerEvent] {
        var events: [WorkerEvent] = [
            .childSpawned(childID: ChildID(childID), taskID: taskID.map(TaskID.init)),
        ]
        for _ in 0..<2 {
            events.append(.childProgress(childID: ChildID(childID)))
        }
        events.append(.childCompleted(childID: ChildID(childID)))
        _ = at
        return events
    }

    /// A hidden `display: false` transcript message: part of the daemon transcript,
    /// never surfaced to the voice UI.
    static func hiddenMessage(
        id: String,
        seq: Int64,
        text: String,
        taskID: String?,
        turnID: String?,
        at: Timestamp
    ) -> WorkerEvent {
        .transcriptAppended(TranscriptMessage(
            id: MessageID(id),
            seq: seq,
            role: .assistant,
            text: text,
            taskID: taskID.map(TaskID.init),
            turnID: turnID.map(TurnID.init),
            at: at
        ))
    }

    /// A daemon outage and recovery: disconnect, reconnecting, connected.
    static func outage(reason: String) -> [WorkerEvent] {
        [.disconnected(reason: reason), .reconnecting, .connected]
    }
}

// MARK: - FakeForeground

/// One recorded unified-start call (A2): every segment (re)start takes exactly this.
struct RecordedForegroundStart: Equatable {
    let sessionID: SessionID
    let segmentID: SegmentID
    let board: TaskBoard
}

/// One recorded announcement speech request (providers must run it `tools: none`).
struct RecordedSpeech: Equatable {
    let utteranceID: UtteranceID
    let text: String
    let kind: UtteranceKind
}

/// One recorded user-speech stream to the provider.
struct RecordedUserSpeech: Equatable {
    let utteranceID: UtteranceID
    let transcript: String
}

/// Scriptable `ForegroundVoiceProtocol` fake (issue #10).
///
/// Records every start / stop / user-speech / speak / truncate call. `failNextStart`
/// scripts an entry failure: the next `start` throws, which the runtime surfaces as a
/// foreground disconnect. Scripted unexpected disconnects are driven by the runtime
/// as `ForegroundEvent`s, not by this fake.
final class FakeForeground: ForegroundVoiceProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var startsStorage: [RecordedForegroundStart] = []
    private var stopsStorage = 0
    private var userSpeechStorage: [RecordedUserSpeech] = []
    private var spokenStorage: [RecordedSpeech] = []
    private var truncatedStorage: [UtteranceID] = []
    private var failedStartsStorage = 0

    /// Scripts the next `start` to throw (entry failure path).
    var failNextStart = false

    let providerID = "fake-voice"
    let capabilities = ForegroundCapabilities(
        supportsTruncation: true,
        supportsOutOfBandResponses: true,
        supportsHiddenPrefixMessages: true
    )

    // MARK: ForegroundVoiceProtocol

    func start(sessionID: SessionID, segmentID: SegmentID, board: TaskBoard) async throws {
        try startSync(sessionID: sessionID, segmentID: segmentID, board: board)
    }

    func stop() async {
        stopSync()
    }

    func sendUserSpeech(utteranceID: UtteranceID, transcript: String) async throws {
        sendUserSpeechSync(utteranceID: utteranceID, transcript: transcript)
    }

    func speak(utteranceID: UtteranceID, text: String, kind: UtteranceKind) async throws {
        speakSync(utteranceID: utteranceID, text: text, kind: kind)
    }

    func truncate(utteranceID: UtteranceID) async throws {
        truncateSync(utteranceID: utteranceID)
    }

    private func startSync(sessionID: SessionID, segmentID: SegmentID, board: TaskBoard) throws {
        lock.lock()
        defer { lock.unlock() }
        if failNextStart {
            failNextStart = false
            failedStartsStorage += 1
            throw FakeForegroundError.startRefused
        }
        startsStorage.append(RecordedForegroundStart(
            sessionID: sessionID,
            segmentID: segmentID,
            board: board
        ))
    }

    private func stopSync() {
        lock.lock()
        defer { lock.unlock() }
        stopsStorage += 1
    }

    private func sendUserSpeechSync(utteranceID: UtteranceID, transcript: String) {
        lock.lock()
        defer { lock.unlock() }
        userSpeechStorage.append(RecordedUserSpeech(utteranceID: utteranceID, transcript: transcript))
    }

    private func speakSync(utteranceID: UtteranceID, text: String, kind: UtteranceKind) {
        lock.lock()
        defer { lock.unlock() }
        spokenStorage.append(RecordedSpeech(utteranceID: utteranceID, text: text, kind: kind))
    }

    private func truncateSync(utteranceID: UtteranceID) {
        lock.lock()
        defer { lock.unlock() }
        truncatedStorage.append(utteranceID)
    }

    // MARK: Snapshots

    func snapshotStarts() -> [RecordedForegroundStart] {
        lock.lock()
        defer { lock.unlock() }
        return startsStorage
    }

    func snapshotUserSpeech() -> [RecordedUserSpeech] {
        lock.lock()
        defer { lock.unlock() }
        return userSpeechStorage
    }

    func snapshotSpoken() -> [RecordedSpeech] {
        lock.lock()
        defer { lock.unlock() }
        return spokenStorage
    }

    func snapshotTruncated() -> [UtteranceID] {
        lock.lock()
        defer { lock.unlock() }
        return truncatedStorage
    }

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stopsStorage
    }

    var failedStartCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return failedStartsStorage
    }
}

/// Scripted foreground failures.
struct FakeForegroundError: Error, Equatable {
    static let startRefused = FakeForegroundError()
    private init() {}
}

// MARK: - FakeAudio

/// Scriptable `AudioEngineProtocol` fake (issue #10).
///
/// Enforces the atomic playback epoch (I1): `emitPlaybackFrames(utteranceID:)` plays
/// frames only while `utteranceID` is the active epoch; frames for any other (stale
/// or cancelled) utterance are refused and recorded as a rejection. The runtime
/// reports barge-in stages (`bargeInTentative` / `bargeInConfirmed`) and deterministic
/// drains (`playbackDrained`) as `AudioEvent`s.
final class FakeAudio: AudioEngineProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var activeEpochStorage: UtteranceID?
    private var startCaptureStorage = 0
    private var stopCaptureStorage = 0
    private var ducksStorage: [Double] = []
    private var flushesStorage: [UtteranceID] = []
    private var emittedStorage: [UtteranceID] = []
    private var rejectionsStorage: [UtteranceID] = []
    private var playedMillisecondsStorage: [UtteranceID: Int64] = [:]

    /// Milliseconds of playback advanced per emitted frame batch.
    static let frameBatchMilliseconds: Int64 = 40

    // MARK: AudioEngineProtocol

    func startCapture() async throws {
        startCaptureSync()
    }

    func stopCapture() async {
        stopCaptureSync()
    }

    func duckPlayback(decibels: Double) async {
        duckPlaybackSync(decibels: decibels)
    }

    func flushPlayback(utteranceID: UtteranceID) async {
        flushPlaybackSync(utteranceID: utteranceID)
    }

    func setPlaybackEpoch(utteranceID: UtteranceID) async {
        setPlaybackEpochSync(utteranceID: utteranceID)
    }

    private func startCaptureSync() {
        lock.lock()
        defer { lock.unlock() }
        startCaptureStorage += 1
    }

    private func stopCaptureSync() {
        lock.lock()
        defer { lock.unlock() }
        stopCaptureStorage += 1
    }

    private func duckPlaybackSync(decibels: Double) {
        lock.lock()
        defer { lock.unlock() }
        ducksStorage.append(decibels)
    }

    private func flushPlaybackSync(utteranceID: UtteranceID) {
        lock.lock()
        defer { lock.unlock() }
        flushesStorage.append(utteranceID)
        if activeEpochStorage == utteranceID {
            activeEpochStorage = nil
            playedMillisecondsStorage[utteranceID] = nil
        }
    }

    private func setPlaybackEpochSync(utteranceID: UtteranceID) {
        lock.lock()
        defer { lock.unlock() }
        activeEpochStorage = utteranceID
        playedMillisecondsStorage[utteranceID] = 0
    }

    // MARK: Epoch gate (I1)

    /// Emits one batch of playback frames for `utteranceID`. Returns true when the
    /// frames played (the utterance owns the active epoch); false when the atomic
    /// gate refused them (I1) — the frames never reach the speaker.
    @discardableResult
    func emitPlaybackFrames(utteranceID: UtteranceID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard activeEpochStorage == utteranceID else {
            rejectionsStorage.append(utteranceID)
            return false
        }
        emittedStorage.append(utteranceID)
        playedMillisecondsStorage[utteranceID, default: 0] += Self.frameBatchMilliseconds
        return true
    }

    // MARK: Snapshots

    var activeEpoch: UtteranceID? {
        lock.lock()
        defer { lock.unlock() }
        return activeEpochStorage
    }

    func snapshotEmitted() -> [UtteranceID] {
        lock.lock()
        defer { lock.unlock() }
        return emittedStorage
    }

    func snapshotRejections() -> [UtteranceID] {
        lock.lock()
        defer { lock.unlock() }
        return rejectionsStorage
    }

    func snapshotDucks() -> [Double] {
        lock.lock()
        defer { lock.unlock() }
        return ducksStorage
    }

    func snapshotFlushes() -> [UtteranceID] {
        lock.lock()
        defer { lock.unlock() }
        return flushesStorage
    }

    /// Playback position reported for a truncate (I3): the honest provider reports
    /// what actually played, not what was buffered.
    func playedMilliseconds(utteranceID: UtteranceID) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return playedMillisecondsStorage[utteranceID] ?? 0
    }

    var startCaptureCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return startCaptureStorage
    }

    var stopCaptureCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stopCaptureStorage
    }
}
