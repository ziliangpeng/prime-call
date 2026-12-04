import Foundation
import Testing
@testable import CallCore

// MARK: - 60-minute virtual-clock soak (issue #18; requirements A2, A4, A5, M7)
//
// One deterministic `CallHarness` replay of a 61+ minute synthetic call: 3.6M+ ms
// of virtual time, zero real sleeps, target wall time < 2 s. The soak drives the
// pure reducer through every long-session hazard at once:
//
// - a 55-minute seamless rollover mid-run (unified start path, A2),
// - multiple daemon outages with transcript-sequence replay (I8 dedupe),
// - a foreground reconnect (unexpected provider disconnect, A2),
// - barge-ins mid-announcement with durable re-offer (I3, I4),
// - a settle-window void (I10),
// - tracked `rlm_child` wakeups vs unsolicited heartbeats (A4),
// - typed passthroughs inside Voice Mode (I12),
// - five Text <-> Voice round trips (I13),
// - liveness beats and milestone pacing across a 50-minute task (A4).
//
// `CallHarness` runs `InvariantChecker` (I1-I15) after EVERY step; the soak
// asserts the collected violation list is empty and that reducer memory
// (speechQueue, tasks, links, tracked children, seen transcript seqs) stays
// bounded at every step along the way.

private func ts(_ ms: Int64) -> Timestamp {
    Timestamp(millisecondsSinceEpoch: ms)
}

/// One scripted soak input: a concrete event at a virtual time, or a driver
/// directive (arming the reactive barge-in).
private enum SoakEntry {
    case event(at: Timestamp, event: CallEvent)
    case armBargeIn(at: Timestamp)

    /// The entry's virtual time (script order is strictly increasing).
    var at: Timestamp {
        switch self {
        case .event(let at, _): at
        case .armBargeIn(let at): at
        }
    }
}

/// Drives `CallHarness` through the scripted entries plus every reducer-requested
/// timer at its exact virtual due time, with three reactive rules that stand in
/// for the real runtime:
///
/// - **Autoplay**: every `.speak` effect is answered by the provider speech
///   lifecycle (`agentSpeechStarted` +120 ms, `agentSpeechEnded` +400 ms,
///   `playbackDrained` +520 ms), mirroring how the fake providers' speech would
///   drain; a flush/truncate of an utterance cancels its not-yet-fired lifecycle
///   events (barge-in).
/// - **Connect ack**: every `.foregroundStart` effect is answered by
///   `.connected` +100 ms (the unified start path completing).
/// - **Liveness arming**: the runtime contract — the FIRST liveness beat is armed
///   when a worker turn starts running (25 s, then the reducer's own backoff
///   re-arm); re-armed on later turn starts while running, never duplicated.
private struct SoakDriver {
    var harness = CallHarness()
    private var pending: [(at: Timestamp, seq: Int, event: CallEvent, autoplayFor: UtteranceID?)] = []
    private var nextSeq = 0
    private var bargeInHook = false
    private var runawayGuard = 0

    /// Peak reducer-memory depths observed after any single step.
    private(set) var peakQueueDepth = 0
    private(set) var peakTasks = 0
    private(set) var peakLinks = 0
    private(set) var peakTrackedChildren = 0
    private(set) var peakSeenSeqs = 0

    private static let maxIterations = 200_000

    /// Replays the script: entries are delivered in order; between entries every
    /// due timer and pending reactive event before the next entry's time runs
    /// first. Stops once nothing is due at or before `simEnd`.
    mutating func play(_ entries: [SoakEntry], simEnd: Timestamp) async {
        var index = 0
        while true {
            runawayGuard += 1
            guard runawayGuard <= Self.maxIterations else { return }
            let horizon = index < entries.count ? entries[index].at : simEnd

            // 1. A pending (reactive) event scheduled EARLIER than the
            //    earliest due timer runs first: virtual-time order must hold
            //    (for example a granted announcement's agentSpeechStarted at
            //    +120 ms must land before a 20 s backstop timer armed by the
            //    same grant, or the backstop fires on an announcement that is
            //    already speaking).
            if let next = pending.first,
               let earliestTimer = harness.timerQueue.earliestDue(at: horizon),
               next.at < earliestTimer, next.at < horizon {
                pending.removeFirst()
                await deliver(TimestampedEvent(at: next.at, event: next.event))
                continue
            }

            // 2. Reducer-requested timers due at or before the horizon.
            let dueTimers = harness.timerQueue.dueTimers(at: horizon)
            if let first = dueTimers.first {
                for timer in dueTimers {
                    await deliver(timer)
                }
                _ = first
                continue
            }

            // 3. Pending (reactive) events strictly before the horizon.
            if let next = pending.first, next.at < horizon {
                pending.removeFirst()
                await deliver(TimestampedEvent(at: next.at, event: next.event))
                continue
            }

            // 3. The scripted entry itself.
            if index < entries.count {
                let entry = entries[index]
                index += 1
                if case .event(let at, let event) = entry {
                    await deliver(TimestampedEvent(at: at, event: event))
                } else if case .armBargeIn = entry {
                    bargeInHook = true
                }
                continue
            }

            // 4. Nothing left at or before simEnd.
            return
        }
    }

