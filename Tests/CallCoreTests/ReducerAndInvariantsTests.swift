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
        #expect(sameCommands(daemonCommandPairs(in: rollover), [(TurnID("turn-1"), .prompt(text: "prepare the launch report"))]))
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
        #expect(sameCommands(daemonCommandPairs(in: settled), [(TurnID("turn-1"), .prompt(text: "summarize the weekly report"))]))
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
        #expect(sameCommands(daemonCommandPairs(in: settled), [(TurnID("turn-2"), .followUp(text: "also check the logs"))]))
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
        #expect(sameCommands(daemonCommandPairs(in: settled), [(TurnID("turn-2"), .steer(text: "focus on the API tests"))]))
        #expect(h.state.session.worker == .steerPending)
        #expect(h.state.session.queueSteer.pendingSteer == "focus on the API tests")
        #expect(h.violations.isEmpty)
    }

    @Test func updateTaskPromptsWhenIdle() {
        var h = ReducerHarness()
        startVoiceWithSpeech(&h)
        h.step(ts(200), .foreground(.toolCall(
            name: "update_task",
            argumentsJSON: #"{"instruction": "tidy the notes"}"#
        )))
        let settled = h.step(ts(1_400), .timer(.settleWindowElapsed))
        #expect(sameCommands(daemonCommandPairs(in: settled), [(TurnID("turn-1"), .prompt(text: "tidy the notes"))]))
        #expect(h.state.session.worker == .running)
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

    @Test func getStatusAndAskAboutResultNeverCommandTheWorker() {
        var h = ReducerHarness()
        startVoiceWithSpeech(&h)
        let status = h.step(ts(200), .foreground(.toolCall(name: "get_status", argumentsJSON: "{}")))
        #expect(daemonCommandPairs(in: status).isEmpty)
        #expect(h.state.voice?.heldDispatch == nil)
        #expect(scheduledTimers(in: status, kind: .settleWindow).isEmpty)
        #expect(userUtteranceRecords(in: status).first?.disposition == .foregroundAnswered)

        h.step(ts(300), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u2"), transcript: "did the build pass")))
        let asked = h.step(ts(400), .foreground(.toolCall(
            name: "ask_about_result",
            argumentsJSON: #"{"question": "did the build pass"}"#
        )))
        #expect(daemonCommandPairs(in: asked).isEmpty)
        #expect(userUtteranceRecords(in: asked).first?.disposition == .foregroundAnswered)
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
        #expect(sameCommands(daemonCommandPairs(in: effects), [(TurnID("turn-1"), .prompt(text: "Fix the login bug"))]))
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
        #expect(sameCommands(daemonCommandPairs(in: second), [(TurnID("turn-2"), .followUp(text: "also lint everything"))]))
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
        #expect(sameCommands(daemonCommandPairs(in: exited), [(TurnID("turn-1"), .prompt(text: "build the site"))]))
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
}

// MARK: - InvariantChecker I1-I15 (positive + negative per invariant)

private func makeAnnouncement(
    _ id: String,
    kind: UtteranceKind = .final,
    delivery: DeliveryState = .pending
) -> Announcement {
    Announcement(
        id: UtteranceID(id),
        kind: kind,
        text: "text",
        asOfSeq: 0,
        createdAt: .zero,
        delivery: delivery
    )
}

private func makeVoiceState(
    floor: Floor = .open,
    announcements: [Announcement] = [],
    held: HeldDispatch? = nil
) -> VoiceState {
    var voice = VoiceState(segmentID: SegmentID("seg-1"), floor: floor)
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

    // I1: no audio from a stale epoch plays after a flush.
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

    // I2: floor arbitration stays local.
    @Test func invariantI2LocalVADOwnership() {
        let event = CallEvent.audio(.speechOnset)
        #expect(violations(check(.init(), event, .init(), []), .i2).isEmpty)
        let bad = check(.init(), event, .init(), [], observation: TransitionObservation(localVADOwned: false))
        #expect(violations(bad, .i2).count == 1)
    }

    // I3: confirmed barge-in during agent speech must flush + truncate within budget.
    @Test func invariantI3BargeInFlushAndTruncate() {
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
            flushLatencyMilliseconds: 50
        ))
        #expect(violations(good, .i3).isEmpty)
        let missingTruncate = check(previous, event, .init(), [.flushPlayback(utteranceID: UtteranceID("utt-1"))])
        #expect(violations(missingTruncate, .i3).count == 1)
        let tooSlow = check(previous, event, .init(), flushAndTruncate, observation: TransitionObservation(
            flushLatencyMilliseconds: 150
        ))
        #expect(violations(tooSlow, .i3).count == 1)
        // While the user (not the agent) holds the floor, no flush is required.
        let userFloor = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(floor: .user)
        )
        #expect(violations(check(userFloor, event, .init(), []), .i3).isEmpty)
    }

    // I4: truncate timestamp matches actually played audio.
    @Test func invariantI4TruncateMatchesPlayedAudio() {
        let event = CallEvent.audio(.bargeInConfirmed)
        #expect(violations(check(.init(), event, .init(), [], observation: TransitionObservation(
            truncateReportedMilliseconds: 250,
            actualPlayedMilliseconds: 250
        )), .i4).isEmpty)
        let bad = check(.init(), event, .init(), [], observation: TransitionObservation(
            truncateReportedMilliseconds: 300,
            actualPlayedMilliseconds: 250
        ))
        #expect(violations(bad, .i4).count == 1)
    }

    // I5: VoiceState existence matches Mode; single .speak per step.
    @Test func invariantI5VoiceStateMatchesMode() {
        let consistent = makeCallState(mode: .voice(segmentID: SegmentID("seg-1")), voice: makeVoiceState())
        #expect(violations(check(.init(), .worker(.connected), consistent, []), .i5).isEmpty)
        #expect(violations(check(.init(), .worker(.connected), .init(), []), .i5).isEmpty)

        var voiceModeNil = CallState()
        voiceModeNil.session.mode = .voice(segmentID: SegmentID("seg-1"))
        #expect(violations(check(.init(), .worker(.connected), voiceModeNil, []), .i5).count == 1)

        let textWithVoice = makeCallState(mode: .text, voice: makeVoiceState())
        #expect(violations(check(.init(), .worker(.connected), textWithVoice, []), .i5).count == 1)

        let doubleSpeak: [CallEffect] = [
            .setPlaybackEpoch(utteranceID: UtteranceID("utt-1")),
            .speak(utteranceID: UtteranceID("utt-1"), text: "one", kind: .smallTalk),
            .setPlaybackEpoch(utteranceID: UtteranceID("utt-2")),
            .speak(utteranceID: UtteranceID("utt-2"), text: "two", kind: .smallTalk),
        ]
        #expect(violations(check(.init(), .timer(.openFloorElapsed), .init(), doubleSpeak), .i5).count == 1)
    }

    // I6: speech onset inside the settle window voids the held dispatch.
    @Test func invariantI6SpeechOnsetVoidsHeldDispatch() {
        let held = HeldDispatch(
            request: .startTask(instruction: "do it", title: nil),
            turnID: TurnID("turn-1"),
            heldAt: .zero
        )
        let previous = makeCallState(mode: .voice(segmentID: SegmentID("seg-1")), voice: makeVoiceState(held: held))
        let voided = makeCallState(mode: .voice(segmentID: SegmentID("seg-1")), voice: makeVoiceState())
        let event = CallEvent.audio(.speechOnset)
        #expect(violations(check(previous, event, voided, [.cancelTimer(.settleWindow)]), .i6).isEmpty)

        let kept = check(previous, event, previous, [])
        #expect(violations(kept, .i6).count == 1)

        let dispatched = check(previous, event, voided, [
            .daemonCommand(turnID: TurnID("turn-1"), command: .prompt(text: "do it"))
        ])
        #expect(violations(dispatched, .i6).count == 1)
    }

    // I7: every daemon command carries a non-empty provenance turnID.
    @Test func invariantI7DaemonCommandProvenance() {
        let event = CallEvent.ui(.composerSubmitted(text: "hello"))
        let good = check(.init(), event, .init(), [
            .daemonCommand(turnID: TurnID("turn-1"), command: .prompt(text: "hello"))
        ])
        #expect(violations(good, .i7).isEmpty)
        let bad = check(.init(), event, .init(), [
            .daemonCommand(turnID: TurnID(""), command: .prompt(text: "hello"))
        ])
        #expect(violations(bad, .i7).count == 1)
    }

    // I8: the speech queue never holds duplicate utteranceIDs.
    @Test func invariantI8DuplicateUtteranceIDs() {
        let event = CallEvent.worker(.queueDepth(depth: 1))
        let unique = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(announcements: [makeAnnouncement("utt-1"), makeAnnouncement("utt-2")])
        )
        #expect(violations(check(.init(), event, unique, []), .i8).isEmpty)
        let duplicated = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(announcements: [makeAnnouncement("utt-1"), makeAnnouncement("utt-1")])
        )
        #expect(violations(check(.init(), event, duplicated, []), .i8).count == 1)
    }

    // I9: tool acknowledgements stay inside the 100 ms budget.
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

    // I10: delivered only via playbackDrained.
    @Test func invariantI10DeliveredOnlyOnPlaybackDrained() {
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
            .i10
        ).isEmpty)
        #expect(violations(check(previous, .timer(.openFloorElapsed), next, []), .i10).count == 1)
    }

    // I11: every .speak carries a matching .setPlaybackEpoch.
    @Test func invariantI11SpeakPairedWithEpoch() {
        let event = CallEvent.timer(.openFloorElapsed)
        let paired: [CallEffect] = [
            .setPlaybackEpoch(utteranceID: UtteranceID("utt-1")),
            .speak(utteranceID: UtteranceID("utt-1"), text: "hi", kind: .smallTalk),
        ]
        #expect(violations(check(.init(), event, .init(), paired), .i11).isEmpty)
        let unpaired: [CallEffect] = [
            .speak(utteranceID: UtteranceID("utt-1"), text: "hi", kind: .smallTalk),
        ]
        #expect(violations(check(.init(), event, .init(), unpaired), .i11).count == 1)
    }

    // I12: typed composer input never emits foreground voice effects.
    @Test func invariantI12TypedInputNeverTouchesForeground() {
        let event = CallEvent.ui(.composerSubmitted(text: "hello"))
        let good = check(.init(), event, .init(), [
            .daemonCommand(turnID: TurnID("turn-1"), command: .prompt(text: "hello"))
        ])
        #expect(violations(good, .i12).isEmpty)
        let bad = check(.init(), event, .init(), [
            .setPlaybackEpoch(utteranceID: UtteranceID("utt-1")),
            .speak(utteranceID: UtteranceID("utt-1"), text: "hello", kind: .smallTalk),
        ])
        #expect(violations(bad, .i12).count == 1)
    }

    // I13: exiting Voice Mode never aborts the worker.
    @Test func invariantI13ExitNeverAbortsWorker() {
        let event = CallEvent.ui(.textModeRequested)
        let clean = check(.init(), event, .init(), [.foregroundStop, .stopCapture])
        #expect(violations(clean, .i13).isEmpty)
        let bad = check(.init(), event, .init(), [
            .daemonCommand(turnID: TurnID("turn-1"), command: .abort)
        ])
        #expect(violations(bad, .i13).count == 1)
    }

    // I14: exiting with a held dispatch flushes it, never drops it.
    @Test func invariantI14ExitFlushesHeldDispatch() {
        let held = HeldDispatch(
            request: .startTask(instruction: "do it", title: nil),
            turnID: TurnID("turn-1"),
            heldAt: .zero
        )
        let previous = makeCallState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            voice: makeVoiceState(held: held)
        )
        let event = CallEvent.ui(.textModeRequested)
        let flushed = check(previous, event, .init(), [
            .daemonCommand(turnID: TurnID("turn-1"), command: .prompt(text: "do it"))
        ])
        #expect(violations(flushed, .i14).isEmpty)
        let dropped = check(previous, event, .init(), [.foregroundStop])
        #expect(violations(dropped, .i14).count == 1)
    }

    // I15: every user utterance sidecar record has a disposition and non-empty ids.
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
