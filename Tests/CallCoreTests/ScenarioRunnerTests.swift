import Testing
import Foundation
@testable import CallCore

// MARK: - Scenario runner tests (issue #10)
//
// Every scenario replays a timestamped JSONL fixture through `CallReducer` and must
// show ZERO `InvariantChecker` violations on EVERY step (asserted inside
// `CallHarness.step`), plus the scenario-specific final state and effect assertions.

private func voiceEnvelope(_ transcript: String, instruction: String? = nil) -> String? {
    CallPrompts.voiceEnvelope(origin: .voice, transcript: transcript, autonomy: .askBeforeWrite, instruction: instruction)
}

private func ts(_ ms: Int64) -> Timestamp {
    Timestamp(millisecondsSinceEpoch: ms)
}

@Suite struct ScenarioRunnerTests {

    // MARK: Fixture hygiene

    @Test func allScenarioFixturesDecodeWithStrictlyIncreasingTimestamps() throws {
        #expect(ScenarioRunner.scenarioNames.count >= 8)
        for name in ScenarioRunner.scenarioNames {
            let events = try ScenarioRunner.load(name)
            #expect(events.count >= 8, "\(name): expected a realistic multi-step trace")
            for pair in zip(events, events.dropFirst()) {
                #expect(pair.0.at < pair.1.at, "\(name): timestamps must be strictly increasing")
            }
        }
    }

    @Test func scenarioLinesAcceptNativeFlightRecorderEncodingToo() throws {
        // The runner also accepts the native `TimestampedEvent` codec, so recorded
        // traces replay through the same path.
        let native = TimestampedEvent(at: ts(42), event: .ui(.voiceModeRequested))
        let data = try JSONEncoder().encode(native)
        let decoded = try ScenarioRunner.decodeLine(String(decoding: data, as: UTF8.self))
        #expect(decoded == native)
    }

    // MARK: 01 — enter Voice Mode while the worker is mid-run

    @Test func enterMidRunCatchesUpWithoutReplayingHistory() async throws {
        let h = try await ScenarioRunner.replay("01-enter-mid-run")

        #expect(h.violations.isEmpty)
        #expect(h.state.session.mode == .voice(segmentID: SegmentID("seg-1")))
        #expect(h.state.session.worker == .idle)
        #expect(h.state.session.tasks.map(\.id) == [TaskID("task-1")])
        #expect(h.state.session.tasks.first?.phase == .completed)
        #expect(h.state.session.tasks.first?.origin == .typed)

        // The unified start path carried the mid-run TaskBoard (< 50 ms catch-up).
        let starts = h.foreground.snapshotStarts()
        #expect(starts.count == 1)
        #expect(starts.first?.segmentID == SegmentID("seg-1"))
        #expect(starts.first?.board.entries.count == 1)
        #expect(starts.first?.board.entries.first?.taskID == TaskID("task-1"))
        #expect(starts.first?.board.entries.first?.phase == .running)

        // I14: only post-entry content is spoken — the pre-segment transcript
        // (seq 1-2) never becomes speech.
        let speaks = speakRequests(in: h.effectsLog)
        #expect(speaks.map(\.text) == ["Draft is ready for review."])
        #expect(speaks.first?.kind == .final)
        #expect(h.state.voice?.speechQueue.announcements.isEmpty == true)
        #expect(voiceOnlyRecords(in: h.effectsLog).count == 1)
    }

    // MARK: 02 — exit mid-flight with a held dispatch

