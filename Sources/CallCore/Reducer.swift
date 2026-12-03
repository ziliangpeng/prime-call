import Foundation

/// Pure, deterministic state-machine reducer for Prime Call (`SessionCore` + `VoiceCore`).
///
/// Requirements: `architecture.md` A2–A5, `product.md` P1, P2, P5.
/// - Zero `Date()`, zero `Task.sleep`, zero AVFoundation, zero networking.
/// - All wall-clock timestamps arrive on `TimestampedEvent.at`; all timers are emitted as `CallEffect`.
public struct CallReducer: Equatable, Sendable, Codable {
    public static let settleWindowMilliseconds: Int64 = 1_200
    /// Segment rollover interval: 55 minutes, deliberately ahead of the 60-minute
    /// provider session cap referenced by A2's "60-minute rollover", so the
    /// seamless rollover always wins the race against a hard provider cutoff.
    public static let rolloverIntervalMilliseconds: Int64 = 55 * 60 * 1_000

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
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID, distiller, scheduler
        case nextSegmentNumber, nextTurnNumber, nextTaskNumber, nextUtteranceNumber
        case pendingComposerDraft, pendingStartReason, pendingSegmentID
        case hasHadVoiceSegment, activePlaybackUtteranceID, lastPlayedUtteranceID
        case seenTranscriptSeqs, pendingAbortFromVoice
        case unprocessedUtteranceID, unprocessedTranscript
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
        lhs.pendingAbortFromVoice == rhs.pendingAbortFromVoice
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
            if state.session.worker == .running || state.session.worker == .steerPending {
                state.session.queueSteer.queuedFollowUps.append(trimmed)
                effects.append(.daemonCommand(turnID: turnID, command: .followUp(text: trimmed)))
            } else {
                state.session.worker = .running
                effects.append(.daemonCommand(turnID: turnID, command: .prompt(text: trimmed)))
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
        effects.append(.cancelTimer(.openFloor))
        effects.append(.cancelTimer(.quietWindow))
        effects.append(.cancelTimer(.livenessBeat))
        effects.append(.cancelTimer(.rollover))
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
            setFloor(.thinking, state: &state, now: now)

        case .agentSpeechStarted(let uttID, let kind):
            guard case .voice(let segID) = state.session.mode else { return }
            // If user had an unprocessed utterance and foreground answered directly without a tool call, link it (I15).
            if kind == .smallTalk || kind == .orientation {
                linkUnprocessed(disposition: .foregroundAnswered, segmentID: segID, state: &state, now: now, effects: &effects)
            }
            activePlaybackUtteranceID = uttID
            setFloor(.agent(utteranceID: uttID, kind: kind), state: &state, now: now)
            effects.append(.setPlaybackEpoch(utteranceID: uttID))

        case .agentSpeechDelta:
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
        switch name {
        case "start_task":
            let instruction = (args["instruction"] as? String) ?? unprocessedUserUtterance?.transcript ?? ""
            let title = args["title"] as? String
            let turnID = allocTurnID()
            let held = HeldDispatch(
                request: .startTask(instruction: instruction, title: title),
                turnID: turnID,
                heldAt: now
            )
            state.voice?.heldDispatch = held
            linkUnprocessed(disposition: .dispatched(turnID: turnID), segmentID: segmentID, state: &state, now: now, effects: &effects)
            scheduler.markDispatchAcknowledged(at: now)
            effects.append(.scheduleTimer(TimerRequest(
                kind: .settleWindow,
                fireAt: now.adding(Self.settleWindowMilliseconds)
            )))

        case "update_task":
            let instruction = (args["instruction"] as? String) ?? unprocessedUserUtterance?.transcript ?? ""
            let explicitTaskID = (args["task_id"] as? String).map { TaskID($0) }
            let targetTaskID = explicitTaskID
                ?? state.session.tasks.last(where: { $0.phase == .running || $0.phase == .created })?.id
                ?? allocTaskID()
            let turnID = allocTurnID()
            let held = HeldDispatch(
                request: .updateTask(taskID: targetTaskID, instruction: instruction),
                turnID: turnID,
                heldAt: now
            )
            state.voice?.heldDispatch = held
            linkUnprocessed(disposition: .dispatched(turnID: turnID), segmentID: segmentID, state: &state, now: now, effects: &effects)
            scheduler.markDispatchAcknowledged(at: now)
            effects.append(.scheduleTimer(TimerRequest(
                kind: .settleWindow,
                fireAt: now.adding(Self.settleWindowMilliseconds)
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

        case "get_status", "ask_about_result":
            // Read-only from foreground; does not command worker.
            linkUnprocessed(disposition: .foregroundAnswered, segmentID: segmentID, state: &state, now: now, effects: &effects)

        default:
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
            if state.session.worker == .running || state.session.worker == .steerPending {
                state.session.queueSteer.queuedFollowUps.append(instruction)
                effects.append(.daemonCommand(turnID: held.turnID, command: .followUp(text: instruction)))
            } else {
                state.session.worker = .running
                effects.append(.daemonCommand(turnID: held.turnID, command: .prompt(text: instruction)))
            }

        case .updateTask(_, let instruction):
            // A3: update_task -> steer (Running), follow_up (SteerPending), prompt (Idle).
            switch state.session.worker {
            case .running:
                state.session.queueSteer.pendingSteer = instruction
                state.session.worker = .steerPending
                effects.append(.daemonCommand(turnID: held.turnID, command: .steer(text: instruction)))
            case .steerPending:
                state.session.queueSteer.queuedFollowUps.append(instruction)
                effects.append(.daemonCommand(turnID: held.turnID, command: .followUp(text: instruction)))
            default:
                state.session.worker = .running
                effects.append(.daemonCommand(turnID: held.turnID, command: .prompt(text: instruction)))
            }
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
            } else if case .draining = state.voice?.floor, let uttID = activePlaybackUtteranceID {
                effects.append(.flushPlayback(utteranceID: uttID))
                effects.append(.truncate(utteranceID: uttID))
                if var q = state.voice?.speechQueue {
                    _ = scheduler.interrupt(utteranceID: uttID, queue: &q)
                    state.voice?.speechQueue = q
                }
                activePlaybackUtteranceID = nil
            }
            setFloor(.user, state: &state, now: now)
            effects.append(.cancelTimer(.openFloor))

        case .speechEnded:
            if state.voice?.floor == .user {
                setFloor(.thinking, state: &state, now: now)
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
            lastPlayedUtteranceID = uttID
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

        case .turnStarted:
            state.session.worker = .running
            state.session.queueSteer.pendingSteer = nil
            if let idx = state.session.tasks.lastIndex(where: { $0.phase == .created }) {
                state.session.tasks[idx].phase = .running
            }

        case .turnEnded(_, let finalText):
            let wasAborting = state.session.worker == .aborting
            if let idx = state.session.tasks.lastIndex(where: { $0.phase == .running || $0.phase == .created }) {
                state.session.tasks[idx].phase = wasAborting ? .aborted : .completed
            }
            if wasAborting {
                // I6: the abort has landed; retire any announcement left for an
                // aborted or failed task.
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
                        fireAt: held.heldAt.adding(Self.settleWindowMilliseconds)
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
        }
    }

    // MARK: - Floor & SpeechQueue Helpers

    private mutating func setFloor(_ floor: Floor, state: inout CallState, now: Timestamp) {
        state.voice?.floor = floor
        scheduler.floorChanged(to: floor, at: now)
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
            activePlaybackUtteranceID = grant.utteranceID
            setFloor(.agent(utteranceID: grant.utteranceID, kind: grant.kind), state: &state, now: now)
            effects.append(.setPlaybackEpoch(utteranceID: grant.utteranceID))
            // I11: Announcements always use .speak (tools: none path).
            effects.append(.speak(utteranceID: grant.utteranceID, text: grant.text, kind: grant.kind))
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
