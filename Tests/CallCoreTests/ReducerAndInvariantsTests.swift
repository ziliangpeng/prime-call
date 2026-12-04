import Testing
@testable import CallCore

// MARK: - Test helpers

private func ts(_ ms: Int64) -> Timestamp {
    Timestamp(millisecondsSinceEpoch: ms)
}

private let rolloverMS: Int64 = 55 * 60 * 1_000

/// Steps a fresh `CallState` + `CallReducer` through events, collecting all emitted
/// effects and running `InvariantChecker.check` after every transition.
private struct ReducerHarness {
    var state = CallState()
    var reducer = CallReducer(sessionID: SessionID("session-alpha"))
    private(set) var effectsLog: [CallEffect] = []
    private(set) var violations: [InvariantViolation] = []

    @discardableResult
    mutating func step(
        _ at: Timestamp,
        _ event: CallEvent,
        observation: TransitionObservation = TransitionObservation()
    ) -> [CallEffect] {
        let previous = state
        let timestamped = TimestampedEvent(at: at, event: event)
        let (nextState, nextReducer, effects) = CallReducer.reduce(
            state: state,
            reducer: reducer,
            event: timestamped
        )
        state = nextState
        reducer = nextReducer
        effectsLog.append(contentsOf: effects)
        violations.append(contentsOf: InvariantChecker.check(
            previous: previous,
            event: timestamped,
            next: nextState,
            effects: effects,
            observation: observation
        ))
        return effects
    }

    /// `voiceModeRequested` followed by a successful foreground connect.
    @discardableResult
    mutating func enterVoice(at: Timestamp) -> [CallEffect] {
        step(at, .ui(.voiceModeRequested))
        return step(at, .foreground(.connected(providerID: "fake-voice")))
    }

    @discardableResult
    mutating func exitVoice(at: Timestamp) -> [CallEffect] {
        step(at, .ui(.textModeRequested))
    }
}

private func voiceEnvelope(_ transcript: String, instruction: String? = nil) -> String? {
    CallPrompts.voiceEnvelope(origin: .voice, transcript: transcript, autonomy: .askBeforeWrite, instruction: instruction)
}

private func daemonCommandPairs(in effects: [CallEffect]) -> [(turnID: TurnID, command: DaemonCommand)] {
    effects.compactMap { eff in
        if case .daemonCommand(let turnID, let command) = eff { return (turnID, command) }
        return nil
    }
}

private func sameCommands(
    _ lhs: [(turnID: TurnID, command: DaemonCommand)],
    _ rhs: [(turnID: TurnID, command: DaemonCommand)]
) -> Bool {
    lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { $0.turnID == $1.turnID && $0.command == $1.command }
}

private func speakEffects(in effects: [CallEffect]) -> [(utteranceID: UtteranceID, text: String, kind: UtteranceKind)] {
    effects.compactMap { eff in
        if case .speak(let utteranceID, let text, let kind) = eff { return (utteranceID, text, kind) }
        return nil
    }
}

private func scheduledTimers(in effects: [CallEffect], kind: TimerKind) -> [TimerRequest] {
    effects.compactMap { eff in
        if case .scheduleTimer(let request) = eff, request.kind == kind { return request }
        return nil
    }
}

private func cancelledTimers(in effects: [CallEffect]) -> [TimerKind] {
    effects.compactMap { eff in
        if case .cancelTimer(let kind) = eff { return kind }
        return nil
    }
}

private func segmentStarts(in effects: [CallEffect]) -> [VoiceSidecarRecord.SegmentStart] {
    effects.compactMap { eff in
        if case .sidecarAppend(.segmentStart(let record)) = eff { return record }
        return nil
    }
}

private func segmentEnds(in effects: [CallEffect]) -> [VoiceSidecarRecord.SegmentEnd] {
    effects.compactMap { eff in
        if case .sidecarAppend(.segmentEnd(let record)) = eff { return record }
        return nil
    }
}

private func userUtteranceRecords(in effects: [CallEffect]) -> [VoiceSidecarRecord.UserUtterance] {
    effects.compactMap { eff in
        if case .sidecarAppend(.userUtterance(let record)) = eff { return record }
        return nil
    }
}

private func voiceOnlyMessages(in effects: [CallEffect]) -> [VoiceSidecarRecord.VoiceOnlyMessage] {
    effects.compactMap { eff in
        if case .sidecarAppend(.voiceOnlyMessage(let record)) = eff { return record }
        return nil
    }
}

/// Every effect that touches the foreground voice or playback plane (I12).
private func foregroundVoiceEffects(in effects: [CallEffect]) -> [CallEffect] {
    effects.filter { eff in
        switch eff {
        case .foregroundStart, .foregroundStop, .speak, .truncate, .duckPlayback, .setPlaybackEpoch:
            return true
        default:
            return false
        }
    }
}

private func violations(_ all: [InvariantViolation], _ id: InvariantID) -> [InvariantViolation] {
    all.filter { $0.invariant == id }
}

// MARK: - Mode transitions (A2)

@Suite struct ReducerModeTransitionTests {

    @Test func fullCycleTextEnteringVoiceVoiceExitingText() {
        var h = ReducerHarness()
        let requested = h.step(ts(0), .ui(.voiceModeRequested))
        #expect(h.state.session.mode == .enteringVoice)
        #expect(h.state.voice == nil)
        #expect(requested.contains(.startCapture))
        #expect(requested.contains(.foregroundStart(
            sessionID: SessionID("session-alpha"),
            segmentID: SegmentID("seg-1"),
            board: TaskBoard()
        )))

        let connected = h.step(ts(10), .foreground(.connected(providerID: "fake-voice")))
        #expect(h.state.session.mode == .voice(segmentID: SegmentID("seg-1")))
        #expect(h.state.voice?.segmentID == SegmentID("seg-1"))
        #expect(h.state.voice?.floor == .open)
        #expect(segmentStarts(in: connected).first?.reason == .initialEntry)
        #expect(scheduledTimers(in: connected, kind: .rollover).first?.fireAt == ts(10).adding(rolloverMS))
        #expect(scheduledTimers(in: connected, kind: .rollover).first?.segmentID == SegmentID("seg-1"))

        let exited = h.step(ts(20_000), .ui(.textModeRequested))
        #expect(h.state.session.mode == .text)
        #expect(h.state.voice == nil)
        #expect(exited.contains(.stopCapture))
        #expect(exited.contains(.foregroundStop))
        #expect(segmentEnds(in: exited).first?.segmentID == SegmentID("seg-1"))
        #expect(segmentEnds(in: exited).first?.reason == .userExit)
        #expect(daemonCommandPairs(in: exited).isEmpty)
        #expect(h.violations.isEmpty)
    }

    @Test func entryFailureOnDisconnectReturnsCleanlyToText() {
        var h = ReducerHarness()
        h.step(ts(0), .ui(.voiceModeRequested))
        let failed = h.step(ts(5), .foreground(.disconnected(reason: "socket closed")))
        #expect(h.state.session.mode == .text)
        #expect(h.state.voice == nil)
        #expect(failed.contains(.stopCapture))
        #expect(failed.contains(.foregroundStop))
        #expect(daemonCommandPairs(in: failed).isEmpty)
        #expect(segmentStarts(in: h.effectsLog).isEmpty)
        #expect(segmentEnds(in: h.effectsLog).isEmpty)
        #expect(h.violations.isEmpty)
    }

    @Test func entryFailureOnForegroundErrorReturnsCleanlyToText() {
        var h = ReducerHarness()
        h.step(ts(0), .ui(.voiceModeRequested))
        let failed = h.step(ts(5), .foreground(.error(message: "provider failed")))
        #expect(h.state.session.mode == .text)
        #expect(h.state.voice == nil)
        #expect(failed.contains(.stopCapture))
        #expect(failed.contains(.foregroundStop))
        #expect(daemonCommandPairs(in: failed).isEmpty)
        #expect(h.violations.isEmpty)
    }

    @Test func textModeRequestedDuringEnteringVoiceCancelsCleanly() {
        var h = ReducerHarness()
        h.step(ts(0), .ui(.voiceModeRequested))
        let cancelled = h.step(ts(5), .ui(.textModeRequested))
        #expect(h.state.session.mode == .text)
        #expect(h.state.voice == nil)
        #expect(cancelled.contains(.stopCapture))
        #expect(cancelled.contains(.foregroundStop))
        // The segment never opened, so no sidecar boundary records exist at all.
        #expect(daemonCommandPairs(in: cancelled).isEmpty)
        #expect(segmentStarts(in: h.effectsLog).isEmpty)
        #expect(segmentEnds(in: h.effectsLog).isEmpty)
        #expect(h.violations.isEmpty)
    }

    @Test func threeEntriesClassifyInitialEntryThenReentry() {
        var h = ReducerHarness()
        var reasons: [VoiceSidecarRecord.SegmentStart.Reason] = []
        var segmentIDs: [SegmentID] = []
        for index in 0..<3 {
            let connected = h.enterVoice(at: ts(Int64(index) * 100_000))
            reasons.append(segmentStarts(in: connected).first?.reason ?? .reentry)
            segmentIDs.append(segmentStarts(in: connected).first?.segmentID ?? SegmentID("seg-x"))
            h.exitVoice(at: ts(Int64(index) * 100_000 + 50))
        }
        #expect(reasons == [.initialEntry, .reentry, .reentry])
        #expect(segmentIDs == [SegmentID("seg-1"), SegmentID("seg-2"), SegmentID("seg-3")])
        #expect(h.state.session.mode == .text)
        #expect(h.violations.isEmpty)
    }

    @Test func rolloverAt55MinutesStartsNewSegmentSeamlessly() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        let rollover = h.step(ts(rolloverMS), .timer(.rolloverDue(segmentID: SegmentID("seg-1"))))
        #expect(h.state.session.mode == .enteringVoice)
        #expect(h.state.voice == nil)
        #expect(rollover.contains(.foregroundStop))
        #expect(rollover.contains(.foregroundStart(
            sessionID: SessionID("session-alpha"),
            segmentID: SegmentID("seg-2"),
            board: TaskBoard()
        )))
        #expect(segmentEnds(in: rollover).first?.reason == .rollover)
        #expect(segmentEnds(in: rollover).first?.segmentID == SegmentID("seg-1"))

        let reconnected = h.step(ts(rolloverMS + 5), .foreground(.connected(providerID: "fake-voice")))
        #expect(h.state.session.mode == .voice(segmentID: SegmentID("seg-2")))
        #expect(h.state.voice?.floor == .open)
        #expect(segmentStarts(in: reconnected).first?.reason == .rollover)
        #expect(scheduledTimers(in: reconnected, kind: .rollover).first?.fireAt == ts(rolloverMS + 5).adding(rolloverMS))

        // A stale rollover for the closed segment is ignored.
        let stale = h.step(ts(rolloverMS + 10), .timer(.rolloverDue(segmentID: SegmentID("seg-1"))))
        #expect(h.state.session.mode == .voice(segmentID: SegmentID("seg-2")))
        #expect(stale.isEmpty)
        #expect(h.violations.isEmpty)
    }

    @Test func rolloverFlushesHeldDispatchInsteadOfDroppingIt() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "prepare the launch report")))
        h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "prepare the launch report"}"#
        )))
        #expect(h.state.voice?.heldDispatch != nil)

        let rollover = h.step(ts(rolloverMS), .timer(.rolloverDue(segmentID: SegmentID("seg-1"))))
        #expect(sameCommands(daemonCommandPairs(in: rollover), [(TurnID("turn-1"), .prompt(text: "prepare the launch report", envelope: voiceEnvelope("prepare the launch report")))]))
        #expect(cancelledTimers(in: rollover).contains(.settleWindow))
        #expect(h.violations.isEmpty)
    }
}

