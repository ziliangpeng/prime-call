import Testing
@testable import CallCore

// MARK: - Test helpers

private func ts(_ ms: Int64) -> Timestamp {
    Timestamp(millisecondsSinceEpoch: ms)
}

/// Steps a fresh `CallState` + `CallReducer` through events, collecting the
/// effects of each step and running `InvariantChecker` after every transition
/// (same shape as `ReducerAndInvariantsTests.ReducerHarness`, which is private
/// to its file).
private struct RecoveryHarness {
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

private func speakEffects(in effects: [CallEffect]) -> [(utteranceID: UtteranceID, kind: UtteranceKind)] {
    effects.compactMap { eff in
        if case .speak(let utteranceID, _, let kind) = eff { return (utteranceID, kind) }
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

private func epochOpens(in effects: [CallEffect]) -> [UtteranceID] {
    effects.compactMap { eff in
        if case .setPlaybackEpoch(let utteranceID) = eff { return utteranceID }
        return nil
    }
}

/// Enqueues one durable final announcement for a finished worker turn and
/// grants it at `grantAt` (the standard announcement setup).
private func grantFinalAnnouncement(
    _ h: inout RecoveryHarness,
    enqueuedAt: Int64 = 400,
    grantAt: Int64 = 1_200
) -> [CallEffect] {
    h.step(ts(100), .ui(.composerSubmitted(text: "run the suite")))
    h.step(ts(200), .worker(.childSpawned(childID: ChildID("c1"), taskID: TaskID("task-1"))))
    h.step(ts(300), .worker(.childCompleted(childID: ChildID("c1"))))
    h.step(ts(enqueuedAt), .worker(.turnEnded(turnID: TurnID("t1"), finalText: "The build finished.")))
    h.step(ts(enqueuedAt + 50), .timer(.quietWindowElapsed))
    return h.step(ts(grantAt), .timer(.openFloorElapsed))
}

// MARK: - turnFinished: every silent/failed turn reopens the Floor (issue #34)

/// One reducer test per failure mode (issue #34): a turn that ends without
/// agent speech — STT error, empty STT text, chat error, tool-loop error, a
/// truncated reply — leaves the Floor `.open` at once, without waiting for
/// the watchdog.
@Suite struct TurnFinishedRecoveryTests {

    @Test func sttErrorTurnFinishedReopensFloorWithoutWatchdog() {
        var h = RecoveryHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "hello")))
        #expect(h.state.voice?.floor == .thinking)

        // The STT exchange failed (the provider also emits .error before the
        // turnFinished; the reducer must not need it).
        h.step(ts(150), .foreground(.error(message: "stt HTTP 500: gateway")))
        let finished = h.step(ts(200), .foreground(.turnFinished(utteranceID: UtteranceID("utt-u1"), spoke: false)))
        #expect(h.state.voice?.floor == .open)
        #expect(cancelledTimers(in: finished).contains(.floorStuck))
        #expect(h.reducer.activeTurnUtteranceID == nil)
        #expect(h.violations.isEmpty)
    }