    @Test func exitMidFlightFlushesHeldDispatchAndNeverAborts() async throws {
        let h = try await ScenarioRunner.replay("02-exit-mid-flight")

        #expect(h.violations.isEmpty)
        #expect(h.state.session.mode == .text)
        #expect(h.state.voice == nil)
        #expect(h.state.session.worker == .idle)
        #expect(h.state.session.tasks.first?.phase == .completed)

        // I14: the held start_task was flushed on exit as exactly ONE prompt.
        let commands = daemonCommands(in: h.effectsLog)
        #expect(commands.count == 1)
        #expect(commands[0].turnID == TurnID("turn-1"))
        #expect(commands[0].command == .prompt(text: "Summarize the deploy notes please", envelope: voiceEnvelope("Summarize the deploy notes please")))

        // I13: zero abort commands on mode exit.
        #expect(!h.effectsLog.contains { eff in
            if case .daemonCommand(_, .abort) = eff { return true }
            return false
        })

        let ends = segmentEndRecords(in: h.effectsLog)
        #expect(ends.map(\.reason) == [.userExit])

        // I15: the user utterance carries an explicit dispatched disposition.
        let utterances = userUtteranceRecordsIn(h.effectsLog)
        #expect(utterances.count == 1)
        #expect(utterances.first?.disposition == .dispatched(turnID: TurnID("turn-1")))
    }

    // MARK: 03 — enter, exit, re-enter x3

    @Test func threeSegmentsClassifyInitialEntryThenReentryWithoutStuckState() async throws {
        let h = try await ScenarioRunner.replay("03-reenter-3x")

        #expect(h.violations.isEmpty)
        let starts = segmentStartRecords(in: h.effectsLog)
        #expect(starts.map(\.reason) == [.initialEntry, .reentry, .reentry])
        #expect(starts.map(\.segmentID) == [
            SegmentID("seg-1"), SegmentID("seg-2"), SegmentID("seg-3"),
        ])
        let ends = segmentEndRecords(in: h.effectsLog)
        #expect(ends.map(\.segmentID) == [SegmentID("seg-1"), SegmentID("seg-2")])

        // No stuck state: the third segment is live and healthy.
        #expect(h.state.session.mode == .voice(segmentID: SegmentID("seg-3")))
        #expect(h.state.voice?.floor == .open)
        #expect(h.foreground.snapshotStarts().count == 3)

        // The status question was answered by the foreground itself (I15).
        let utterances = userUtteranceRecordsIn(h.effectsLog)
        #expect(utterances.map(\.disposition) == [.foregroundAnswered])
    }

    // MARK: 04 — hard barge-in during final speech

    @Test func bargeInDuringFinalSpeechFlushesTruncatesAndReoffersOneSentence() async throws {
        let h = try await ScenarioRunner.replay("04-barge-in-and-reoffer")

        #expect(h.violations.isEmpty)

        // I3: the confirmed barge-in during agent speech flushed playback and
        // truncated the provider response (same-step, 0 ms latency in observation).
        #expect(h.audio.snapshotDucks() == [-12.0])
        #expect(h.audio.snapshotFlushes() == [UtteranceID("utt-1")])
        #expect(h.foreground.snapshotTruncated() == [UtteranceID("utt-1")])

        // The durable final was interrupted, then re-offered as ONE sentence (I5).
        let speaks = speakRequests(in: h.effectsLog)
        #expect(speaks.count == 2)
        #expect(speaks[0].utteranceID == UtteranceID("utt-1"))
        #expect(speaks[0].text.hasSuffix("The full write-up is in the doc."))
        #expect(speaks[1].utteranceID == UtteranceID("utt-1"))
        #expect(speaks[1].text == "The deploy notes are summarized: three fixes shipped.")
        #expect(!speaks[1].text.contains("full write-up"))

        // The re-offer drained and closed the loop (I4).
        #expect(h.state.voice?.speechQueue.announcements.isEmpty == true)
        #expect(voiceOnlyRecords(in: h.effectsLog).count == 1)
    }

    // MARK: 05 — settle window voided by resumed speech

    @Test func speechInsideSettleWindowVoidsHeldDispatch() async throws {
        let h = try await ScenarioRunner.replay("05-settle-window-void")

        #expect(h.violations.isEmpty)
        // I10: the held dispatch was voided, never dispatched.
        #expect(daemonCommands(in: h.effectsLog).isEmpty)
        #expect(h.state.voice?.heldDispatch == nil)
        #expect(h.state.session.worker == .idle)
        #expect(h.state.session.tasks.isEmpty)
        #expect(h.state.session.mode == .voice(segmentID: SegmentID("seg-1")))

        // The settle timer was cancelled when the user resumed speaking.
        #expect(h.effectsLog.contains { eff in
            if case .cancelTimer(.settleWindow) = eff { return true }
            return false
        })

        // Both utterances resolved: the first linked at the tool call, the second
        // answered by the foreground (I15).
        let utterances = userUtteranceRecordsIn(h.effectsLog)
        #expect(utterances.map(\.utteranceID) == [UtteranceID("fg-1"), UtteranceID("fg-2")])
        #expect(utterances.map(\.disposition) == [
            .dispatched(turnID: TurnID("turn-1")),
            .foregroundAnswered,
        ])
    }

    // MARK: 06 — typed passthrough while in Voice Mode

    @Test func composerSubmittedInVoiceModePassesThroughByteIdentically() async throws {
        let h = try await ScenarioRunner.replay("06-typed-passthrough-in-voice")

        #expect(h.violations.isEmpty)
        #expect(h.state.session.mode == .voice(segmentID: SegmentID("seg-1")))
        #expect(h.state.session.tasks.first?.origin == .typed)

        // I12: the composer step emitted exactly one daemon command — byte-identical
        // text, zero foreground voice effects.
        let typed = "Please also run the linter."
        let commands = daemonCommands(in: h.effectsLog)
        #expect(commands.count == 1)
        #expect(commands[0].command == .prompt(text: typed, envelope: nil))

        // The typed task ran in the background and its final was spoken in Voice
        // Mode like any other content.
        let speaks = speakRequests(in: h.effectsLog)
        #expect(speaks.map(\.text) == ["Lint finished: two warnings fixed."])
        #expect(h.foreground.snapshotUserSpeech().isEmpty)
        #expect(h.state.voice?.speechQueue.announcements.isEmpty == true)
    }

    // MARK: 07 — tracked child completion vs unsolicited heartbeat

    @Test func trackedChildCompletionIsSpokenWhileHeartbeatIsSuppressed() async throws {
        let h = try await ScenarioRunner.replay("07-tracked-child-vs-heartbeat")

        #expect(h.violations.isEmpty)
        let speaks = speakRequests(in: h.effectsLog)
        #expect(speaks.map(\.text) == [
            "Delegated to a subagent.",
            "The refactor is complete and all tests pass.",
        ])
        // The unsolicited heartbeat turn was suppressed from speech entirely.
        #expect(!speakRequests(in: h.effectsLog).contains { $0.text.contains("Heartbeat") })
        #expect(h.state.session.worker == .idle)
        #expect(h.state.session.trackedChildren.isEmpty)
        #expect(h.state.voice?.speechQueue.announcements.isEmpty == true)
        #expect(voiceOnlyRecords(in: h.effectsLog).count == 2)
    }

    // MARK: 08 — foreground reconnect and 55-minute rollover

    @Test func reconnectAndRolloverReuseUnifiedStartPathAndDedupeReplay() async throws {
        let h = try await ScenarioRunner.replay("08-reconnect-and-rollover")

        #expect(h.violations.isEmpty)

        // All three segment starts took the unified path with the right reasons.
        let starts = segmentStartRecords(in: h.effectsLog)
        #expect(starts.map(\.reason) == [.initialEntry, .reconnect, .rollover])
        #expect(starts.map(\.segmentID) == [
            SegmentID("seg-1"), SegmentID("seg-2"), SegmentID("seg-3"),
        ])
        let ends = segmentEndRecords(in: h.effectsLog)
        #expect(ends.map(\.reason) == [.disconnect, .rollover])

        // I8: the reconnect replay (duplicate transcript seq 1, replayed
        // turnStarted) produced exactly ONE announcement — no duplicates.
        let speaks = speakRequests(in: h.effectsLog)
        #expect(speaks.map(\.text) == ["Report filed and shared."])

        // The rolled-over third segment is live and answers the status question.
        #expect(h.state.session.mode == .voice(segmentID: SegmentID("seg-3")))
        #expect(h.state.voice?.floor == .open)
        #expect(h.foreground.snapshotStarts().count == 3)
        #expect(userUtteranceRecordsIn(h.effectsLog).map(\.disposition) == [
            .dispatched(turnID: TurnID("turn-1")),
            .foregroundAnswered,
        ])
    }

    // MARK: Virtual-time catch-up budget

    @Test func taskBoardCatchUpStaysUnderVirtualTimeBudget() {
        // The unified start path rebuilds the TaskBoard deterministically from
        // SessionCore with zero LLM round trips (A2, < 50 ms). 500 synthetic tasks
        // with near-budget summaries must project far inside the budget.
        var session = SessionState()
        for index in 1...500 {
            session.tasks.append(AgentTask(
                id: TaskID("task-\(index)"),
                title: "Task \(index)",
                instruction: String(repeating: "x", count: TaskBoard.maxEntryCharacters - 10),
                origin: .external,
                phase: .running,
                createdAt: ts(Int64(index))
            ))
        }
        let start = DispatchTime.now()
        let board = CallReducer.buildTaskBoard(from: session)
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000_000
        #expect(board.entries.count == 500)
        #expect(board.entries.allSatisfy { $0.summary.count <= TaskBoard.maxEntryCharacters })
        #expect(elapsed < 0.05, "TaskBoard catch-up took \(elapsed)s for 500 tasks")
    }
}