// MARK: - Intent tools, settle window (A3, A4)

private func startVoiceWithSpeech(_ h: inout ReducerHarness) {
    h.enterVoice(at: ts(0))
    h.step(ts(100), .foreground(.userSpeechFinal(
        utteranceID: UtteranceID("utt-u1"),
        transcript: "summarize the weekly report"
    )))
}

@Suite struct ReducerIntentToolTests {

    @Test func startTaskHoldsForSettleWindowThenPromptsWhenIdle() {
        var h = ReducerHarness()
        startVoiceWithSpeech(&h)
        let held = h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "summarize the weekly report", "title": "Weekly summary"}"#
        )))
        #expect(h.state.voice?.heldDispatch?.request == .startTask(
            instruction: "summarize the weekly report",
            title: "Weekly summary"
        ))
        #expect(h.state.voice?.heldDispatch?.turnID == TurnID("turn-1"))
        #expect(daemonCommandPairs(in: held).isEmpty)
        #expect(scheduledTimers(in: held, kind: .settleWindow).first?.fireAt == ts(1_400))
        #expect(userUtteranceRecords(in: held).first?.disposition == .dispatched(turnID: TurnID("turn-1")))

        let settled = h.step(ts(1_400), .timer(.settleWindowElapsed))
        #expect(sameCommands(daemonCommandPairs(in: settled), [(TurnID("turn-1"), .prompt(text: "summarize the weekly report", envelope: voiceEnvelope("summarize the weekly report")))]))
        #expect(h.state.voice?.heldDispatch == nil)
        #expect(h.state.session.worker == .running)
        let task = h.state.session.tasks.first
        #expect(task?.id == TaskID("task-1"))
        #expect(task?.origin == .voice(segmentID: SegmentID("seg-1")))
        #expect(task?.title == "Weekly summary")
        #expect(task?.phase == .created)
        #expect(h.violations.isEmpty)
    }

    @Test func startTaskWhileRunningQueuesFollowUp() {
        var h = ReducerHarness()
        startVoiceWithSpeech(&h)
        h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "summarize the weekly report"}"#
        )))
        h.step(ts(1_400), .timer(.settleWindowElapsed))

        h.step(ts(2_000), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u2"), transcript: "also check the logs")))
        h.step(ts(2_100), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "also check the logs"}"#
        )))
        let settled = h.step(ts(3_300), .timer(.settleWindowElapsed))
        #expect(sameCommands(daemonCommandPairs(in: settled), [(TurnID("turn-2"), .followUp(text: "also check the logs", envelope: voiceEnvelope("also check the logs")))]))
        #expect(h.state.session.queueSteer.queuedFollowUps == ["also check the logs"])
        #expect(h.state.session.tasks.count == 2)
        #expect(h.violations.isEmpty)
    }

    @Test func startTaskFallsBackToUnprocessedTranscriptWhenArgsEmpty() {
        var h = ReducerHarness()
        startVoiceWithSpeech(&h)
        h.step(ts(200), .foreground(.toolCall(name: "start_task", argumentsJSON: "{}")))
        #expect(h.state.voice?.heldDispatch?.request == .startTask(
            instruction: "summarize the weekly report",
            title: nil
        ))
    }

    @Test func speechOnsetInsideSettleWindowVoidsHeldDispatch() {
        var h = ReducerHarness()
        startVoiceWithSpeech(&h)
        h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "summarize the weekly report"}"#
        )))
        let onset = h.step(ts(500), .audio(.speechOnset))
        #expect(h.state.voice?.heldDispatch == nil)
        #expect(daemonCommandPairs(in: onset).isEmpty)
        #expect(cancelledTimers(in: onset).contains(.settleWindow))
        let late = h.step(ts(1_400), .timer(.settleWindowElapsed))
        #expect(daemonCommandPairs(in: late).isEmpty)
        #expect(h.violations.isEmpty)
    }

    @Test func settleWindowTimerFiringEarlyReArmsInsteadOfDropping() {
        var h = ReducerHarness()
        startVoiceWithSpeech(&h)
        h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "summarize the weekly report"}"#
        )))
        let early = h.step(ts(1_000), .timer(.settleWindowElapsed))
        #expect(daemonCommandPairs(in: early).isEmpty)
        #expect(h.state.voice?.heldDispatch != nil)
        #expect(scheduledTimers(in: early, kind: .settleWindow).first?.fireAt == ts(1_400))
        let onTime = h.step(ts(1_400), .timer(.settleWindowElapsed))
        #expect(daemonCommandPairs(in: onTime).count == 1)
    }

    @Test func updateTaskSteersWhileRunning() {
        var h = ReducerHarness()
        startVoiceWithSpeech(&h)
        h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "run the migration"}"#
        )))
        h.step(ts(1_400), .timer(.settleWindowElapsed))
        #expect(h.state.session.worker == .running)

        h.step(ts(2_000), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u2"), transcript: "focus on the API tests")))
        let held = h.step(ts(2_100), .foreground(.toolCall(
            name: "update_task",
            argumentsJSON: #"{"instruction": "focus on the API tests"}"#
        )))
        #expect(h.state.voice?.heldDispatch?.request == .updateTask(
            taskID: TaskID("task-1"),
            instruction: "focus on the API tests"
        ))
        #expect(daemonCommandPairs(in: held).isEmpty)

        let settled = h.step(ts(3_300), .timer(.settleWindowElapsed))
        #expect(sameCommands(daemonCommandPairs(in: settled), [(TurnID("turn-2"), .steer(text: "focus on the API tests", envelope: voiceEnvelope("focus on the API tests")))]))
        #expect(h.state.session.worker == .steerPending)
        #expect(h.state.session.queueSteer.pendingSteer == "focus on the API tests")
        #expect(h.violations.isEmpty)
    }

    @Test func updateTaskWhileIdleCreatesATaskAndPrompts() {
        var h = ReducerHarness()
        startVoiceWithSpeech(&h)
        let held = h.step(ts(200), .foreground(.toolCall(
            name: "update_task",
            argumentsJSON: #"{"instruction": "tidy the notes"}"#
        )))
        // No task id is burned at hold time (issue #36): the hold targets
        // nothing, and nothing is allocated while it may still be voided.
        #expect(h.state.voice?.heldDispatch?.request == .updateTask(taskID: nil, instruction: "tidy the notes"))
        #expect(h.state.session.tasks.isEmpty)
        #expect(h.reducer.nextTaskNumber == 1)

        let settled = h.step(ts(1_400), .timer(.settleWindowElapsed))
        // The envelope carries the model's clear instruction AND the verbatim
        // transcript it rephrased (PR2).
        #expect(sameCommands(daemonCommandPairs(in: settled), [(TurnID("turn-1"), .prompt(
            text: "tidy the notes",
            envelope: voiceEnvelope("summarize the weekly report", instruction: "tidy the notes")
        ))]))
        #expect(h.state.session.worker == .running)
        // The idle path creates the task at dispatch time (issue #36): the
        // work shows on the board, and the dispatched turn is attributed to
        // it in the FIFO.
        #expect(h.state.session.tasks.count == 1)
        #expect(h.state.session.tasks.first?.id == TaskID("task-1"))
        #expect(h.state.session.tasks.first?.origin == .voice(segmentID: SegmentID("seg-1")))
        #expect(h.state.session.tasks.first?.phase == .created)
        #expect(h.reducer.dispatchedTurnTasks == [DispatchedTurnTask(turnID: TurnID("turn-1"), taskID: TaskID("task-1"))])
        #expect(h.violations.isEmpty)
    }

    @Test func updateTaskWhileIdleWithExplicitQueuedTaskUpdatesIt() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "run task A")))
        h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "run task A"}"#
        )))
        h.step(ts(1_400), .timer(.settleWindowElapsed))
        h.step(ts(1_500), .worker(.turnStarted(turnID: TurnID("tA"), wokenBy: .userTurn(turnID: TurnID("turn-1")))))
        // B is queued as a follow-up while A runs...
        h.step(ts(2_000), .ui(.composerSubmitted(text: "then run task B")))
        // ...and A ends: the worker goes idle with B still queued (created).
        h.step(ts(9_000), .worker(.turnEnded(turnID: TurnID("tA"), finalText: "Task A finished.")))
        #expect(h.state.session.worker == .idle)
        #expect(h.state.session.tasks.map(\.phase) == [.completed, .created])

        // An explicit update of the queued task while idle reuses it instead
        // of minting a second task (issue #36).
        h.step(ts(10_000), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u2"), transcript: "also tidy the notes for B")))
        h.step(ts(10_100), .foreground(.toolCall(
            name: "update_task",
            argumentsJSON: #"{"task_id": "task-2", "instruction": "also tidy the notes for B"}"#
        )))
        let settled = h.step(ts(11_300), .timer(.settleWindowElapsed))
        #expect(sameCommands(daemonCommandPairs(in: settled), [(TurnID("turn-3"), .prompt(
            text: "also tidy the notes for B",
            envelope: voiceEnvelope("also tidy the notes for B")
        ))]))
        #expect(h.state.session.tasks.count == 2)
        #expect(h.reducer.dispatchedTurnTasks.map(\.taskID) == [TaskID("task-2"), TaskID("task-2")])
        #expect(h.violations.isEmpty)
    }

    @Test func voidedUpdateTaskHoldBurnsNoTaskID() {
        var h = ReducerHarness()
        startVoiceWithSpeech(&h)
        h.step(ts(200), .foreground(.toolCall(
            name: "update_task",
            argumentsJSON: #"{"instruction": "tidy the notes"}"#
        )))
        // The user resumes speaking inside the settle window: the hold is
        // voided and no task id was consumed (issue #36).
        h.step(ts(500), .audio(.speechOnset))
        #expect(h.state.voice?.heldDispatch == nil)
        #expect(h.state.session.tasks.isEmpty)
        #expect(h.reducer.nextTaskNumber == 1)
        #expect(h.violations.isEmpty)
    }

    @Test func updateTaskUsesExplicitTaskIDFromArguments() {
        var h = ReducerHarness()
        startVoiceWithSpeech(&h)
        h.step(ts(200), .foreground(.toolCall(
            name: "update_task",
            argumentsJSON: #"{"task_id": "task-9", "instruction": "redo the summary"}"#
        )))
        #expect(h.state.voice?.heldDispatch?.request == .updateTask(
            taskID: TaskID("task-9"),
            instruction: "redo the summary"
        ))
    }

    @Test func cancelTaskAbortsImmediatelyWhileRunning() {
        var h = ReducerHarness()
        startVoiceWithSpeech(&h)
        h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "run the migration"}"#
        )))
        h.step(ts(1_400), .timer(.settleWindowElapsed))
        h.step(ts(2_000), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u2"), transcript: "stop everything")))
        let cancelled = h.step(ts(2_100), .foreground(.toolCall(name: "cancel_task", argumentsJSON: "{}")))
        #expect(sameCommands(daemonCommandPairs(in: cancelled), [(TurnID("turn-2"), .abort)]))
        #expect(h.state.voice?.heldDispatch == nil)
        #expect(h.state.session.worker == .aborting)
        #expect(h.state.session.queueSteer.queuedFollowUps.isEmpty)
        #expect(userUtteranceRecords(in: cancelled).first?.disposition == .dispatched(turnID: TurnID("turn-2")))
        // Never held: no settle window timer was scheduled by cancel_task itself.
        #expect(scheduledTimers(in: cancelled, kind: .settleWindow).isEmpty)
        #expect(h.violations.isEmpty)
    }

    @Test func cancelTaskIsNoOpWhileIdle() {
        var h = ReducerHarness()
        startVoiceWithSpeech(&h)
        let cancelled = h.step(ts(200), .foreground(.toolCall(name: "cancel_task", argumentsJSON: "{}")))
        #expect(daemonCommandPairs(in: cancelled).isEmpty)
        #expect(h.state.session.worker == .offline)
        #expect(userUtteranceRecords(in: cancelled).first?.disposition == .foregroundAnswered)
        #expect(h.violations.isEmpty)
    }

    @Test func removedStatusToolsNeverCommandTheWorker() {
        // `get_status` and `ask_about_result` are gone (issue #36): status is
        // answered from the live board in the system message. A stale model
        // calling a removed name changes nothing — no dispatch, no hold, no
        // timer; the utterance stays unprocessed until the foreground answers
        // it directly.
        var h = ReducerHarness()
        startVoiceWithSpeech(&h)
        let status = h.step(ts(200), .foreground(.toolCall(name: "get_status", argumentsJSON: "{}")))
        #expect(daemonCommandPairs(in: status).isEmpty)
        #expect(h.state.voice?.heldDispatch == nil)
        #expect(scheduledTimers(in: status, kind: .settleWindow).isEmpty)
        #expect(userUtteranceRecords(in: status).isEmpty)

        h.step(ts(300), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u2"), transcript: "did the build pass")))
        let asked = h.step(ts(400), .foreground(.toolCall(
            name: "ask_about_result",
            argumentsJSON: #"{"question": "did the build pass"}"#
        )))
        #expect(daemonCommandPairs(in: asked).isEmpty)
        #expect(userUtteranceRecords(in: asked).isEmpty)
        // The turn then ends without a dispatch or an answer: the utterance
        // still gets its I15 disposition instead of being silently dropped
        // (issue #36 review N3).
        let finished = h.step(ts(500), .foreground(.turnFinished(utteranceID: UtteranceID("utt-u2"), spoke: false)))
        #expect(userUtteranceRecords(in: finished).map(\.disposition) == [.foregroundAnswered])
        #expect(h.reducer.unprocessedUserUtterance == nil)
        #expect(h.violations.isEmpty)
    }
}