    @Test func emptySTTTextTurnFinishedReopensFloorWithoutWatchdog() {
        var h = RecoveryHarness()
        h.enterVoice(at: ts(0))
        // Every noise-triggered utterance: STT answered an empty transcript,
        // which the provider treats as a parse failure and throws.
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "hello")))
        h.step(ts(150), .foreground(.error(message: #"malformed stt response: no "text" field"#)))
        h.step(ts(200), .foreground(.turnFinished(utteranceID: UtteranceID("utt-u1"), spoke: false)))
        #expect(h.state.voice?.floor == .open)
        #expect(h.violations.isEmpty)
    }

    @Test func chatErrorTurnFinishedReopensFloorWithoutWatchdog() {
        var h = RecoveryHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "hello")))
        h.step(ts(150), .foreground(.error(message: "chat HTTP 500: overloaded")))
        h.step(ts(200), .foreground(.turnFinished(utteranceID: UtteranceID("utt-u1"), spoke: false)))
        #expect(h.state.voice?.floor == .open)
        #expect(h.violations.isEmpty)
    }

    @Test func toolLoopErrorTurnFinishedReopensFloorWithoutWatchdog() {
        var h = RecoveryHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "run tests")))
        // The model kept calling tools; the provider gave up and threw.
        h.step(ts(150), .foreground(.toolCall(name: "start_task", argumentsJSON: #"{"instruction": "run tests"}"#)))
        h.step(ts(200), .foreground(.error(message: "tool loop exceeded 3 rounds")))
        h.step(ts(250), .foreground(.turnFinished(utteranceID: UtteranceID("utt-u1"), spoke: false)))
        #expect(h.state.voice?.floor == .open)
        #expect(h.violations.isEmpty)
    }

    @Test func truncatedReplyTurnFinishedReopensFloorWithoutWatchdog() {
        var h = RecoveryHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "hello")))
        // The reply was truncated before any speech was emitted; the turn
        // ends silent.
        h.step(ts(150), .foreground(.turnFinished(utteranceID: UtteranceID("utt-u1"), spoke: false)))
        #expect(h.state.voice?.floor == .open)
        #expect(h.violations.isEmpty)
    }

    @Test func turnFinishedWithSpokeTrueLeavesAgentFloorAlone() {
        var h = RecoveryHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "hello")))
        h.step(ts(150), .foreground(.agentSpeechStarted(utteranceID: UtteranceID("utt-u1"), kind: .smallTalk)))
        h.step(ts(200), .foreground(.agentSpeechEnded(utteranceID: UtteranceID("utt-u1"))))
        #expect(h.state.voice?.floor == .draining)

        // The turn completed with speech: playbackDrained owns the exit, the
        // terminal event must not yank the Floor open mid-playback.
        h.step(ts(250), .foreground(.turnFinished(utteranceID: UtteranceID("utt-u1"), spoke: true)))
        #expect(h.state.voice?.floor == .draining)
        h.step(ts(300), .audio(.playbackDrained(utteranceID: UtteranceID("utt-u1"))))
        #expect(h.state.voice?.floor == .open)
        #expect(h.violations.isEmpty)
    }

    @Test func lateTurnFinishedFromOlderTurnNeverReopensFloorForNewerTurn() {
        var h = RecoveryHarness()
        h.enterVoice(at: ts(0))
        // Turn A starts, then the user barges in with turn B before A's
        // provider exchange finished.
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-a"), transcript: "first")))
        h.step(ts(200), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-b"), transcript: "second")))
        #expect(h.state.voice?.floor == .thinking)
        #expect(h.reducer.activeTurnUtteranceID == UtteranceID("utt-b"))

        // A's late terminal event must not act: the Floor stays with B's turn.
        let stale = h.step(ts(250), .foreground(.turnFinished(utteranceID: UtteranceID("utt-a"), spoke: false)))
        #expect(h.state.voice?.floor == .thinking)
        #expect(speakEffects(in: stale).isEmpty)

        // B's terminal event reopens it.
        h.step(ts(300), .foreground(.turnFinished(utteranceID: UtteranceID("utt-b"), spoke: false)))
        #expect(h.state.voice?.floor == .open)
        #expect(h.reducer.activeTurnUtteranceID == nil)
        #expect(h.violations.isEmpty)
    }

    @Test func thinkingArmsAndAudioStartCancelsFloorStuckWatchdog() {
        var h = RecoveryHarness()
        h.enterVoice(at: ts(0))
        let final = h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "hello")))
        // Arming the backstop accompanies every .thinking entry.
        let armed = scheduledTimers(in: final, kind: .floorStuck)
        #expect(armed.count == 1)
        #expect(armed.first?.utteranceID == UtteranceID("utt-u1"))
        #expect(armed.first?.fireAt == ts(100 + CallReducer.floorStuckMilliseconds))

        let started = h.step(ts(150), .foreground(.agentSpeechStarted(utteranceID: UtteranceID("utt-u1"), kind: .smallTalk)))
        #expect(cancelledTimers(in: started).contains(.floorStuck))
        #expect(h.violations.isEmpty)
    }
}

// MARK: - speakFailed (issue #34)

@Suite struct SpeakFailedRecoveryTests {

