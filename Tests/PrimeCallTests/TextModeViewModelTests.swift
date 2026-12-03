import Testing
import Foundation

import CallCore
import DaemonKit

@testable import PrimeCall

// MARK: - TextModeViewModel (issue #12)
//
// Deterministic tests against the scripted FakeTextDaemon: session listing and the
// ⌘K switcher, streaming transcript assembly, hidden-context filtering, composer
// prompt/follow-up/steer/stop (I12, P6), and disconnect/reconnect state.

@MainActor
private func makeModel(_ fake: FakeTextDaemon) -> TextModeViewModel {
    TextModeViewModel(service: fake)
}

@MainActor
private func startedModel(
    sessions: [DaemonClient.SessionSummary],
    snapshot: [TranscriptMessage] = []
) async throws -> (TextModeViewModel, FakeTextDaemon) {
    let fake = FakeTextDaemon()
    await fake.setSessions(sessions)
    await fake.setSnapshotMessages(snapshot)
    let model = makeModel(fake)
    await model.start()
    return (model, fake)
}

// MARK: - Lifecycle and session listing

@Test @MainActor func startConnectsListsAndAttachesFirstSession() async throws {
    let sessions = [
        DaemonClient.SessionSummary(activeSessionId: "session-alpha", sessionName: "alpha"),
        DaemonClient.SessionSummary(activeSessionId: "session-beta", sessionName: "beta"),
    ]
    let snapshot = [fixtureMessage(id: "s1", seq: -1, role: .assistant, text: "Hello from a fake session.")]
    let (model, fake) = try await startedModel(sessions: sessions, snapshot: snapshot)

    #expect(await fake.connectCount == 1)
    #expect(model.connection == .connected)
    #expect(model.currentSessionID == "session-alpha")
    #expect(model.sessions.count == 2)
    #expect(model.currentSessionTitle == "alpha")
    let seeded = await waitUntil { model.transcript.count == 1 }
    #expect(seeded, "attach snapshot should seed the transcript")
    #expect(model.transcript.first?.text == "Hello from a fake session.")
}

@Test @MainActor func startIsIdempotent() async throws {
    let sessions = [
        DaemonClient.SessionSummary(activeSessionId: "session-alpha", sessionName: "alpha"),
        DaemonClient.SessionSummary(activeSessionId: "session-beta", sessionName: "beta"),
    ]
    let fake = FakeTextDaemon()
    await fake.setSessions(sessions)
    let model = makeModel(fake)

    // The window's .task can re-run; only the first start() may connect.
    await model.start()
    await model.start()
    await model.start(preferredSessionID: "session-beta")

    #expect(await fake.connectCount == 1)
    #expect(await fake.attachCalls == ["session-alpha"])
    #expect(model.currentSessionID == "session-alpha")
}

@Test @MainActor func startWithPreferredSessionAttachesIt() async throws {
    let sessions = [
        DaemonClient.SessionSummary(activeSessionId: "session-alpha", sessionName: "alpha"),
        DaemonClient.SessionSummary(activeSessionId: "session-beta", sessionName: "beta"),
    ]
    let fake = FakeTextDaemon()
    await fake.setSessions(sessions)
    let model = makeModel(fake)
    await model.start(preferredSessionID: "session-beta")

    #expect(model.currentSessionID == "session-beta")
    #expect(await fake.attachCalls == ["session-beta"])
}

@Test @MainActor func connectFailureShowsOfflineWithError() async throws {
    let fake = FakeTextDaemon()
    await fake.setFailConnect(true)
    let model = makeModel(fake)
    await model.start()

    #expect(model.connection == .offline)
    #expect(model.statusBanner == .offline)
    #expect(model.lastError != nil)
    #expect(model.currentSessionID == nil)
}

// MARK: - ⌘K switcher: search/filter, create, switch