// MARK: - Typed input passthrough (I12)

@Suite struct ReducerTypedInputTests {

    @Test func composerSubmittedInVoiceModeNeverEmitsForegroundEffects() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        let effects = h.step(ts(100), .ui(.composerSubmitted(text: "Fix the login bug")))
        #expect(foregroundVoiceEffects(in: effects).isEmpty)
        #expect(sameCommands(daemonCommandPairs(in: effects), [(TurnID("turn-1"), .prompt(text: "Fix the login bug", envelope: nil))]))
        let task = h.state.session.tasks.first
        #expect(task?.origin == .typed)
        #expect(task?.instruction == "Fix the login bug")
        #expect(h.violations.isEmpty)
    }

    @Test func composerSubmittedIsByteIdenticalInBothModes() {
        var voiceHarness = ReducerHarness()
        voiceHarness.enterVoice(at: ts(0))
        let voiceEffects = voiceHarness.step(ts(100), .ui(.composerSubmitted(text: "Fix the login bug")))

        var textHarness = ReducerHarness()
        let textEffects = textHarness.step(ts(100), .ui(.composerSubmitted(text: "Fix the login bug")))

        #expect(sameCommands(daemonCommandPairs(in: voiceEffects), daemonCommandPairs(in: textEffects)))
    }

    @Test func composerSubmittedWhileRunningQueuesFollowUp() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .ui(.composerSubmitted(text: "run the suite")))
        let second = h.step(ts(200), .ui(.composerSubmitted(text: "also lint everything")))
        #expect(sameCommands(daemonCommandPairs(in: second), [(TurnID("turn-2"), .followUp(text: "also lint everything", envelope: nil))]))
        #expect(h.state.session.queueSteer.queuedFollowUps == ["also lint everything"])
        #expect(h.state.session.tasks.count == 2)
    }
}

// MARK: - Exit Voice Mode (I13, I14, I15)

@Suite struct ReducerExitVoiceTests {

    @Test func exitFlushesHeldDispatchImmediately() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "build the site")))
        h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "build the site"}"#
        )))
        #expect(h.state.voice?.heldDispatch != nil)

        let exited = h.step(ts(300), .ui(.textModeRequested))
        #expect(h.state.session.mode == .text)
        #expect(h.state.voice == nil)
        #expect(sameCommands(daemonCommandPairs(in: exited), [(TurnID("turn-1"), .prompt(text: "build the site", envelope: voiceEnvelope("build the site")))]))
        #expect(cancelledTimers(in: exited).contains(.settleWindow))
        // Flushing a held dispatch is allowed, but never an abort (I13).
        #expect(daemonCommandPairs(in: exited).contains { $0.command == .abort } == false)
        #expect(h.violations.isEmpty)
    }

    @Test func exitConvertsUnprocessedSpeechIntoComposerDraft() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(
            utteranceID: UtteranceID("utt-u1"),
            transcript: "what about the staging deploy"
        )))
        let exited = h.step(ts(200), .ui(.textModeRequested))
        #expect(h.state.session.mode == .text)
        #expect(h.reducer.pendingComposerDraft == "what about the staging deploy")
        let records = userUtteranceRecords(in: exited)
        #expect(records.count == 1)
        #expect(records.first?.utteranceID == UtteranceID("utt-u1"))
        #expect(records.first?.segmentID == SegmentID("seg-1"))
        #expect(records.first?.transcript == "what about the staging deploy")
        #expect(records.first?.disposition == .composerDraft)
        #expect(h.reducer.unprocessedUserUtterance == nil)
        #expect(daemonCommandPairs(in: exited).isEmpty)

        // The draft is consumed (and cleared) by the next composer submit.
        h.step(ts(300), .ui(.composerSubmitted(text: "what about the staging deploy")))
        #expect(h.reducer.pendingComposerDraft == nil)
        #expect(h.violations.isEmpty)
    }

    @Test func exitEmitsZeroAbortCommandsEvenWhileWorkerRuns() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "run the suite")))
        h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "run the suite"}"#
        )))
        h.step(ts(1_400), .timer(.settleWindowElapsed))
        #expect(h.state.session.worker == .running)

        let exited = h.step(ts(10_000), .ui(.textModeRequested))
        #expect(daemonCommandPairs(in: exited).isEmpty)
        #expect(h.state.session.worker == .running)
        #expect(h.state.session.mode == .text)
        #expect(h.violations.isEmpty)
    }
}

// MARK: - Grant protocol & barge-in (I3, I10, I11)

@Suite struct ReducerGrantProtocolTests {