    @Test func speakFailedClearsGrantRequeuesDurableFinalAndReopensFloor() {
        var h = RecoveryHarness()
        h.enterVoice(at: ts(0))
        let granted = grantFinalAnnouncement(&h)
        let grantID = UtteranceID("utt-1")
        #expect(speakEffects(in: granted).map(\.utteranceID) == [grantID])
        #expect(h.state.voice?.floor == .agent(utteranceID: grantID, kind: .final))
        #expect(h.reducer.scheduler.inFlight == grantID)

        // The provider's speak threw (digester/TTS failure).
        let failed = h.step(ts(1_300), .foreground(.speakFailed(utteranceID: grantID)))
        #expect(h.reducer.scheduler.inFlight == nil)
        #expect(h.state.voice?.speechQueue.announcements.count == 1)
        #expect(h.state.voice?.speechQueue.announcements.first?.delivery == .pending,
                "the durable final is re-queued for another attempt")
        #expect(h.state.voice?.floor == .open)
        #expect(scheduledTimers(in: failed, kind: .openFloor).count == 1)
        #expect(h.violations.isEmpty)
    }

    @Test func speakFailedAfterTwoRetriesMarksDurableNotSpokenAndKeepsAuditRecord() {
        var h = RecoveryHarness()
        h.enterVoice(at: ts(0))
        _ = grantFinalAnnouncement(&h, grantAt: 1_200)
        let grantID = UtteranceID("utt-1")

        // Attempt 1 fails -> requeued; grant again; attempt 2 fails ->
        // requeued; grant again; attempt 3 fails -> notSpoken (1 + 2 retries).
        h.step(ts(1_300), .foreground(.speakFailed(utteranceID: grantID)))
        let regrant1 = h.step(ts(2_200), .timer(.openFloorElapsed))
        #expect(speakEffects(in: regrant1).map(\.utteranceID) == [grantID])
        h.step(ts(2_300), .foreground(.speakFailed(utteranceID: grantID)))
        let regrant2 = h.step(ts(3_200), .timer(.openFloorElapsed))
        #expect(speakEffects(in: regrant2).map(\.utteranceID) == [grantID])
        h.step(ts(3_300), .foreground(.speakFailed(utteranceID: grantID)))

        let queue = h.state.voice?.speechQueue.announcements ?? []
        #expect(queue.count == 1)
        #expect(queue.first?.delivery == .notSpoken)
        #expect(h.reducer.scheduler.inFlight == nil)

        // The next announcement is still spoken (no permanent mute).
        h.step(ts(3_400), .worker(.childSpawned(childID: ChildID("c2"), taskID: TaskID("task-1"))))
        h.step(ts(3_500), .worker(.childCompleted(childID: ChildID("c2"))))
        h.step(ts(3_600), .worker(.turnEnded(turnID: TurnID("t2"), finalText: "The lint finished.")))
        let regranted = h.step(ts(9_000), .timer(.openFloorElapsed))
        #expect(speakEffects(in: regranted).count == 1)
        #expect(speakEffects(in: regranted).first?.utteranceID == UtteranceID("utt-2"))
        #expect(h.violations.isEmpty)
    }

    @Test func speakFailedForUnknownUtteranceIsANoOp() {
        var h = RecoveryHarness()
        h.enterVoice(at: ts(0))
        let effects = h.step(ts(100), .foreground(.speakFailed(utteranceID: UtteranceID("utt-unknown"))))
        #expect(h.state.voice?.floor == .open)
        #expect(speakEffects(in: effects).isEmpty)
        #expect(truncates(in: effects).isEmpty)
        #expect(h.violations.isEmpty)
    }
}

// MARK: - floorStuck watchdog (issue #34)

@Suite struct FloorStuckWatchdogTests {

