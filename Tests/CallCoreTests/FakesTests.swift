import Testing
import Foundation
@testable import CallCore

// MARK: - Fakes unit tests (issue #10)

private func ts(_ ms: Int64) -> Timestamp {
    Timestamp(millisecondsSinceEpoch: ms)
}

@Suite struct FakesTests {

    // MARK: VirtualClock (from CallCore) + VirtualTimerQueue

    @Test func virtualClockOnlyMovesWhenAdvanced() {
        let clock = VirtualClock()
        #expect(clock.now() == ts(0))
        #expect(clock.advance(byMilliseconds: 1_500) == ts(1_500))
        #expect(clock.now() == ts(1_500))
        #expect(clock.advance(byMilliseconds: 250) == ts(1_750))
    }

    @Test func timerQueueFiresDueOneShotsInFireTimeThenScheduleOrder() {
        var queue = VirtualTimerQueue()
        queue.schedule(TimerRequest(kind: .openFloor, fireAt: ts(1_000)))
        queue.schedule(TimerRequest(kind: .settleWindow, fireAt: ts(500)))
        queue.schedule(TimerRequest(kind: .openFloor, fireAt: ts(900)))

        var due = queue.dueTimers(at: ts(999))
        #expect(due.map(\.at) == [ts(500), ts(900)])
        if case .timer(.settleWindowElapsed) = due[0].event {} else {
            Issue.record("expected settleWindowElapsed first")
        }
        if case .timer(.openFloorElapsed) = due[1].event {} else {
            Issue.record("expected openFloorElapsed second")
        }

        due = queue.dueTimers(at: ts(999))
        #expect(due.isEmpty)

        due = queue.dueTimers(at: ts(1_000))
        #expect(due.count == 1)
        #expect(queue.firedCount == 3)
    }

    @Test func timerQueueAppliesEffectsAndCancelsWholeKinds() {
        var queue = VirtualTimerQueue()
        queue.apply([
            .scheduleTimer(TimerRequest(kind: .settleWindow, fireAt: ts(1_200))),
            .scheduleTimer(TimerRequest(kind: .rollover, fireAt: ts(3_300_000), segmentID: SegmentID("seg-1"))),
            .scheduleTimer(TimerRequest(kind: .speechTTL, fireAt: ts(20_000), utteranceID: UtteranceID("utt-1"))),
        ])
        #expect(queue.isArmed(kind: .settleWindow))
        queue.apply([.cancelTimer(.settleWindow)])
        #expect(!queue.isArmed(kind: .settleWindow))
        #expect(queue.isArmed(kind: .rollover))

        let due = queue.dueTimers(at: ts(4_000_000))
        #expect(due.count == 2)
        var sawRollover = false
        var sawTTL = false
        for event in due {
            if case .timer(.rolloverDue(let segmentID)) = event.event, segmentID == SegmentID("seg-1") {
                sawRollover = true
            }
            if case .timer(.speechTTLExpired(let utteranceID)) = event.event, utteranceID == UtteranceID("utt-1") {
                sawTTL = true
            }
        }
        #expect(sawRollover && sawTTL)
    }

    @Test func timerQueueCarriesRecurringRequests() {
        var queue = VirtualTimerQueue()
        queue.schedule(TimerRequest(kind: .livenessBeat, everyMilliseconds: 25_000))
        #expect(queue.isArmed(kind: .livenessBeat))
        let due = queue.dueTimers(at: ts(30_000))
        #expect(due.count == 1)
        // Recurring requests stay armed.
        #expect(queue.isArmed(kind: .livenessBeat))
        let second = queue.dueTimers(at: ts(30_001))
        #expect(second.count == 1)
    }

    // MARK: FakeDaemon