    @Test func speakIsAlwaysPairedWithSetPlaybackEpoch() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        // A stalled worker distills a liveness announcement.
        h.step(ts(100), .worker(.stalled))
        let granted = h.step(ts(800), .timer(.openFloorElapsed))
        let speaks = speakEffects(in: granted)
        #expect(speaks.count == 1)
        #expect(speaks.first?.utteranceID == UtteranceID("utt-1"))
        #expect(speaks.first?.kind == .liveness)
        #expect(granted.contains(.setPlaybackEpoch(utteranceID: UtteranceID("utt-1"))))
        #expect(h.state.voice?.floor == .agent(utteranceID: UtteranceID("utt-1"), kind: .liveness))
        #expect(h.violations.isEmpty)
    }

    @Test func deliveredOnlyOnPlaybackDrained() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .worker(.stalled))
        h.step(ts(800), .timer(.openFloorElapsed))
        // In flight: dispatched but not delivered, still in the queue.
        #expect(h.state.voice?.speechQueue.announcements.count == 1)
        #expect(h.state.voice?.speechQueue.announcements.first?.delivery == .dispatched)

        // Neither unrelated events nor an unrelated drain may deliver it.
        h.step(ts(850), .audio(.routeChanged))
        h.step(ts(900), .foreground(.toolResult(name: "get_status", status: "dispatched")))
        h.step(ts(950), .audio(.playbackDrained(utteranceID: UtteranceID("utt-other"))))
        #expect(h.state.voice?.speechQueue.announcements.count == 1)
        #expect(h.state.voice?.speechQueue.announcements.first?.delivery == .dispatched)

        let drained = h.step(ts(1_000), .audio(.playbackDrained(utteranceID: UtteranceID("utt-1"))))
        #expect(h.state.voice?.speechQueue.announcements.isEmpty == true)
        #expect(h.reducer.lastPlayedUtteranceID == UtteranceID("utt-1"))
        let spoken = voiceOnlyMessages(in: drained)
        #expect(spoken.count == 1)
        #expect(spoken.first?.utteranceID == UtteranceID("utt-1"))
        #expect(spoken.first?.kind == .liveness)
        #expect(h.state.voice?.floor == .open)
        #expect(h.violations.isEmpty)
    }

    @Test func postAckQuietWindowHoldsAnnouncements() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "start a long build")))
        // Ack at 200 -> quiet window until 4200.
        h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "start a long build"}"#
        )))
        // The foreground acknowledges the dispatch out loud, reopening the floor.
        h.step(ts(250), .foreground(.agentSpeechStarted(utteranceID: UtteranceID("utt-a1"), kind: .smallTalk)))
        h.step(ts(300), .foreground(.agentSpeechEnded(utteranceID: UtteranceID("utt-a1"))))
        h.step(ts(350), .audio(.playbackDrained(utteranceID: UtteranceID("utt-a1"))))
        #expect(h.state.voice?.floor == .open)

        // Dispatch settles at 1400, then a tracked child finishes.
        h.step(ts(1_400), .timer(.settleWindowElapsed))
        h.step(ts(1_500), .worker(.childSpawned(childID: ChildID("c1"), taskID: nil)))
        h.step(ts(1_600), .worker(.childCompleted(childID: ChildID("c1"))))
        h.step(ts(1_700), .worker(.turnStarted(turnID: TurnID("t1"), wokenBy: .trackedChild(childID: ChildID("c1")))))
        h.step(ts(1_800), .worker(.turnEnded(turnID: TurnID("t1"), finalText: "The build finished.")))
        #expect(h.state.voice?.speechQueue.announcements.count == 1)

        // Inside the 4 s quiet window nothing speaks...
        let held1 = h.step(ts(2_500), .timer(.openFloorElapsed))
        #expect(speakEffects(in: held1).isEmpty)
        // ...and only after the window elapses does the grant go out.
        let granted = h.step(ts(4_200), .timer(.openFloorElapsed))
        #expect(speakEffects(in: granted).count == 1)
        #expect(speakEffects(in: granted).first?.kind == .final)
        #expect(h.violations.isEmpty)
    }

    @Test func hardBargeInFlushesTruncatesAndReoffersDurableFinal() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .ui(.composerSubmitted(text: "run the suite")))
        h.step(ts(200), .worker(.childSpawned(childID: ChildID("c1"), taskID: TaskID("task-1"))))
        h.step(ts(300), .worker(.childCompleted(childID: ChildID("c1"))))
        h.step(ts(400), .worker(.turnStarted(turnID: TurnID("t1"), wokenBy: .trackedChild(childID: ChildID("c1")))))
        h.step(ts(500), .worker(.turnEnded(turnID: TurnID("t1"), finalText: "The build finished. 42 tests passed and 0 failed.")))
        h.step(ts(1_100), .timer(.openFloorElapsed))
        #expect(h.state.voice?.floor == .agent(utteranceID: UtteranceID("utt-1"), kind: .final))

        // Stage 1: tentative barge-in ducks playback.
        let tentative = h.step(ts(1_150), .audio(.bargeInTentative))
        #expect(tentative.contains(.duckPlayback(decibels: -12.0)))

        // Stage 2: confirmed barge-in flushes and truncates (I3) and interrupts the final.
        let confirmed = h.step(ts(1_200), .audio(.bargeInConfirmed))
        #expect(confirmed.contains(.flushPlayback(utteranceID: UtteranceID("utt-1"))))
        #expect(confirmed.contains(.truncate(utteranceID: UtteranceID("utt-1"))))
        #expect(h.state.voice?.floor == .user)
        #expect(h.state.voice?.speechQueue.announcements.count == 1)
        #expect(h.state.voice?.speechQueue.announcements.first?.delivery == .partial)

        // The user finishes; the foreground answers directly.
        h.step(ts(1_250), .audio(.speechOnset))
        h.step(ts(1_300), .audio(.speechEnded))
        h.step(ts(1_350), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "wait what happened")))
        let answered = h.step(ts(1_400), .foreground(.agentSpeechStarted(utteranceID: UtteranceID("utt-a1"), kind: .smallTalk)))
        #expect(answered.contains(.setPlaybackEpoch(utteranceID: UtteranceID("utt-a1"))))
        #expect(userUtteranceRecords(in: answered).first?.disposition == .foregroundAnswered)
        h.step(ts(1_450), .foreground(.agentSpeechEnded(utteranceID: UtteranceID("utt-a1"))))
        h.step(ts(1_500), .audio(.playbackDrained(utteranceID: UtteranceID("utt-a1"))))
        #expect(h.state.voice?.floor == .open)

        // The interrupted final is re-offered as a one-sentence reminder (A4).
        let reoffered = h.step(ts(2_200), .timer(.openFloorElapsed))
        let speaks = speakEffects(in: reoffered)
        #expect(speaks.count == 1)
        #expect(speaks.first?.utteranceID == UtteranceID("utt-1"))
        #expect(speaks.first?.text == "The build finished.")
        #expect(speaks.first?.kind == .final)
        #expect(reoffered.contains(.setPlaybackEpoch(utteranceID: UtteranceID("utt-1"))))

        h.step(ts(2_300), .audio(.playbackDrained(utteranceID: UtteranceID("utt-1"))))
        #expect(h.state.voice?.speechQueue.announcements.isEmpty == true)
        #expect(h.violations.isEmpty)
    }
}

// MARK: - Tracked child wakeups vs unsolicited heartbeats (A4)

@Suite struct ReducerWorkerWakeTests {

    @Test func trackedChildWakeupIsSpokenAsFinal() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(50), .worker(.connected))
        h.step(ts(100), .worker(.childSpawned(childID: ChildID("c1"), taskID: nil)))
        h.step(ts(150), .worker(.childCompleted(childID: ChildID("c1"))))
        h.step(ts(200), .worker(.turnStarted(turnID: TurnID("t1"), wokenBy: .trackedChild(childID: ChildID("c1")))))
        h.step(ts(300), .worker(.turnEnded(turnID: TurnID("t1"), finalText: "The build finished with all tests green.")))
        #expect(h.state.voice?.speechQueue.announcements.count == 1)
        #expect(h.state.voice?.speechQueue.announcements.first?.kind == .final)

        let granted = h.step(ts(1_000), .timer(.openFloorElapsed))
        let speaks = speakEffects(in: granted)
        #expect(speaks.count == 1)
        #expect(speaks.first?.text == "The build finished with all tests green.")
        #expect(speaks.first?.kind == .final)
        #expect(h.violations.isEmpty)
    }

    @Test func unrelatedHeartbeatWakeupIsSuppressed() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(50), .worker(.connected))
        h.step(ts(100), .worker(.turnStarted(
            turnID: TurnID("t2"),
            wokenBy: .unsolicited(trigger: "heartbeat:standing")
        )))
        h.step(ts(200), .worker(.turnEnded(turnID: TurnID("t2"), finalText: "Standing heartbeat fired.")))
        #expect(h.state.voice?.speechQueue.announcements.isEmpty == true)
        #expect(speakEffects(in: h.effectsLog).isEmpty)
        #expect(voiceOnlyMessages(in: h.effectsLog).isEmpty)
        #expect(h.state.session.worker == .idle)
        #expect(h.violations.isEmpty)
    }
}

// MARK: - Abort suppression (A5 I6)

private func runningTaskWithPendingLiveness(_ h: inout ReducerHarness) {
    h.enterVoice(at: ts(0))
    h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "run the build")))
    h.step(ts(200), .foreground(.toolCall(
        name: "start_task",
        argumentsJSON: #"{"instruction": "run the build"}"#
    )))
    h.step(ts(1_400), .timer(.settleWindowElapsed))
    h.step(ts(1_500), .worker(.turnStarted(
        turnID: TurnID("t1"),
        wokenBy: .userTurn(turnID: TurnID("turn-1"))
    )))
    // A liveness beat queues a pending announcement attributed to the running task.
    h.step(ts(2_000), .timer(.livenessBeat))
    #expect(h.state.voice?.speechQueue.announcements.count == 1)
    #expect(h.state.voice?.speechQueue.announcements.first?.taskID == TaskID("task-1"))
    #expect(h.state.voice?.speechQueue.announcements.first?.kind == .liveness)
}

@Suite struct ReducerAbortSuppressionTests {

    @Test func cancelTaskNeverSpeaksForTheAbortedTaskAfterwards() {
        var h = ReducerHarness()
        runningTaskWithPendingLiveness(&h)
        h.step(ts(2_100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u2"), transcript: "stop it")))
        let cancelled = h.step(ts(2_200), .foreground(.toolCall(name: "cancel_task", argumentsJSON: "{}")))
        #expect(daemonCommandPairs(in: cancelled).count == 1)
        #expect(h.state.session.worker == .aborting)
        // The pending liveness announcement ends as .notSpoken (I5/I6).
        #expect(h.state.voice?.speechQueue.announcements.first?.delivery == .notSpoken)

        // The foreground confirms the cancellation; the floor reopens.
        h.step(ts(2_250), .foreground(.agentSpeechStarted(utteranceID: UtteranceID("utt-a1"), kind: .smallTalk)))
        h.step(ts(2_300), .foreground(.agentSpeechEnded(utteranceID: UtteranceID("utt-a1"))))
        h.step(ts(2_350), .audio(.playbackDrained(utteranceID: UtteranceID("utt-a1"))))
        #expect(h.state.voice?.floor == .open)

        // The abort lands.
        h.step(ts(2_400), .worker(.turnEnded(turnID: TurnID("t1"), finalText: "")))
        #expect(h.state.session.tasks.first?.phase == .aborted)

        // Open floor fires well after the quiet window: nothing is spoken for the
        // aborted task (I6).
        let granted = h.step(ts(5_000), .timer(.openFloorElapsed))
        #expect(speakEffects(in: granted).isEmpty)
        #expect(speakEffects(in: h.effectsLog).isEmpty)
        #expect(h.violations.isEmpty)
    }

    @Test func stopPressedNeverSpeaksForTheAbortedTaskAfterwards() {
        var h = ReducerHarness()
        runningTaskWithPendingLiveness(&h)
        let stopped = h.step(ts(2_100), .ui(.stopPressed))
        #expect(sameCommands(daemonCommandPairs(in: stopped), [(TurnID("turn-2"), .abort)]))
        #expect(h.state.session.worker == .aborting)
        #expect(h.state.voice?.speechQueue.announcements.first?.delivery == .notSpoken)
        h.step(ts(2_200), .worker(.turnEnded(turnID: TurnID("t1"), finalText: "")))
        #expect(h.state.session.tasks.first?.phase == .aborted)
        let granted = h.step(ts(5_000), .timer(.openFloorElapsed))
        #expect(speakEffects(in: granted).isEmpty)
        #expect(h.violations.isEmpty)
    }

    @Test func announcementsForAbortedTaskAreNotReEnqueued() {
        var h = ReducerHarness()
        runningTaskWithPendingLiveness(&h)
        h.step(ts(2_100), .ui(.stopPressed))
        h.step(ts(2_200), .worker(.turnEnded(turnID: TurnID("t1"), finalText: "")))
        // A late worker event for the aborted task distills nothing new for it:
        // reconnecting does not resurrect the announcement either.
        h.step(ts(2_300), .worker(.turnEnded(turnID: TurnID("t1"), finalText: "")))
        #expect(h.state.voice?.speechQueue.announcements.count == 1)
        #expect(h.state.voice?.speechQueue.announcements.first?.delivery == .notSpoken)
        #expect(h.violations.isEmpty)
    }
}

// MARK: - Reconnect replay idempotency (I8)

@Suite struct ReducerReconnectTests {

    @Test func duplicateTranscriptSeqReplayIsIgnored() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(50), .worker(.connected))
        h.step(ts(100), .worker(.transcriptAppended(TranscriptMessage(
            id: MessageID("m-1"),
            seq: 1,
            role: .assistant,
            text: "Working on it.",
            taskID: TaskID("task-1"),
            turnID: TurnID("t-1"),
            at: ts(100)
        ))))
        // Reconnect replays the same seq with different (stale) task attribution.
        let replay = h.step(ts(150), .worker(.transcriptAppended(TranscriptMessage(
            id: MessageID("m-2"),
            seq: 1,
            role: .assistant,
            text: "Working on it.",
            taskID: TaskID("task-999"),
            turnID: TurnID("t-1"),
            at: ts(150)
        ))))
        #expect(replay.isEmpty)

        // The tracked-child final keeps the ORIGINAL task attribution (task-1, not task-999).
        h.step(ts(200), .worker(.childSpawned(childID: ChildID("c1"), taskID: nil)))
        h.step(ts(250), .worker(.childCompleted(childID: ChildID("c1"))))
        h.step(ts(300), .worker(.turnStarted(turnID: TurnID("t-1"), wokenBy: .trackedChild(childID: ChildID("c1")))))
        h.step(ts(400), .worker(.turnEnded(turnID: TurnID("t-1"), finalText: "Done.")))
        #expect(h.state.voice?.speechQueue.announcements.count == 1)
        #expect(h.state.voice?.speechQueue.announcements.first?.taskID == TaskID("task-1"))
        #expect(h.violations.isEmpty)
    }

