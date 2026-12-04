import Foundation

/// Pure, deterministic state-machine reducer for Prime Call (`SessionCore` + `VoiceCore`).
///
/// Requirements: `architecture.md` A2–A5, `product.md` P1, P2, P5.
/// - Zero `Date()`, zero `Task.sleep`, zero AVFoundation, zero networking.
/// - All wall-clock timestamps arrive on `TimestampedEvent.at`; all timers are emitted as `CallEffect`.
public struct CallReducer: Equatable, Sendable, Codable {
    /// Default settle window length (A4): 1.2 s. Push-to-talk runs it at zero
    /// (issue #35: releasing the key is the explicit end of the turn, so the
    /// dispatch leaves at once); the coordinator sets the instance property
    /// from the input mode.
    public static let defaultSettleWindowMilliseconds: Int64 = 1_200
    /// The settle window this reducer currently runs with (issue #35): 0 in
    /// push-to-talk, `defaultSettleWindowMilliseconds` in hands-free.
    public var settleWindowMilliseconds: Int64 = defaultSettleWindowMilliseconds
    /// Segment rollover interval: 55 minutes, deliberately ahead of the 60-minute
    /// provider session cap referenced by A2's "60-minute rollover", so the
    /// seamless rollover always wins the race against a hard provider cutoff.
    public static let rolloverIntervalMilliseconds: Int64 = 55 * 60 * 1_000
    /// Floor-stuck watchdog (issue #34): how long the Floor may sit in
    /// `.thinking` or a silent `.agent` without audio before the backstop
    /// recovers it. Also the fuzz invariant bound: the Floor never stays
    /// non-open for more than this many virtual milliseconds without audio.
    public static let floorStuckMilliseconds: Int64 = 20_000
    /// Cap on remembered truncated utterance ids (issue #34), mirroring the
    /// providers' truncation memory bound.
    private static let truncatedUtteranceLimit = 64

    public var sessionID: SessionID
    public var distiller: WorkerDistiller
    public var scheduler: SpeechQueueScheduler
    public var nextSegmentNumber: Int
    public var nextTurnNumber: Int
    public var nextTaskNumber: Int
    public var nextUtteranceNumber: Int
    public var pendingComposerDraft: String?
    public var unprocessedUserUtterance: (utteranceID: UtteranceID, transcript: String)?
    public var pendingStartReason: VoiceSidecarRecord.SegmentStart.Reason?
    public var pendingSegmentID: SegmentID?
    public var hasHadVoiceSegment: Bool
    public var activePlaybackUtteranceID: UtteranceID?
    public var lastPlayedUtteranceID: UtteranceID?
    public var seenTranscriptSeqs: Set<Int64>
    public var pendingAbortFromVoice: Bool
    /// The user turn whose foreground exchange is in flight (issue #34):
    /// `userSpeechFinal` arms it, `turnFinished` for the same id clears it.
    /// A late `turnFinished` from an older turn must never act.
    public var activeTurnUtteranceID: UtteranceID?
    /// The verbatim transcript of the in-flight user turn (issue #36): the
    /// `Heard:` line of the voice envelope. It survives the I15 disposition
    /// link — the foreground's spoken acknowledgement often starts before its
    /// tool call arrives, which consumes `unprocessedUserUtterance` — and is
    /// cleared wherever the turn id is.
    public var activeTurnTranscript: String?
    /// The utterance whose agent audio has actually started (issue #34):
    /// set only by an ACCEPTED `agentSpeechStarted`, cleared on drain or
    /// interrupt. Distinguishes a silent `.agent` (watchdog-armed) from a
    /// legally long playing one.
    public var audioStartedUtteranceID: UtteranceID?
    /// Utterances rejected or interrupted by the Floor owner (issue #34):
    /// `agentSpeechStarted` for them is rejected in EVERY Floor state — a
    /// stale reply must never play over the user. Cleared for an id the
    /// moment it is freshly granted again (a reminder re-offer or a
    /// re-queued announcement is a new, intentional attempt).
    public var truncatedUtteranceIDs: [UtteranceID]
    /// The autonomy soft gate (issue #36): the level the voice envelope carries
    /// for voice-origin worker commands. Set by the runtime from settings; the
    /// foreground prompt itself carries no write gate.
    public var autonomyLevel: CallPrompts.AutonomyLevel = .askBeforeWrite
    /// Dispatched daemon turns awaiting their `turnStarted` (issue #36), in
    /// dispatch order: a FIFO of provenance turnID -> taskID. Popped by
    /// `turnStarted(wokenBy: .userTurn)` to attribute the daemon's turn to its
    /// task; unsolicited and child-wake turns never pop it, so a heartbeat can
    /// never steal a queued task's slot.
    public var dispatchedTurnTasks: [DispatchedTurnTask] = []

    /// Bound on the dispatched-turn FIFO (issue #36): a backstop for replayed
    /// or lost `turnStarted` events, so the queue never grows without limit.
    private static let dispatchedTurnLimit = 32

