import Testing
import Foundation
@testable import CallCore

// MARK: - Identifiers

@Test func callIDDebugDescriptionUsesTagLabel() {
    #expect(TaskID("task-1").description == "task:task-1")
    #expect(UtteranceID("utt-1").description == "utterance:utt-1")
}

@Test func callIDOrderingFollowsRawValue() {
    #expect(TaskID("a") < TaskID("b"))
    #expect(!(TaskID("b") < TaskID("a")))
    #expect(TaskID("same") == TaskID("same"))
}

// MARK: - Timestamp

@Test func timestampArithmetic() {
    let base = Timestamp(millisecondsSinceEpoch: 1_000)
    #expect(base.adding(1_200) == Timestamp(millisecondsSinceEpoch: 2_200))
    #expect(base.adding(-100) == Timestamp(millisecondsSinceEpoch: 900))
    #expect(base.milliseconds(until: base.adding(500)) == 500)
    #expect(base < base.adding(1))
}

// MARK: - needsUser heuristic (A2)

@Test func needsUserHintDetectsQuestionEndings() {
    #expect(SessionState.needsUserHint(finalText: "Which option do you prefer?"))
    #expect(SessionState.needsUserHint(finalText: "选哪个方案？"))
}

@Test func needsUserHintIgnoresNonQuestions() {
    #expect(!SessionState.needsUserHint(finalText: "All tests passed."))
    #expect(!SessionState.needsUserHint(finalText: "Done!\nNext step follows."))
    #expect(!SessionState.needsUserHint(finalText: ""))
}

@Test func needsUserHintTrimsTrailingWhitespace() {
    #expect(SessionState.needsUserHint(finalText: "Which option?  \n"))
    #expect(SessionState.needsUserHint(finalText: "Still running...\nWhat next? \t"))
}

// MARK: - TaskBoard compaction (A2)

@Test func taskBoardCompactsOverlongSummaries() {
    let long = String(repeating: "x", count: TaskBoard.maxEntryCharacters + 50)
    let entry = TaskBoardEntry(taskID: TaskID("task-1"), title: "Big task", summary: long, phase: .running)
    let board = TaskBoard(entries: [entry])
    let compacted = board.entries[0]
    #expect(compacted.summary.count == TaskBoard.maxEntryCharacters)
    #expect(compacted.summary.hasSuffix("..."))
    #expect(compacted.taskID == entry.taskID)
    #expect(compacted.title == entry.title)
    #expect(compacted.phase == entry.phase)
}

@Test func taskBoardKeepsShortSummaries() {
    let entry = TaskBoardEntry(taskID: TaskID("task-1"), title: "Small task", summary: "running", phase: .running)
    let board = TaskBoard(entries: [entry])
    #expect(board.entries[0].summary == "running")
}

// MARK: - HeldDispatch settle window (A4, I10)

@Test func heldDispatchSettlesAfterWindow() {
    let held = HeldDispatch(
        request: .startTask(instruction: "run tests", title: "Tests"),
        turnID: TurnID("turn-1"),
        heldAt: Timestamp(millisecondsSinceEpoch: 10_000)
    )
    #expect(!held.isSettled(at: Timestamp(millisecondsSinceEpoch: 11_199)))
    #expect(held.isSettled(at: Timestamp(millisecondsSinceEpoch: 11_200)))
    #expect(held.isSettled(at: Timestamp(millisecondsSinceEpoch: 12_000)))

    // Push-to-talk settle window (issue #35): zero — the dispatch is settled
    // the instant it is held.
    let immediate = HeldDispatch(
        request: .startTask(instruction: "run tests", title: "Tests"),
        turnID: TurnID("turn-1"),
        heldAt: Timestamp(millisecondsSinceEpoch: 5_000),
        settleWindowMilliseconds: 0
    )
    #expect(immediate.isSettled(at: Timestamp(millisecondsSinceEpoch: 5_000)))
}