    @Test func replayedTurnEventsNeverDuplicateAnnouncements() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(50), .worker(.connected))
        h.step(ts(100), .worker(.childSpawned(childID: ChildID("c1"), taskID: nil)))
        h.step(ts(150), .worker(.turnStarted(turnID: TurnID("t1"), wokenBy: .trackedChild(childID: ChildID("c1")))))
        h.step(ts(200), .worker(.turnEnded(turnID: TurnID("t1"), finalText: "Report written.")))
        #expect(h.state.voice?.speechQueue.announcements.count == 1)

        // The reconnect replays the turnStarted + turnEnded prefix: no duplicates.
        h.step(ts(250), .worker(.turnStarted(turnID: TurnID("t1"), wokenBy: .trackedChild(childID: ChildID("c1")))))
        let replayed = h.step(ts(300), .worker(.turnEnded(turnID: TurnID("t1"), finalText: "Report written.")))
        #expect(replayed.isEmpty)
        #expect(h.state.voice?.speechQueue.announcements.count == 1)
        #expect(h.violations.isEmpty)
    }

    @Test func unexpectedDisconnectReconnectsViaUnifiedStartPath() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(
            utteranceID: UtteranceID("utt-u1"),
            transcript: "keep taking notes"
        )))
        let dropped = h.step(ts(200), .foreground(.disconnected(reason: "network flap")))
        // The segment closes as a disconnect and a reconnect segment starts through
        // the unified start path (A2) — no exit to Text Mode, no worker command.
        #expect(h.state.session.mode == .enteringVoice)
        #expect(h.state.voice == nil)
        #expect(dropped.contains(.foregroundStop))
        #expect(dropped.contains(.startCapture))
        #expect(dropped.contains(.foregroundStart(
            sessionID: SessionID("session-alpha"),
            segmentID: SegmentID("seg-2"),
            board: TaskBoard()
        )))
        #expect(segmentEnds(in: dropped).first?.reason == .disconnect)
        #expect(daemonCommandPairs(in: dropped).isEmpty)
        // The unprocessed user speech survives the reconnect (I15).
        #expect(h.reducer.unprocessedUserUtterance?.transcript == "keep taking notes")

        let reconnected = h.step(ts(210), .foreground(.connected(providerID: "fake-voice")))
        #expect(h.state.session.mode == .voice(segmentID: SegmentID("seg-2")))
        #expect(h.state.voice?.floor == .open)
        #expect(segmentStarts(in: reconnected).first?.reason == .reconnect)
        #expect(scheduledTimers(in: reconnected, kind: .rollover).first?.segmentID == SegmentID("seg-2"))

        // The surviving utterance is dispatched from the new segment.
        let held = h.step(ts(300), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "keep taking notes"}"#
        )))
        #expect(userUtteranceRecords(in: held).first?.segmentID == SegmentID("seg-2"))
        #expect(userUtteranceRecords(in: held).first?.disposition == .dispatched(turnID: TurnID("turn-1")))
        #expect(h.violations.isEmpty)
    }

    @Test func reconnectFlushesHeldDispatchInsteadOfDroppingIt() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "build the site")))
        h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "build the site"}"#
        )))
        #expect(h.state.voice?.heldDispatch != nil)
        let dropped = h.step(ts(250), .foreground(.disconnected(reason: "network flap")))
        #expect(sameCommands(daemonCommandPairs(in: dropped), [(TurnID("turn-1"), .prompt(text: "build the site", envelope: voiceEnvelope("build the site")))]))
        #expect(cancelledTimers(in: dropped).contains(.settleWindow))
        #expect(h.violations.isEmpty)
    }

    @Test func failedReconnectReturnsCleanlyToText() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        // First disconnect: reconnect segment starts.
        h.step(ts(100), .foreground(.disconnected(reason: "network flap")))
        #expect(h.state.session.mode == .enteringVoice)
        // The reconnect attempt fails: back to Text Mode with zero worker commands.
        let failed = h.step(ts(110), .foreground(.disconnected(reason: "gateway unreachable")))
        #expect(h.state.session.mode == .text)
        #expect(h.state.voice == nil)
        #expect(failed.contains(.stopCapture))
        #expect(failed.contains(.foregroundStop))
        #expect(daemonCommandPairs(in: failed).isEmpty)
        #expect(h.violations.isEmpty)
    }

    @Test func explicitTextModeRequestedStillExitsToTextAfterReconnect() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.disconnected(reason: "network flap")))
        h.step(ts(110), .foreground(.connected(providerID: "fake-voice")))
        #expect(h.state.session.mode == .voice(segmentID: SegmentID("seg-2")))
        let exited = h.step(ts(200), .ui(.textModeRequested))
        #expect(h.state.session.mode == .text)
        #expect(h.state.voice == nil)
        #expect(segmentEnds(in: exited).first?.reason == .userExit)
        #expect(daemonCommandPairs(in: exited).isEmpty)
        #expect(h.violations.isEmpty)
    }
}

// MARK: - InvariantChecker I1-I15 (A5 definitions, positive + negative per invariant)

private func makeAnnouncement(
    _ id: String,
    kind: UtteranceKind = .final,
    taskID: String? = nil,
    asOfSeq: Int64 = 0,
    text: String? = nil,
    delivery: DeliveryState = .pending
) -> Announcement {
    Announcement(
        id: UtteranceID(id),
        taskID: taskID.map(TaskID.init),
        kind: kind,
        text: text ?? "text-\(id)",
        asOfSeq: asOfSeq,
        createdAt: .zero,
        delivery: delivery
    )
}

private func makeVoiceState(
    floor: Floor = .open,
    announcements: [Announcement] = [],
    held: HeldDispatch? = nil,
    startSeq: Int64 = 0
) -> VoiceState {
    var voice = VoiceState(segmentID: SegmentID("seg-1"), floor: floor, startSeq: startSeq)
    voice.speechQueue = SpeechQueue(announcements: announcements)
    voice.heldDispatch = held
    return voice
}

private func makeCallState(mode: Mode = .text, voice: VoiceState? = nil) -> CallState {
    var state = CallState()
    state.session.mode = mode
    state.voice = voice
    return state
}

private func makeTaskState(_ id: String, phase: TaskPhase) -> AgentTask {
    AgentTask(
        id: TaskID(id),
        title: id,
        instruction: "do \(id)",
        origin: .typed,
        phase: phase,
        createdAt: .zero
    )
}

private func check(
    _ previous: CallState,
    _ event: CallEvent,
    _ next: CallState,
    _ effects: [CallEffect],
    observation: TransitionObservation = TransitionObservation()
) -> [InvariantViolation] {
    InvariantChecker.check(
        previous: previous,
        event: TimestampedEvent(at: .zero, event: event),
        next: next,
        effects: effects,
        observation: observation
    )
}

@Suite struct InvariantCheckerTests {

    // I1: Single speaker — the player accepts frames only for the floor utterance.
    @Test func invariantI1StaleEpochPlayback() {
        let event = CallEvent.audio(.playbackDrained(utteranceID: UtteranceID("utt-2")))
        let good = check(.init(), event, .init(), [], observation: TransitionObservation(
            emittedPlaybackEpochs: [UtteranceID("utt-2")],
            activeAudioEpoch: UtteranceID("utt-2")
        ))
        #expect(violations(good, .i1).isEmpty)
        let bad = check(.init(), event, .init(), [], observation: TransitionObservation(
            emittedPlaybackEpochs: [UtteranceID("utt-1"), UtteranceID("utt-2")],
            activeAudioEpoch: UtteranceID("utt-2")
        ))
        #expect(violations(bad, .i1).count == 1)
    }

    // I2: Single in-flight response — .speak only when nothing is in flight and the
    // floor is Thinking/Open; at most one grant per step.
    @Test func invariantI2SingleInFlightResponse() {
        let paired: [CallEffect] = [
            .setPlaybackEpoch(utteranceID: UtteranceID("utt-1")),
            .speak(utteranceID: UtteranceID("utt-1"), text: "one", kind: .smallTalk),
        ]
        let openFloor = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(floor: .open)
        )
        #expect(violations(check(openFloor, .timer(.openFloorElapsed), openFloor, paired), .i2).isEmpty)