@Test @MainActor func switcherSearchFiltersByNameIDAndFile() async throws {
    let sessions = [
        DaemonClient.SessionSummary(activeSessionId: "session-alpha", sessionName: "alpha"),
        DaemonClient.SessionSummary(activeSessionId: "session-beta", sessionName: "beta worker"),
        DaemonClient.SessionSummary(
            activeSessionId: "session-gamma",
            sessionName: nil,
            sessionFile: "~/.prime/agent/sessions/gamma-file.jsonl"
        ),
    ]
    let (model, _) = try await startedModel(sessions: sessions)

    #expect(SessionSwitcherFilter.filter(model.sessions, query: "").count == 3)
    #expect(SessionSwitcherFilter.filter(model.sessions, query: "   ").count == 3)
    // Name, case-insensitive.
    #expect(
        SessionSwitcherFilter.filter(model.sessions, query: "BETA").map(\.activeSessionId)
            == ["session-beta"]
    )
    // Id substring.
    #expect(
        SessionSwitcherFilter.filter(model.sessions, query: "gamma").map(\.activeSessionId)
            == ["session-gamma"]
    )
    // Saved-file path.
    #expect(
        SessionSwitcherFilter.filter(model.sessions, query: "gamma-file").count == 1
    )
    #expect(SessionSwitcherFilter.filter(model.sessions, query: "nothing-matches").isEmpty)
}

@Test @MainActor func switchSessionDetachesThenAttachesAndResets() async throws {
    let sessions = [
        DaemonClient.SessionSummary(activeSessionId: "session-alpha", sessionName: "alpha"),
        DaemonClient.SessionSummary(activeSessionId: "session-beta", sessionName: "beta"),
    ]
    let (model, fake) = try await startedModel(
        sessions: sessions,
        snapshot: [fixtureMessage(id: "s1", seq: -1, role: .user, text: "old session content")]
    )
    _ = await waitUntil { !model.transcript.isEmpty }
    // Only the first attach carries a snapshot; beta attaches empty.
    await fake.setSnapshotMessages([])
    await fake.emit(.turnStarted(turnID: TurnID("t1"), wokenBy: .unsolicited(trigger: "test")))

    await model.switchSession(to: "session-beta")

    #expect(await fake.detachCount == 1)
    #expect(await fake.attachCalls == ["session-alpha", "session-beta"])
    #expect(model.currentSessionID == "session-beta")
    #expect(model.transcript.isEmpty)
    #expect(model.worker == .idle)
    // Switching to the current session is a no-op.
    await model.switchSession(to: "session-beta")
    #expect(await fake.detachCount == 1)
}

@Test @MainActor func createSessionCreatesAttachesAndRefreshes() async throws {
    let sessions = [DaemonClient.SessionSummary(activeSessionId: "session-alpha", sessionName: "alpha")]
    let (model, fake) = try await startedModel(sessions: sessions)

    await model.createSession(cwd: "/tmp", provider: nil, model: nil)

    #expect(await fake.createCalls == [.init(cwd: "/tmp", provider: nil, model: nil)])
    #expect(model.currentSessionID == "session-created-1")
    #expect(model.currentSessionTitle == "created-1")
    #expect(model.sessions.contains { $0.activeSessionId == "session-created-1" })
    // Creating while attached detaches the old session first.
    #expect(await fake.detachCount == 1)
}

// MARK: - Streaming transcript assembly

@Test @MainActor func transcriptStreamsInAndMarksLiveAssistantRow() async throws {
    let (model, fake) = try await startedModel(
        sessions: [DaemonClient.SessionSummary(activeSessionId: "session-alpha", sessionName: "alpha")]
    )

    await fake.emitTurn(
        messages: [
            (role: .user, text: "List the files."),
            (role: .tool, text: "exit 0\n42 files"),
            (role: .assistant, text: "Found 42 files."),
        ],
        finalText: "Found 42 files."
    )

    let assembled = await waitUntil { model.rows.count == 3 }
    #expect(assembled, "turn messages should stream into the transcript")
    #expect(model.worker == .idle)

    var roles: [TranscriptRole] = []
    for row in model.rows {
        if case .chat(let message) = row.kind { roles.append(message.role) }
        if case .toolActivity(let message) = row.kind { roles.append(message.role) }
    }
    #expect(roles == [.user, .tool, .assistant])

    // While running, the last assistant row is flagged streaming; after turn end it is not.
    await fake.emit(.turnStarted(turnID: TurnID("t2"), wokenBy: .unsolicited(trigger: "test")))
    _ = await fake.emitMessage(id: "a2", role: .assistant, text: "Working…")
    let live = await waitUntil {
        model.rows.last.map { row in
            row.isStreaming && row.message.role == .assistant
        } == true
    }
    #expect(live, "last assistant row should be flagged streaming while the turn runs")
}