    @Test func watchdogRecoversThinkingTurnByTruncatingItAndOpeningFloor() {
        var h = RecoveryHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "hello")))
        #expect(h.state.voice?.floor == .thinking)

        // No terminal event ever arrives; the backstop fires.
        let fired = h.step(
            ts(100 + CallReducer.floorStuckMilliseconds),
            .timer(.floorStuckElapsed(utteranceID: UtteranceID("utt-u1")))
        )
        #expect(h.state.voice?.floor == .open)
        #expect(truncates(in: fired) == [UtteranceID("utt-u1")])
        #expect(flushes(in: fired) == [UtteranceID("utt-u1")])
        #expect(h.reducer.activeTurnUtteranceID == nil)
        #expect(h.reducer.truncatedUtteranceIDs.contains(UtteranceID("utt-u1")))
        #expect(h.violations.isEmpty)
    }

    @Test func watchdogRecoversSilentAnnouncementAndRequeuesIt() {
        var h = RecoveryHarness()
        h.enterVoice(at: ts(0))
        _ = grantFinalAnnouncement(&h, grantAt: 1_200)
        let grantID = UtteranceID("utt-1")
        #expect(h.state.voice?.floor == .agent(utteranceID: grantID, kind: .final))

        // The digest/TTS phase stays silent past the window.
        let fired = h.step(
            ts(1_200 + CallReducer.floorStuckMilliseconds),
            .timer(.floorStuckElapsed(utteranceID: grantID))
        )
        #expect(h.state.voice?.floor == .open)
        #expect(h.reducer.scheduler.inFlight == nil)
        #expect(truncates(in: fired) == [grantID])
        #expect(flushes(in: fired) == [grantID])
        #expect(h.state.voice?.speechQueue.announcements.first?.delivery == .pending)
        #expect(h.violations.isEmpty)
    }

    @Test func watchdogDoesNotFireWhileAgentAudioPlaysAlongReplyIsLegal() {
        var h = RecoveryHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "hello")))
        h.step(ts(150), .foreground(.agentSpeechStarted(utteranceID: UtteranceID("utt-u1"), kind: .smallTalk)))
        #expect(h.state.voice?.floor == .agent(utteranceID: UtteranceID("utt-u1"), kind: .smallTalk))

        // A stale watchdog fire while audio is playing is a no-op.
        let fired = h.step(
            ts(150 + CallReducer.floorStuckMilliseconds),
            .timer(.floorStuckElapsed(utteranceID: UtteranceID("utt-u1")))
        )
        #expect(h.state.voice?.floor == .agent(utteranceID: UtteranceID("utt-u1"), kind: .smallTalk))
        #expect(truncates(in: fired).isEmpty)
        #expect(h.violations.isEmpty)
    }

    @Test func staleWatchdogFireWithMismatchedPayloadIsIgnored() {
        var h = RecoveryHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "hello")))
        // A newer turn took over; the old timer's payload no longer matches.
        h.step(ts(150), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u2"), transcript: "again")))
        let fired = h.step(ts(1_000), .timer(.floorStuckElapsed(utteranceID: UtteranceID("utt-u1"))))
        #expect(h.state.voice?.floor == .thinking)
        #expect(truncates(in: fired).isEmpty)
        #expect(h.violations.isEmpty)
    }
}

// MARK: - agentSpeechStarted guard (issue #34)

@Suite struct AgentSpeechStartGuardTests {

    @Test func acceptedFromThinkingAndOpen() {
        var h = RecoveryHarness()
        h.enterVoice(at: ts(0))
        let fromThinking = h.step(ts(100), .foreground(.agentSpeechStarted(utteranceID: UtteranceID("utt-1"), kind: .smallTalk)))
        #expect(h.state.voice?.floor == .agent(utteranceID: UtteranceID("utt-1"), kind: .smallTalk))
        #expect(epochOpens(in: fromThinking) == [UtteranceID("utt-1")])

        h.step(ts(150), .audio(.playbackDrained(utteranceID: UtteranceID("utt-1"))))
        #expect(h.state.voice?.floor == .open)
        let fromOpen = h.step(ts(200), .foreground(.agentSpeechStarted(utteranceID: UtteranceID("utt-2"), kind: .smallTalk)))
        #expect(h.state.voice?.floor == .agent(utteranceID: UtteranceID("utt-2"), kind: .smallTalk))
        #expect(epochOpens(in: fromOpen) == [UtteranceID("utt-2")])
        #expect(h.violations.isEmpty)
    }