        // .speak while the agent already holds the floor.
        let agentFloor = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(floor: .agent(utteranceID: UtteranceID("utt-old"), kind: .final))
        )
        #expect(violations(check(agentFloor, .timer(.openFloorElapsed), agentFloor, paired), .i2).count == 1)

        // .speak while the provider still streams another response.
        let inFlight = check(openFloor, .timer(.openFloorElapsed), openFloor, paired, observation: TransitionObservation(
            responseInFlight: true
        ))
        #expect(violations(inFlight, .i2).count == 1)

        // Two grants in one step.
        let doubleSpeak: [CallEffect] = [
            .setPlaybackEpoch(utteranceID: UtteranceID("utt-1")),
            .speak(utteranceID: UtteranceID("utt-1"), text: "one", kind: .smallTalk),
            .setPlaybackEpoch(utteranceID: UtteranceID("utt-2")),
            .speak(utteranceID: UtteranceID("utt-2"), text: "two", kind: .smallTalk),
        ]
        #expect(violations(check(openFloor, .timer(.openFloorElapsed), openFloor, doubleSpeak), .i2).count == 1)
    }

    // I3: Clean interrupt — flush + truncate within 100 ms, truncate reports played audio.
    @Test func invariantI3CleanInterrupt() {
        let previous = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(floor: .agent(utteranceID: UtteranceID("utt-1"), kind: .final))
        )
        let event = CallEvent.audio(.bargeInConfirmed)
        let flushAndTruncate: [CallEffect] = [
            .flushPlayback(utteranceID: UtteranceID("utt-1")),
            .truncate(utteranceID: UtteranceID("utt-1")),
        ]
        let good = check(previous, event, .init(), flushAndTruncate, observation: TransitionObservation(
            flushLatencyMilliseconds: 50,
            truncateReportedMilliseconds: 250,
            actualPlayedMilliseconds: 250
        ))
        #expect(violations(good, .i3).isEmpty)
        let missingTruncate = check(previous, event, .init(), [.flushPlayback(utteranceID: UtteranceID("utt-1"))])
        #expect(violations(missingTruncate, .i3).count == 1)
        let tooSlow = check(previous, event, .init(), flushAndTruncate, observation: TransitionObservation(
            flushLatencyMilliseconds: 150
        ))
        #expect(violations(tooSlow, .i3).count == 1)
        let wrongOffset = check(previous, event, .init(), flushAndTruncate, observation: TransitionObservation(
            truncateReportedMilliseconds: 300,
            actualPlayedMilliseconds: 250
        ))
        #expect(violations(wrongOffset, .i3).count == 1)
        // While the user (not the agent) holds the floor, no flush is required.
        let userFloor = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(floor: .user)
        )
        #expect(violations(check(userFloor, event, .init(), []), .i3).isEmpty)
    }

    // I4: Heard = delivered — .delivered only via playbackDrained for that utterance.
    @Test func invariantI4DeliveredRequiresPlaybackDrained() {
        let dispatched = makeAnnouncement("utt-1", delivery: .dispatched)
        let delivered = makeAnnouncement("utt-1", delivery: .delivered)
        let previous = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(announcements: [dispatched])
        )
        let next = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(announcements: [delivered])
        )
        #expect(violations(
            check(previous, .audio(.playbackDrained(utteranceID: UtteranceID("utt-1"))), next, []),
            .i4
        ).isEmpty)
        #expect(violations(check(previous, .timer(.openFloorElapsed), next, []), .i4).count == 1)
        // A drain of a DIFFERENT utterance does not deliver utt-1 either.
        #expect(violations(
            check(previous, .audio(.playbackDrained(utteranceID: UtteranceID("utt-9"))), next, []),
            .i4
        ).count == 1)
    }

    // I5: No silent loss of finals — durables leave the queue only via drain or segment end.
    @Test func invariantI5NoSilentLossOfFinals() {
        let durable = makeAnnouncement("utt-1", kind: .final, delivery: .dispatched)
        let previous = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(announcements: [durable])
        )
        let emptied = makeCallState(mode: .voice(segmentID: SegmentID("seg-1")), voice: makeVoiceState())

        // Removed with neither a drain nor a segment end: silent loss.
        #expect(violations(check(previous, .timer(.speechTTLExpired(utteranceID: UtteranceID("utt-1"))), emptied, []), .i5).count == 1)

        // Drained: delivered.
        #expect(violations(
            check(previous, .audio(.playbackDrained(utteranceID: UtteranceID("utt-1"))), emptied, []),
            .i5
        ).isEmpty)

        // Segment ended: not spoken, visible in the transcript.
        let exitEffects: [CallEffect] = [.sidecarAppend(.segmentEnd(.init(
            segmentID: SegmentID("seg-1"),
            reason: .userExit,
            endedAt: .zero
        )))]
        #expect(violations(check(previous, .ui(.textModeRequested), .init(), exitEffects), .i5).isEmpty)

        // Marked .notSpoken (for example after an abort) it stays in the queue.
        let notSpoken = makeAnnouncement("utt-1", kind: .final, delivery: .notSpoken)
        let kept = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(announcements: [notSpoken])
        )
        #expect(violations(check(previous, .worker(.queueDepth(depth: 0)), kept, []), .i5).isEmpty)
    }

    // I6: Causal ordering — nothing spoken for an aborted task; asOfSeq monotonic per task.
    @Test func invariantI6NothingSpokenForAbortedTask() {
        let announcement = makeAnnouncement("utt-1", kind: .milestone, taskID: "task-1", delivery: .dispatched)
        let effects: [CallEffect] = [
            .setPlaybackEpoch(utteranceID: UtteranceID("utt-1")),
            .speak(utteranceID: UtteranceID("utt-1"), text: "progress", kind: .milestone),
        ]
        var running = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(announcements: [announcement])
        )
        running.session.tasks = [makeTaskState("task-1", phase: .running)]
        #expect(violations(check(running, .timer(.openFloorElapsed), running, effects), .i6).isEmpty)

        var aborted = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(announcements: [announcement])
        )
        aborted.session.tasks = [makeTaskState("task-1", phase: .aborted)]
        #expect(violations(check(aborted, .timer(.openFloorElapsed), aborted, effects), .i6).count == 1)

        // A new announcement for a task whose queue already carries a newer watermark.
        let older = makeAnnouncement("utt-2", kind: .milestone, taskID: "task-1", asOfSeq: 3)
        let previous = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(announcements: [makeAnnouncement("utt-1", kind: .milestone, taskID: "task-1", asOfSeq: 5)])
        )
        let next = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(announcements: [previous.voice!.speechQueue.announcements[0], older])
        )
        #expect(violations(check(previous, .worker(.turnEnded(turnID: TurnID("t1"), finalText: "x")), next, []), .i6).count == 1)
        let newer = makeAnnouncement("utt-3", kind: .milestone, taskID: "task-1", asOfSeq: 6)
        let nextNewer = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(announcements: [previous.voice!.speechQueue.announcements[0], newer])
        )
        #expect(violations(check(previous, .worker(.turnEnded(turnID: TurnID("t1"), finalText: "x")), nextNewer, []), .i6).isEmpty)
    }

    // I7: User provenance — every daemon command carries a non-empty turnID.
    @Test func invariantI7DaemonCommandProvenance() {
        let event = CallEvent.ui(.composerSubmitted(text: "hello"))
        let good = check(.init(), event, .init(), [
            .daemonCommand(turnID: TurnID("turn-1"), command: .prompt(text: "hello", envelope: nil))
        ])
        #expect(violations(good, .i7).isEmpty)
        let bad = check(.init(), event, .init(), [
            .daemonCommand(turnID: TurnID(""), command: .prompt(text: "hello", envelope: nil))
        ])
        #expect(violations(bad, .i7).count == 1)
    }

    // I8: Reconnect idempotency — replayed daemon events never duplicate announcements.
    @Test func invariantI8ReplayNeverDuplicatesAnnouncements() {
        let event = CallEvent.worker(.queueDepth(depth: 1))
        let unique = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(announcements: [
                makeAnnouncement("utt-1", kind: .final, taskID: "task-1"),
                makeAnnouncement("utt-2", kind: .milestone, taskID: "task-1", asOfSeq: 1),
            ])
        )
        #expect(violations(check(.init(), event, unique, []), .i8).isEmpty)

        // Same utteranceID twice (distinct content, so only the id rule fires).
        let duplicatedID = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(announcements: [
                makeAnnouncement("utt-1", kind: .final, text: "first"),
                makeAnnouncement("utt-1", kind: .milestone, taskID: "task-1", asOfSeq: 1, text: "second"),
            ])
        )
        #expect(violations(check(.init(), event, duplicatedID, []), .i8).count == 1)

        // Identical content re-distilled under a fresh utteranceID (replayed turnEnded).
        let duplicatedContent = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(announcements: [
                makeAnnouncement("utt-1", kind: .final, taskID: "task-1", asOfSeq: 4, text: "Report written."),
                makeAnnouncement("utt-2", kind: .final, taskID: "task-1", asOfSeq: 4, text: "Report written."),
            ])
        )
        #expect(violations(check(.init(), event, duplicatedContent, []), .i8).count == 1)
    }

    // I9: Non-blocking tools — acknowledgement inside the 100 ms budget.
    @Test func invariantI9ToolAckLatency() {
        let event = CallEvent.foreground(.toolResult(name: "get_status", status: "dispatched"))
        #expect(violations(check(.init(), event, .init(), [], observation: TransitionObservation(
            toolAckLatencyMilliseconds: 50
        )), .i9).isEmpty)
        let bad = check(.init(), event, .init(), [], observation: TransitionObservation(
            toolAckLatencyMilliseconds: 150
        ))
        #expect(violations(bad, .i9).count == 1)
    }

    // I10: Settle window — user speech inside the 1.2 s window voids the held dispatch.
    @Test func invariantI10SettleWindowVoidsHeldDispatch() {
        let held = HeldDispatch(
            request: .startTask(instruction: "do it", title: nil),
            turnID: TurnID("turn-1"),
            heldAt: .zero
        )
        let previous = makeCallState(mode: .voice(segmentID: SegmentID("seg-1")), voice: makeVoiceState(held: held))
        let voided = makeCallState(mode: .voice(segmentID: SegmentID("seg-1")), voice: makeVoiceState())
        #expect(violations(
            check(previous, .audio(.speechOnset), voided, [.cancelTimer(.settleWindow)]),
            .i10
        ).isEmpty)
        #expect(violations(
            check(previous, .audio(.bargeInConfirmed), voided, [.cancelTimer(.settleWindow)]),
            .i10
        ).isEmpty)

        let kept = check(previous, .audio(.speechOnset), previous, [])
        #expect(violations(kept, .i10).count == 1)

        let dispatched = check(previous, .audio(.speechOnset), voided, [
            .daemonCommand(turnID: TurnID("turn-1"), command: .prompt(text: "do it", envelope: nil))
        ])
        #expect(violations(dispatched, .i10).count == 1)
    }

    // I11: Quiet Text Mode — zero mic capture, zero foreground socket, zero speech.
    @Test func invariantI11QuietTextMode() {
        let next = makeCallState(mode: .text)
        #expect(violations(check(.init(), .ui(.composerSubmitted(text: "hi")), next, [
            .stopCapture, .foregroundStop,
            .daemonCommand(turnID: TurnID("turn-1"), command: .prompt(text: "hi", envelope: nil))
        ]), .i11).isEmpty)

        for forbidden in [CallEffect.startCapture, .foregroundStart(
            sessionID: SessionID("session-alpha"),
            segmentID: SegmentID("seg-1"),
            board: TaskBoard()
        )] {
            #expect(violations(check(.init(), .worker(.connected), next, [forbidden]), .i11).count == 1)
        }
        #expect(violations(check(.init(), .worker(.connected), next, [
            .setPlaybackEpoch(utteranceID: UtteranceID("utt-1")),
            .speak(utteranceID: UtteranceID("utt-1"), text: "hi", kind: .smallTalk),
        ]), .i11).count == 1)
    }

    // I12: Pure typed input — composer messages carry no voice envelope.
    @Test func invariantI12TypedInputNeverTouchesForeground() {
        let event = CallEvent.ui(.composerSubmitted(text: "hello"))
        let good = check(.init(), event, .init(), [
            .daemonCommand(turnID: TurnID("turn-1"), command: .prompt(text: "hello", envelope: nil))
        ])
        #expect(violations(good, .i12).isEmpty)
        let bad = check(.init(), event, .init(), [
            .setPlaybackEpoch(utteranceID: UtteranceID("utt-1")),
            .speak(utteranceID: UtteranceID("utt-1"), text: "hello", kind: .smallTalk),
        ])
        #expect(violations(bad, .i12).count == 1)
    }

    // I13: Clean mode switch — no worker command on enter/exit, except a held-dispatch flush.
    @Test func invariantI13CleanModeSwitch() {
        #expect(violations(check(.init(), .ui(.voiceModeRequested), .init(), [.startCapture]), .i13).isEmpty)
        #expect(violations(check(.init(), .ui(.voiceModeRequested), .init(), [
            .daemonCommand(turnID: TurnID("turn-1"), command: .prompt(text: "x", envelope: nil))
        ]), .i13).count == 1)

        #expect(violations(check(.init(), .ui(.textModeRequested), .init(), [.foregroundStop]), .i13).isEmpty)
        #expect(violations(check(.init(), .ui(.textModeRequested), .init(), [
            .daemonCommand(turnID: TurnID("turn-1"), command: .abort)
        ]), .i13).count == 1)

        // Exiting with a held dispatch: exactly one flush command is allowed.
        let held = HeldDispatch(
            request: .startTask(instruction: "do it", title: nil),
            turnID: TurnID("turn-1"),
            heldAt: .zero
        )
        let previous = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(held: held)
        )
        #expect(violations(check(previous, .ui(.textModeRequested), .init(), [
            .daemonCommand(turnID: TurnID("turn-1"), command: .prompt(text: "do it", envelope: nil))
        ]), .i13).isEmpty)
        #expect(violations(check(previous, .ui(.textModeRequested), .init(), [
            .daemonCommand(turnID: TurnID("turn-1"), command: .prompt(text: "do it", envelope: nil)),
            .daemonCommand(turnID: TurnID("turn-2"), command: .abort),
        ]), .i13).count == 1)
    }

    // I14: History stays history — nothing spoken whose watermark predates the segment.
    @Test func invariantI14HistoryStaysHistory() {
        let announcement = makeAnnouncement("utt-1", kind: .final, asOfSeq: 2, delivery: .dispatched)
        let effects: [CallEffect] = [
            .setPlaybackEpoch(utteranceID: UtteranceID("utt-1")),
            .speak(utteranceID: UtteranceID("utt-1"), text: "old news", kind: .final),
        ]
        let stale = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(announcements: [announcement], startSeq: 5)
        )
        #expect(violations(check(stale, .timer(.openFloorElapsed), stale, effects), .i14).count == 1)

        let current = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(announcements: [announcement], startSeq: 2)
        )
        #expect(violations(check(current, .timer(.openFloorElapsed), current, effects), .i14).isEmpty)

        // The orientation line is exempt.
        let orientation = makeAnnouncement("utt-2", kind: .orientation, asOfSeq: 0, delivery: .dispatched)
        let orientationEffects: [CallEffect] = [
            .setPlaybackEpoch(utteranceID: UtteranceID("utt-2")),
            .speak(utteranceID: UtteranceID("utt-2"), text: "welcome back", kind: .orientation),
        ]
        let orientationState = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(announcements: [orientation], startSeq: 9)
        )
        #expect(violations(check(orientationState, .timer(.openFloorElapsed), orientationState, orientationEffects), .i14).isEmpty)
    }

    // I15: No lost utterances — every userUtterance sidecar record has a disposition and ids.
    @Test func invariantI15UserUtteranceDispositions() {
        let event = CallEvent.ui(.textModeRequested)
        let valid: [CallEffect] = [
            .sidecarAppend(.userUtterance(.init(
                utteranceID: UtteranceID("utt-1"),
                segmentID: SegmentID("seg-1"),
                transcript: "hello",
                disposition: .dispatched(turnID: TurnID("turn-1")),
                at: .zero
            ))),
        ]
        #expect(violations(check(.init(), event, .init(), valid), .i15).isEmpty)

        let emptyID = check(.init(), event, .init(), [
            .sidecarAppend(.userUtterance(.init(
                utteranceID: UtteranceID(""),
                segmentID: SegmentID("seg-1"),
                transcript: "hello",
                disposition: .foregroundAnswered,
                at: .zero
            ))),
        ])
        #expect(violations(emptyID, .i15).count == 1)

        let emptyTurn = check(.init(), event, .init(), [
            .sidecarAppend(.userUtterance(.init(
                utteranceID: UtteranceID("utt-1"),
                segmentID: SegmentID("seg-1"),
                transcript: "hello",
                disposition: .dispatched(turnID: TurnID("")),
                at: .zero
            ))),
        ])
        #expect(violations(emptyTurn, .i15).count == 1)
    }
}