@Test @MainActor func hiddenAndSystemMessagesNeverRender() async throws {
    let (model, fake) = try await startedModel(
        sessions: [DaemonClient.SessionSummary(activeSessionId: "session-alpha", sessionName: "alpha")]
    )

    // A hidden custom message (`display: false`) that leaked past DaemonKit would
    // arrive as a system-role row: it must never render (I12/S1 defense in depth).
    await fake.emitTurn(
        messages: [
            (role: .system, text: "hidden context: the secret word is BRAVO."),
            (role: .user, text: "hello"),
            (role: .assistant, text: "hi"),
            (role: .assistant, text: ""),  // empty assistant message: no row
        ],
        finalText: "hi"
    )

    let settled = await waitUntil { model.rows.count == 2 }
    #expect(settled)
    #expect(model.rows.allSatisfy { row in
        row.message.text != "hidden context: the secret word is BRAVO."
    })
    #expect(model.transcript.count == 4)  // kept in the transcript, not rendered
}

@Test @MainActor func replayedMessageIDReplacesInsteadOfDuplicating() async throws {
    let (model, fake) = try await startedModel(
        sessions: [DaemonClient.SessionSummary(activeSessionId: "session-alpha", sessionName: "alpha")]
    )

    await fake.emit(.transcriptAppended(fixtureMessage(id: "m7", seq: 7, role: .assistant, text: "part")))
    _ = await fake.emit(.transcriptAppended(fixtureMessage(id: "m7", seq: 7, role: .assistant, text: "part one two")))

    let deduped = await waitUntil { model.transcript.count == 1 && model.rows.first?.message.text == "part one two" }
    #expect(deduped, "a replayed message id must replace in place, never duplicate (I8)")
}

// MARK: - Composer: prompt, follow-up, steer, stop (I12, P6)

@Test @MainActor func idleSendPromptsByteIdenticalText() async throws {
    let (model, fake) = try await startedModel(
        sessions: [DaemonClient.SessionSummary(activeSessionId: "session-alpha", sessionName: "alpha")]
    )
    let tricky = "Line 1\n\ttabbed, emoji 🚀, \"quotes\", trailing spaces   \n\nand a trailing newline\n"

    model.composerText = tricky
    await model.send()

    #expect(await fake.promptCalls == [.init(text: tricky, asFollowUp: false)])
    #expect(model.composerText.isEmpty)
    #expect(model.lastError == nil)
}

@Test @MainActor func runningSendQueuesFollowUpAndShowsIt() async throws {
    let (model, fake) = try await startedModel(
        sessions: [DaemonClient.SessionSummary(activeSessionId: "session-alpha", sessionName: "alpha")]
    )
    await fake.emit(.turnStarted(turnID: TurnID("t1"), wokenBy: .unsolicited(trigger: "test")))
    _ = await waitUntil { model.isRunning }

    model.composerText = "When done, also check the logs."
    await model.send()

    #expect(await fake.promptCalls.map(\.asFollowUp) == [true])
    let shown = await waitUntil { model.pendingFollowUps == ["When done, also check the logs."] }
    #expect(shown, "queued follow-up should be visible")
    #expect(model.composerText.isEmpty)
    // The daemon's queue-depth event (S1: immediate session_action_update) lands.
    _ = await waitUntil { model.queueDepth == 1 }
}

@Test @MainActor func steerWhileRunningSendsExactText() async throws {
    let (model, fake) = try await startedModel(
        sessions: [DaemonClient.SessionSummary(activeSessionId: "session-alpha", sessionName: "alpha")]
    )
    await fake.emit(.turnStarted(turnID: TurnID("t1"), wokenBy: .unsolicited(trigger: "test")))
    _ = await waitUntil { model.isRunning }

    model.composerText = "Actually, use PINEAPPLE."
    await model.steer()

    #expect(await fake.steerCalls == ["Actually, use PINEAPPLE."])
    #expect(model.composerText.isEmpty)
    // Steer while idle is a no-op.
    await fake.emit(.turnEnded(turnID: TurnID("t1"), finalText: "done"))
    _ = await waitUntil { !model.isRunning }
    model.composerText = "late steer"
    await model.steer()
    #expect(await fake.steerCalls.count == 1)
}