    @Test func rejectedWhileUserHoldsFloorWithTruncateAndFlush() {
        var h = RecoveryHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .audio(.speechOnset))
        #expect(h.state.voice?.floor == .user)

        // A stale reply arrives while the user speaks: truncated, never played.
        let stale = h.step(ts(150), .foreground(.agentSpeechStarted(utteranceID: UtteranceID("utt-stale"), kind: .smallTalk)))
        #expect(h.state.voice?.floor == .user)
        #expect(truncates(in: stale) == [UtteranceID("utt-stale")])
        #expect(flushes(in: stale) == [UtteranceID("utt-stale")])
        #expect(epochOpens(in: stale).isEmpty)
        #expect(h.reducer.truncatedUtteranceIDs.contains(UtteranceID("utt-stale")))
        #expect(h.violations.isEmpty)
    }

    @Test func rejectedForADifferentAgentUtterance() {
        var h = RecoveryHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.agentSpeechStarted(utteranceID: UtteranceID("utt-1"), kind: .smallTalk)))
        #expect(h.state.voice?.floor == .agent(utteranceID: UtteranceID("utt-1"), kind: .smallTalk))

        // A stale second reply for a different id must not cut the first.
        let stale = h.step(ts(150), .foreground(.agentSpeechStarted(utteranceID: UtteranceID("utt-stale"), kind: .smallTalk)))
        #expect(h.state.voice?.floor == .agent(utteranceID: UtteranceID("utt-1"), kind: .smallTalk))
        #expect(truncates(in: stale) == [UtteranceID("utt-stale")])
        #expect(epochOpens(in: stale).isEmpty)
        #expect(h.violations.isEmpty)
    }

    @Test func acceptedForSameUtteranceIdSecondSentence() {
        var h = RecoveryHarness()
        h.enterVoice(at: ts(0))
        h.step(ts(100), .foreground(.agentSpeechStarted(utteranceID: UtteranceID("utt-1"), kind: .smallTalk)))
        // The same reply continues (F2's second synthesize round for one turn).
        let again = h.step(ts(150), .foreground(.agentSpeechStarted(utteranceID: UtteranceID("utt-1"), kind: .smallTalk)))
        #expect(h.state.voice?.floor == .agent(utteranceID: UtteranceID("utt-1"), kind: .smallTalk))
        #expect(epochOpens(in: again) == [UtteranceID("utt-1")])
        #expect(truncates(in: again).isEmpty)
        #expect(h.violations.isEmpty)
    }

    @Test func interruptedIdRejectedEvenFromOpenUntilFreshlyRegranted() {
        var h = RecoveryHarness()
        h.enterVoice(at: ts(0))
        _ = grantFinalAnnouncement(&h, grantAt: 1_200)
        let grantID = UtteranceID("utt-1")
        #expect(h.state.voice?.floor == .agent(utteranceID: grantID, kind: .final))

        // Confirmed barge-in interrupts the final: the id is remembered.
        h.step(ts(1_250), .audio(.bargeInConfirmed))
        #expect(h.state.voice?.floor == .user)
        #expect(h.state.voice?.speechQueue.announcements.first?.delivery == .partial)
        h.step(ts(1_300), .audio(.speechEnded))
        h.step(ts(1_350), .foreground(.userSpeechFinal(utteranceID: UtteranceID("utt-u1"), transcript: "wait what")))
        h.step(ts(1_400), .foreground(.turnFinished(utteranceID: UtteranceID("utt-u1"), spoke: false)))
        #expect(h.state.voice?.floor == .open)

        // A stale reply for the interrupted id is rejected even from .open.
        let stale = h.step(ts(1_500), .foreground(.agentSpeechStarted(utteranceID: grantID, kind: .final)))
        #expect(h.state.voice?.floor == .open)
        #expect(truncates(in: stale) == [grantID])
        #expect(epochOpens(in: stale).isEmpty)

        // The re-offer (same id, fresh grant) is a new intentional attempt:
        // the memory clears and its speech is accepted.
        let regrant = h.step(ts(2_500), .timer(.openFloorElapsed))
        #expect(speakEffects(in: regrant).map(\.utteranceID) == [grantID])
        #expect(!h.reducer.truncatedUtteranceIDs.contains(grantID))
        let accepted = h.step(ts(2_600), .foreground(.agentSpeechStarted(utteranceID: grantID, kind: .final)))
        #expect(h.state.voice?.floor == .agent(utteranceID: grantID, kind: .final))
        #expect(epochOpens(in: accepted) == [grantID])
        #expect(h.violations.isEmpty)
    }
}