// MARK: - End-to-end scenario through the checker

@Suite struct ReducerScenarioInvariantTests {

    @Test func fullScenarioProducesZeroInvariantViolations() {
        var h = ReducerHarness()
        h.step(ts(0), .worker(.connected))
        h.enterVoice(at: ts(10))
        h.step(ts(100), .ui(.composerSubmitted(text: "run the full test suite")))
        h.step(ts(200), .worker(.childSpawned(childID: ChildID("c1"), taskID: TaskID("task-1"))))
        h.step(ts(300), .worker(.childCompleted(childID: ChildID("c1"))))
        h.step(ts(400), .worker(.turnStarted(turnID: TurnID("t1"), wokenBy: .trackedChild(childID: ChildID("c1")))))
        h.step(ts(500), .worker(.turnEnded(turnID: TurnID("t1"), finalText: "The suite passed.")))
        // The final is granted after the open-floor delay.
        h.step(ts(1_000), .timer(.openFloorElapsed))
        // The user barges in mid-announcement.
        h.step(ts(1_050), .audio(.bargeInTentative))
        h.step(ts(1_100), .audio(.bargeInConfirmed))
        h.step(ts(1_150), .audio(.speechEnded))
        h.step(ts(1_200), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "what happened?")))
        h.step(ts(1_300), .foreground(.agentSpeechStarted(utteranceID: UtteranceID("utt-a1"), kind: .smallTalk)))
        h.step(ts(1_400), .foreground(.agentSpeechEnded(utteranceID: UtteranceID("utt-a1"))))
        h.step(ts(1_500), .audio(.playbackDrained(utteranceID: UtteranceID("utt-a1"))))
        // The interrupted final is re-offered, then delivered.
        h.step(ts(2_200), .timer(.openFloorElapsed))
        h.step(ts(2_300), .audio(.playbackDrained(utteranceID: UtteranceID("utt-1"))))
        h.exitVoice(at: ts(10_000))
        #expect(h.state.session.mode == .text)
        #expect(h.violations.isEmpty)
    }
}

// MARK: - Foreground <-> worker contract (issue #36)

@Suite struct ReducerWorkerContractTests {

    // MARK: Item 1 — the voice envelope on voice-origin commands

