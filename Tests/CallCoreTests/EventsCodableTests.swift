import Testing
import Foundation
@testable import CallCore

// MARK: - Fixtures (synthetic only)

private func segmentID(_ raw: String) -> SegmentID { SegmentID(raw) }
private func utteranceID(_ raw: String) -> UtteranceID { UtteranceID(raw) }
private func turnID(_ raw: String) -> TurnID { TurnID(raw) }
private func taskID(_ raw: String) -> TaskID { TaskID(raw) }
private func childID(_ raw: String) -> ChildID { ChildID(raw) }
private func sessionID(_ raw: String) -> SessionID { SessionID(raw) }

private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
    let data = try JSONEncoder().encode(value)
    return try JSONDecoder().decode(T.self, from: data)
}

// MARK: - Events

@Test func audioEventRoundTrip() throws {
    let events: [AudioEvent] = [
        .speechOnset,
        .bargeInTentative,
        .bargeInConfirmed,
        .speechEnded,
        .playbackDrained(utteranceID: utteranceID("utt-1")),
        .routeChanged,
    ]
    for event in events {
        #expect(try roundTrip(event) == event)
    }
}

@Test func foregroundEventRoundTrip() throws {
    let events: [ForegroundEvent] = [
        .connected(providerID: "f1-realtime"),
        .disconnected(reason: "socket closed"),
        .disconnected(reason: nil),
        .userSpeechFinal(utteranceID: utteranceID("utt-1"), transcript: "Start a build please"),
        .agentSpeechStarted(utteranceID: utteranceID("utt-2"), kind: .milestone),
        .agentSpeechDelta(utteranceID: utteranceID("utt-2"), text: "Still working"),
        .agentSpeechEnded(utteranceID: utteranceID("utt-2")),
        .chatCompleted(utteranceID: utteranceID("utt-2")),
        .toolCall(name: "start_task", argumentsJSON: #"{"instruction": "run tests"}"#),
        .toolResult(name: "start_task", status: "dispatched"),
        .error(message: "provider timed out"),
        .turnFinished(utteranceID: utteranceID("utt-1"), spoke: false),
        .turnFinished(utteranceID: utteranceID("utt-2"), spoke: true),
        .speakFailed(utteranceID: utteranceID("utt-3")),
    ]
    for event in events {
        #expect(try roundTrip(event) == event)
    }
}

@Test func workerEventRoundTrip() throws {
    let events: [WorkerEvent] = [
        .connected,
        .disconnected(reason: "daemon stopped"),
        .transcriptAppended(TranscriptMessage(
            id: MessageID("msg-1"), seq: 1, role: .assistant,
            text: "Done.", taskID: taskID("task-1"), turnID: turnID("turn-1"),
            at: Timestamp(millisecondsSinceEpoch: 1_000)
        )),
        .turnStarted(turnID: turnID("turn-1"), wokenBy: .userTurn(turnID: turnID("turn-0"))),
        .turnStarted(turnID: turnID("turn-2"), wokenBy: .trackedChild(childID: childID("child-1"))),
        .turnStarted(turnID: turnID("turn-3"), wokenBy: .unsolicited(trigger: "heartbeat")),
        .turnEnded(turnID: turnID("turn-1"), finalText: "All tests passed."),
        .queueDepth(depth: 0),
        .childSpawned(childID: childID("child-1"), taskID: taskID("task-1")),
        .childProgress(childID: childID("child-1")),
        .childCompleted(childID: childID("child-1")),
        .stalled,
        .reconnecting,
    ]
    for event in events {
        #expect(try roundTrip(event) == event)
    }
}

@Test func timerEventRoundTrip() throws {
    let events: [TimerEvent] = [
        .settleWindowElapsed,
        .speechTTLExpired(utteranceID: utteranceID("utt-1")),
        .livenessBeat,
        .quietWindowElapsed,
        .openFloorElapsed,
        .rolloverDue(segmentID: segmentID("seg-1")),
        .floorStuckElapsed(utteranceID: utteranceID("utt-1")),
        .floorStuckElapsed(utteranceID: nil),
    ]
    for event in events {
        #expect(try roundTrip(event) == event)
    }
}

@Test func uiEventRoundTrip() throws {
    let events: [UIEvent] = [
        .voiceModeRequested,
        .textModeRequested,
        .composerSubmitted(text: "Hello from a fake session."),
        .stopPressed,
        .pillTapped,
    ]
    for event in events {
        #expect(try roundTrip(event) == event)
    }
}

@Test func callEventRoundTrip() throws {
    let events: [CallEvent] = [
        .audio(.playbackDrained(utteranceID: utteranceID("utt-1"))),
        .foreground(.agentSpeechStarted(utteranceID: utteranceID("utt-2"), kind: .final)),
        .worker(.turnEnded(turnID: turnID("turn-1"), finalText: "Done.")),
        .timer(.rolloverDue(segmentID: segmentID("seg-1"))),
        .ui(.composerSubmitted(text: "typed message")),
    ]
    for event in events {
        #expect(try roundTrip(event) == event)
    }
}

@Test func timestampedEventRoundTrip() throws {
    let stamped = TimestampedEvent(
        at: Timestamp(millisecondsSinceEpoch: 1_234),
        event: .audio(.speechOnset)
    )
    #expect(try roundTrip(stamped) == stamped)
}

// MARK: - Effects

@Test func callEffectRoundTrip() throws {
    let board = TaskBoard(entries: [
        TaskBoardEntry(taskID: taskID("task-1"), title: "Run tests", summary: "running", phase: .running),
    ])
    let effects: [CallEffect] = [
        .daemonCommand(turnID: turnID("turn-1"), command: .prompt(text: "run tests", envelope: "voice envelope text")),
        .daemonCommand(turnID: turnID("turn-2"), command: .followUp(text: "also lint", envelope: nil)),
        .daemonCommand(turnID: turnID("turn-3"), command: .steer(text: "only the core module", envelope: "voice envelope text")),
        .daemonCommand(turnID: turnID("turn-4"), command: .abort),
        .foregroundStart(sessionID: sessionID("session-alpha"), segmentID: segmentID("seg-1"), board: board),
        .foregroundStop,
        .speak(utteranceID: utteranceID("utt-1"), text: "Still working.", kind: .liveness),
        .truncate(utteranceID: utteranceID("utt-1")),
        .startCapture,
        .stopCapture,
        .duckPlayback(decibels: -12),
        .flushPlayback(utteranceID: utteranceID("utt-1")),
        .setPlaybackEpoch(utteranceID: utteranceID("utt-2")),
        .sidecarAppend(.latencyStamp(.init(
            segmentID: segmentID("seg-1"), utteranceID: utteranceID("utt-1"),
            kind: .dispatchToAck, milliseconds: 200,
            at: Timestamp(millisecondsSinceEpoch: 1_000)
        ))),
        .scheduleTimer(TimerRequest(
            kind: .settleWindow, fireAt: Timestamp(millisecondsSinceEpoch: 1_200)
        )),
        .scheduleTimer(TimerRequest(
            kind: .livenessBeat, everyMilliseconds: 25_000
        )),
        .cancelTimer(.livenessBeat),
    ]
    for effect in effects {
        #expect(try roundTrip(effect) == effect)
    }
}

// MARK: - Timer request

@Test func timerRequestCarriesPayloads() throws {
    let ttl = TimerRequest(
        kind: .speechTTL,
        fireAt: Timestamp(millisecondsSinceEpoch: 21_000),
        utteranceID: utteranceID("utt-1")
    )
    #expect(ttl.utteranceID == utteranceID("utt-1"))
    #expect(ttl.everyMilliseconds == nil)

    let rollover = TimerRequest(
        kind: .rollover,
        fireAt: Timestamp(millisecondsSinceEpoch: 3_600_000),
        segmentID: segmentID("seg-1")
    )
    #expect(rollover.segmentID == segmentID("seg-1"))

    #expect(try roundTrip(ttl) == ttl)
    #expect(try roundTrip(rollover) == rollover)
}