    private mutating func deliver(_ timestamped: TimestampedEvent) async {
        let effects = await harness.step(timestamped.at, timestamped.event)

        // Runtime contract: arm the first liveness beat when a turn starts (or
        // resumes) running, never duplicating an armed beat.
        if case .worker(.turnStarted) = timestamped.event {
            let worker = harness.state.session.worker
            if worker == .running || worker == .steerPending {
                if !harness.timerQueue.isArmed(kind: .livenessBeat) {
                    harness.timerQueue.schedule(TimerRequest(
                        kind: .livenessBeat,
                        fireAt: timestamped.at.adding(25_000)
                    ))
                }
            }
        }

        // Reactive effects: provider connect ack, speech lifecycle autoplay,
        // scripted barge-in on the next granted announcement.
        for effect in effects {
            switch effect {
            case .foregroundStart:
                enqueue(at: timestamped.at.adding(100), .foreground(.connected(providerID: "fake-voice")))
            case .speak(let utteranceID, _, let kind):
                enqueue(at: timestamped.at.adding(120), .foreground(.agentSpeechStarted(utteranceID: utteranceID, kind: kind)), autoplayFor: utteranceID)
                if bargeInHook {
                    // Confirmed barge-in mid-announcement (+300 ms, while the floor
                    // is agent), then the user finishes their remark and the
                    // foreground answers directly; the durable re-offer follows on
                    // the next open floor.
                    bargeInHook = false
                    enqueue(at: timestamped.at.adding(200), .audio(.bargeInTentative))
                    enqueue(at: timestamped.at.adding(300), .audio(.bargeInConfirmed))
                    enqueue(at: timestamped.at.adding(600), .audio(.speechEnded))
                    enqueue(at: timestamped.at.adding(700), .foreground(.userSpeechFinal(utteranceID: UtteranceID("fg-barge"), transcript: "Great, thanks")))
                    enqueue(at: timestamped.at.adding(900), .foreground(.agentSpeechStarted(utteranceID: UtteranceID("fg-barge-reply"), kind: .smallTalk)))
                    enqueue(at: timestamped.at.adding(1_200), .foreground(.agentSpeechEnded(utteranceID: UtteranceID("fg-barge-reply"))))
                    enqueue(at: timestamped.at.adding(1_300), .audio(.playbackDrained(utteranceID: UtteranceID("fg-barge-reply"))))
                } else {
                    enqueue(at: timestamped.at.adding(400), .foreground(.agentSpeechEnded(utteranceID: utteranceID)), autoplayFor: utteranceID)
                    enqueue(at: timestamped.at.adding(520), .audio(.playbackDrained(utteranceID: utteranceID)), autoplayFor: utteranceID)
                }
            case .flushPlayback(let utteranceID), .truncate(let utteranceID):
                // The barge-in flushed this utterance: cancel its not-yet-fired
                // autoplay lifecycle events (the started event already fired so
                // the floor was agent for the interrupt; ended/drain must not).
                pending.removeAll { $0.autoplayFor == utteranceID && $0.at > timestamped.at }
            default:
                break
            }
        }

        recordMemoryBounds()
    }

    private mutating func enqueue(
        at: Timestamp,
        _ event: CallEvent,
        autoplayFor: UtteranceID? = nil
    ) {
        nextSeq += 1
        pending.append((at: at, seq: nextSeq, event: event, autoplayFor: autoplayFor))
        pending.sort { ($0.at, $0.seq) < ($1.at, $1.seq) }
    }