// MARK: - SpeechQueueScheduler.speakFailed (issue #34)

@Suite struct SchedulerSpeakFailedTests {

    private func makeQueue() -> (SpeechQueueScheduler, SpeechQueue) {
        var scheduler = SpeechQueueScheduler()
        scheduler.floorChanged(to: .open, at: ts(0))
        var queue = SpeechQueue()
        _ = scheduler.enqueue(
            id: UtteranceID("utt-f1"),
            kind: .final,
            text: "The build finished.",
            taskID: TaskID("task-1"),
            asOfSeq: 1,
            now: ts(100),
            into: &queue
        )
        _ = scheduler.nextGrant(queue: &queue, now: ts(1_000))
        return (scheduler, queue)
    }

    @Test func firstFailureClearsInFlightAndRequeuesDurableFullText() {
        var (scheduler, queue) = makeQueue()
        #expect(scheduler.inFlight == UtteranceID("utt-f1"))
        let outcome = scheduler.speakFailed(utteranceID: UtteranceID("utt-f1"), queue: &queue)
        #expect(outcome == .requeued(utteranceID: UtteranceID("utt-f1"), attempts: 1))
        #expect(scheduler.inFlight == nil)
        #expect(queue.announcements.count == 1)
        #expect(queue.announcements.first?.delivery == .pending)
        // The re-queue is the full text, not the interrupted-reminder path.
        #expect(queue.announcements.first?.text == "The build finished.")
        // And it can be granted again.
        #expect(scheduler.nextGrant(queue: &queue, now: ts(2_000))?.utteranceID == UtteranceID("utt-f1"))
    }

    @Test func thirdFailureMarksNotSpokenAndKeepsAuditRecord() {
        var (scheduler, queue) = makeQueue()
        for _ in 0..<2 {
            _ = scheduler.speakFailed(utteranceID: UtteranceID("utt-f1"), queue: &queue)
            _ = scheduler.nextGrant(queue: &queue, now: ts(2_000))
        }
        let third = scheduler.speakFailed(utteranceID: UtteranceID("utt-f1"), queue: &queue)
        #expect(third == .notSpoken(utteranceID: UtteranceID("utt-f1"), attempts: 3))
        #expect(scheduler.inFlight == nil)
        #expect(queue.announcements.count == 1)
        #expect(queue.announcements.first?.delivery == .notSpoken)
        // No longer eligible for grants.
        #expect(scheduler.nextGrant(queue: &queue, now: ts(60_000)) == nil)
    }

    @Test func nonDurableFailsStraightToNotSpokenAndDrops() {
        var scheduler = SpeechQueueScheduler()
        scheduler.floorChanged(to: .open, at: ts(0))
        var queue = SpeechQueue()
        _ = scheduler.enqueue(
            id: UtteranceID("utt-l1"),
            kind: .liveness,
            text: "Still working.",
            taskID: nil,
            asOfSeq: 1,
            now: ts(100),
            into: &queue
        )
        _ = scheduler.nextGrant(queue: &queue, now: ts(1_000))
        let outcome = scheduler.speakFailed(utteranceID: UtteranceID("utt-l1"), queue: &queue)
        #expect(outcome == .notSpoken(utteranceID: UtteranceID("utt-l1"), attempts: 1))
        #expect(scheduler.inFlight == nil)
    }

    @Test func unknownIdIsNotInQueueAndChangesNothing() {
        var (scheduler, queue) = makeQueue()
        let outcome = scheduler.speakFailed(utteranceID: UtteranceID("utt-unknown"), queue: &queue)
        #expect(outcome == .notInQueue)
        #expect(scheduler.inFlight == UtteranceID("utt-f1"),
                "an unrelated failure never clears the live grant")
        #expect(queue.announcements.first?.delivery == .dispatched)
    }
}