    @Test func voiceStartTaskPromptCarriesTheEnvelopeWithHeardAndSoftGate() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "compile the report")))
        h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "Compile the weekly report."}"#
        )))
        let settled = h.step(ts(1_400), .timer(.settleWindowElapsed))
        let commands = daemonCommandPairs(in: settled)
        #expect(commands.count == 1)
        guard case .prompt(_, let envelope) = commands[0].command else {
            Issue.record("expected a prompt command")
            return
        }
        #expect(envelope != nil)
        // The write soft-gate lives in the envelope now, not the foreground
        // prompt (issue #36).
        #expect(envelope?.contains("ask before writing files") == true)
        // The clear instruction is included when it differs from the
        // transcript...
        #expect(envelope?.contains("Compile the weekly report.") == true)
        // ...followed by the verbatim Heard marker.
        #expect(envelope?.contains(#"Heard: "compile the report""#) == true)
        #expect(h.violations.isEmpty)
    }

    @Test func envelopeOmitsHeardWhenTheTranscriptIsEmpty() {
        // F1 spoken turns today: the server hears the audio item, so the local
        // transcript is empty (issue #36).
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "")))
        h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "compile the report"}"#
        )))
        let settled = h.step(ts(1_400), .timer(.settleWindowElapsed))
        let commands = daemonCommandPairs(in: settled)
        guard case .prompt(_, let envelope) = commands.first?.command else {
            Issue.record("expected a prompt command")
            return
        }
        #expect(envelope != nil)
        #expect(envelope?.contains("Heard:") == false)
        // The instruction differs from the (empty) transcript, so it is the
        // only thing after the one-line envelope.
        #expect(envelope == CallPrompts.envelopeLine(autonomy: .askBeforeWrite)
            + "\n\n" + "compile the report" + "\n\n")
        #expect(h.violations.isEmpty)
    }

    @Test func envelopeInstructionIsOmittedWhenItMatchesTheTranscript() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "compile the report")))
        h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "compile the report"}"#
        )))
        let settled = h.step(ts(1_400), .timer(.settleWindowElapsed))
        let commands = daemonCommandPairs(in: settled)
        guard case .prompt(_, let envelope) = commands.first?.command else {
            Issue.record("expected a prompt command")
            return
        }
        #expect(envelope == CallPrompts.envelopeLine(autonomy: .askBeforeWrite)
            + "\n\n" + #"Heard: "compile the report""#)
        #expect(h.violations.isEmpty)
    }

    @Test func fullAutonomyDropsTheSoftGateHintFromTheEnvelope() {
        var h = ReducerHarness()
        h.reducer.autonomyLevel = .full
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "compile the report")))
        h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "compile the report"}"#
        )))
        let settled = h.step(ts(1_400), .timer(.settleWindowElapsed))
        let commands = daemonCommandPairs(in: settled)
        guard case .prompt(_, let envelope) = commands.first?.command else {
            Issue.record("expected a prompt command")
            return
        }
        #expect(envelope == CallPrompts.envelopeLine(autonomy: .full)
            + "\n\n" + #"Heard: "compile the report""#)
        #expect(h.violations.isEmpty)
    }

    @Test func voiceSteerCarriesTheEnvelopeToo() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "run the migration")))
        h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "run the migration"}"#
        )))
        h.step(ts(1_400), .timer(.settleWindowElapsed))
        h.step(ts(1_500), .worker(.turnStarted(turnID: TurnID("t1"), wokenBy: .userTurn(turnID: TurnID("turn-1")))))
        h.step(ts(2_000), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u2"), transcript: "focus on the API tests")))
        h.step(ts(2_100), .foreground(.toolCall(
            name: "update_task",
            argumentsJSON: #"{"instruction": "focus on the API tests"}"#
        )))
        let settled = h.step(ts(3_300), .timer(.settleWindowElapsed))
        let commands = daemonCommandPairs(in: settled)
        #expect(commands.count == 1)
        guard case .steer(_, let envelope) = commands[0].command else {
            Issue.record("expected a steer command")
            return
        }
        #expect(envelope == CallPrompts.envelopeLine(autonomy: .askBeforeWrite)
            + "\n\n" + #"Heard: "focus on the API tests""#)
        // A steer redirects the running turn: nothing new enters the FIFO
        // (A's entry was already popped by its turnStarted).
        #expect(h.reducer.dispatchedTurnTasks.isEmpty)
        #expect(h.violations.isEmpty)
    }

    // MARK: Item 3 — task attribution

    /// The standard two-task setup: A dispatched and running, B dispatched as a
    /// queued follow-up whose daemon turn has not started yet.
    private func runningTaskWithQueuedFollowUp(_ h: inout ReducerHarness) {
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "run task A")))
        h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "run task A"}"#
        )))
        h.step(ts(1_400), .timer(.settleWindowElapsed))
        // A's daemon turn starts: the FIFO pops and A goes running.
        h.step(ts(1_500), .worker(.turnStarted(turnID: TurnID("tA"), wokenBy: .userTurn(turnID: TurnID("turn-1")))))
        // B is dispatched while A runs: a queued follow-up, still `.created`.
        h.step(ts(2_000), .ui(.composerSubmitted(text: "then run task B")))
        #expect(h.state.session.tasks.map(\.phase) == [.running, .created])
    }

    @Test func aRunningWithBQueuedAsEndCompletesOnlyA() {
        var h = ReducerHarness()
        runningTaskWithQueuedFollowUp(&h)

        // A's turn ends: A completes, B stays queued for its own turn.
        h.step(ts(9_000), .worker(.turnEnded(turnID: TurnID("tA"), finalText: "Task A finished.")))
        #expect(h.state.session.tasks.map(\.phase) == [.completed, .created])
        #expect(h.state.session.worker == .idle)
        #expect(h.violations.isEmpty)
    }

    @Test func finalWithAQueuedFollowUpIsClassifiedAsFinal() {
        var h = ReducerHarness()
        runningTaskWithQueuedFollowUp(&h)
        // B is still queued when A ends: A's completion must distill as a
        // durable final, not a milestone demoted by B's existence (issue #36).
        h.step(ts(9_000), .worker(.turnEnded(turnID: TurnID("tA"), finalText: "Task A finished.")))
        #expect(h.state.voice?.speechQueue.announcements.count == 1)
        #expect(h.state.voice?.speechQueue.announcements.first?.kind == .final)
        // Worker-derived announcements carry the attributed task id.
        #expect(h.state.voice?.speechQueue.announcements.first?.taskID == TaskID("task-1"))
        #expect(h.violations.isEmpty)
    }

    @Test func heartbeatTurnChangesNoTask() {
        var h = ReducerHarness()
        runningTaskWithQueuedFollowUp(&h)

        // A standing heartbeat starts and ends between the two task turns:
        // neither phase nor attribution may move.
        h.step(ts(3_000), .worker(.turnStarted(
            turnID: TurnID("thb"),
            wokenBy: .unsolicited(trigger: "heartbeat:standing")
        )))
        #expect(h.state.session.tasks.map(\.phase) == [.running, .created])
        h.step(ts(3_500), .worker(.turnEnded(turnID: TurnID("thb"), finalText: "Heartbeat fired.")))
        #expect(h.state.session.tasks.map(\.phase) == [.running, .created])
        // The heartbeat consumed no FIFO slot: B's own turn still claims B.
        h.step(ts(4_000), .worker(.turnStarted(turnID: TurnID("tB"), wokenBy: .userTurn(turnID: TurnID("turn-2")))))
        #expect(h.state.session.tasks.map(\.phase) == [.running, .running])
        h.step(ts(9_000), .worker(.turnEnded(turnID: TurnID("tA"), finalText: "Task A finished.")))
        h.step(ts(10_000), .worker(.turnEnded(turnID: TurnID("tB"), finalText: "Task B finished.")))
        #expect(h.state.session.tasks.map(\.phase) == [.completed, .completed])
        #expect(h.violations.isEmpty)
    }

    @Test func replayedUserTurnStartPopsNothingTwice() {
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "run task A")))
        h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "run task A"}"#
        )))
        h.step(ts(1_400), .timer(.settleWindowElapsed))
        h.step(ts(1_500), .worker(.turnStarted(turnID: TurnID("tA"), wokenBy: .userTurn(turnID: TurnID("turn-1")))))
        #expect(h.reducer.dispatchedTurnTasks.isEmpty)
        // The reconnect replays the same turnStarted: no second pop, no phase
        // change (I8).
        h.step(ts(1_600), .worker(.turnStarted(turnID: TurnID("tA"), wokenBy: .userTurn(turnID: TurnID("turn-1")))))
        #expect(h.reducer.dispatchedTurnTasks.isEmpty)
        #expect(h.state.session.tasks.first?.phase == .running)
        #expect(h.violations.isEmpty)
    }

    // MARK: Item 3 review fixes — abort clears the FIFO; symmetric fallbacks

    @Test func stopThenNewTaskIsAttributedToItsOwnTaskAndCompletes() {
        // Issue #36 review B1: after Stop aborts a queued follow-up, the next
        // dispatched task must be attributed to itself, complete normally,
        // and leave no stale task on the board.
        var h = ReducerHarness()
        runningTaskWithQueuedFollowUp(&h)
        #expect(h.state.session.tasks.map(\.phase) == [.running, .created])
        #expect(h.reducer.dispatchedTurnTasks.map(\.taskID) == [TaskID("task-2")])

        // Stop: the abort lands, A and the queued B die, and the FIFO —
        // whose only entry was B's never-starting turn — is emptied.
        h.step(ts(3_500), .ui(.stopPressed))
        h.step(ts(3_600), .worker(.turnEnded(turnID: TurnID("tA"), finalText: "")))
        #expect(h.state.session.tasks.map(\.phase) == [.aborted, .aborted])
        #expect(h.reducer.dispatchedTurnTasks.isEmpty)

        // A new task C is dispatched and runs: attributed to itself.
        h.step(ts(4_000), .ui(.composerSubmitted(text: "run task C")))
        #expect(h.reducer.dispatchedTurnTasks.map(\.taskID) == [TaskID("task-3")])
        h.step(ts(4_100), .worker(.turnStarted(turnID: TurnID("tC"), wokenBy: .userTurn(turnID: TurnID("turn-3")))))
        #expect(h.state.session.tasks.map(\.phase) == [.aborted, .aborted, .running])
        h.step(ts(5_000), .worker(.turnEnded(turnID: TurnID("tC"), finalText: "Task C finished.")))
        #expect(h.state.session.tasks.map(\.phase) == [.aborted, .aborted, .completed])
        #expect(h.reducer.dispatchedTurnTasks.isEmpty)
        // The live board (the status source, issue #36 item 2) shows no
        // stale running or queued task.
        #expect(!h.state.session.tasks.contains { $0.phase == .created || $0.phase == .running })
        #expect(h.violations.isEmpty)
    }

    @Test func staleFIFOEntryForADeadTaskIsSkippedAtPop() {
        // Defense in depth (issue #36 review B1): even when a stale entry
        // survives (a lost turnStarted, or a task ended by the attach
        // mid-turn fallback), the pop skips it instead of attributing the
        // next turn to a dead task.
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .ui(.composerSubmitted(text: "run task A")))
        // A turn whose start was never seen ends mid-attach: the fallback
        // completes A, but A's FIFO entry is still queued.
        h.step(ts(200), .worker(.turnEnded(turnID: TurnID("tLost"), finalText: "A done.")))
        #expect(h.state.session.tasks.map(\.phase) == [.completed])
        #expect(h.reducer.dispatchedTurnTasks.map(\.taskID) == [TaskID("task-1")])

        // Task B is dispatched; its turn pops past A's dead entry.
        h.step(ts(300), .ui(.composerSubmitted(text: "run task B")))
        h.step(ts(400), .worker(.turnStarted(turnID: TurnID("tB"), wokenBy: .userTurn(turnID: TurnID("turn-2")))))
        #expect(h.state.session.tasks.map(\.phase) == [.completed, .running])
        h.step(ts(500), .worker(.turnEnded(turnID: TurnID("tB"), finalText: "B done.")))
        #expect(h.state.session.tasks.map(\.phase) == [.completed, .completed])
        #expect(h.reducer.dispatchedTurnTasks.isEmpty)
        #expect(h.violations.isEmpty)
    }

    @Test func externalUserTurnWithEmptyFIFOTouchesNoTask() {
        // Issue #36 review B2: with no dispatch pending (an external client
        // prompted the daemon), a user-woken turn promotes no task AND
        // completes no task — the empty-FIFO fallbacks are symmetric.
        var h = ReducerHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .ui(.composerSubmitted(text: "run A")))
        h.step(ts(200), .worker(.turnStarted(turnID: TurnID("tA"), wokenBy: .userTurn(turnID: TurnID("turn-1")))))
        h.step(ts(300), .worker(.turnEnded(turnID: TurnID("tA"), finalText: "A done.")))
        #expect(h.state.session.tasks.map(\.phase) == [.completed])
        #expect(h.reducer.dispatchedTurnTasks.isEmpty)

        h.step(ts(400), .worker(.turnStarted(turnID: TurnID("tExt"), wokenBy: .userTurn(turnID: TurnID("ext-1")))))
        #expect(h.state.session.tasks.map(\.phase) == [.completed])
        h.step(ts(500), .worker(.turnEnded(turnID: TurnID("tExt"), finalText: "External work done.")))
        #expect(h.state.session.tasks.map(\.phase) == [.completed])
        #expect(h.state.session.worker == .idle)
        #expect(h.violations.isEmpty)
    }

    @Test func cancelVoidsQueuedAnnouncementsAndAbortsQueuedTasks() {
        var h = ReducerHarness()
        runningTaskWithQueuedFollowUp(&h)
        // A pending announcement attributed to the running task.
        h.step(ts(3_000), .timer(.livenessBeat))
        #expect(h.state.voice?.speechQueue.announcements.count == 1)
        #expect(h.state.voice?.speechQueue.announcements.first?.taskID == TaskID("task-1"))

        // Stop: the running task AND the queued follow-up die (the daemon
        // queue was cleared), and the queued announcement is voided.
        h.step(ts(3_500), .ui(.stopPressed))
        #expect(h.state.session.worker == .aborting)
        #expect(h.state.voice?.speechQueue.announcements.first?.delivery == .notSpoken)
        h.step(ts(3_600), .worker(.turnEnded(turnID: TurnID("tA"), finalText: "")))
        #expect(h.state.session.tasks.map(\.phase) == [.aborted, .aborted])
        let granted = h.step(ts(30_000), .timer(.openFloorElapsed))
        #expect(speakEffects(in: granted).isEmpty)
        #expect(h.violations.isEmpty)
    }
}