    private mutating func recordMemoryBounds() {
        peakQueueDepth = max(peakQueueDepth, harness.state.voice?.speechQueue.announcements.count ?? 0)
        peakTasks = max(peakTasks, harness.state.session.tasks.count)
        peakLinks = max(peakLinks, harness.state.voice?.links.utterances.count ?? 0)
        peakTrackedChildren = max(peakTrackedChildren, harness.state.session.trackedChildren.count)
        peakSeenSeqs = max(peakSeenSeqs, harness.reducer.seenTranscriptSeqs.count)
    }
}

// MARK: - The soak script

/// Builds the full 61-minute synthetic session (all data synthetic; see the
/// `session-alpha` fixture convention).
private func soakScript() -> [SoakEntry] {
    var entries: [SoakEntry] = []
    var fgCounter = 0
    var transcriptSeq: Int64 = 0

    func at(_ ms: Int64, _ event: CallEvent) {
        entries.append(.event(at: ts(ms), event: event))
    }
    func armBargeIn(_ ms: Int64) {
        entries.append(.armBargeIn(at: ts(ms)))
    }

    /// One spoken user intent turn: onset, finalized transcript, an intent tool
    /// call, the spoken acknowledgement, and its drain.
    func spokenIntent(
        _ start: Int64,
        transcript: String,
        tool: String,
        arguments: String,
        acknowledge kind: UtteranceKind = .smallTalk
    ) {
        fgCounter += 1
        let user = UtteranceID("fg-\(fgCounter)")
        fgCounter += 1
        let ack = UtteranceID("fg-\(fgCounter)")
        at(start, .audio(.speechOnset))
        at(start + 400, .foreground(.userSpeechFinal(utteranceID: user, transcript: transcript)))
        at(start + 500, .foreground(.toolCall(name: tool, argumentsJSON: arguments)))
        at(start + 600, .foreground(.agentSpeechStarted(utteranceID: ack, kind: kind)))
        at(start + 1_000, .foreground(.agentSpeechEnded(utteranceID: ack)))
        at(start + 1_100, .audio(.playbackDrained(utteranceID: ack)))
    }

    /// One assistant transcript message of the running worker turn.
    func workerMessage(_ ms: Int64, taskID: String, turnID: String, text: String) {
        transcriptSeq += 1
        at(ms, .worker(.transcriptAppended(TranscriptMessage(
            id: MessageID("msg-\(transcriptSeq)"),
            seq: transcriptSeq,
            role: .assistant,
            text: text,
            taskID: TaskID(taskID),
            turnID: TurnID(turnID),
            at: ts(ms)
        ))))
    }

    // ---- Act 0-1: connect, enter Voice Mode (seg-1), first spoken task ----
    at(0, .worker(.connected))
    at(1_000, .ui(.voiceModeRequested))
    spokenIntent(2_000,
        transcript: "Please compile the weekly report and post a summary.",
        tool: "start_task",
        arguments: #"{"instruction":"Compile the weekly report and post a summary."}"#)
    at(4_000, .worker(.turnStarted(turnID: TurnID("wturn-1"), wokenBy: .userTurn(turnID: TurnID("turn-1")))))
    workerMessage(5_000, taskID: "task-1", turnID: "wturn-1", text: "Compiling the report.")
    at(6_000, .worker(.childSpawned(childID: ChildID("child-1"), taskID: TaskID("task-1"))))
    at(7_000, .worker(.childProgress(childID: ChildID("child-1"))))
    // Tracked-child progress wake: parent turn -> spoken milestone.
    at(8_000, .worker(.turnStarted(turnID: TurnID("wturn-2"), wokenBy: .trackedChild(childID: ChildID("child-1")))))
    workerMessage(8_500, taskID: "task-1", turnID: "wturn-2", text: "Subagent is halfway through the compile.")
    // Typed passthrough inside Voice Mode (I12), while wturn-2 is awake
    // (8_000..9_000) so it lands on the worker as a follow-up.
    at(8_800, .ui(.composerSubmitted(text: "Also run the linter please.")))
    at(9_000, .worker(.turnEnded(turnID: TurnID("wturn-2"), finalText: "The subagent finished the first half of the compile.")))
    // The queued follow-up then runs as its own user-woken turn (issue #36:
    // the dispatched-turn FIFO attributes it to the linter task).
    at(10_000, .worker(.turnStarted(turnID: TurnID("wturn-2b"), wokenBy: .userTurn(turnID: TurnID("turn-2")))))
    at(11_000, .worker(.turnEnded(turnID: TurnID("wturn-2b"), finalText: "The linter run is queued.")))
    at(12_500, .worker(.queueDepth(depth: 0)))

    // ---- Act 4: tracked-child completion final, barge-in mid-announcement (I3) ----
    at(13_500, .worker(.childCompleted(childID: ChildID("child-1"))))
    at(13_600, .worker(.turnStarted(turnID: TurnID("wturn-3"), wokenBy: .trackedChild(childID: ChildID("child-1")))))
    workerMessage(13_700, taskID: "task-1", turnID: "wturn-3", text: "Compile finished.")
    armBargeIn(13_750)
    at(13_800, .worker(.turnEnded(turnID: TurnID("wturn-3"), finalText: "Compile finished: 42 files built, zero warnings.")))

    // ---- Act 5: settle-window void (I10): update_task held, then voided ----
    spokenIntent(20_000,
        transcript: "Actually, also include the lint report.",
        tool: "update_task",
        arguments: #"{"instruction":"Also include the lint report."}"#)
    at(21_500, .audio(.speechOnset))
    at(21_900, .foreground(.userSpeechFinal(utteranceID: UtteranceID("fg-void"), transcript: "Never mind, just the status.")))
    // The status question is answered directly from the live board in the
    // system message (issue #36: no status tool).
    at(22_100, .foreground(.agentSpeechStarted(utteranceID: UtteranceID("fg-void-reply"), kind: .smallTalk)))
    at(22_400, .foreground(.agentSpeechEnded(utteranceID: UtteranceID("fg-void-reply"))))
    at(22_500, .audio(.playbackDrained(utteranceID: UtteranceID("fg-void-reply"))))

    // ---- Act 6: daemon outage #1 with transcript replay (I8) ----
    at(25_000, .worker(.disconnected(reason: "socket closed by peer")))
    at(25_500, .worker(.reconnecting))
    at(26_000, .worker(.connected))
    // Replayed prefix: the daemon re-delivers seq 2 and the already-ended
    // wturn-2; both must distill to nothing new.
    at(26_100, .worker(.transcriptAppended(TranscriptMessage(
        id: MessageID("msg-replay-1"),
        seq: 2,
        role: .assistant,
        text: "Subagent is halfway through the compile.",
        taskID: TaskID("task-1"),
        turnID: TurnID("wturn-2"),
        at: ts(26_100)
    ))))
    at(26_200, .worker(.turnStarted(turnID: TurnID("wturn-2"), wokenBy: .trackedChild(childID: ChildID("child-1")))))
    at(26_300, .worker(.turnEnded(turnID: TurnID("wturn-2"), finalText: "The subagent finished the first half of the compile.")))

    // ---- Act 6.5: foreground reconnect (unexpected provider disconnect, A2) ----
    at(28_000, .foreground(.disconnected(reason: "socket closed")))

    // ---- Act 7: unsolicited heartbeat (A4) — suppressed from speech ----
    at(30_000, .worker(.turnStarted(turnID: TurnID("wturn-4"), wokenBy: .unsolicited(trigger: "standing heartbeat"))))
    at(31_000, .worker(.turnEnded(turnID: TurnID("wturn-4"), finalText: "Heartbeat check: nothing to report.")))

    // ---- Act 8: the first spoken task finishes ----
    workerMessage(35_000, taskID: "task-1", turnID: "wturn-1", text: "Report drafted.")
    at(36_000, .worker(.turnEnded(turnID: TurnID("wturn-1"), finalText: "Weekly report compiled and posted.")))
    at(36_500, .worker(.queueDepth(depth: 0)))

    // ---- Act 9: a 50-minute typed task (spanning the 55-minute rollover) ----
    at(40_000, .ui(.composerSubmitted(text: "Start a long soak simulation run.")))
    at(40_100, .worker(.turnStarted(turnID: TurnID("wturn-5"), wokenBy: .userTurn(turnID: TurnID("turn-3")))))
    at(41_000, .worker(.childSpawned(childID: ChildID("child-2"), taskID: TaskID("task-3"))))
    // Eight tracked-child milestone wakes, seven minutes apart, across the
    // rollover boundary (the rollover itself fires from the reducer's own timer
    // at segment start + 55 min).
    for step in 1...8 {
        let m = 60_000 + Int64(step - 1) * 420_000
        let turn = TurnID("wturn-ms-\(step)")
        at(m, .worker(.turnStarted(turnID: turn, wokenBy: .trackedChild(childID: ChildID("child-2")))))
        workerMessage(m + 500, taskID: "task-3", turnID: turn.rawValue, text: "Soak step \(step) of 8 complete.")
        at(m + 1_000, .worker(.turnEnded(turnID: turn, finalText: "Soak step \(step) of 8 complete.")))
    }

    // ---- Act 11: daemon outage #2 with replay, after the rollover ----
    at(3_350_000, .worker(.disconnected(reason: "socket reset")))
    at(3_350_500, .worker(.reconnecting))
    at(3_351_000, .worker(.connected))
    at(3_351_100, .worker(.transcriptAppended(TranscriptMessage(
        id: MessageID("msg-replay-2"),
        seq: 12,
        role: .assistant,
        text: "Soak step 8 of 8 complete.",
        taskID: TaskID("task-3"),
        turnID: TurnID("wturn-ms-8"),
        at: ts(3_351_100)
    ))))
    at(3_351_200, .worker(.turnStarted(turnID: TurnID("wturn-ms-8"), wokenBy: .trackedChild(childID: ChildID("child-2")))))
    at(3_351_300, .worker(.turnEnded(turnID: TurnID("wturn-ms-8"), finalText: "Soak step 8 of 8 complete.")))

    // ---- Act 12: the long task finishes (two durable finals) ----
    at(3_395_000, .worker(.childCompleted(childID: ChildID("child-2"))))
    at(3_396_000, .worker(.turnStarted(turnID: TurnID("wturn-16"), wokenBy: .trackedChild(childID: ChildID("child-2")))))
    workerMessage(3_397_000, taskID: "task-3", turnID: "wturn-16", text: "All soak checks green.")
    at(3_398_000, .worker(.turnEnded(turnID: TurnID("wturn-16"), finalText: "All soak checks are green.")))
    at(3_399_000, .worker(.turnEnded(turnID: TurnID("wturn-5"), finalText: "Soak simulation finished.")))
    at(3_401_000, .worker(.queueDepth(depth: 0)))

    // ---- Act 13: five Text <-> Voice round trips (I13) ----
    for round in 0..<5 {
        let base = 3_420_000 + Int64(round) * 60_000
        at(base, .ui(.textModeRequested))
        at(base + 5_000, .ui(.voiceModeRequested))
    }

    // ---- Act 14: one last spoken exchange in the final segment ----
    // A direct answer from the foreground itself (no tool call — the status
    // tools are gone, issue #36).
    fgCounter += 1
    let lastUser = UtteranceID("fg-\(fgCounter)")
    fgCounter += 1
    let lastAck = UtteranceID("fg-\(fgCounter)")
    at(3_670_000, .audio(.speechOnset))
    at(3_670_400, .foreground(.userSpeechFinal(utteranceID: lastUser, transcript: "Thanks, that's everything for today.")))
    at(3_670_600, .foreground(.agentSpeechStarted(utteranceID: lastAck, kind: .smallTalk)))
    at(3_671_000, .foreground(.agentSpeechEnded(utteranceID: lastAck)))
    at(3_671_100, .audio(.playbackDrained(utteranceID: lastAck)))

    return entries
}

// MARK: - The soak test

@Suite struct SoakTests {

    /// The full 61-minute virtual-clock soak: zero invariant violations on every
    /// step, bounded reducer memory, and well under 2 s of wall time.
    @Test func sixtyMinuteVirtualSoakStaysInvariantCleanAndBounded() async throws {
        let wallStart = ContinuousClock.now
        var driver = SoakDriver()
        let simEnd = ts(3_700_000)
        await driver.play(soakScript(), simEnd: simEnd)
        let wallElapsed = ContinuousClock.now - wallStart
        let h = driver.harness

        // Virtual time: 61+ minutes of simulated call, zero real sleeps.
        #expect(h.clock.now().millisecondsSinceEpoch >= 3_600_000)
        #expect(h.stepCount > 100, "expected a dense multi-step trace, got \(h.stepCount)")

        // Wall time: a 60-minute session replays in under 2 seconds.
        let wallSeconds = Double(wallElapsed.components.seconds) + Double(wallElapsed.components.attoseconds) / 1e18
        #expect(wallSeconds < 2, "soak wall time was \(wallSeconds)s")

        // I1-I15: zero violations across every single step.
        #expect(h.violations.isEmpty, "invariant violations: \(h.violations)")

        // The 55-minute rollover fired mid-run through the unified start path.
        let starts = segmentStartRecords(in: h.effectsLog)
        let ends = segmentEndRecords(in: h.effectsLog)
        #expect(starts.map(\.reason) == [
            .initialEntry, .reconnect, .rollover,
            .reentry, .reentry, .reentry, .reentry, .reentry,
        ])
        #expect(ends.map(\.reason) == [
            .disconnect, .rollover, .userExit, .userExit, .userExit, .userExit, .userExit,
        ])
        // Rollover continuity: the rolled-over segment's fresh catch-up board
        // still carries the soak task (unified start path, A2).
        let foregroundStarts = h.foreground.snapshotStarts()
        let rolloverBoard = try #require(foregroundStarts.count >= 3 ? foregroundStarts[2].board : nil)
        #expect(rolloverBoard.entries.contains { $0.taskID == TaskID("task-3") })

        // Multiple daemon outages: each loss spoken exactly once, and the
        // replayed transcript/turn prefix produced zero duplicate announcements
        // (I8).
        let speaks = speakRequests(in: h.effectsLog)
        let lostConnectionCount = speaks.filter { $0.text.contains("Lost connection") }.count
        #expect(lostConnectionCount == 2)
        let soakStepSpeaks = speaks.filter { $0.text.contains("Soak step") }
        #expect(soakStepSpeaks.count == 8)

        // Barge-in: the durable final was interrupted (flush + truncate) and
        // re-offered as a concise reminder (I3, I4, I5).
        #expect(!h.audio.snapshotFlushes().isEmpty)
        #expect(!h.foreground.snapshotTruncated().isEmpty)
        let reoffered = Dictionary(grouping: h.foreground.snapshotSpoken(), by: { $0.utteranceID })
            .filter { $0.value.count == 2 }
        #expect(!reoffered.isEmpty, "expected one interrupted durable to be re-offered")

        // Settle-window void: the update_task dispatch was never sent to the
        // daemon (I10) — the only worker prompts are the spoken start_task and
        // the long typed task (the linter passthrough is a follow-up).
        let commands = daemonCommands(in: h.effectsLog)
        let prompts = commands.filter { pair in
            if case .prompt = pair.command { return true }
            return false
        }
        #expect(prompts.count == 2)
        #expect(commands.contains { pair in
            pair.command == .prompt(text: "Start a long soak simulation run.", envelope: nil)
        })

        // I12: typed passthroughs ran byte-identical with zero foreground effects
        // (checked per step by the harness); the follow-up landed on the worker.
        #expect(commands.contains { pair in
            pair.command == .followUp(text: "Also run the linter please.", envelope: nil)
        })

        // Unsolicited heartbeats were suppressed from speech entirely.
        #expect(!speaks.contains { $0.text.contains("Heartbeat") || $0.text.contains("nothing to report") })

        // Liveness beats were spoken across the long run.
        #expect(speaks.filter { $0.kind == .liveness }.count >= 3)

        // Final state: live, healthy, and fully drained.
        #expect(h.state.session.mode == .voice(segmentID: SegmentID("seg-8")))
        #expect(h.state.voice?.floor == .open)
        #expect(h.state.voice?.speechQueue.announcements.isEmpty == true)
        #expect(h.state.session.worker == .idle)
        #expect(h.state.session.trackedChildren.isEmpty == true)

        // Bounded memory at every step of the 61 minutes.
        #expect(driver.peakQueueDepth <= 8, "speechQueue peak \(driver.peakQueueDepth)")
        #expect(driver.peakTasks <= 6, "tasks peak \(driver.peakTasks)")
        #expect(driver.peakLinks <= 16, "links peak \(driver.peakLinks)")
        #expect(driver.peakTrackedChildren <= 2, "tracked children peak \(driver.peakTrackedChildren)")
        #expect(driver.peakSeenSeqs <= 32, "seen transcript seqs peak \(driver.peakSeenSeqs)")
    }

}