// MARK: - Announcement durability (A4)

@Test func durableAnnouncementsNeverExpire() {
    let final = Announcement(
        id: UtteranceID("utt-1"), kind: .final, text: "Done.",
        asOfSeq: 3, createdAt: .zero, expiresAt: nil
    )
    let liveness = Announcement(
        id: UtteranceID("utt-2"), kind: .liveness, text: "Still working.",
        asOfSeq: 3, createdAt: .zero, expiresAt: Timestamp(millisecondsSinceEpoch: 20_000)
    )
    #expect(final.isDurable)
    #expect(!liveness.isDurable)
    let queue = SpeechQueue(announcements: [final, liveness])
    #expect(queue.durable == [final])
}

// MARK: - Links (I15)

@Test func linksLookupByUtterance() {
    let link = UtteranceLink(
        utteranceID: UtteranceID("utt-1"),
        segmentID: SegmentID("seg-1"),
        transcript: "Start a build please",
        disposition: .dispatched(turnID: TurnID("turn-1"))
    )
    let links = Links(utterances: [link])
    #expect(links.link(for: UtteranceID("utt-1")) == link)
    #expect(links.link(for: UtteranceID("utt-9")) == nil)
}

// MARK: - Default state

@Test func defaultCallStateIsTextModeWithNoVoice() {
    let state = CallState()
    #expect(state.session.mode == .text)
    #expect(state.session.worker == .offline)
    #expect(state.session.tasks.isEmpty)
    #expect(state.session.trackedChildren.isEmpty)
    #expect(!state.session.needsUser)
    #expect(state.voice == nil)
}

// MARK: - State Codable round-trip (flight recorder foundation)

@Test func callStateRoundTripsThroughJSON() throws {
    let state = CallState(
        session: SessionState(
            mode: .voice(segmentID: SegmentID("seg-1")),
            worker: .running,
            tasks: [
                AgentTask(
                    id: TaskID("task-1"), title: "Run tests",
                    instruction: "run the test suite",
                    origin: .voice(segmentID: SegmentID("seg-1")),
                    phase: .running,
                    createdAt: Timestamp(millisecondsSinceEpoch: 1_000)
                ),
            ],
            trackedChildren: [
                TrackedChild(
                    childID: ChildID("child-1"), taskID: TaskID("task-1"),
                    spawnedAt: Timestamp(millisecondsSinceEpoch: 1_100)
                ),
            ],
            queueSteer: QueueSteerState(queuedFollowUps: ["also lint"], pendingSteer: nil),
            needsUser: true
        ),
        voice: VoiceState(
            segmentID: SegmentID("seg-1"),
            floor: .agent(utteranceID: UtteranceID("utt-1"), kind: .milestone),
            speechQueue: SpeechQueue(announcements: [
                Announcement(
                    id: UtteranceID("utt-2"), taskID: TaskID("task-1"), kind: .final,
                    text: "Done.", asOfSeq: 7,
                    createdAt: Timestamp(millisecondsSinceEpoch: 2_000)
                ),
            ]),
            links: Links(utterances: [
                UtteranceLink(
                    utteranceID: UtteranceID("utt-0"), segmentID: SegmentID("seg-1"),
                    transcript: "Run tests", disposition: .dispatched(turnID: TurnID("turn-1"))
                ),
            ]),
            taskBoard: TaskBoard(entries: [
                TaskBoardEntry(taskID: TaskID("task-1"), title: "Run tests", summary: "running", phase: .running),
            ]),
            heldDispatch: HeldDispatch(
                request: .startTask(instruction: "run tests", title: "Tests"),
                turnID: TurnID("turn-1"),
                heldAt: Timestamp(millisecondsSinceEpoch: 1_500)
            )
        )
    )
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    let data = try encoder.encode(state)
    let decoded = try decoder.decode(CallState.self, from: data)
    #expect(decoded == state)
}
