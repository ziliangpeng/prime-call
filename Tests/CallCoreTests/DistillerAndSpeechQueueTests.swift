import Testing
@testable import CallCore

// MARK: - Helpers

private func ts(_ ms: Int64) -> Timestamp {
    Timestamp(millisecondsSinceEpoch: ms)
}

private func makeSession(
    trackedChildren: [TrackedChild] = [],
    tasks: [AgentTask] = []
) -> SessionState {
    SessionState(tasks: tasks, trackedChildren: trackedChildren)
}

private func runningTask(_ id: String, phase: TaskPhase = .running) -> AgentTask {
    AgentTask(
        id: TaskID(id),
        title: id,
        instruction: "do " + id,
        origin: .typed,
        phase: phase,
        createdAt: .zero
    )
}

private func makeScheduler(floorOpenedAt openedAt: Timestamp?) -> SpeechQueueScheduler {
    var scheduler = SpeechQueueScheduler()
    if let openedAt {
        scheduler.floorChanged(to: .user, at: openedAt.adding(-1))
        scheduler.floorChanged(to: .open, at: openedAt)
    }
    return scheduler
}

@discardableResult
private func enqueue(
    _ scheduler: inout SpeechQueueScheduler,
    _ queue: inout SpeechQueue,
    id: String,
    kind: UtteranceKind,
    text: String,
    taskID: String? = nil,
    at: Timestamp
) -> EnqueueOutcome {
    scheduler.enqueue(
        id: UtteranceID(id),
        kind: kind,
        text: text,
        taskID: taskID.map(TaskID.init),
        asOfSeq: 0,
        now: at,
        into: &queue
    )
}

private func speakable(_ distillation: Distillation) -> DistilledAnnouncement? {
    if case .speakable(let announcement) = distillation { return announcement }
    return nil
}

private func unsolicited(_ distillation: Distillation) -> (trigger: String, text: String)? {
    if case .unsolicited(let trigger, let text) = distillation { return (trigger, text) }
    return nil
}

// MARK: - WorkerDistiller (A4)

@Suite struct WorkerDistillerTests {

    // MARK: needsUser heuristic (A2)

    @Test func needsUserDetectsQuestionEnding() {
        #expect(WorkerDistiller.needsUserHint(finalText: "Which option do you prefer?"))
        #expect(WorkerDistiller.needsUserHint(finalText: "Still running.\nWhat next?"))
    }

    @Test func needsUserDetectsFullWidthQuestionMark() {
        #expect(WorkerDistiller.needsUserHint(finalText: "选哪个方案？"))
        #expect(!WorkerDistiller.needsUserHint(finalText: "All tests passed."))
        #expect(!WorkerDistiller.needsUserHint(finalText: ""))
    }

    @Test func needsUserDetectsExplicitQuestionMarker() {
        #expect(WorkerDistiller.needsUserHint(finalText: "Question: pick a cluster"))
        #expect(WorkerDistiller.needsUserHint(finalText: "question: pick a cluster"))
        #expect(!WorkerDistiller.needsUserHint(finalText: "questionnaire filled in"))
    }

    // MARK: user turns

    @Test func userTurnWithoutRunningTasksDistillsDurableFinal() {
        var distiller = WorkerDistiller()
        let state = makeSession()
        distiller.distill(
            .turnStarted(turnID: TurnID("t1"), wokenBy: .userTurn(turnID: TurnID("u1"))),
            session: state
        )
        let result = distiller.distill(
            .turnEnded(turnID: TurnID("t1"), finalText: "All tests passed."),
            session: state
        )
        let announcement = speakable(result)
        #expect(announcement?.kind == .final)
        #expect(announcement?.kind.isDurable == true)
        #expect(announcement?.kind.utteranceKind == .final)
        #expect(announcement?.needsUser == false)
        #expect(announcement?.text == "All tests passed.")
        #expect(announcement?.turnID == TurnID("t1"))
    }

    @Test func userTurnAnswerNeedingUserIsFinalEvenWhileTaskRuns() {
        var distiller = WorkerDistiller()
        let state = makeSession(tasks: [runningTask("task-1")])
        distiller.distill(
            .turnStarted(turnID: TurnID("t1"), wokenBy: .userTurn(turnID: TurnID("u1"))),
            session: state
        )
        let result = distiller.distill(
            .turnEnded(turnID: TurnID("t1"), finalText: "Which option do you prefer?"),
            session: state
        )
        let announcement = speakable(result)
        #expect(announcement?.kind == .final)
        #expect(announcement?.needsUser == true)
    }

