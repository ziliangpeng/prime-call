import Testing
@testable import CallCore

// MARK: - Test helpers

private func ts(_ ms: Int64) -> Timestamp {
    Timestamp(millisecondsSinceEpoch: ms)
}

/// Steps a fresh `CallState` + `CallReducer` through events, collecting the
/// effects of each step and running `InvariantChecker` after every transition
/// (same shape as `TerminalEventRecoveryTests.RecoveryHarness`, which is
/// private to its file).
private struct PTTHarness {
    var state = CallState()
    var reducer = CallReducer(sessionID: SessionID("session-alpha"))
    private(set) var violations: [InvariantViolation] = []

    @discardableResult
    mutating func step(_ at: Timestamp, _ event: CallEvent) -> [CallEffect] {
        let previous = state
        let timestamped = TimestampedEvent(at: at, event: event)
        let (nextState, nextReducer, effects) = CallReducer.reduce(
            state: state,
            reducer: reducer,
            event: timestamped
        )
        state = nextState
        reducer = nextReducer
        violations.append(contentsOf: InvariantChecker.check(
            previous: previous,
            event: timestamped,
            next: nextState,
            effects: effects
        ))
        return effects
    }

    @discardableResult
    mutating func enterVoice(at: Timestamp) -> [CallEffect] {
        step(at, .ui(.voiceModeRequested))
        return step(at, .foreground(.connected(providerID: "fake-voice")))
    }
}

private func voiceEnvelope(_ transcript: String, instruction: String? = nil) -> String? {
    CallPrompts.voiceEnvelope(origin: .voice, transcript: transcript, autonomy: .askBeforeWrite, instruction: instruction)
}

private func cancelledTimers(in effects: [CallEffect]) -> [TimerKind] {
    effects.compactMap { eff in
        if case .cancelTimer(let kind) = eff { return kind }
        return nil
    }
}

private func truncates(in effects: [CallEffect]) -> [UtteranceID] {
    effects.compactMap { eff in
        if case .truncate(let utteranceID) = eff { return utteranceID }
        return nil
    }
}

private func flushes(in effects: [CallEffect]) -> [UtteranceID] {
    effects.compactMap { eff in
        if case .flushPlayback(let utteranceID) = eff { return utteranceID }
        return nil
    }
}

private func containsCancelForegroundTurn(_ effects: [CallEffect]) -> Bool {
    effects.contains { eff in
        if case .cancelForegroundTurn = eff { return true }
        return false
    }
}

private func speakEffects(in effects: [CallEffect]) -> [(utteranceID: UtteranceID, text: String, kind: UtteranceKind)] {
    effects.compactMap { eff in
        if case .speak(let utteranceID, let text, let kind) = eff { return (utteranceID, text, kind) }
        return nil
    }
}

private func plainDaemonCommands(in effects: [CallEffect]) -> [DaemonCommand] {
    effects.compactMap { eff in
        if case .daemonCommand(_, let command) = eff { return command }
        return nil
    }
}

// MARK: - Push-to-talk reducer events (issue #34 A2)

/// Press/release as first-class UI events, with "press always cancels"
/// decided from the Floor (issue #34): `.thinking` turns, playing or draining
/// audio, AND the silent digest/TTS phase of a granted announcement are all
/// interrupted; a stale reply never plays; the release reopens the Floor.
@Suite struct PushToTalkReducerTests {

    // MARK: Press during .thinking (the PR-A checklist line)