@Test @MainActor func stopAbortsClearsQueueAndReturnsToIdle() async throws {
    let (model, fake) = try await startedModel(
        sessions: [DaemonClient.SessionSummary(activeSessionId: "session-alpha", sessionName: "alpha")]
    )
    await fake.emit(.turnStarted(turnID: TurnID("t1"), wokenBy: .unsolicited(trigger: "test")))
    _ = await waitUntil { model.isRunning }
    model.composerText = "queued follow-up"
    await model.send()
    _ = await waitUntil { model.queueDepth == 1 }

    await model.stopWorker()

    #expect(await fake.stopCount == 1)
    let stopped = await waitUntil { !model.isRunning && model.pendingFollowUps.isEmpty && model.queueDepth == 0 }
    #expect(stopped, "stop should end the turn and drop the queue (P6)")
    #expect(model.isStopping == false)
    // The next composer message is admitted after resume_queue.
    model.composerText = "next message"
    await model.send()
    #expect(await fake.promptCalls.count == 2)
}

@Test @MainActor func stopWhileIdleWithEmptyQueueIsNoOp() async throws {
    let (model, fake) = try await startedModel(
        sessions: [DaemonClient.SessionSummary(activeSessionId: "session-alpha", sessionName: "alpha")]
    )

    await model.stopWorker()

    #expect(await fake.stopCount == 0)
}

@Test @MainActor func promptFailureKeepsDraftAndSurfacesError() async throws {
    let (model, fake) = try await startedModel(
        sessions: [DaemonClient.SessionSummary(activeSessionId: "session-alpha", sessionName: "alpha")]
    )
    await fake.setFailPrompt(true)

    model.composerText = "must not be lost"
    await model.send()

    #expect(model.composerText == "must not be lost")
    #expect(model.lastError != nil)
}

// MARK: - Worker status and needs-input

@Test @MainActor func questionFinalTextSetsNeedsInputBanner() async throws {
    let (model, fake) = try await startedModel(
        sessions: [DaemonClient.SessionSummary(activeSessionId: "session-alpha", sessionName: "alpha")]
    )

    await fake.emitTurn(messages: [], finalText: "Deploy now, or wait for review?")
    _ = await waitUntil { model.worker == .needsInput }

    #expect(model.statusBanner == .needsInput)

    await fake.emitTurn(messages: [], finalText: "Deployed. Done.")
    _ = await waitUntil { model.worker == .idle }
    #expect(model.statusBanner == nil)
}

@Test @MainActor func childSpawnAndCompletionDriveActiveChildren() async throws {
    let (model, fake) = try await startedModel(
        sessions: [DaemonClient.SessionSummary(activeSessionId: "session-alpha", sessionName: "alpha")]
    )

    await fake.emit(.childSpawned(childID: ChildID("sub-1"), taskID: nil))
    await fake.emit(.childSpawned(childID: ChildID("sub-2"), taskID: nil))
    let two = await waitUntil { model.activeChildren.count == 2 }
    #expect(two)

    await fake.emit(.childCompleted(childID: ChildID("sub-1")))
    let one = await waitUntil { model.activeChildren.map(\.rawValue) == ["sub-2"] }
    #expect(one)
}

// MARK: - Disconnect / reconnect indicator

@Test @MainActor func disconnectReconnectCycleDrivesBanner() async throws {
    let (model, fake) = try await startedModel(
        sessions: [DaemonClient.SessionSummary(activeSessionId: "session-alpha", sessionName: "alpha")]
    )
    #expect(model.statusBanner == nil)

    await fake.emit(.disconnected(reason: "socket closed"))
    let offline = await waitUntil { model.connection == .offline }
    #expect(offline)
    #expect(model.statusBanner == .offline)

    await fake.emit(.reconnecting)
    let reconnecting = await waitUntil { model.connection == .reconnecting }
    #expect(reconnecting)
    #expect(model.statusBanner == .reconnecting)

    await fake.emit(.connected)
    let back = await waitUntil { model.connection == .connected && model.statusBanner == nil }
    #expect(back)
}