    @Test func fakeDaemonRecordsCommandsWithProvenanceAndScriptedReplies() async throws {
        let daemon = FakeDaemon()
        let script = FakeDaemonScript.childLifecycle(childID: "child-1", taskID: "task-1", at: ts(0))
        daemon.enqueueScripted(script)

        daemon.onCommand = { record in
            if case .prompt = record.command {
                return [.turnStarted(turnID: TurnID("wturn-1"), wokenBy: .userTurn(turnID: record.turnID))]
            }
            return []
        }

        try await daemon.connect()
        daemon.record(turnID: TurnID("turn-1"), command: .prompt(text: "run the tests", envelope: nil))
        daemon.record(turnID: TurnID("turn-2"), command: .abort)

        #expect(daemon.connectAttempts == 1)
        #expect(daemon.snapshotCommands() == [
            RecordedDaemonCommand(turnID: TurnID("turn-1"), command: .prompt(text: "run the tests", envelope: nil)),
            RecordedDaemonCommand(turnID: TurnID("turn-2"), command: .abort),
        ])

        // Scripted FIFO: the pre-queued lifecycle first, then the per-command reply.
        let events = daemon.dequeueScriptedEvents()
        #expect(events.count == 5)
        if case .childSpawned(let childID, let taskID) = events[0] {
            #expect(childID == ChildID("child-1"))
            #expect(taskID == TaskID("task-1"))
        } else {
            Issue.record("expected childSpawned first")
        }
        if case .childCompleted(let childID) = events[3] {
            #expect(childID == ChildID("child-1"))
        } else {
            Issue.record("expected childCompleted last in the lifecycle")
        }
        if case .turnStarted(let turnID, .userTurn(let wokenBy)) = events[4] {
            #expect(turnID == TurnID("wturn-1"))
            #expect(wokenBy == TurnID("turn-1"))
        } else {
            Issue.record("expected scripted turnStarted reply last")
        }
        #expect(daemon.dequeueScriptedEvents().isEmpty)

        await daemon.disconnect()
        #expect(daemon.disconnectCount == 1)
    }

    @Test func fakeDaemonProtocolSendRecordsUnattributedProvenance() async throws {
        let daemon = FakeDaemon()
        try await daemon.send(.steer(text: "only the core module", envelope: nil))
        let commands = daemon.snapshotCommands()
        #expect(commands.count == 1)
        #expect(commands[0].turnID == TurnID("protocol-send"))
        #expect(commands[0].command == .steer(text: "only the core module", envelope: nil))
    }

    @Test func fakeDaemonCanRefuseConnect() async {
        let daemon = FakeDaemon()
        daemon.connectError = FakeDaemonError(message: "socket missing")
        do {
            try await daemon.connect()
            Issue.record("expected connect to throw")
        } catch {
            #expect(daemon.connectAttempts == 1)
        }
    }

    @Test func fakeDaemonScriptProducesOutageAndHiddenMessages() {
        let outage = FakeDaemonScript.outage(reason: "daemon stopped")
        #expect(outage.count == 3)
        if case .disconnected(let reason) = outage[0] {
            #expect(reason == "daemon stopped")
        } else {
            Issue.record("expected disconnected first")
        }
        if case .reconnecting = outage[1] {} else {
            Issue.record("expected reconnecting second")
        }
        if case .connected = outage[2] {} else {
            Issue.record("expected connected last")
        }

        let hidden = FakeDaemonScript.hiddenMessage(
            id: "msg-9",
            seq: 9,
            text: "Hello from a fake session.",
            taskID: "task-1",
            turnID: "wturn-2",
            at: ts(4_000)
        )
        if case .transcriptAppended(let message) = hidden {
            #expect(message.seq == 9)
            #expect(message.text == "Hello from a fake session.")
            #expect(message.taskID == TaskID("task-1"))
        } else {
            Issue.record("expected a transcript message")
        }
    }

    // MARK: FakeForeground

    @Test func fakeForegroundRecordsTheUnifiedStartPathAndSpeech() async throws {
        let foreground = FakeForeground()
        let board = TaskBoard(entries: [
            TaskBoardEntry(taskID: TaskID("task-1"), title: "Run tests", summary: "running", phase: .running),
        ])
        try await foreground.start(
            sessionID: SessionID("session-alpha"),
            segmentID: SegmentID("seg-1"),
            board: board
        )
        try await foreground.sendUserSpeech(utteranceID: UtteranceID("fg-1"), transcript: "run the tests")
        try await foreground.speak(utteranceID: UtteranceID("utt-1"), text: "Still working.", kind: .liveness)
        try await foreground.truncate(utteranceID: UtteranceID("utt-1"))
        await foreground.stop()

        #expect(foreground.providerID == "fake-voice")
        #expect(foreground.capabilities.supportsTruncation)
        #expect(foreground.snapshotStarts() == [RecordedForegroundStart(
            sessionID: SessionID("session-alpha"),
            segmentID: SegmentID("seg-1"),
            board: board
        )])
        #expect(foreground.snapshotUserSpeech() == [RecordedUserSpeech(
            utteranceID: UtteranceID("fg-1"),
            transcript: "run the tests"
        )])
        #expect(foreground.snapshotSpoken() == [RecordedSpeech(
            utteranceID: UtteranceID("utt-1"),
            text: "Still working.",
            kind: .liveness
        )])
        #expect(foreground.snapshotTruncated() == [UtteranceID("utt-1")])
        #expect(foreground.stopCount == 1)
        #expect(foreground.failedStartCount == 0)
    }

    @Test func fakeForegroundScriptsEntryFailure() async throws {
        let foreground = FakeForeground()
        foreground.failNextStart = true
        do {
            try await foreground.start(
                sessionID: SessionID("session-alpha"),
                segmentID: SegmentID("seg-1"),
                board: TaskBoard()
            )
            Issue.record("expected start to throw")
        } catch {}
        #expect(foreground.failedStartCount == 1)
        #expect(foreground.snapshotStarts().isEmpty)
        #expect(!foreground.failNextStart)

        // The failure armed exactly once; the next start succeeds.
        try await foreground.start(
            sessionID: SessionID("session-alpha"),
            segmentID: SegmentID("seg-1"),
            board: TaskBoard()
        )
        #expect(foreground.snapshotStarts().count == 1)
    }

    // MARK: FakeAudio

    @Test func fakeAudioEnforcesThePlaybackEpochGate() async throws {
        let audio = FakeAudio()
        try await audio.startCapture()
        await audio.setPlaybackEpoch(utteranceID: UtteranceID("utt-1"))

        // Frames play only while utt-1 owns the epoch (I1).
        #expect(audio.emitPlaybackFrames(utteranceID: UtteranceID("utt-1")))
        #expect(!audio.emitPlaybackFrames(utteranceID: UtteranceID("utt-2")))
        #expect(audio.snapshotEmitted() == [UtteranceID("utt-1")])
        #expect(audio.snapshotRejections() == [UtteranceID("utt-2")])

        // Ducking does not change the epoch.
        await audio.duckPlayback(decibels: -12)
        #expect(audio.emitPlaybackFrames(utteranceID: UtteranceID("utt-1")))
        #expect(audio.snapshotDucks() == [-12.0])

        // A flush cancels playback of its utterance and closes the gate.
        await audio.flushPlayback(utteranceID: UtteranceID("utt-1"))
        #expect(audio.snapshotFlushes() == [UtteranceID("utt-1")])
        #expect(!audio.emitPlaybackFrames(utteranceID: UtteranceID("utt-1")))
        #expect(audio.activeEpoch == nil)

        // A new epoch reopens the gate; the honest played position resets (I3).
        await audio.setPlaybackEpoch(utteranceID: UtteranceID("utt-2"))
        #expect(audio.emitPlaybackFrames(utteranceID: UtteranceID("utt-2")))
        #expect(audio.playedMilliseconds(utteranceID: UtteranceID("utt-2")) == FakeAudio.frameBatchMilliseconds)

        await audio.stopCapture()
        #expect(audio.startCaptureCount == 1)
        #expect(audio.stopCaptureCount == 1)
    }
}