    @Test func pressDuringThinkingCancelsTurnTruncatesReplyAndTakesFloor() {
        var h = PTTHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "hello")))
        #expect(h.state.voice?.floor == .thinking)

        let effects = h.step(ts(300), .ui(.pushToTalkPressed(interruptPlayedMilliseconds: nil)))
        // The in-flight turn is cancelled outright and its reply truncated —
        // the old turn's answer must never play over the user.
        #expect(containsCancelForegroundTurn(effects))
        #expect(truncates(in: effects) == [UtteranceID("utt-u1")])
        #expect(cancelledTimers(in: effects).contains(.floorStuck))
        #expect(h.state.voice?.floor == .user)
        #expect(h.reducer.activeTurnUtteranceID == nil, "the turn is no longer armed")
        #expect(h.reducer.truncatedUtteranceIDs.contains(UtteranceID("utt-u1")))
        #expect(h.violations.isEmpty)
    }

    @Test func lateReplyOfAPressedTurnIsRejectedAndNeverPlays() {
        var h = PTTHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "hello")))
        h.step(ts(300), .ui(.pushToTalkPressed(interruptPlayedMilliseconds: nil)))
        #expect(h.state.voice?.floor == .user)

        // The cancelled turn's reply arrives late: rejected with a truncate,
        // no epoch opened, the floor stays the user's.
        let late = h.step(ts(500), .foreground(.agentSpeechStarted(utteranceID: UtteranceID("utt-u1"), kind: .smallTalk)))
        #expect(truncates(in: late) == [UtteranceID("utt-u1")])
        #expect(flushes(in: late) == [UtteranceID("utt-u1")])
        #expect(h.state.voice?.floor == .user)
        #expect(h.reducer.audioStartedUtteranceID == nil, "no audio started for the stale reply")
        // And a late turnFinished for the pressed turn is a no-op (the press
        // already cleared the armed turn id).
        h.step(ts(600), .foreground(.turnFinished(utteranceID: UtteranceID("utt-u1"), spoke: false)))
        #expect(h.state.voice?.floor == .user)
        #expect(h.violations.isEmpty)
    }

    @Test func pressDuringThinkingWithoutTurnIDStillCancelsTheProviderTurn() {
        var h = PTTHarness()
        h.enterVoice(at: ts(0))
        // Hands-free: speech ended, the provider turn (STT) is still in
        // flight — `.thinking` without a known turn id (no userSpeechFinal
        // yet). The cancel effect must still fire: the provider knows its
        // own turn.
        h.step(ts(100), .audio(.speechOnset))
        h.step(ts(200), .audio(.speechEnded))
        #expect(h.state.voice?.floor == .thinking)
        let effects = h.step(ts(300), .ui(.pushToTalkPressed(interruptPlayedMilliseconds: nil)))
        #expect(containsCancelForegroundTurn(effects))
        #expect(truncates(in: effects).isEmpty, "no utterance id to truncate yet")
        #expect(h.state.voice?.floor == .user)
        #expect(cancelledTimers(in: effects).contains(.floorStuck))
        #expect(h.violations.isEmpty)
    }

    // MARK: Press during the silent announcement phase and during playback

    /// Grants one durable final announcement (the standard setup) WITHOUT any
    /// agent speech yet: the silent digest/TTS phase of `.agent`.
    private func grantSilentAnnouncement(_ h: inout PTTHarness) -> UtteranceID {
        h.step(ts(100), .ui(.composerSubmitted(text: "run the suite")))
        h.step(ts(200), .worker(.childSpawned(childID: ChildID("c1"), taskID: TaskID("task-1"))))
        h.step(ts(300), .worker(.childCompleted(childID: ChildID("c1"))))
        h.step(ts(400), .worker(.turnEnded(turnID: TurnID("t1"), finalText: "The build finished.")))
        h.step(ts(450), .timer(.quietWindowElapsed))
        h.step(ts(2_000), .timer(.openFloorElapsed))
        let uttID = h.reducer.activePlaybackUtteranceID
        #expect(uttID != nil)
        #expect(h.state.voice?.floor == .agent(utteranceID: uttID!, kind: .final))
        return uttID!
    }

    @Test func pressDuringSilentAnnouncementPhaseInterruptsTheGrant() {
        var h = PTTHarness()
        h.enterVoice(at: ts(0))
        let uttID = grantSilentAnnouncement(&h)

        // The press lands in the SILENT phase (no agentSpeechStarted, no
        // audio): the grant is interrupted exactly like a confirmed barge-in
        // (issue #34: decided from the Floor, not a controller projection).
        let effects = h.step(ts(2_100), .ui(.pushToTalkPressed(interruptPlayedMilliseconds: nil)))
        #expect(flushes(in: effects) == [uttID])
        #expect(truncates(in: effects) == [uttID])
        #expect(containsCancelForegroundTurn(effects))
        #expect(h.state.voice?.floor == .user)
        #expect(h.reducer.scheduler.inFlight == nil, "the grant is recovered")
        // The interrupted durable announcement is partial (re-offered later).
        let announcement = h.state.voice?.speechQueue.announcements.first { $0.id == uttID }
        #expect(announcement?.delivery == .partial)
        // Its stale agentSpeechStarted is rejected even from `.open`.
        let late = h.step(ts(2_200), .foreground(.agentSpeechStarted(utteranceID: uttID, kind: .final)))
        #expect(truncates(in: late) == [uttID])
        #expect(h.state.voice?.floor == .user)
        #expect(h.violations.isEmpty)
    }

    @Test func pressDuringPlayingAudioInterruptsPlaybackAndTakesFloor() {
        var h = PTTHarness()
        h.enterVoice(at: ts(0))
        let uttID = grantSilentAnnouncement(&h)
        // Audio started and is playing.
        h.step(ts(2_050), .foreground(.agentSpeechStarted(utteranceID: uttID, kind: .final)))
        #expect(h.state.voice?.floor == .agent(utteranceID: uttID, kind: .final))
        #expect(h.reducer.audioStartedUtteranceID == uttID)

        let effects = h.step(ts(2_600), .ui(.pushToTalkPressed(interruptPlayedMilliseconds: nil)))
        #expect(flushes(in: effects) == [uttID])
        #expect(truncates(in: effects) == [uttID])
        #expect(h.state.voice?.floor == .user)
        #expect(h.reducer.audioStartedUtteranceID == nil)
        #expect(h.violations.isEmpty)
    }

    // MARK: No re-offer after an explicit press with >1 s played (issue #36)

    @Test func pressAfterMoreThanOneSecondOfAFinalNeverReoffers() {
        var h = PTTHarness()
        h.enterVoice(at: ts(0))
        let uttID = grantSilentAnnouncement(&h)
        h.step(ts(2_050), .foreground(.agentSpeechStarted(utteranceID: uttID, kind: .final)))
        #expect(h.reducer.audioStartedUtteranceID == uttID)

        // 1.5 s of the final actually played, then an explicit press: the user
        // heard enough — the final is partial and NEVER re-offered.
        let effects = h.step(ts(4_000), .ui(.pushToTalkPressed(interruptPlayedMilliseconds: 1_500)))
        #expect(flushes(in: effects) == [uttID])
        #expect(truncates(in: effects) == [uttID])
        #expect(h.state.voice?.floor == .user)
        let announcement = h.state.voice?.speechQueue.announcements.first { $0.id == uttID }
        #expect(announcement?.delivery == .partial)

        // The floor reopens and stays open: no reminder is ever granted.
        h.step(ts(4_100), .ui(.pushToTalkReleased))
        let granted = h.step(ts(30_000), .timer(.openFloorElapsed))
        #expect(speakEffects(in: granted).isEmpty)
        #expect(h.state.voice?.floor == .open)
        #expect(h.state.voice?.speechQueue.announcements.first?.delivery == .partial)
        #expect(h.violations.isEmpty)
    }

    @Test func pressWithinOneSecondOfAFinalStillReoffersTheReminder() {
        var h = PTTHarness()
        h.enterVoice(at: ts(0))
        let uttID = grantSilentAnnouncement(&h)
        h.step(ts(2_050), .foreground(.agentSpeechStarted(utteranceID: uttID, kind: .final)))

        // 0.4 s played: too little to have heard the gist — the concise
        // reminder is re-offered once the floor reopens (A4).
        h.step(ts(2_500), .ui(.pushToTalkPressed(interruptPlayedMilliseconds: 400)))
        #expect(h.state.voice?.speechQueue.announcements.first?.delivery == .partial)
        h.step(ts(2_600), .ui(.pushToTalkReleased))
        let granted = h.step(ts(30_000), .timer(.openFloorElapsed))
        let speaks = speakEffects(in: granted)
        #expect(speaks.map(\.utteranceID) == [uttID])
        #expect(speaks.first?.text == "The build finished.")
        #expect(h.violations.isEmpty)
    }

    @Test func pressWithUnknownPlayedPositionStillReoffers() {
        // No live playback side (typed runs): the played position is unknown,
        // so the interrupt keeps the A4 re-offer behavior.
        var h = PTTHarness()
        h.enterVoice(at: ts(0))
        let uttID = grantSilentAnnouncement(&h)
        h.step(ts(2_050), .foreground(.agentSpeechStarted(utteranceID: uttID, kind: .final)))
        h.step(ts(4_000), .ui(.pushToTalkPressed(interruptPlayedMilliseconds: nil)))
        #expect(h.state.voice?.speechQueue.announcements.first?.delivery == .partial)
        h.step(ts(4_100), .ui(.pushToTalkReleased))
        let granted = h.step(ts(30_000), .timer(.openFloorElapsed))
        #expect(speakEffects(in: granted).map(\.utteranceID) == [uttID])
        #expect(h.violations.isEmpty)
    }

    @Test func reofferedReminderInterruptedLateIsNeverReofferedAgain() {
        var h = PTTHarness()
        h.enterVoice(at: ts(0))
        let uttID = grantSilentAnnouncement(&h)
        h.step(ts(2_050), .foreground(.agentSpeechStarted(utteranceID: uttID, kind: .final)))
        // First press: little played, reminder re-offered.
        h.step(ts(2_500), .ui(.pushToTalkPressed(interruptPlayedMilliseconds: 400)))
        h.step(ts(2_600), .ui(.pushToTalkReleased))
        let granted = h.step(ts(30_000), .timer(.openFloorElapsed))
        #expect(speakEffects(in: granted).map(\.utteranceID) == [uttID])
        // The reminder plays, then a second press lands after >1 s of it.
        h.step(ts(30_100), .foreground(.agentSpeechStarted(utteranceID: uttID, kind: .final)))
        h.step(ts(32_000), .ui(.pushToTalkPressed(interruptPlayedMilliseconds: 2_000)))
        #expect(h.state.voice?.speechQueue.announcements.first?.delivery == .partial)
        h.step(ts(32_100), .ui(.pushToTalkReleased))
        let regranted = h.step(ts(60_000), .timer(.openFloorElapsed))
        #expect(speakEffects(in: regranted).isEmpty)
        #expect(h.violations.isEmpty)
    }

    // MARK: Press from every other Floor state

    @Test func pressAlwaysCancelsTheProviderTurnFromEveryFloorState() {
        // From `.open` and `.user` there is nothing of the agent's in flight
        // from the Floor's view, but the cancel effect still stops any
        // provider-side turn the reducer has not seen yet (for example STT of
        // the previous hold).
        var h = PTTHarness()
        h.enterVoice(at: ts(0))
        var effects = h.step(ts(100), .ui(.pushToTalkPressed(interruptPlayedMilliseconds: nil)))
        #expect(containsCancelForegroundTurn(effects))
        #expect(truncates(in: effects).isEmpty)
        #expect(h.state.voice?.floor == .user)
        // A second press from another source while already holding: no-op
        // beyond the (harmless) cancel effect.
        effects = h.step(ts(150), .ui(.pushToTalkPressed(interruptPlayedMilliseconds: nil)))
        #expect(containsCancelForegroundTurn(effects))
        #expect(h.state.voice?.floor == .user)
        #expect(h.violations.isEmpty)
    }

    @Test func pressVoidsAHeldDispatchInsideTheSettleWindow() {
        var h = PTTHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "run tests")))
        h.step(ts(150), .foreground(.toolCall(name: "start_task", argumentsJSON: #"{"instruction":"run tests"}"#)))
        #expect(h.state.voice?.heldDispatch != nil)

        // A press inside the 1.2 s settle window is the user talking again:
        // the held dispatch is voided, never dispatched (I10).
        let effects = h.step(ts(300), .ui(.pushToTalkPressed(interruptPlayedMilliseconds: nil)))
        #expect(h.state.voice?.heldDispatch == nil)
        #expect(cancelledTimers(in: effects).contains(.settleWindow))
        #expect(plainDaemonCommands(in: effects).isEmpty)
        #expect(h.state.voice?.floor == .user)
        #expect(h.violations.isEmpty)
    }

    // MARK: Release

    @Test func releaseReopensTheUserFloorAndReschedulesAnnouncements() {
        var h = PTTHarness()
        h.enterVoice(at: ts(0))
        // A queued announcement exists (interrupted by the press, re-offered
        // as partial): the release must re-arm the open-floor pacing for it.
        let uttID = grantSilentAnnouncement(&h)
        h.step(ts(2_100), .ui(.pushToTalkPressed(interruptPlayedMilliseconds: nil)))
        #expect(h.state.voice?.floor == .user)
        _ = uttID

        let effects = h.step(ts(2_600), .ui(.pushToTalkReleased))
        #expect(h.state.voice?.floor == .open)
        // With a queued announcement waiting, the open-floor pacing is
        // re-armed.
        #expect(effects.contains { eff in
            if case .scheduleTimer(let request) = eff { return request.kind == .openFloor }
            return false
        })

        // The submitted hold's transcript then re-takes the floor as
        // `.thinking` and arms the backstop for that turn (issue #34).
        let turnEffects = h.step(ts(600), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u2"), transcript: "hello again")))
        _ = turnEffects
        #expect(h.state.voice?.floor == .thinking)
        #expect(h.reducer.activeTurnUtteranceID == UtteranceID("utt-u2"))
        #expect(h.violations.isEmpty)
    }

    @Test func releaseOutsideAUserHoldIsANoOp() {
        var h = PTTHarness()
        h.enterVoice(at: ts(0))
        // A stray release (the press was ignored outside Voice Mode, or the
        // hold already ended): nothing changes.
        let effects = h.step(ts(100), .ui(.pushToTalkReleased))
        #expect(h.state.voice?.floor == .open)
        #expect(effects.isEmpty)
        #expect(h.violations.isEmpty)
    }

    @Test func releaseWithoutOpenFloorSchedulesNothingWhenQueueIsEmpty() {
        var h = PTTHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .ui(.pushToTalkPressed(interruptPlayedMilliseconds: nil)))
        let effects = h.step(ts(500), .ui(.pushToTalkReleased))
        #expect(h.state.voice?.floor == .open)
        #expect(!effects.contains { eff in
            if case .scheduleTimer = eff { return true }
            return false
        })
        #expect(h.violations.isEmpty)
    }

    // MARK: Press/release are ignored outside Voice Mode

    @Test func pressAndReleaseAreNoOpsOutsideVoiceMode() {
        var h = PTTHarness()
        let press = h.step(ts(0), .ui(.pushToTalkPressed(interruptPlayedMilliseconds: nil)))
        #expect(press.isEmpty)
        #expect(h.state.voice == nil)
        h.enterVoice(at: ts(100))
        h.step(ts(200), .ui(.textModeRequested))
        let released = h.step(ts(300), .ui(.pushToTalkReleased))
        #expect(released.isEmpty)
        #expect(h.state.voice == nil)
        #expect(h.violations.isEmpty)
    }

    // MARK: playbackOverflowed never counts as full delivery (issue #34)

    @Test func playbackOverflowedRecoversTheAnnouncementAsInterruptedNotDelivered() {
        var h = PTTHarness()
        h.enterVoice(at: ts(0))
        let uttID = grantSilentAnnouncement(&h)
        h.step(ts(2_050), .foreground(.agentSpeechStarted(utteranceID: uttID, kind: .final)))
        h.step(ts(2_100), .foreground(.agentSpeechEnded(utteranceID: uttID)))
        #expect(h.state.voice?.floor == .draining)

        // The playback FIFO overflowed and dropped the tail: the reducer
        // recovers the announcement like an interrupted one — the durable
        // item is re-offered (partial), never marked delivered — and the
        // Floor reopens.
        h.step(ts(3_000), .audio(.playbackOverflowed(utteranceID: uttID)))
        #expect(h.state.voice?.floor == .open)
        let announcement = h.state.voice?.speechQueue.announcements.first { $0.id == uttID }
        #expect(announcement?.delivery == .partial, "an overflowed playback is not a delivery")
        #expect(h.reducer.scheduler.inFlight == nil)
        #expect(h.violations.isEmpty)
    }
}