    @Test func userTurnProgressWhileTaskRunsDistillsMilestone() {
        var distiller = WorkerDistiller()
        let state = makeSession(tasks: [runningTask("task-1")])
        distiller.distill(
            .turnStarted(turnID: TurnID("t1"), wokenBy: .userTurn(turnID: TurnID("u1"))),
            session: state
        )
        let result = distiller.distill(
            .turnEnded(turnID: TurnID("t1"), finalText: "Step 3 of 5 done."),
            session: state
        )
        let announcement = speakable(result)
        #expect(announcement?.kind == .milestone)
        #expect(announcement?.kind.isDurable == false)
        #expect(announcement?.kind.utteranceKind == .milestone)
        #expect(announcement?.needsUser == false)
    }

    @Test func emptyFinalTextDistillsNothing() {
        var distiller = WorkerDistiller()
        let state = makeSession()
        distiller.distill(
            .turnStarted(turnID: TurnID("t1"), wokenBy: .userTurn(turnID: TurnID("u1"))),
            session: state
        )
        #expect(
            distiller.distill(.turnEnded(turnID: TurnID("t1"), finalText: "  \n"), session: state)
                == .nothing
        )
    }

    @Test func turnEndedWithoutStartIsStillSpeakable() {
        var distiller = WorkerDistiller()
        let state = makeSession(tasks: [runningTask("task-1")])
        let result = distiller.distill(
            .turnEnded(turnID: TurnID("t9"), finalText: "Compiling."),
            session: state
        )
        #expect(speakable(result)?.kind == .milestone)
    }

    // MARK: tracked children vs unsolicited (A4)

    @Test func trackedChildProgressWakeDistillsMilestoneNotUnsolicited() {
        var distiller = WorkerDistiller()
        let state = makeSession(
            trackedChildren: [TrackedChild(childID: ChildID("c1"), taskID: TaskID("task-1"), spawnedAt: .zero)],
            tasks: [runningTask("task-1")]
        )
        distiller.distill(
            .turnStarted(turnID: TurnID("t2"), wokenBy: .trackedChild(childID: ChildID("c1"))),
            session: state
        )
        let result = distiller.distill(
            .turnEnded(turnID: TurnID("t2"), finalText: "Halfway through."),
            session: state
        )
        let announcement = speakable(result)
        #expect(announcement?.kind == .milestone)
        #expect(announcement?.taskID == TaskID("task-1"))
        #expect(unsolicited(result) == nil)
    }

    @Test func trackedChildCompletionWakeDistillsFinal() {
        var distiller = WorkerDistiller()
        let state = makeSession(
            trackedChildren: [TrackedChild(childID: ChildID("c1"), taskID: TaskID("task-1"), spawnedAt: .zero)],
            tasks: [runningTask("task-1")]
        )
        distiller.distill(.childCompleted(childID: ChildID("c1")), session: state)
        distiller.distill(
            .turnStarted(turnID: TurnID("t2"), wokenBy: .trackedChild(childID: ChildID("c1"))),
            session: state
        )
        let result = distiller.distill(
            .turnEnded(turnID: TurnID("t2"), finalText: "Report written."),
            session: state
        )
        #expect(speakable(result)?.kind == .final)
    }

    @Test func userTurnFinalForACompletedTaskStaysFinalWithAQueuedFollowUp() {
        // Issue #36: the attributed task completed, but another task is still
        // queued — the finished task's word is a durable final, not a
        // milestone demoted by the queued follow-up.
        var distiller = WorkerDistiller()
        let state = makeSession(tasks: [
            runningTask("task-1", phase: .completed),
            runningTask("task-2", phase: .created),
        ])
        distiller.distill(
            .turnStarted(turnID: TurnID("t1"), wokenBy: .userTurn(turnID: TurnID("u1"))),
            session: state
        )
        distiller.attribute(turnID: TurnID("t1"), taskID: TaskID("task-1"))
        let result = distiller.distill(
            .turnEnded(turnID: TurnID("t1"), finalText: "Task one is done."),
            session: state
        )
        let announcement = speakable(result)
        #expect(announcement?.kind == .final)
        #expect(announcement?.taskID == TaskID("task-1"))
    }

    @Test func userTurnProgressForAStillRunningAttributedTaskDistillsMilestone() {
        var distiller = WorkerDistiller()
        let state = makeSession(tasks: [
            runningTask("task-1", phase: .running),
            runningTask("task-2", phase: .completed),
        ])
        distiller.distill(
            .turnStarted(turnID: TurnID("t1"), wokenBy: .userTurn(turnID: TurnID("u1"))),
            session: state
        )
        distiller.attribute(turnID: TurnID("t1"), taskID: TaskID("task-1"))
        let result = distiller.distill(
            .turnEnded(turnID: TurnID("t1"), finalText: "Step 2 of 5 done."),
            session: state
        )
        #expect(speakable(result)?.kind == .milestone)
    }

    @Test func trackedChildWakeWithoutRunningTaskDistillsFinal() {
        var distiller = WorkerDistiller()
        let state = makeSession(
            trackedChildren: [TrackedChild(childID: ChildID("c1"), taskID: TaskID("task-1"), spawnedAt: .zero)]
        )
        distiller.distill(
            .turnStarted(turnID: TurnID("t2"), wokenBy: .trackedChild(childID: ChildID("c1"))),
            session: state
        )
        let result = distiller.distill(
            .turnEnded(turnID: TurnID("t2"), finalText: "Everything finished."),
            session: state
        )
        #expect(speakable(result)?.kind == .final)
    }

    @Test func childWakeWithUnknownIDStillSpeakableWhenOthersTracked() {
        var distiller = WorkerDistiller()
        let state = makeSession(
            trackedChildren: [TrackedChild(childID: ChildID("c2"), taskID: nil, spawnedAt: .zero)],
            tasks: [runningTask("task-1")]
        )
        distiller.distill(
            .turnStarted(turnID: TurnID("t2"), wokenBy: .trackedChild(childID: ChildID("c1"))),
            session: state
        )
        let result = distiller.distill(
            .turnEnded(turnID: TurnID("t2"), finalText: "Making progress."),
            session: state
        )
        #expect(speakable(result)?.kind == .milestone)
        #expect(unsolicited(result) == nil)
    }

    @Test func childWakeWithNoTrackedChildrenFallsBackToUnsolicited() {
        var distiller = WorkerDistiller()
        let state = makeSession(tasks: [runningTask("task-1")])
        distiller.distill(
            .turnStarted(turnID: TurnID("t2"), wokenBy: .trackedChild(childID: ChildID("c1"))),
            session: state
        )
        let result = distiller.distill(
            .turnEnded(turnID: TurnID("t2"), finalText: "Orphan wake."),
            session: state
        )
        let unsolicitedTurn = unsolicited(result)
        #expect(unsolicitedTurn?.trigger == "child:c1")
        #expect(unsolicitedTurn?.text == "Orphan wake.")
        #expect(speakable(result) == nil)
    }

    @Test func unsolicitedHeartbeatIsNeverSpeakable() {
        var distiller = WorkerDistiller()
        let state = makeSession(tasks: [runningTask("task-1")])
        let start = distiller.distill(
            .turnStarted(turnID: TurnID("t3"), wokenBy: .unsolicited(trigger: "heartbeat")),
            session: state
        )
        #expect(unsolicited(start)?.trigger == "heartbeat")
        #expect(unsolicited(start)?.text == "")
        let end = distiller.distill(
            .turnEnded(turnID: TurnID("t3"), finalText: "Heartbeat fired."),
            session: state
        )
        #expect(unsolicited(end)?.text == "Heartbeat fired.")
        #expect(speakable(start) == nil)
        #expect(speakable(end) == nil)
    }

    // MARK: worker health

    @Test func disconnectedDistillsDurableError() {
        var distiller = WorkerDistiller()
        let withReason = speakable(
            distiller.distill(.disconnected(reason: "socket closed"), session: makeSession())
        )
        #expect(withReason?.kind == .error)
        #expect(withReason?.kind.isDurable == true)
        #expect(withReason?.kind.utteranceKind == .error)
        #expect(withReason?.text == "Lost connection to the worker: socket closed.")

        let withoutReason = speakable(
            distiller.distill(.disconnected(reason: nil), session: makeSession())
        )
        #expect(withoutReason?.text == "Lost connection to the worker.")
    }

    @Test func stalledAndReconnectingDistillLiveness() {
        var distiller = WorkerDistiller()
        let stalled = speakable(distiller.distill(.stalled, session: makeSession()))
        #expect(stalled?.kind == .liveness)
        #expect(stalled?.kind.isDurable == false)
        let reconnecting = speakable(distiller.distill(.reconnecting, session: makeSession()))
        #expect(reconnecting?.kind == .liveness)
        #expect(reconnecting?.text == "Reconnecting to the worker.")
    }

    // MARK: bookkeeping events

    @Test func bookkeepingEventsDistillNothing() {
        var distiller = WorkerDistiller()
        let state = makeSession()
        let events: [WorkerEvent] = [
            .connected,
            .queueDepth(depth: 3),
            .childSpawned(childID: ChildID("c1"), taskID: TaskID("task-1")),
            .childProgress(childID: ChildID("c1")),
            .childCompleted(childID: ChildID("c1")),
        ]
        for event in events {
            #expect(distiller.distill(event, session: state) == .nothing)
        }
    }

    @Test func transcriptWatermarkStampsAnnouncements() {
        var distiller = WorkerDistiller()
        let state = makeSession()
        distiller.distill(
            .transcriptAppended(TranscriptMessage(
                id: MessageID("m1"), seq: 7, role: .assistant, text: "working",
                taskID: TaskID("task-1"), turnID: TurnID("t1"), at: ts(100)
            )),
            session: state
        )
        distiller.distill(
            .turnStarted(turnID: TurnID("t1"), wokenBy: .userTurn(turnID: TurnID("u1"))),
            session: state
        )
        let result = distiller.distill(
            .turnEnded(turnID: TurnID("t1"), finalText: "Done."),
            session: state
        )
        #expect(speakable(result)?.asOfSeq == 7)
        #expect(speakable(result)?.taskID == TaskID("task-1"))
    }
}