    public init(sessionID: SessionID) {
        self.sessionID = sessionID
        self.distiller = WorkerDistiller()
        self.scheduler = SpeechQueueScheduler()
        self.nextSegmentNumber = 1
        self.nextTurnNumber = 1
        self.nextTaskNumber = 1
        self.nextUtteranceNumber = 1
        self.pendingComposerDraft = nil
        self.unprocessedUserUtterance = nil
        self.pendingStartReason = nil
        self.pendingSegmentID = nil
        self.hasHadVoiceSegment = false
        self.activePlaybackUtteranceID = nil
        self.lastPlayedUtteranceID = nil
        self.seenTranscriptSeqs = []
        self.pendingAbortFromVoice = false
        self.activeTurnUtteranceID = nil
        self.activeTurnTranscript = nil
        self.audioStartedUtteranceID = nil
        self.truncatedUtteranceIDs = []
        self.autonomyLevel = .askBeforeWrite
        self.dispatchedTurnTasks = []
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID, distiller, scheduler
        case nextSegmentNumber, nextTurnNumber, nextTaskNumber, nextUtteranceNumber
        case pendingComposerDraft, pendingStartReason, pendingSegmentID
        case hasHadVoiceSegment, activePlaybackUtteranceID, lastPlayedUtteranceID
        case seenTranscriptSeqs, pendingAbortFromVoice
        case activeTurnUtteranceID, audioStartedUtteranceID, truncatedUtteranceIDs
        case activeTurnTranscript
        case unprocessedUtteranceID, unprocessedTranscript
        case autonomyLevel, dispatchedTurnTasks
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try c.decode(SessionID.self, forKey: .sessionID)
        distiller = try c.decode(WorkerDistiller.self, forKey: .distiller)
        scheduler = try c.decode(SpeechQueueScheduler.self, forKey: .scheduler)
        nextSegmentNumber = try c.decode(Int.self, forKey: .nextSegmentNumber)
        nextTurnNumber = try c.decode(Int.self, forKey: .nextTurnNumber)
        nextTaskNumber = try c.decode(Int.self, forKey: .nextTaskNumber)
        nextUtteranceNumber = try c.decode(Int.self, forKey: .nextUtteranceNumber)
        pendingComposerDraft = try c.decodeIfPresent(String.self, forKey: .pendingComposerDraft)
        pendingStartReason = try c.decodeIfPresent(VoiceSidecarRecord.SegmentStart.Reason.self, forKey: .pendingStartReason)
        pendingSegmentID = try c.decodeIfPresent(SegmentID.self, forKey: .pendingSegmentID)
        hasHadVoiceSegment = try c.decode(Bool.self, forKey: .hasHadVoiceSegment)
        activePlaybackUtteranceID = try c.decodeIfPresent(UtteranceID.self, forKey: .activePlaybackUtteranceID)
        lastPlayedUtteranceID = try c.decodeIfPresent(UtteranceID.self, forKey: .lastPlayedUtteranceID)
        seenTranscriptSeqs = try c.decode(Set<Int64>.self, forKey: .seenTranscriptSeqs)
        pendingAbortFromVoice = try c.decode(Bool.self, forKey: .pendingAbortFromVoice)
        activeTurnUtteranceID = try c.decodeIfPresent(UtteranceID.self, forKey: .activeTurnUtteranceID)
        activeTurnTranscript = try c.decodeIfPresent(String.self, forKey: .activeTurnTranscript)
        audioStartedUtteranceID = try c.decodeIfPresent(UtteranceID.self, forKey: .audioStartedUtteranceID)
        truncatedUtteranceIDs = try c.decodeIfPresent([UtteranceID].self, forKey: .truncatedUtteranceIDs) ?? []
        autonomyLevel = try c.decodeIfPresent(CallPrompts.AutonomyLevel.self, forKey: .autonomyLevel) ?? .askBeforeWrite
        dispatchedTurnTasks = try c.decodeIfPresent([DispatchedTurnTask].self, forKey: .dispatchedTurnTasks) ?? []
        if let uid = try c.decodeIfPresent(UtteranceID.self, forKey: .unprocessedUtteranceID),
           let txt = try c.decodeIfPresent(String.self, forKey: .unprocessedTranscript) {
            unprocessedUserUtterance = (uid, txt)
        } else {
            unprocessedUserUtterance = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encode(distiller, forKey: .distiller)
        try c.encode(scheduler, forKey: .scheduler)
        try c.encode(nextSegmentNumber, forKey: .nextSegmentNumber)
        try c.encode(nextTurnNumber, forKey: .nextTurnNumber)
        try c.encode(nextTaskNumber, forKey: .nextTaskNumber)
        try c.encode(nextUtteranceNumber, forKey: .nextUtteranceNumber)
        try c.encodeIfPresent(pendingComposerDraft, forKey: .pendingComposerDraft)
        try c.encodeIfPresent(pendingStartReason, forKey: .pendingStartReason)
        try c.encodeIfPresent(pendingSegmentID, forKey: .pendingSegmentID)
        try c.encode(hasHadVoiceSegment, forKey: .hasHadVoiceSegment)
        try c.encodeIfPresent(activePlaybackUtteranceID, forKey: .activePlaybackUtteranceID)
        try c.encodeIfPresent(lastPlayedUtteranceID, forKey: .lastPlayedUtteranceID)
        try c.encode(seenTranscriptSeqs, forKey: .seenTranscriptSeqs)
        try c.encode(pendingAbortFromVoice, forKey: .pendingAbortFromVoice)
        try c.encodeIfPresent(activeTurnUtteranceID, forKey: .activeTurnUtteranceID)
        try c.encodeIfPresent(activeTurnTranscript, forKey: .activeTurnTranscript)
        try c.encodeIfPresent(audioStartedUtteranceID, forKey: .audioStartedUtteranceID)
        try c.encode(truncatedUtteranceIDs, forKey: .truncatedUtteranceIDs)
        try c.encode(autonomyLevel, forKey: .autonomyLevel)
        try c.encode(dispatchedTurnTasks, forKey: .dispatchedTurnTasks)
        try c.encodeIfPresent(unprocessedUserUtterance?.utteranceID, forKey: .unprocessedUtteranceID)
        try c.encodeIfPresent(unprocessedUserUtterance?.transcript, forKey: .unprocessedTranscript)
    }

    public static func == (lhs: CallReducer, rhs: CallReducer) -> Bool {
        lhs.sessionID == rhs.sessionID &&
        lhs.distiller == rhs.distiller &&
        lhs.scheduler == rhs.scheduler &&
        lhs.nextSegmentNumber == rhs.nextSegmentNumber &&
        lhs.nextTurnNumber == rhs.nextTurnNumber &&
        lhs.nextTaskNumber == rhs.nextTaskNumber &&
        lhs.nextUtteranceNumber == rhs.nextUtteranceNumber &&
        lhs.pendingComposerDraft == rhs.pendingComposerDraft &&
        lhs.unprocessedUserUtterance?.utteranceID == rhs.unprocessedUserUtterance?.utteranceID &&
        lhs.unprocessedUserUtterance?.transcript == rhs.unprocessedUserUtterance?.transcript &&
        lhs.pendingStartReason == rhs.pendingStartReason &&
        lhs.pendingSegmentID == rhs.pendingSegmentID &&
        lhs.hasHadVoiceSegment == rhs.hasHadVoiceSegment &&
        lhs.activePlaybackUtteranceID == rhs.activePlaybackUtteranceID &&
        lhs.lastPlayedUtteranceID == rhs.lastPlayedUtteranceID &&
        lhs.seenTranscriptSeqs == rhs.seenTranscriptSeqs &&
        lhs.pendingAbortFromVoice == rhs.pendingAbortFromVoice &&
        lhs.activeTurnUtteranceID == rhs.activeTurnUtteranceID &&
        lhs.activeTurnTranscript == rhs.activeTurnTranscript &&
        lhs.audioStartedUtteranceID == rhs.audioStartedUtteranceID &&
        lhs.truncatedUtteranceIDs == rhs.truncatedUtteranceIDs &&
        lhs.autonomyLevel == rhs.autonomyLevel &&
        lhs.dispatchedTurnTasks == rhs.dispatchedTurnTasks
    }

    /// Pure functional wrapper over `reduce(state:event:)`.
    public static func reduce(
        state: CallState,
        reducer: CallReducer,
        event: TimestampedEvent
    ) -> (CallState, CallReducer, [CallEffect]) {
        var nextState = state
        var nextReducer = reducer
        let effects = nextReducer.reduce(state: &nextState, event: event)
        return (nextState, nextReducer, effects)
    }

    /// Deterministic TaskBoard catch-up projection from `SessionState` (<50 ms, zero LLM).
    public static func buildTaskBoard(from session: SessionState) -> TaskBoard {
        let entries = session.tasks.map { task -> TaskBoardEntry in
            let entry = TaskBoardEntry(
                taskID: task.id,
                title: task.title,
                summary: task.instruction,
                phase: task.phase
            )
            return TaskBoard.compacted(entry)
        }
        return TaskBoard(entries: entries)
    }

    /// Primary transition entry point.
    public mutating func reduce(state: inout CallState, event: TimestampedEvent) -> [CallEffect] {
        var effects: [CallEffect] = []
        let now = event.at

        switch event.event {
        case .ui(let uiEvent):
            handleUI(uiEvent, state: &state, now: now, effects: &effects)
        case .worker(let workerEvent):
            handleWorker(workerEvent, state: &state, now: now, effects: &effects)
        case .foreground(let fgEvent):
            handleForeground(fgEvent, state: &state, now: now, effects: &effects)
        case .audio(let audioEvent):
            handleAudio(audioEvent, state: &state, now: now, effects: &effects)
        case .timer(let timerEvent):
            handleTimer(timerEvent, state: &state, now: now, effects: &effects)
        }

        // Keep VoiceState taskBoard synchronized while in Voice Mode.
        if state.voice != nil {
            state.voice?.taskBoard = Self.buildTaskBoard(from: state.session)
        }

        return effects
    }

    // MARK: - ID generators (deterministic)

    private mutating func allocSegmentID() -> SegmentID {
        defer { nextSegmentNumber += 1 }
        return SegmentID("seg-\(nextSegmentNumber)")
    }

    private mutating func allocTurnID() -> TurnID {
        defer { nextTurnNumber += 1 }
        return TurnID("turn-\(nextTurnNumber)")
    }

    private mutating func allocTaskID() -> TaskID {
        defer { nextTaskNumber += 1 }
        return TaskID("task-\(nextTaskNumber)")
    }

    private mutating func allocUtteranceID() -> UtteranceID {
        defer { nextUtteranceNumber += 1 }
        return UtteranceID("utt-\(nextUtteranceNumber)")
    }

    // MARK: - UI Events

    private mutating func handleUI(
        _ ui: UIEvent,
        state: inout CallState,
        now: Timestamp,
        effects: inout [CallEffect]
    ) {
        switch ui {
        case .voiceModeRequested:
            guard case .text = state.session.mode else { return }
            let reason: VoiceSidecarRecord.SegmentStart.Reason = hasHadVoiceSegment ? .reentry : .initialEntry
            startVoiceSegment(reason: reason, state: &state, now: now, effects: &effects)

        case .textModeRequested:
            switch state.session.mode {
            case .voice(let segID):
                exitVoiceMode(segmentID: segID, reason: .userExit, state: &state, now: now, effects: &effects)
            case .enteringVoice:
                // Cancel entry cleanly; emit zero worker commands (I13).
                state.session.mode = .text
                state.voice = nil
                pendingSegmentID = nil
                pendingStartReason = nil
                effects.append(.stopCapture)
                effects.append(.foregroundStop)
            case .text, .exitingVoice:
                break
            }

        case .composerSubmitted(let text):
            // I12: Typed messages NEVER receive a voice envelope and NEVER involve ForegroundVoice.
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            pendingComposerDraft = nil
            let turnID = allocTurnID()
            let taskID = allocTaskID()
            let task = AgentTask(
                id: taskID,
                title: String(trimmed.prefix(48)),
                instruction: trimmed,
                origin: .typed,
                phase: .created,
                createdAt: now
            )
            state.session.tasks.append(task)
            state.session.needsUser = false
            // I12: typed messages never carry the voice envelope, in either
            // mode. The dispatch still enters the turn FIFO so its daemon
            // turn attributes to this task (issue #36).
            pushDispatchedTurn(turnID, taskID: taskID)
            if state.session.worker == .running || state.session.worker == .steerPending {
                state.session.queueSteer.queuedFollowUps.append(trimmed)
                effects.append(.daemonCommand(turnID: turnID, command: .followUp(text: trimmed, envelope: nil)))
            } else {
                state.session.worker = .running
                effects.append(.daemonCommand(turnID: turnID, command: .prompt(text: trimmed, envelope: nil)))
            }

        case .stopPressed:
            // Explicit user Stop aborts the worker (allowed in any mode; carries provenance turnID).
            let turnID = allocTurnID()
            state.session.worker = .aborting
            state.session.queueSteer.queuedFollowUps.removeAll()
            state.session.queueSteer.pendingSteer = nil
            // I6: nothing is spoken for the aborted task afterwards.
            voidAnnouncements(for: abortTargetTaskIDs(in: state.session), state: &state)
            effects.append(.daemonCommand(turnID: turnID, command: .abort))

        case .pillTapped:
            break

        case .pushToTalkPressed(let interruptPlayedMilliseconds):
            // A push-to-talk press is first-class user input (issue #34): the
            // user takes the Floor, and everything the agent had in flight is
            // cancelled — decided from the Floor, so the silent digest/TTS
            // phase of an announcement (`.agent` before any audio) is covered
            // exactly like playing audio or a `.thinking` turn.
            guard case .voice = state.session.mode else { return }
            // Like resumed speech inside the settle window (I10): the user is
            // talking again, so a held dispatch is voided, never dispatched.
            if state.voice?.heldDispatch != nil {
                state.voice?.heldDispatch = nil
                effects.append(.cancelTimer(.settleWindow))
            }
            // A press always cancels the provider's in-flight turn (STT,
            // chat, or TTS — including a turn whose id the reducer does not
            // know yet, for example STT of the previous hold).
            effects.append(.cancelForegroundTurn)
            let agentUtteranceID: UtteranceID?
            switch state.voice?.floor {
            case .agent(let uttID, _):
                agentUtteranceID = uttID
            case .draining:
                agentUtteranceID = activePlaybackUtteranceID
            default:
                agentUtteranceID = nil
            }
            if let uttID = agentUtteranceID {
                // Playing or draining agent audio, or the silent phase of a
                // granted announcement: flush, truncate, and recover the
                // grant exactly like a confirmed barge-in (I3).
                effects.append(.flushPlayback(utteranceID: uttID))
                effects.append(.truncate(utteranceID: uttID))
                if var q = state.voice?.speechQueue {
                    // An explicit press after >1 s of a durable announcement
                    // played means the user heard enough: it is never
                    // re-offered (issue #36).
                    _ = scheduler.interrupt(
                        utteranceID: uttID,
                        queue: &q,
                        playedMilliseconds: interruptPlayedMilliseconds
                    )
                    state.voice?.speechQueue = q
                }
                activePlaybackUtteranceID = nil
                audioStartedUtteranceID = nil
                // The interrupted reply is dead: a stale
                // agentSpeechStarted for it is rejected even once the
                // Floor reopens (issue #34).
                rememberTruncated(uttID)
            } else if case .thinking = state.voice?.floor {
                // The in-flight turn is cancelled outright; its reply must
                // never play later, so the turn's utterance id (when the
                // reducer knows it) is truncated and remembered.
                effects.append(.cancelTimer(.floorStuck))
                if let uttID = activeTurnUtteranceID {
                    effects.append(.truncate(utteranceID: uttID))
                    rememberTruncated(uttID)
                    activeTurnUtteranceID = nil
                    activeTurnTranscript = nil
                }
            }
            // `.open` / `.user`: nothing of the agent's in flight from the
            // Floor's view; the cancel effect above still stops any
            // provider-side turn the reducer has not seen yet.
            setFloor(.user, state: &state, now: now)
            effects.append(.cancelTimer(.openFloor))

        case .pushToTalkReleased:
            // The last source released. The Floor returns to `.open`; if the
            // hold produced submittable audio, the provider's
            // `userSpeechFinal` re-takes it as `.thinking` (and arms the
            // floor-stuck backstop for that turn).
            guard case .voice = state.session.mode else { return }
            if state.voice?.floor == .user {
                setFloor(.open, state: &state, now: now)
                scheduleOpenFloorIfNeeded(state: state, now: now, effects: &effects)
            }
        }
    }

    // MARK: - Unified Voice Segment Start & Exit

    private mutating func startVoiceSegment(
        reason: VoiceSidecarRecord.SegmentStart.Reason,
        state: inout CallState,
        now: Timestamp,
        effects: inout [CallEffect]
    ) {
        let segID = allocSegmentID()
        let board = Self.buildTaskBoard(from: state.session)
        pendingSegmentID = segID
        pendingStartReason = reason
        state.session.mode = .enteringVoice
        effects.append(.startCapture)
        effects.append(.foregroundStart(sessionID: sessionID, segmentID: segID, board: board))
    }

    private mutating func exitVoiceMode(
        segmentID: SegmentID,
        reason: VoiceSidecarRecord.SegmentEnd.Reason,
        state: inout CallState,
        now: Timestamp,
        effects: inout [CallEffect]
    ) {
        state.session.mode = .exitingVoice

        // I14: Flush held dispatch immediately (never silently drop).
        if let held = state.voice?.heldDispatch {
            state.voice?.heldDispatch = nil
            effects.append(.cancelTimer(.settleWindow))
            dispatchHeld(held, segmentID: segmentID, state: &state, now: now, effects: &effects)
        }

        // Convert unprocessed user speech into composer draft (I14/I15).
        if let transcript = unprocessedUserUtterance?.transcript {
            pendingComposerDraft = transcript
        }
        linkUnprocessed(disposition: .composerDraft, segmentID: segmentID, state: &state, now: now, effects: &effects)

        // Flush any active audio playback cleanly (agent floor, or draining with a
        // tracked active playback utterance).
        if case .agent(let uttID, _) = state.voice?.floor {
            effects.append(.flushPlayback(utteranceID: uttID))
        } else if case .draining = state.voice?.floor, let uttID = activePlaybackUtteranceID {
            effects.append(.flushPlayback(utteranceID: uttID))
        }
        activePlaybackUtteranceID = nil

        // Cancel voice-only timers.
        effects.append(.cancelTimer(.openFloor))
        effects.append(.cancelTimer(.quietWindow))
        effects.append(.cancelTimer(.livenessBeat))
        effects.append(.cancelTimer(.rollover))
        effects.append(.cancelTimer(.floorStuck))

        effects.append(.stopCapture)
        effects.append(.foregroundStop)
        effects.append(.sidecarAppend(.segmentEnd(.init(
            segmentID: segmentID,
            reason: reason,
            endedAt: now
        ))))

        // I13: Transition to .text, clear VoiceCore, emit ZERO worker abort/stop commands on exit.
        state.voice = nil
        state.session.mode = .text
        pendingSegmentID = nil
        pendingStartReason = nil
        activeTurnUtteranceID = nil
        activeTurnTranscript = nil
        audioStartedUtteranceID = nil
        truncatedUtteranceIDs.removeAll()
    }

    /// Seamless in-call segment restart (A2 unified start path): closes the current
    /// segment (`reason`), flushes a held dispatch (I14: never silently dropped),
    /// cancels voice-only timers, and immediately starts the next segment — used by
    /// the 55-minute rollover and the foreground reconnect.
    private mutating func restartVoiceSegment(
        segmentID: SegmentID,
        endReason: VoiceSidecarRecord.SegmentEnd.Reason,
        startReason: VoiceSidecarRecord.SegmentStart.Reason,
        state: inout CallState,
        now: Timestamp,
        effects: inout [CallEffect]
    ) {
        if let held = state.voice?.heldDispatch {
            state.voice?.heldDispatch = nil
            effects.append(.cancelTimer(.settleWindow))
            dispatchHeld(held, segmentID: segmentID, state: &state, now: now, effects: &effects)
        }
        if case .agent(let utteranceID, _) = state.voice?.floor {
            effects.append(.flushPlayback(utteranceID: utteranceID))
        }
        activePlaybackUtteranceID = nil
        activeTurnUtteranceID = nil
        activeTurnTranscript = nil
        audioStartedUtteranceID = nil
        truncatedUtteranceIDs.removeAll()
        effects.append(.cancelTimer(.openFloor))
        effects.append(.cancelTimer(.quietWindow))
        effects.append(.cancelTimer(.livenessBeat))
        effects.append(.cancelTimer(.rollover))
        effects.append(.cancelTimer(.floorStuck))
        effects.append(.foregroundStop)
        effects.append(.sidecarAppend(.segmentEnd(.init(
            segmentID: segmentID,
            reason: endReason,
            endedAt: now
        ))))
        state.voice = nil
        startVoiceSegment(reason: startReason, state: &state, now: now, effects: &effects)
    }

    // MARK: - Foreground Events

    private mutating func handleForeground(
        _ fg: ForegroundEvent,
        state: inout CallState,
        now: Timestamp,
        effects: inout [CallEffect]
    ) {
        switch fg {
        case .connected:
            guard case .enteringVoice = state.session.mode,
                  let segID = pendingSegmentID else { return }
            let reason = pendingStartReason ?? .initialEntry
            hasHadVoiceSegment = true
            state.session.mode = .voice(segmentID: segID)
            let board = Self.buildTaskBoard(from: state.session)
            state.voice = VoiceState(segmentID: segID, floor: .open, taskBoard: board)
            // I14: the segment's transcript watermark — history stays history.
            state.voice?.startSeq = distiller.latestSeq
            scheduler = SpeechQueueScheduler()
            scheduler.floorChanged(to: .open, at: now)
            pendingSegmentID = nil
            pendingStartReason = nil
            // Per-segment utterance tracking starts clean (issue #34).
            activeTurnUtteranceID = nil
            activeTurnTranscript = nil
            audioStartedUtteranceID = nil
            truncatedUtteranceIDs.removeAll()

            effects.append(.sidecarAppend(.segmentStart(.init(
                segmentID: segID,
                sessionID: sessionID,
                reason: reason,
                startedAt: now
            ))))
            effects.append(.scheduleTimer(TimerRequest(
                kind: .rollover,
                fireAt: now.adding(Self.rolloverIntervalMilliseconds),
                segmentID: segID
            )))
            scheduleOpenFloorIfNeeded(state: state, now: now, effects: &effects)

        case .disconnected:
            switch state.session.mode {
            case .enteringVoice:
                // Entry failure: return cleanly to .text with zero worker side effects.
                state.session.mode = .text
                state.voice = nil
                pendingSegmentID = nil
                pendingStartReason = nil
                effects.append(.stopCapture)
                effects.append(.foregroundStop)
            case .voice(let segID):
                // A2: an unexpected foreground disconnect reconnects transparently
                // through the unified start path; only an explicit textModeRequested
                // exits to Text Mode.
                restartVoiceSegment(
                    segmentID: segID,
                    endReason: .disconnect,
                    startReason: .reconnect,
                    state: &state,
                    now: now,
                    effects: &effects
                )
            case .text, .exitingVoice:
                break
            }

        case .userSpeechFinal(let uttID, let transcript):
            guard case .voice = state.session.mode else { return }
            unprocessedUserUtterance = (uttID, transcript)
            activeTurnUtteranceID = uttID
            activeTurnTranscript = transcript
            setFloor(.thinking, state: &state, now: now)
            armFloorStuck(utteranceID: uttID, now: now, effects: &effects)

        case .agentSpeechStarted(let uttID, let kind):
            guard case .voice(let segID) = state.session.mode else { return }
            // A stale reply must never take the Floor or open an epoch
            // (issue #34, I1/I3): accept only while the Floor is idle for it
            // (`.thinking` / `.open`) or already the agent's for the SAME id
            // (a second sentence of the same reply). Anything else — the
            // user holds the Floor, another utterance plays, the id was
            // truncated or rejected — is truncated and ignored.
            if !Self.agentSpeechMayStart(
                floor: state.voice?.floor,
                utteranceID: uttID,
                truncatedUtteranceIDs: truncatedUtteranceIDs
            ) {
                effects.append(.truncate(utteranceID: uttID))
                effects.append(.flushPlayback(utteranceID: uttID))
                rememberTruncated(uttID)
                return
            }
            // If user had an unprocessed utterance and foreground answered directly without a tool call, link it (I15).
            if kind == .smallTalk || kind == .orientation {
                linkUnprocessed(disposition: .foregroundAnswered, segmentID: segID, state: &state, now: now, effects: &effects)
            }
            audioStartedUtteranceID = uttID
            activePlaybackUtteranceID = uttID
            setFloor(.agent(utteranceID: uttID, kind: kind), state: &state, now: now)
            effects.append(.setPlaybackEpoch(utteranceID: uttID))
            // Agent audio started: a long reply is legal, not stuck.
            effects.append(.cancelTimer(.floorStuck))

        case .turnFinished(let uttID, _):
            guard case .voice(let segID) = state.session.mode else { return }
            // Matched by utterance id (issue #34): a late turnFinished from
            // an older turn must not reopen the Floor for a newer one.
            guard activeTurnUtteranceID == uttID else { return }
            activeTurnUtteranceID = nil
            activeTurnTranscript = nil
            // I15 completeness (issue #36 review N3): a turn that ended
            // without a dispatch or a spoken answer still owes its utterance
            // a disposition — record it as foreground-answered so the audit
            // trail is complete and the next utterance cannot silently
            // overwrite it.
            if unprocessedUserUtterance != nil {
                linkUnprocessed(disposition: .foregroundAnswered, segmentID: segID, state: &state, now: now, effects: &effects)
            }
            effects.append(.cancelTimer(.floorStuck))
            // A turn that ended without any agent speech leaves `.thinking`
            // at once (STT error, empty STT, chat error, tool-loop error, a
            // truncated reply) — the Floor never waits for the watchdog.
            // With speech the Floor is already `.agent`/`.draining` and
            // playbackDrained owns the exit; a `.thinking` Floor at this
            // point means the speech events were lost or rejected, so it
            // reopens too.
            if state.voice?.floor == .thinking {
                setFloor(.open, state: &state, now: now)
                scheduleOpenFloorIfNeeded(state: state, now: now, effects: &effects)
            }

        case .speakFailed(let uttID):
            guard case .voice = state.session.mode else { return }
            recoverFailedAnnouncement(utteranceID: uttID, state: &state, now: now, effects: &effects)

        case .agentSpeechDelta:
            break

        case .chatFirstToken:
            // Observational latency signal (issue #35 part 2): the first
            // streamed chunk of the turn's chat reply; no state change.
            break

        case .chatCompleted:
            // Observational latency signal (issue #35): the chat stage of the
            // turn is done; no state change.
            break

        case .agentSpeechEnded(let uttID):
            guard case .voice = state.session.mode else { return }
            if case .agent(let activeID, _) = state.voice?.floor, activeID == uttID {
                setFloor(.draining, state: &state, now: now)
            }

        case .toolCall(let name, let argumentsJSON):
            guard case .voice(let segID) = state.session.mode else { return }
            handleIntentToolCall(name: name, argumentsJSON: argumentsJSON, segmentID: segID, state: &state, now: now, effects: &effects)

        case .toolResult:
            break

        case .error:
            if case .enteringVoice = state.session.mode {
                state.session.mode = .text
                state.voice = nil
                pendingSegmentID = nil
                pendingStartReason = nil
                effects.append(.stopCapture)
                effects.append(.foregroundStop)
            }
        }
    }

    // MARK: - Intent Tool Mapping (5 tools, 1.2s settle window, I6/I7/I15)

    private mutating func handleIntentToolCall(
        name: String,
        argumentsJSON: String,
        segmentID: SegmentID,
        state: inout CallState,
        now: Timestamp,
        effects: inout [CallEffect]
    ) {
        let args = parseJSONObject(argumentsJSON)
        // The verbatim transcript of the turn this tool call belongs to
        // (issue #36): the in-flight turn's transcript outlives the I15
        // disposition link, so the envelope's `Heard:` line survives a spoken
        // acknowledgement that lands before the tool call.
        let turnTranscript = activeTurnTranscript ?? unprocessedUserUtterance?.transcript ?? ""
        switch name {
        case "start_task":
            let instruction = (args["instruction"] as? String) ?? turnTranscript
            let title = args["title"] as? String
            let turnID = allocTurnID()
            let held = HeldDispatch(
                request: .startTask(instruction: instruction, title: title),
                turnID: turnID,
                transcript: turnTranscript,
                heldAt: now,
                settleWindowMilliseconds: settleWindowMilliseconds
            )
            state.voice?.heldDispatch = held
            linkUnprocessed(disposition: .dispatched(turnID: turnID), segmentID: segmentID, state: &state, now: now, effects: &effects)
            scheduler.markDispatchAcknowledged(at: now)
            effects.append(.scheduleTimer(TimerRequest(
                kind: .settleWindow,
                fireAt: now.adding(settleWindowMilliseconds)
            )))

        case "update_task":
            let instruction = (args["instruction"] as? String) ?? turnTranscript
            let explicitTaskID = (args["task_id"] as? String).map { TaskID($0) }
            // No task id is allocated here (issue #36): a target exists only
            // when the model named one or a running/created task does. The
            // idle path creates its task at dispatch time, so a hold that is
            // voided inside the settle window burns nothing.
            let targetTaskID = explicitTaskID
                ?? state.session.tasks.last(where: { $0.phase == .running || $0.phase == .created })?.id
            let turnID = allocTurnID()
            let held = HeldDispatch(
                request: .updateTask(taskID: targetTaskID, instruction: instruction),
                turnID: turnID,
                transcript: turnTranscript,
                heldAt: now,
                settleWindowMilliseconds: settleWindowMilliseconds
            )
            state.voice?.heldDispatch = held
            linkUnprocessed(disposition: .dispatched(turnID: turnID), segmentID: segmentID, state: &state, now: now, effects: &effects)
            scheduler.markDispatchAcknowledged(at: now)
            effects.append(.scheduleTimer(TimerRequest(
                kind: .settleWindow,
                fireAt: now.adding(settleWindowMilliseconds)
            )))

        case "cancel_task":
            let turnID = allocTurnID()
            state.voice?.heldDispatch = nil
            effects.append(.cancelTimer(.settleWindow))
            if state.session.worker == .running || state.session.worker == .steerPending {
                linkUnprocessed(disposition: .dispatched(turnID: turnID), segmentID: segmentID, state: &state, now: now, effects: &effects)
                state.session.worker = .aborting
                state.session.queueSteer.queuedFollowUps.removeAll()
                state.session.queueSteer.pendingSteer = nil
                pendingAbortFromVoice = true
                // I6: nothing is spoken for the aborted task afterwards.
                voidAnnouncements(for: abortTargetTaskIDs(in: state.session), state: &state)
                effects.append(.daemonCommand(turnID: turnID, command: .abort))
            } else {
                // A3: cancel_task is a no-op while Idle; the foreground answers directly (I15).
                linkUnprocessed(disposition: .foregroundAnswered, segmentID: segmentID, state: &state, now: now, effects: &effects)
            }

        default:
            // `get_status` and `ask_about_result` are gone (issue #36): status
            // is answered from the live board in the system message, and the
            // side-question tool returns when it is actually wired. A call to
            // a removed tool changes nothing here.
            break
        }
    }

    /// Records the pending unprocessed user utterance with an explicit disposition
    /// (I15): links it in `VoiceCore` and appends the sidecar audit record.
    private mutating func linkUnprocessed(
        disposition: UtteranceDisposition,
        segmentID: SegmentID,
        state: inout CallState,
        now: Timestamp,
        effects: inout [CallEffect]
    ) {
        guard let unprocessed = unprocessedUserUtterance else { return }
        state.voice?.links.utterances.append(UtteranceLink(
            utteranceID: unprocessed.utteranceID,
            segmentID: segmentID,
            transcript: unprocessed.transcript,
            disposition: disposition
        ))
        effects.append(.sidecarAppend(.userUtterance(.init(
            utteranceID: unprocessed.utteranceID,
            segmentID: segmentID,
            transcript: unprocessed.transcript,
            disposition: disposition,
            at: now
        ))))
        unprocessedUserUtterance = nil
    }

    private mutating func dispatchHeld(
        _ held: HeldDispatch,
        segmentID: SegmentID,
        state: inout CallState,
        now: Timestamp,
        effects: inout [CallEffect]
    ) {
        switch held.request {
        case .startTask(let instruction, let title):
            let taskID = allocTaskID()
            let task = AgentTask(
                id: taskID,
                title: title ?? String(instruction.prefix(48)),
                instruction: instruction,
                origin: .voice(segmentID: segmentID),
                phase: .created,
                createdAt: now
            )
            state.session.tasks.append(task)
            state.session.needsUser = false
            let envelope = voiceEnvelope(for: held, instruction: instruction)
            pushDispatchedTurn(held.turnID, taskID: taskID)
            if state.session.worker == .running || state.session.worker == .steerPending {
                state.session.queueSteer.queuedFollowUps.append(instruction)
                effects.append(.daemonCommand(turnID: held.turnID, command: .followUp(text: instruction, envelope: envelope)))
            } else {
                state.session.worker = .running
                effects.append(.daemonCommand(turnID: held.turnID, command: .prompt(text: instruction, envelope: envelope)))
            }

        case .updateTask(let explicitTaskID, let instruction):
            // A3: update_task -> steer (Running), follow_up (SteerPending), prompt (Idle).
            switch state.session.worker {
            case .running:
                state.session.queueSteer.pendingSteer = instruction
                state.session.worker = .steerPending
                effects.append(.daemonCommand(turnID: held.turnID, command: .steer(
                    text: instruction,
                    envelope: voiceEnvelope(for: held, instruction: instruction)
                )))
            case .steerPending:
                state.session.queueSteer.queuedFollowUps.append(instruction)
                pushDispatchedTurn(held.turnID, taskID: nil)
                effects.append(.daemonCommand(turnID: held.turnID, command: .followUp(
                    text: instruction,
                    envelope: voiceEnvelope(for: held, instruction: instruction)
                )))
            default:
                // Idle: an update IS new work (issue #36) — the task is
                // created here, at dispatch time, never at hold time, so the
                // idle path burns no task id. An explicit target that matches
                // a still-queued task updates that task; anything else starts
                // a fresh one.
                let queued = explicitTaskID.flatMap { id in
                    state.session.tasks.first { $0.id == id && $0.phase == .created }
                }
                let taskID: TaskID
                if let queued {
                    taskID = queued.id
                } else {
                    taskID = allocTaskID()
                    state.session.tasks.append(AgentTask(
                        id: taskID,
                        title: String(instruction.prefix(48)),
                        instruction: instruction,
                        origin: .voice(segmentID: segmentID),
                        phase: .created,
                        createdAt: now
                    ))
                }
                state.session.needsUser = false
                state.session.worker = .running
                pushDispatchedTurn(held.turnID, taskID: taskID)
                effects.append(.daemonCommand(turnID: held.turnID, command: .prompt(
                    text: instruction,
                    envelope: voiceEnvelope(for: held, instruction: instruction)
                )))
            }
        }
    }

    /// The PR2 voice envelope for one held dispatch (issue #36): sent as hidden
    /// context with the daemon command, carrying the autonomy soft gate and the
    /// verbatim `Heard:` transcript. The clear instruction is included only when
    /// it differs from what the user actually said.
    private func voiceEnvelope(for held: HeldDispatch, instruction: String) -> String? {
        CallPrompts.voiceEnvelope(
            origin: .voice,
            transcript: held.transcript,
            autonomy: autonomyLevel,
            instruction: instruction == held.transcript ? nil : instruction
        )
    }

    /// Records one dispatched daemon turn in the attribution FIFO (issue #36).
    private mutating func pushDispatchedTurn(_ turnID: TurnID, taskID: TaskID?) {
        dispatchedTurnTasks.append(DispatchedTurnTask(turnID: turnID, taskID: taskID))
        if dispatchedTurnTasks.count > Self.dispatchedTurnLimit {
            dispatchedTurnTasks.removeFirst(dispatchedTurnTasks.count - Self.dispatchedTurnLimit)
        }
    }

    /// The tasks the current worker abort targets: the newest running task, falling
    /// back to the newest created one.
    private func abortTargetTaskIDs(in session: SessionState) -> Set<TaskID> {
        if let id = session.tasks.last(where: { $0.phase == .running })?.id { return [id] }
        if let id = session.tasks.last(where: { $0.phase == .created })?.id { return [id] }
        return []
    }

    /// I6: nothing is spoken for a task after abort — pending and interrupted
    /// (`partial`) announcements of the aborted tasks end as `.notSpoken` (still
    /// visible in the daemon transcript, which stays the source of truth). They stay
    /// in the queue as an audit record until the segment ends (I5).
    private func voidAnnouncements(for taskIDs: Set<TaskID>, state: inout CallState) {
        guard !taskIDs.isEmpty, var queue = state.voice?.speechQueue else { return }
        for index in queue.announcements.indices {
            guard let taskID = queue.announcements[index].taskID, taskIDs.contains(taskID) else { continue }
            if queue.announcements[index].delivery == .pending || queue.announcements[index].delivery == .partial {
                queue.announcements[index].delivery = .notSpoken
            }
        }
        state.voice?.speechQueue = queue
    }

    // MARK: - Audio Events

    private mutating func handleAudio(
        _ audio: AudioEvent,
        state: inout CallState,
        now: Timestamp,
        effects: inout [CallEffect]
    ) {
        guard case .voice = state.session.mode else { return }

        switch audio {
        case .speechOnset:
            // I6: User resumed speaking during 1.2s settle window -> void held dispatch!
            if state.voice?.heldDispatch != nil {
                state.voice?.heldDispatch = nil
                effects.append(.cancelTimer(.settleWindow))
            }
            if state.voice?.floor == .open {
                setFloor(.user, state: &state, now: now)
                effects.append(.cancelTimer(.openFloor))
            }

        case .bargeInTentative:
            if case .agent = state.voice?.floor {
                effects.append(.duckPlayback(decibels: -12.0))
            }

        case .bargeInConfirmed:
            if state.voice?.heldDispatch != nil {
                state.voice?.heldDispatch = nil
                effects.append(.cancelTimer(.settleWindow))
            }
            if case .agent(let uttID, _) = state.voice?.floor {
                effects.append(.flushPlayback(utteranceID: uttID))
                effects.append(.truncate(utteranceID: uttID))
                if var q = state.voice?.speechQueue {
                    _ = scheduler.interrupt(utteranceID: uttID, queue: &q)
                    state.voice?.speechQueue = q
                }
                activePlaybackUtteranceID = nil
                audioStartedUtteranceID = nil
                // The interrupted reply is dead: a stale agentSpeechStarted
                // for it is rejected even once the Floor reopens (issue #34).
                rememberTruncated(uttID)
            } else if case .draining = state.voice?.floor, let uttID = activePlaybackUtteranceID {
                effects.append(.flushPlayback(utteranceID: uttID))
                effects.append(.truncate(utteranceID: uttID))
                if var q = state.voice?.speechQueue {
                    _ = scheduler.interrupt(utteranceID: uttID, queue: &q)
                    state.voice?.speechQueue = q
                }
                activePlaybackUtteranceID = nil
                audioStartedUtteranceID = nil
                rememberTruncated(uttID)
            }
            setFloor(.user, state: &state, now: now)
            effects.append(.cancelTimer(.openFloor))
            effects.append(.cancelTimer(.floorStuck))

        case .speechEnded:
            if state.voice?.floor == .user {
                setFloor(.thinking, state: &state, now: now)
                // Hands-free: the provider turn for this speech is about to
                // start; arm the backstop for the pre-transcript window too
                // (issue #34).
                armFloorStuck(utteranceID: nil, now: now, effects: &effects)
            }

        case .playbackDrained(let uttID):
            // I10: Mark announcement .delivered ONLY on playbackDrained!
            if var q = state.voice?.speechQueue {
                let drained = scheduler.playbackDrained(utteranceID: uttID, queue: &q)
                state.voice?.speechQueue = q
                if let drained, case .voice(let segID) = state.session.mode {
                    effects.append(.sidecarAppend(.voiceOnlyMessage(.init(
                        segmentID: segID,
                        utteranceID: drained.id,
                        kind: drained.kind,
                        text: drained.text,
                        at: now
                    ))))
                }
            }
            if activePlaybackUtteranceID == uttID {
                activePlaybackUtteranceID = nil
            }
            if audioStartedUtteranceID == uttID {
                audioStartedUtteranceID = nil
            }
            lastPlayedUtteranceID = uttID
            if state.voice?.floor == .draining || state.voice?.floor == .agent(utteranceID: uttID, kind: .milestone) || state.voice?.floor == .agent(utteranceID: uttID, kind: .final) || state.voice?.floor == .agent(utteranceID: uttID, kind: .error) || state.voice?.floor == .agent(utteranceID: uttID, kind: .liveness) || state.voice?.floor == .agent(utteranceID: uttID, kind: .orientation) || state.voice?.floor == .agent(utteranceID: uttID, kind: .smallTalk) {
                setFloor(.open, state: &state, now: now)
                scheduleOpenFloorIfNeeded(state: state, now: now, effects: &effects)
            }

        case .playbackOverflowed(let uttID):
            // The playback FIFO hit its overflow bound and dropped the tail
            // (issue #34): this must NEVER count as full delivery (I4). The
            // announcement is recovered exactly like an interrupted one —
            // durable items are re-offered as a concise reminder, non-durable
            // ones end `.notSpoken` — and the Floor reopens.
            if var q = state.voice?.speechQueue {
                _ = scheduler.interrupt(utteranceID: uttID, queue: &q)
                state.voice?.speechQueue = q
            }
            if activePlaybackUtteranceID == uttID {
                activePlaybackUtteranceID = nil
            }
            if audioStartedUtteranceID == uttID {
                audioStartedUtteranceID = nil
            }
            if state.voice?.floor == .draining || state.voice?.floor == .agent(utteranceID: uttID, kind: .milestone) || state.voice?.floor == .agent(utteranceID: uttID, kind: .final) || state.voice?.floor == .agent(utteranceID: uttID, kind: .error) || state.voice?.floor == .agent(utteranceID: uttID, kind: .liveness) || state.voice?.floor == .agent(utteranceID: uttID, kind: .orientation) || state.voice?.floor == .agent(utteranceID: uttID, kind: .smallTalk) {
                setFloor(.open, state: &state, now: now)
                scheduleOpenFloorIfNeeded(state: state, now: now, effects: &effects)
            }

        case .routeChanged:
            break
        }
    }

    // MARK: - Worker Events

    private mutating func handleWorker(
        _ worker: WorkerEvent,
        state: inout CallState,
        now: Timestamp,
        effects: inout [CallEffect]
    ) {
        // I8: Deduplicate replayed transcript messages by sequence number.
        if case .transcriptAppended(let msg) = worker {
            if seenTranscriptSeqs.contains(msg.seq) {
                return
            }
            seenTranscriptSeqs.insert(msg.seq)
        }

        // Update SessionCore Worker region & tasks.
        switch worker {
        case .connected:
            if state.session.worker == .offline || state.session.worker == .reconnecting || state.session.worker == .starting {
                state.session.worker = .idle
            }

        case .disconnected:
            state.session.worker = .offline

        case .reconnecting:
            state.session.worker = .reconnecting

        case .stalled:
            state.session.worker = .stalled

        case .queueDepth(let depth):
            if depth == 0 {
                state.session.queueSteer.queuedFollowUps.removeAll()
            }

        case .turnStarted(let turnID, let wokenBy):
            state.session.worker = .running
            state.session.queueSteer.pendingSteer = nil
            // Task attribution (issue #36): only a user-woken turn claims a
            // dispatched task — the FIFO pops in dispatch order — and only
            // user-woken turns move a task to `.running`. Child-wake and
            // unsolicited (heartbeat) turns never touch task phases, so a
            // queued task cannot be started or completed by a heartbeat.
            // A replayed turnStarted (reconnect, I8) is recognized by the
            // wake reason the distiller already recorded and pops nothing.
            let replayed = distiller.turnWakeReasons[turnID] != nil
            if !replayed {
                switch wokenBy {
                case .userTurn:
                    // Pop entries until one can still claim this wake: an
                    // entry whose task is no longer queued (aborted, already
                    // ended — the daemon queue was cleared, or a turnStarted
                    // was lost) can never start, so the next live entry takes
                    // the slot instead of a dead task being attributed
                    // (issue #36 review B1). Entries without a task (an
                    // update-task follow-up) always claim.
                    var attributed: TaskID?
                    while let entry = dispatchedTurnTasks.first {
                        dispatchedTurnTasks.removeFirst()
                        if let taskID = entry.taskID,
                           !state.session.tasks.contains(where: { $0.id == taskID && $0.phase == .created }) {
                            continue
                        }
                        attributed = entry.taskID
                        break
                    }
                    if let taskID = attributed {
                        if let idx = state.session.tasks.lastIndex(where: { $0.id == taskID && $0.phase == .created }) {
                            state.session.tasks[idx].phase = .running
                        }
                        distiller.attribute(turnID: turnID, taskID: taskID)
                    }
                    // An empty FIFO means no Prime Call dispatch is pending
                    // (an external client prompted the daemon): nothing is
                    // promoted, and the matching turnEnded completes nothing
                    // either — the fallbacks are symmetric (issue #36 review B2).
                case .trackedChild(let childID):
                    // The child's wake belongs to the task it was spawned for;
                    // the task itself keeps its phase.
                    if let taskID = state.session.trackedChildren.first(where: { $0.childID == childID })?.taskID {
                        distiller.attribute(turnID: turnID, taskID: taskID)
                    }
                case .unsolicited:
                    break
                }
            }

        case .turnEnded(let turnID, let finalText):
            let wasAborting = state.session.worker == .aborting
            // Task attribution (issue #36): the turn's task comes from the
            // attribution recorded at its start (or learned from transcript
            // messages). A replayed turnEnded (reconnect, I8) changes no
            // phases — the original already did.
            let replayed = distiller.endedTurns.contains(turnID)
            let wake = distiller.turnWakeReasons[turnID]
            let attributedTaskID = distiller.turnTaskIDs[turnID]
            if !replayed {
                switch wake {
                case .unsolicited, .trackedChild:
                    // A heartbeat or child-progress turn never completes a
                    // task: the task's own dispatched turn does (issue #36).
                    break
                case .userTurn, nil:
                    if let taskID = attributedTaskID {
                        if let idx = state.session.tasks.lastIndex(where: {
                            $0.id == taskID && ($0.phase == .running || $0.phase == .created)
                        }) {
                            state.session.tasks[idx].phase = wasAborting ? .aborted : .completed
                        }
                    } else if wake == nil,
                              let idx = state.session.tasks.lastIndex(where: { $0.phase == .running || $0.phase == .created }) {
                        // The turn's start was never seen (attach mid-turn):
                        // the newest running/created task is the best guess
                        // (the pre-attribution behavior).
                        state.session.tasks[idx].phase = wasAborting ? .aborted : .completed
                    }
                    if wasAborting {
                        // The abort cleared the daemon queue: every task still
                        // queued or running will never run again, and their
                        // dispatched turns will never start — the attribution
                        // FIFO is emptied so the next task is attributed to
                        // itself, not to a dead one (issue #36 review B1).
                        for idx in state.session.tasks.indices
                        where state.session.tasks[idx].phase == .created || state.session.tasks[idx].phase == .running {
                            state.session.tasks[idx].phase = .aborted
                        }
                        dispatchedTurnTasks.removeAll()
                    }
                }
            }
            if wasAborting {
                // I6: the abort has landed; retire any announcement left for an
                // aborted or failed task — including the queued ones the
                // cleared daemon queue will never run (issue #36).
                voidAnnouncements(
                    for: Set(state.session.tasks.filter { $0.phase == .aborted || $0.phase == .failed }.map(\.id)),
                    state: &state
                )
            }
            state.session.worker = .idle
            state.session.needsUser = SessionState.needsUserHint(finalText: finalText)
            pendingAbortFromVoice = false

        case .childSpawned(let childID, let taskID):
            if !state.session.trackedChildren.contains(where: { $0.childID == childID }) {
                state.session.trackedChildren.append(TrackedChild(
                    childID: childID,
                    taskID: taskID,
                    spawnedAt: now
                ))
            }

        case .childProgress:
            break

        case .childCompleted(let childID):
            state.session.trackedChildren.removeAll { $0.childID == childID }

        case .transcriptAppended:
            break
        }

        // Distill event (tracks state across modes; enqueues speech ONLY while in Voice Mode).
        let distillation = distiller.distill(worker, session: state.session)
        guard case .voice = state.session.mode else { return }

        switch distillation {
        case .nothing:
            break
        case .unsolicited:
            // Unsolicited heartbeat: suppressed from Voice speech queue (stays in transcript).
            break
        case .speakable(let distilled):
            guard let uttKind = distilled.kind.utteranceKind, var q = state.voice?.speechQueue else { break }
            // I6: nothing is spoken for a task after abort.
            if let taskID = distilled.taskID,
               let phase = state.session.tasks.first(where: { $0.id == taskID })?.phase,
               phase == .aborted || phase == .failed {
                break
            }
            // I14: history stays history — content whose transcript watermark
            // predates the segment start is never spoken; the daemon transcript
            // stays the source of truth.
            if let startSeq = state.voice?.startSeq, distilled.asOfSeq < startSeq {
                break
            }
            let uttID = allocUtteranceID()
            _ = scheduler.enqueue(
                id: uttID,
                kind: uttKind,
                text: distilled.text,
                taskID: distilled.taskID,
                asOfSeq: distilled.asOfSeq,
                now: now,
                into: &q
            )
            state.voice?.speechQueue = q
            tryGrantOrSchedule(state: &state, now: now, effects: &effects)
        }
    }

    // MARK: - Timer Events

    private mutating func handleTimer(
        _ timer: TimerEvent,
        state: inout CallState,
        now: Timestamp,
        effects: inout [CallEffect]
    ) {
        guard case .voice(let segID) = state.session.mode else { return }

        switch timer {
        case .settleWindowElapsed:
            if let held = state.voice?.heldDispatch {
                if held.isSettled(at: now) {
                    state.voice?.heldDispatch = nil
                    dispatchHeld(held, segmentID: segID, state: &state, now: now, effects: &effects)
                } else {
                    // The timer fired before the window fully elapsed (skewed or replayed
                    // clock): re-arm it so a held dispatch is never silently dropped (I14).
                    effects.append(.scheduleTimer(TimerRequest(
                        kind: .settleWindow,
                        fireAt: held.heldAt.adding(held.settleWindowMilliseconds)
                    )))
                }
            }

        case .openFloorElapsed, .quietWindowElapsed:
            tryGrantOrSchedule(state: &state, now: now, effects: &effects)

        case .speechTTLExpired:
            if var q = state.voice?.speechQueue {
                _ = scheduler.sweepExpired(queue: &q, now: now)
                state.voice?.speechQueue = q
            }

        case .livenessBeat:
            // Contract: the runtime arms the FIRST liveness beat when a worker turn
            // starts running; the reducer advances the backoff ramp and re-arms each
            // subsequent beat here.
            guard state.session.worker == .running || state.session.worker == .steerPending else { return }
            guard let interval = scheduler.nextLivenessInterval() else { return }
            scheduler.recordLivenessBeat()
            if var q = state.voice?.speechQueue {
                let uttID = allocUtteranceID()
                // The liveness beat is not transcript-derived content, but it still
                // carries the current transcript watermark: a placeholder 0 would
                // regress the per-task watermark (I6) and count as pre-segment
                // history (I14) once the transcript has advanced.
                _ = scheduler.enqueue(
                    id: uttID,
                    kind: .liveness,
                    text: "Still working on your request.",
                    taskID: state.session.tasks.last(where: { $0.phase == .running })?.id,
                    asOfSeq: distiller.latestSeq,
                    now: now,
                    into: &q
                )
                state.voice?.speechQueue = q
                tryGrantOrSchedule(state: &state, now: now, effects: &effects)
            }
            if let nextInterval = scheduler.nextLivenessInterval() {
                effects.append(.scheduleTimer(TimerRequest(
                    kind: .livenessBeat,
                    fireAt: now.adding(nextInterval)
                )))
            }
            _ = interval

        case .rolloverDue(let dueSegID):
            guard dueSegID == segID else { return }
            // Seamless 55-min rollover: close the segment and immediately start the
            // next one through the unified start path.
            restartVoiceSegment(
                segmentID: segID,
                endReason: .rollover,
                startReason: .rollover,
                state: &state,
                now: now,
                effects: &effects
            )

        case .floorStuckElapsed(let uttID):
            // Backstop (issue #34): the Floor sat in `.thinking` or a silent
            // `.agent` past the watchdog window. A stale fire (audio since
            // started, the Floor moved on, or a newer turn took over) is a
            // no-op; a real one truncates the stuck utterance, recovers the
            // announcement grant if any, and reopens the Floor.
            let stuck: Bool
            switch state.voice?.floor {
            case .thinking:
                stuck = uttID == nil || activeTurnUtteranceID == uttID
            case .agent(let floorID, _):
                // Silent agent phase only: once audio started, a long reply
                // is legal and the timer should have been cancelled.
                stuck = uttID == floorID && audioStartedUtteranceID != floorID
            default:
                stuck = false
            }
            guard stuck else { return }
            // The stuck turn is dead from here on, whether or not its id is
            // known (a nil payload was armed before the turn id existed).
            activeTurnUtteranceID = nil
            activeTurnTranscript = nil
            if let uttID {
                effects.append(.truncate(utteranceID: uttID))
                effects.append(.flushPlayback(utteranceID: uttID))
                rememberTruncated(uttID)
                recoverFailedAnnouncement(utteranceID: uttID, state: &state, now: now, effects: &effects)
            }
            setFloor(.open, state: &state, now: now)
            scheduleOpenFloorIfNeeded(state: state, now: now, effects: &effects)
        }
    }

    // MARK: - Floor & SpeechQueue Helpers

    private mutating func setFloor(_ floor: Floor, state: inout CallState, now: Timestamp) {
        state.voice?.floor = floor
        scheduler.floorChanged(to: floor, at: now)
    }

    /// Arms (or re-arms) the floor-stuck watchdog (issue #34). Always
    /// cancel-then-schedule so at most one is pending per segment.
    private mutating func armFloorStuck(utteranceID: UtteranceID?, now: Timestamp, effects: inout [CallEffect]) {
        effects.append(.cancelTimer(.floorStuck))
        effects.append(.scheduleTimer(TimerRequest(
            kind: .floorStuck,
            fireAt: now.adding(Self.floorStuckMilliseconds),
            utteranceID: utteranceID
        )))
    }

    /// Remembers an interrupted or rejected utterance id (issue #34):
    /// `agentSpeechStarted` for it is rejected in every Floor state until it
    /// is freshly granted again.
    private mutating func rememberTruncated(_ utteranceID: UtteranceID) {
        guard !truncatedUtteranceIDs.contains(utteranceID) else { return }
        truncatedUtteranceIDs.append(utteranceID)
        if truncatedUtteranceIDs.count > Self.truncatedUtteranceLimit {
            truncatedUtteranceIDs.removeFirst(truncatedUtteranceIDs.count - Self.truncatedUtteranceLimit)
        }
    }

    /// Whether `agentSpeechStarted` for `utteranceID` may take the Floor
    /// (issue #34): never for a remembered truncated id; otherwise only from
    /// `.thinking` / `.open`, or `.agent` for the very same id.
    static func agentSpeechMayStart(
        floor: Floor?,
        utteranceID: UtteranceID,
        truncatedUtteranceIDs: [UtteranceID]
    ) -> Bool {
        if truncatedUtteranceIDs.contains(utteranceID) { return false }
        switch floor {
        case .thinking, .open, nil:
            return true
        case .agent(let activeID, _) where activeID == utteranceID:
            return true
        default:
            return false
        }
    }

    /// Recovers a failed or watchdog-expired announcement grant (issue #34):
    /// clears `inFlight`, re-queues the durable item (bounded retries, then
    /// `notSpoken` — I5 audit record, never silently dropped), and reopens
    /// the Floor if the failed grant held it. The next grant comes through
    /// the normal open-floor pacing.
    private mutating func recoverFailedAnnouncement(
        utteranceID: UtteranceID,
        state: inout CallState,
        now: Timestamp,
        effects: inout [CallEffect]
    ) {
        if var q = state.voice?.speechQueue {
            _ = scheduler.speakFailed(utteranceID: utteranceID, queue: &q)
            state.voice?.speechQueue = q
        }
        if activePlaybackUtteranceID == utteranceID {
            activePlaybackUtteranceID = nil
        }
        if audioStartedUtteranceID == utteranceID {
            audioStartedUtteranceID = nil
        }
        if case .agent(utteranceID, _) = state.voice?.floor {
            setFloor(.open, state: &state, now: now)
        }
        scheduleOpenFloorIfNeeded(state: state, now: now, effects: &effects)
    }

    private mutating func scheduleOpenFloorIfNeeded(
        state: CallState,
        now: Timestamp,
        effects: inout [CallEffect]
    ) {
        guard let voice = state.voice,
              voice.floor == .open,
              !voice.speechQueue.announcements.isEmpty else { return }
        effects.append(.scheduleTimer(TimerRequest(
            kind: .openFloor,
            fireAt: now.adding(SpeechQueueScheduler.openFloorDelayMilliseconds)
        )))
    }

    private mutating func tryGrantOrSchedule(
        state: inout CallState,
        now: Timestamp,
        effects: inout [CallEffect]
    ) {
        guard var voice = state.voice else { return }
        _ = scheduler.sweepExpired(queue: &voice.speechQueue, now: now)
        if let grant = scheduler.nextGrant(queue: &voice.speechQueue, now: now) {
            state.voice = voice
            // A fresh grant is a fresh, intentional attempt (a reminder
            // re-offer or a re-queued announcement may reuse an id that was
            // interrupted): its truncation memory is cleared (issue #34).
            truncatedUtteranceIDs.removeAll { $0 == grant.utteranceID }
            activePlaybackUtteranceID = grant.utteranceID
            setFloor(.agent(utteranceID: grant.utteranceID, kind: grant.kind), state: &state, now: now)
            effects.append(.setPlaybackEpoch(utteranceID: grant.utteranceID))
            // I11: Announcements always use .speak (tools: none path).
            effects.append(.speak(utteranceID: grant.utteranceID, text: grant.text, kind: grant.kind))
            // The silent digest/TTS phase before the first audio frame is
            // watchdog-armed; agent audio cancels it (issue #34).
            armFloorStuck(utteranceID: grant.utteranceID, now: now, effects: &effects)
        } else {
            state.voice = voice
            scheduleOpenFloorIfNeeded(state: state, now: now, effects: &effects)
        }
    }

    private func parseJSONObject(_ json: String) -> [String: Any] {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }
}