// MARK: - Settle window in push-to-talk (issue #35)

private func scheduledTimers(in effects: [CallEffect], kind: TimerKind) -> [TimerRequest] {
    effects.compactMap { eff in
        if case .scheduleTimer(let request) = eff, request.kind == kind { return request }
        return nil
    }
}

/// Push-to-talk ends the turn explicitly at key release, so the settle window
/// runs at zero (issue #35): the held dispatch's timer fires at the hold
/// instant and dispatches at once. Hands-free keeps 1.2 s (covered by
/// `ReducerAndInvariantsTests`).
@Suite struct PushToTalkSettleWindowTests {

    @Test func zeroWindowSchedulesAtHoldTimeAndDispatchesImmediately() {
        var h = PTTHarness()
        h.reducer.settleWindowMilliseconds = 0
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "run tests")))
        let held = h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "run tests"}"#
        )))
        #expect(h.state.voice?.heldDispatch != nil)
        // The timer fires AT the hold time (a zero window), not 1.2 s later.
        #expect(scheduledTimers(in: held, kind: .settleWindow).first?.fireAt == ts(200))

        // The elapsed event at the very same instant dispatches at once.
        let dispatched = h.step(ts(200), .timer(.settleWindowElapsed))
        #expect(plainDaemonCommands(in: dispatched) == [.prompt(text: "run tests", envelope: voiceEnvelope("run tests"))])
        #expect(h.state.voice?.heldDispatch == nil)
        #expect(h.violations.isEmpty)
    }

    @Test func handsFreeWindowKeepsTheFullDelay() {
        var h = PTTHarness()
        h.reducer.settleWindowMilliseconds = CallReducer.defaultSettleWindowMilliseconds
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "run tests")))
        h.step(ts(200), .foreground(.toolCall(
            name: "start_task",
            argumentsJSON: #"{"instruction": "run tests"}"#
        )))
        // Nothing dispatches before the window elapsed.
        let early = h.step(ts(1_000), .timer(.settleWindowElapsed))
        #expect(plainDaemonCommands(in: early).isEmpty)
        let onTime = h.step(ts(1_400), .timer(.settleWindowElapsed))
        #expect(plainDaemonCommands(in: onTime).count == 1)
    }
}