// MARK: - SpeechQueueScheduler (A4)

@Suite struct SpeechQueueSchedulerTests {

    // MARK: Open-floor delay (A4: >= 700 ms)

    @Test func openFloorDelayHoldsGrantUntil700Milliseconds() {
        var scheduler = makeScheduler(floorOpenedAt: ts(1_000))
        var queue = SpeechQueue()
        enqueue(&scheduler, &queue, id: "a1", kind: .final, text: "Done.", at: ts(1_000))

        #expect(scheduler.nextGrant(queue: &queue, now: ts(1_699)) == nil)
        let grant = scheduler.nextGrant(queue: &queue, now: ts(1_700))
        #expect(grant?.utteranceID == UtteranceID("a1"))
        #expect(grant?.text == "Done.")
        #expect(grant?.kind == .final)
        #expect(grant?.isReminder == false)
    }

    @Test func unknownOpenedAtGrantsImmediately() {
        var scheduler = makeScheduler(floorOpenedAt: nil)
        var queue = SpeechQueue()
        enqueue(&scheduler, &queue, id: "a1", kind: .final, text: "Done.", at: ts(5_000))
        #expect(scheduler.nextGrant(queue: &queue, now: ts(5_000)) != nil)
    }

    @Test func nonOpenFloorBlocksGrant() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        enqueue(&scheduler, &queue, id: "a1", kind: .final, text: "Done.", at: ts(0))
        scheduler.floorChanged(
            to: .agent(utteranceID: UtteranceID("x"), kind: .milestone),
            at: ts(100)
        )
        #expect(scheduler.nextGrant(queue: &queue, now: ts(100_000)) == nil)
    }

    // MARK: Post-ack quiet window (A4: 4 s)

    @Test func postAckQuietWindowBlocksUntilFourSeconds() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        scheduler.markDispatchAcknowledged(at: ts(5_000))
        enqueue(&scheduler, &queue, id: "a1", kind: .final, text: "Done.", at: ts(5_000))

        #expect(scheduler.nextGrant(queue: &queue, now: ts(8_999)) == nil)
        #expect(scheduler.nextGrant(queue: &queue, now: ts(9_000)) != nil)
    }

    @Test func openFloorDelayAndQuietWindowCombine() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        scheduler.markDispatchAcknowledged(at: ts(100))
        enqueue(&scheduler, &queue, id: "a1", kind: .final, text: "Done.", at: ts(100))

        // The open-floor delay (until 800 ms) passes first; the quiet window (until
        // 4_100 ms) holds longer.
        #expect(scheduler.nextGrant(queue: &queue, now: ts(700)) == nil)
        #expect(scheduler.nextGrant(queue: &queue, now: ts(4_099)) == nil)
        #expect(scheduler.nextGrant(queue: &queue, now: ts(4_100)) != nil)
    }

    // MARK: Grant protocol (A4, I4)

    @Test func grantMarksInFlightAndDispatchedButNotDelivered() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        enqueue(&scheduler, &queue, id: "a1", kind: .final, text: "Done.", at: ts(0))

        let grant = scheduler.nextGrant(queue: &queue, now: ts(700))
        #expect(grant?.utteranceID == UtteranceID("a1"))
        #expect(scheduler.inFlight == UtteranceID("a1"))
        #expect(queue.announcements.first?.delivery == .dispatched)
        // I4: a grant alone never reaches `delivered`.
        #expect(queue.announcements.first?.delivery != .delivered)
        // One grant at a time.
        enqueue(&scheduler, &queue, id: "a2", kind: .final, text: "Also done.", at: ts(701))
        #expect(scheduler.nextGrant(queue: &queue, now: ts(100_000)) == nil)
    }

    @Test func playbackDrainedMarksDeliveredAndClearsInFlight() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        enqueue(&scheduler, &queue, id: "a1", kind: .final, text: "Done.", at: ts(0))
        enqueue(&scheduler, &queue, id: "a2", kind: .final, text: "Also done.", at: ts(1))
        _ = scheduler.nextGrant(queue: &queue, now: ts(700))

        let delivered = scheduler.playbackDrained(utteranceID: UtteranceID("a1"), queue: &queue)
        #expect(delivered?.delivery == .delivered)
        #expect(delivered?.id == UtteranceID("a1"))
        #expect(scheduler.inFlight == nil)
        #expect(queue.announcements.map(\.id) == [UtteranceID("a2")])

        // The next announcement can be granted once the floor re-opens.
        scheduler.floorChanged(to: .draining, at: ts(800))
        scheduler.floorChanged(to: .open, at: ts(900))
        let nextGrant = scheduler.nextGrant(queue: &queue, now: ts(1_600))
        #expect(nextGrant?.utteranceID == UtteranceID("a2"))
    }

    @Test func playbackDrainedForUnknownUtteranceIsNil() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        #expect(
            scheduler.playbackDrained(utteranceID: UtteranceID("nope"), queue: &queue) == nil
        )
    }

    @Test func grantOnEmptyQueueReturnsNil() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        #expect(scheduler.nextGrant(queue: &queue, now: ts(1_000)) == nil)
    }

    // MARK: Milestone spacing (A4: >= 12 s per task)

    @Test func milestoneSpacingPerTaskHoldsTwelveSeconds() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        enqueue(&scheduler, &queue, id: "m1", kind: .milestone, text: "First.", taskID: "A", at: ts(0))
        let firstGrant = scheduler.nextGrant(queue: &queue, now: ts(700))
        #expect(firstGrant?.utteranceID == UtteranceID("m1"))
        _ = scheduler.playbackDrained(utteranceID: UtteranceID("m1"), queue: &queue)
        scheduler.floorChanged(to: .draining, at: ts(750))
        scheduler.floorChanged(to: .open, at: ts(800))

        enqueue(&scheduler, &queue, id: "m2", kind: .milestone, text: "Second.", taskID: "A", at: ts(900))
        // Spacing anchor is the first grant at 700 ms: the next milestone of task A
        // waits until 12_700 ms.
        #expect(scheduler.nextGrant(queue: &queue, now: ts(1_600)) == nil)
        #expect(scheduler.nextGrant(queue: &queue, now: ts(12_699)) == nil)
        #expect(scheduler.nextGrant(queue: &queue, now: ts(12_700))?.utteranceID == UtteranceID("m2"))
    }

    @Test func milestoneSpacingIsPerTask() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        enqueue(&scheduler, &queue, id: "m1", kind: .milestone, text: "First.", taskID: "A", at: ts(0))
        _ = scheduler.nextGrant(queue: &queue, now: ts(700))
        _ = scheduler.playbackDrained(utteranceID: UtteranceID("m1"), queue: &queue)
        scheduler.floorChanged(to: .draining, at: ts(750))
        scheduler.floorChanged(to: .open, at: ts(800))

        // A milestone of a different task is not held by task A's spacing.
        enqueue(&scheduler, &queue, id: "m2", kind: .milestone, text: "Other.", taskID: "B", at: ts(900))
        let grant = scheduler.nextGrant(queue: &queue, now: ts(1_600))
        #expect(grant?.utteranceID == UtteranceID("m2"))
    }

    @Test func durableFinalJumpsAheadOfSpacingHeldMilestone() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        enqueue(&scheduler, &queue, id: "m1", kind: .milestone, text: "First.", taskID: "A", at: ts(0))
        _ = scheduler.nextGrant(queue: &queue, now: ts(700))
        _ = scheduler.playbackDrained(utteranceID: UtteranceID("m1"), queue: &queue)
        scheduler.floorChanged(to: .draining, at: ts(750))
        scheduler.floorChanged(to: .open, at: ts(800))

        // Task A's next milestone is spacing-held; task B's durable final is not.
        enqueue(&scheduler, &queue, id: "m2", kind: .milestone, text: "Second.", taskID: "A", at: ts(900))
        enqueue(&scheduler, &queue, id: "f1", kind: .final, text: "B done.", taskID: "B", at: ts(1_000))
        let grant = scheduler.nextGrant(queue: &queue, now: ts(1_700))
        #expect(grant?.utteranceID == UtteranceID("f1"))
    }

    // MARK: Milestone coalescing (A4: latest wins)

    @Test func pendingMilestoneOfSameTaskCoalescesToLatest() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        let first = enqueue(&scheduler, &queue, id: "m1", kind: .milestone, text: "10%.", taskID: "A", at: ts(0))
        #expect(first == .queued)
        let second = enqueue(&scheduler, &queue, id: "m2", kind: .milestone, text: "40%.", taskID: "A", at: ts(500))
        #expect(second == .coalescedMilestone(replaced: UtteranceID("m1")))

        #expect(queue.announcements.count == 1)
        #expect(queue.announcements.first?.id == UtteranceID("m2"))
        #expect(queue.announcements.first?.text == "40%.")

        let grant = scheduler.nextGrant(queue: &queue, now: ts(700))
        #expect(grant?.text == "40%.")
    }

    @Test func milestonesOfDifferentTasksDoNotCoalesce() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        enqueue(&scheduler, &queue, id: "m1", kind: .milestone, text: "A.", taskID: "A", at: ts(0))
        let outcome = enqueue(&scheduler, &queue, id: "m2", kind: .milestone, text: "B.", taskID: "B", at: ts(100))
        #expect(outcome == .queued)
        #expect(queue.announcements.count == 2)
    }

    @Test func inFlightMilestoneIsNotCoalesced() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        enqueue(&scheduler, &queue, id: "m1", kind: .milestone, text: "10%.", taskID: "A", at: ts(0))
        _ = scheduler.nextGrant(queue: &queue, now: ts(700))

        let outcome = enqueue(&scheduler, &queue, id: "m2", kind: .milestone, text: "40%.", taskID: "A", at: ts(800))
        #expect(outcome == .queued)
        #expect(queue.announcements.count == 2)
    }

    // MARK: Speech TTL (A4: 20 s milestones, durable never expires)

    @Test func milestoneExpiresAfterTwentySeconds() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        scheduler.floorChanged(to: .user, at: ts(100))
        enqueue(&scheduler, &queue, id: "m1", kind: .milestone, text: "40%.", taskID: "A", at: ts(1_000))

        // Just before the TTL the milestone is still speakable.
        #expect(scheduler.sweepExpired(queue: &queue, now: ts(20_999)).isEmpty)
        scheduler.floorChanged(to: .open, at: ts(20_299))
        let grant = scheduler.nextGrant(queue: &queue, now: ts(20_999))
        #expect(grant?.utteranceID == UtteranceID("m1"))
        _ = scheduler.playbackDrained(utteranceID: UtteranceID("m1"), queue: &queue)

        // At the TTL an unspoken milestone expires and is dropped.
        scheduler.floorChanged(to: .user, at: ts(21_100))
        enqueue(&scheduler, &queue, id: "m2", kind: .milestone, text: "50%.", taskID: "B", at: ts(22_000))
        let expired = scheduler.sweepExpired(queue: &queue, now: ts(42_000))
        #expect(expired.map(\.id) == [UtteranceID("m2")])
        #expect(expired.first?.delivery == .expired)
        #expect(queue.announcements.isEmpty)
        scheduler.floorChanged(to: .open, at: ts(42_100))
        #expect(scheduler.nextGrant(queue: &queue, now: ts(100_000)) == nil)
    }

    @Test func livenessCarriesTwentySecondTTL() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        enqueue(&scheduler, &queue, id: "l1", kind: .liveness, text: "Still working.", at: ts(1_000))
        #expect(queue.announcements.first?.expiresAt == ts(21_000))

        let expired = scheduler.sweepExpired(queue: &queue, now: ts(21_000))
        #expect(expired.map(\.id) == [UtteranceID("l1")])
    }

    @Test func durableAnnouncementsNeverExpire() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        enqueue(&scheduler, &queue, id: "f1", kind: .final, text: "Done.", taskID: "A", at: ts(1_000))
        enqueue(&scheduler, &queue, id: "e1", kind: .error, text: "Failed.", taskID: "A", at: ts(1_001))
        #expect(queue.announcements.allSatisfy { $0.expiresAt == nil })

        #expect(scheduler.sweepExpired(queue: &queue, now: ts(1_000_000)).isEmpty)
        let grant = scheduler.nextGrant(queue: &queue, now: ts(1_000_000))
        #expect(grant != nil)
    }

    @Test func durableFinalSupersedesPendingMilestonesOfSameTask() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        enqueue(&scheduler, &queue, id: "m1", kind: .milestone, text: "40%.", taskID: "A", at: ts(0))
        enqueue(&scheduler, &queue, id: "m2", kind: .milestone, text: "80%.", taskID: "A", at: ts(100))
        let outcome = enqueue(&scheduler, &queue, id: "f1", kind: .final, text: "Done.", taskID: "A", at: ts(200))
        #expect(outcome == .supersededPending(taskID: TaskID("A"), dropped: [UtteranceID("m2")]))

        #expect(queue.announcements.map(\.id) == [UtteranceID("f1")])
        let grant = scheduler.nextGrant(queue: &queue, now: ts(700))
        #expect(grant?.utteranceID == UtteranceID("f1"))
    }

    // MARK: Interrupt: partial re-offer (A4, I3)

    @Test func interruptedDurableBecomesPartialWithOneSentenceReminder() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        enqueue(
            &scheduler, &queue, id: "f1", kind: .final,
            text: "The build failed. See the log for details. A fix is coming.", at: ts(0)
        )
        _ = scheduler.nextGrant(queue: &queue, now: ts(700))

        let outcome = scheduler.interrupt(utteranceID: UtteranceID("f1"), queue: &queue)
        #expect(outcome == .reoffered(utteranceID: UtteranceID("f1"), reminderText: "The build failed."))
        #expect(queue.announcements.first?.delivery == .partial)
        #expect(scheduler.inFlight == nil)
    }

    @Test func partialIsReofferedOnNextOpenFloorAndDrainsDelivered() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        enqueue(
            &scheduler, &queue, id: "f1", kind: .final,
            text: "The build failed. See the log for details.", at: ts(0)
        )
        _ = scheduler.nextGrant(queue: &queue, now: ts(700))
        _ = scheduler.interrupt(utteranceID: UtteranceID("f1"), queue: &queue)

        // The user spoke; the floor re-opens at 5_000 ms.
        scheduler.floorChanged(to: .user, at: ts(4_000))
        scheduler.floorChanged(to: .open, at: ts(5_000))
        #expect(scheduler.nextGrant(queue: &queue, now: ts(5_699)) == nil)

        let reminderGrant = scheduler.nextGrant(queue: &queue, now: ts(5_700))
        #expect(reminderGrant?.utteranceID == UtteranceID("f1"))
        #expect(reminderGrant?.text == "The build failed.")
        #expect(reminderGrant?.isReminder == true)
        #expect(scheduler.inFlight == UtteranceID("f1"))

        let delivered = scheduler.playbackDrained(utteranceID: UtteranceID("f1"), queue: &queue)
        #expect(delivered?.delivery == .delivered)
        #expect(queue.announcements.isEmpty)
        #expect(scheduler.reminders[UtteranceID("f1")] == nil)
    }

    @Test func reInterruptedReminderStaysOneSentence() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        enqueue(
            &scheduler, &queue, id: "f1", kind: .error,
            text: "The cluster is down. Retry scheduled.", at: ts(0)
        )
        _ = scheduler.nextGrant(queue: &queue, now: ts(700))
        _ = scheduler.interrupt(utteranceID: UtteranceID("f1"), queue: &queue)
        // The reminder itself is granted and interrupted again.
        scheduler.floorChanged(to: .open, at: ts(5_000))
        _ = scheduler.nextGrant(queue: &queue, now: ts(5_700))
        let second = scheduler.interrupt(utteranceID: UtteranceID("f1"), queue: &queue)
        #expect(second == .reoffered(utteranceID: UtteranceID("f1"), reminderText: "The cluster is down."))
    }

    @Test func interruptedNonDurableIsNotSpokenAndDropped() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        enqueue(&scheduler, &queue, id: "m1", kind: .milestone, text: "40% done.", taskID: "A", at: ts(0))
        _ = scheduler.nextGrant(queue: &queue, now: ts(700))

        let outcome = scheduler.interrupt(utteranceID: UtteranceID("m1"), queue: &queue)
        #expect(outcome == .notSpoken(utteranceID: UtteranceID("m1")))
        #expect(queue.announcements.isEmpty)
        #expect(scheduler.inFlight == nil)
        scheduler.floorChanged(to: .open, at: ts(5_000))
        #expect(scheduler.nextGrant(queue: &queue, now: ts(100_000)) == nil)
    }

    @Test func interruptUnknownUtteranceIsNotInQueue() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        #expect(scheduler.interrupt(utteranceID: UtteranceID("nope"), queue: &queue) == .notInQueue)
    }

    // MARK: Interrupt re-offer threshold (issue #36)

    @Test func interruptAfterMoreThanOneSecondPlayedNeverReoffers() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        enqueue(&scheduler, &queue, id: "f1", kind: .final, text: "The build finished. 42 tests passed.", at: ts(0))
        _ = scheduler.nextGrant(queue: &queue, now: ts(700))

        let outcome = scheduler.interrupt(
            utteranceID: UtteranceID("f1"),
            queue: &queue,
            playedMilliseconds: 1_001
        )
        #expect(outcome == .interruptedNoReoffer(utteranceID: UtteranceID("f1")))
        #expect(queue.announcements.first?.delivery == .partial)
        // The partial stays in the queue as an audit record (I5) and is never
        // re-granted, however long the floor stays open.
        scheduler.floorChanged(to: .open, at: ts(5_000))
        #expect(scheduler.nextGrant(queue: &queue, now: ts(1_000_000)) == nil)
    }

    @Test func interruptAtOrBelowOneSecondPlayedStillReoffers() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        enqueue(&scheduler, &queue, id: "f1", kind: .final, text: "The build finished. 42 tests passed.", at: ts(0))
        _ = scheduler.nextGrant(queue: &queue, now: ts(700))

        // Exactly 1 s is not "more than 1 s": the reminder is re-offered.
        let atThreshold = scheduler.interrupt(
            utteranceID: UtteranceID("f1"),
            queue: &queue,
            playedMilliseconds: 1_000
        )
        #expect(atThreshold == .reoffered(utteranceID: UtteranceID("f1"), reminderText: "The build finished."))
        // So is any shorter position, and an unknown one (typed runs).
        _ = scheduler.nextGrant(queue: &queue, now: ts(100_000))
        let shortPlayed = scheduler.interrupt(utteranceID: UtteranceID("f1"), queue: &queue, playedMilliseconds: 200)
        #expect(shortPlayed == .reoffered(utteranceID: UtteranceID("f1"), reminderText: "The build finished."))
        _ = scheduler.nextGrant(queue: &queue, now: ts(200_000))
        let unknownPlayed = scheduler.interrupt(utteranceID: UtteranceID("f1"), queue: &queue)
        #expect(unknownPlayed == .reoffered(utteranceID: UtteranceID("f1"), reminderText: "The build finished."))
    }

    @Test func lateInterruptOfAReofferDropsTheReminderForGood() {
        var scheduler = makeScheduler(floorOpenedAt: ts(0))
        var queue = SpeechQueue()
        enqueue(&scheduler, &queue, id: "f1", kind: .final, text: "The cluster is down. Recovery started.", at: ts(0))
        _ = scheduler.nextGrant(queue: &queue, now: ts(700))
        // First interrupt: little played, a reminder is armed.
        _ = scheduler.interrupt(utteranceID: UtteranceID("f1"), queue: &queue, playedMilliseconds: 100)
        // The reminder is granted again, then interrupted late.
        _ = scheduler.nextGrant(queue: &queue, now: ts(100_000))
        let late = scheduler.interrupt(utteranceID: UtteranceID("f1"), queue: &queue, playedMilliseconds: 3_000)
        #expect(late == .interruptedNoReoffer(utteranceID: UtteranceID("f1")))
        scheduler.floorChanged(to: .open, at: ts(200_000))
        #expect(scheduler.nextGrant(queue: &queue, now: ts(1_000_000)) == nil)
    }

    // MARK: Liveness backoff (A4: 25 s -> 60 s -> 120 s, max 2 consecutive)

    @Test func livenessBackoffGrowsAndCapsWithoutContent() {
        var scheduler = SpeechQueueScheduler()
        scheduler.noteNewContent(at: ts(0))
        #expect(scheduler.nextLivenessInterval() == 25_000)

        scheduler.recordLivenessBeat()
        #expect(scheduler.nextLivenessInterval() == 60_000)

        scheduler.recordLivenessBeat()
        // Two consecutive beats without new content: stop scheduling (A4).
        #expect(scheduler.nextLivenessInterval() == nil)
    }

    @Test func newContentResetsConsecutiveCap() {
        var scheduler = SpeechQueueScheduler()
        scheduler.noteNewContent(at: ts(0))
        scheduler.recordLivenessBeat()
        scheduler.recordLivenessBeat()
        #expect(scheduler.nextLivenessInterval() == nil)

        scheduler.noteNewContent(at: ts(200_000))
        #expect(scheduler.consecutiveLivenessBeats == 0)
        #expect(scheduler.nextLivenessInterval() != nil)
    }

    @Test func backoffRampReaches120WithInterleavedContent() {
        var scheduler = SpeechQueueScheduler()
        scheduler.noteNewContent(at: ts(0))
        #expect(scheduler.nextLivenessInterval() == 25_000)
        scheduler.recordLivenessBeat()

        scheduler.noteNewContent(at: ts(30_000))
        #expect(scheduler.nextLivenessInterval() == 60_000)
        scheduler.recordLivenessBeat()

        // The ramp advanced twice; with the consecutive cap reset by content, the
        // 120 s step is reachable.
        scheduler.noteNewContent(at: ts(100_000))
        #expect(scheduler.nextLivenessInterval() == 120_000)
        scheduler.recordLivenessBeat()
        scheduler.noteNewContent(at: ts(230_000))
        #expect(scheduler.nextLivenessInterval() == 120_000)
    }

    @Test func enqueueingContentResetsLivenessCap() {
        var scheduler = SpeechQueueScheduler()
        var queue = SpeechQueue()
        scheduler.noteNewContent(at: ts(0))
        scheduler.recordLivenessBeat()
        scheduler.recordLivenessBeat()
        #expect(scheduler.nextLivenessInterval() == nil)

        // A milestone enqueued through the scheduler counts as new content.
        enqueue(&scheduler, &queue, id: "m1", kind: .milestone, text: "40%.", taskID: "A", at: ts(150_000))
        #expect(scheduler.lastContentAt == ts(150_000))
        #expect(scheduler.nextLivenessInterval() != nil)
    }

    @Test func livenessEnqueueDoesNotResetCap() {
        var scheduler = SpeechQueueScheduler()
        var queue = SpeechQueue()
        scheduler.noteNewContent(at: ts(0))
        scheduler.recordLivenessBeat()
        scheduler.recordLivenessBeat()
        #expect(scheduler.nextLivenessInterval() == nil)

        enqueue(&scheduler, &queue, id: "l1", kind: .liveness, text: "Still working.", at: ts(150_000))
        #expect(scheduler.nextLivenessInterval() == nil)
    }
}
