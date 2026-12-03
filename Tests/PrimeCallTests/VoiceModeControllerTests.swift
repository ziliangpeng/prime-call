import Foundation
import Testing

import CallCore
import DaemonKit

@testable import PrimeCall

// MARK: - Mock typed-speech foreground

/// Scriptable `TypedSpeechForegroundVoice` mock: the exact seam `TextForegroundProvider`
/// implements, with canned turns, for deterministic `VoiceModeController` tests.
final class MockTypedForeground: TypedSpeechForegroundVoice, @unchecked Sendable {
    enum Style: Equatable {
        /// Spoken acknowledgement, then the intent tool call (the order the real
        /// provider emits when one reply carries both).
        case toolAndAck(tool: String)
        /// `userSpeechFinal` only — speech still being processed at exit (I15).
        case silent
    }

    struct StartRecord: Equatable {
        let segmentID: SegmentID
        let boardEntryCount: Int
    }

    struct SpeakRecord: Equatable {
        let utteranceID: UtteranceID
        let text: String
        let kind: UtteranceKind
    }

    private let lock = NSLock()
    private let channel: ForegroundEventChannel
    private var style: Style
    private var utteranceCount = 0
    /// Test knob: hold the typed utterance's speech open (no `agentSpeechEnded`)
    /// until it is truncated, so a streaming utterance is deterministically
    /// interrupt-able with zero timing dependence.
    var holdUtteranceOpen = false

    /// Synchronous scoped locking (NSLock is unavailable directly inside async
    /// contexts under Swift 6 concurrency checking).
    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private(set) var starts: [StartRecord] = []
    private(set) var stops = 0
    private(set) var submissions: [String] = []
    private(set) var speaks: [SpeakRecord] = []
    private(set) var truncates: [UtteranceID] = []

    init(channel: ForegroundEventChannel, style: Style = .toolAndAck(tool: "start_task")) {
        self.channel = channel
        self.style = style
    }

    let providerID = "mock-typed-voice"
    let capabilities = ForegroundCapabilities(
        supportsTruncation: true,
        supportsOutOfBandResponses: true,
        supportsHiddenPrefixMessages: false
    )

    // MARK: TypedSpeechForegroundVoice

    func start(sessionID: SessionID, segmentID: SegmentID, board: TaskBoard) async throws {
        withLock { starts.append(StartRecord(segmentID: segmentID, boardEntryCount: board.entries.count)) }
        channel.send(.connected(providerID: providerID))
    }

    func stop() async {
        withLock { stops += 1 }
        channel.send(.disconnected(reason: nil))
    }

    func sendUserSpeech(utteranceID: UtteranceID, transcript: String) async throws {
        // The controller routes typed-as-speech through `submitTypedUtterance`; a call
        // here would mean the raw seam was used directly.
        submissions.append("(raw sendUserSpeech) \(transcript)")
    }

    func speak(utteranceID: UtteranceID, text: String, kind: UtteranceKind) async throws {
        withLock { speaks.append(SpeakRecord(utteranceID: utteranceID, text: text, kind: kind)) }
        channel.send(.agentSpeechStarted(utteranceID: utteranceID, kind: kind))
        channel.send(.agentSpeechDelta(utteranceID: utteranceID, text: text))
        channel.send(.agentSpeechEnded(utteranceID: utteranceID))
    }

    func truncate(utteranceID: UtteranceID) async throws {
        withLock { truncates.append(utteranceID) }
    }

    @discardableResult
    func submitTypedUtterance(_ text: String) async throws -> UtteranceID {
        var utteranceID = UtteranceID("typed_0")
        var style = Style.toolAndAck(tool: "start_task")
        var holdOpen = false
        withLock {
            submissions.append(text)
            utteranceCount += 1
            utteranceID = UtteranceID("typed_\(utteranceCount)")
            style = self.style
            holdOpen = holdUtteranceOpen
        }
        channel.send(.userSpeechFinal(utteranceID: utteranceID, transcript: text))
        switch style {
        case .toolAndAck(let tool):
            channel.send(.agentSpeechStarted(utteranceID: utteranceID, kind: .smallTalk))
            channel.send(.agentSpeechDelta(utteranceID: utteranceID, text: "On it."))
            if !holdOpen {
                channel.send(.agentSpeechEnded(utteranceID: utteranceID))
            }
            channel.send(.toolCall(name: tool, argumentsJSON: Self.argumentsJSON(instruction: text)))
            channel.send(.toolResult(name: tool, status: "dispatched"))
        case .silent:
            break
        }
        return utteranceID
    }

    // MARK: Snapshots (synchronous, lock-guarded)

    var startCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return starts.count
    }

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stops
    }

    var speakCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return speaks.count
    }

    var speakRecords: [SpeakRecord] {
        lock.lock()
        defer { lock.unlock() }
        return speaks
    }

    var submissionTexts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return submissions
    }

    private static func argumentsJSON(instruction: String) -> String {
        guard
            let data = try? JSONSerialization.data(withJSONObject: ["instruction": instruction]),
            let json = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return json
    }
}

/// Records every foreground provider the controller's factory built.
final class MockForegroundFactory: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var mocks: [MockTypedForeground] = []
    private(set) var instructions: [String] = []
    var style: MockTypedForeground.Style = .toolAndAck(tool: "start_task")

    func make(_ instructions: String, _ channel: ForegroundEventChannel) throws -> MockTypedForeground {
        lock.lock()
        defer { lock.unlock() }
        let mock = MockTypedForeground(channel: channel, style: style)
        mocks.append(mock)
        self.instructions.append(instructions)
        return mock
    }

    var lastMock: MockTypedForeground? {
        lock.lock()
        defer { lock.unlock() }
        return mocks.last
    }
}

/// Digester mock: tags the distilled text so tests can prove the announcement ran
/// through the out-of-band digester seam (A3).
actor MockDigester: DigesterProtocol {
    func speechText(for message: TranscriptMessage, board: TaskBoard) -> String {
        "Digested: \(message.text)"
    }
}

// MARK: - Async polling

/// Polls an async condition (actor state) until it holds or the timeout elapses.
@discardableResult
func waitUntilAsync(
    timeout: TimeInterval = 4,
    _ condition: @Sendable () async -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

// MARK: - Tests

/// `VoiceModeController` scenario tests (issue #13): the M3 typed-as-speech loop over
/// the real `CallReducer`, a scripted daemon, and a mock typed-speech foreground.
@MainActor
struct VoiceModeControllerTests {
    // MARK: Fixtures

    private func makeController(
        daemon: FakeTextDaemon,
        factory: MockForegroundFactory,
        digester: (any DigesterProtocol)? = nil
    ) -> VoiceModeController {
        VoiceModeController(
            sessionID: SessionID("session-alpha"),
            service: daemon,
            digester: digester,
            makeForeground: { instructions, channel in
                try factory.make(instructions, channel)
            }
        )
    }

    private func enterVoice(_ voice: VoiceModeController) async {
        await voice.requestVoiceMode(externalSession: false)
        let active = await waitUntil { voice.isVoiceActive }
        #expect(active)
    }

    // MARK: Enter mid-run + settle window (A4, I13)

    @Test func enterMidRunDispatchesFollowUpAfterSettleWindow() async {
        let daemon = FakeTextDaemon()
        let factory = MockForegroundFactory()
        let voice = makeController(daemon: daemon, factory: factory)
        await voice.start()

        // A worker turn is already running when Voice Mode is requested.
        await daemon.emit(.connected)
        await daemon.emit(.turnStarted(turnID: TurnID("wturn-1"), wokenBy: .userTurn(turnID: TurnID("seed"))))
        await waitUntil { voice.workerState == .running }

        await enterVoice(voice)
        #expect(voice.activeSegmentID == SegmentID("seg-1"))
        #expect(voice.floorBadge == .open)
        #expect(voice.providerID == "mock-typed-voice")

        await voice.submitSimulatedSpeech("Summarize the deploy notes")
        await waitUntil { voice.isHoldingDispatch }
        #expect(voice.lastUserCaption == "Summarize the deploy notes")

        // Nothing reaches the daemon before the 1.2 s settle window elapses.
        let beforeWindow = await daemon.promptCalls
        #expect(beforeWindow.isEmpty)

        // After the window: one follow-up (the pre-entry turn is still running),
        // byte-identical to the spoken instruction.
        let dispatched = await waitUntilAsync(timeout: 5) { await daemon.promptCalls.count == 1 }
        #expect(dispatched)
        let calls = await daemon.promptCalls
        #expect(calls.map(\.text) == ["Summarize the deploy notes"])
        #expect(calls.map(\.asFollowUp) == [true])
        let abortsAfterDispatch = await daemon.stopCount
        #expect(abortsAfterDispatch == 0)
    }

    // MARK: Exit mid-flight (I13, I14)

    @Test func exitMidFlightFlushesHeldDispatchWithZeroAbort() async {
        let daemon = FakeTextDaemon()
        let factory = MockForegroundFactory()
        let voice = makeController(daemon: daemon, factory: factory)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)

        await voice.submitSimulatedSpeech("Write a haiku about sea shells")
        await waitUntil { voice.isHoldingDispatch }

        await voice.endVoiceMode()

        let exited = await waitUntil {
            if case .text = voice.mode { return true }
            return false
        }
        #expect(exited)
        // I14: the held start_task flushed as a prompt (worker was idle).
        let dispatched = await waitUntilAsync { await daemon.promptCalls.count == 1 }
        #expect(dispatched)
        let calls = await daemon.promptCalls
        #expect(calls.map(\.text) == ["Write a haiku about sea shells"])
        #expect(calls.map(\.asFollowUp) == [false])
        // I13: exit never aborts the worker.
        let aborts = await daemon.stopCount
        #expect(aborts == 0)
        // The foreground segment ended.
        #expect(factory.lastMock?.stopCount == 1)
        #expect(voice.pendingComposerDraft == nil)
        #expect(voice.invariantViolations.isEmpty)
    }

    // MARK: Unprocessed speech -> composer draft (I15)

    @Test func exitConvertsUnprocessedSpeechToComposerDraft() async {
        let daemon = FakeTextDaemon()
        let factory = MockForegroundFactory()
        factory.style = .silent
        let voice = makeController(daemon: daemon, factory: factory)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)

        await voice.submitSimulatedSpeech("One more thing about the logs")
        await waitUntil { voice.floorBadge == .thinking }

        await voice.endVoiceMode()
        let draft = await waitUntil { voice.pendingComposerDraft != nil }
        #expect(draft)
        #expect(voice.pendingComposerDraft == "One more thing about the logs")

        // The composer adopts the draft exactly once.
        #expect(voice.adoptComposerDraft() == "One more thing about the logs")
        #expect(voice.adoptComposerDraft() == nil)

        let commands = await daemon.promptCalls
        let aborts = await daemon.stopCount
        #expect(commands.isEmpty)
        #expect(aborts == 0)
    }

    // MARK: Re-enter 3x

    @Test func reEnterThreeTimesCleanly() async {
        let daemon = FakeTextDaemon()
        let factory = MockForegroundFactory()
        let voice = makeController(daemon: daemon, factory: factory)
        await voice.start()
        await daemon.emit(.connected)

        for round in 1...3 {
            await enterVoice(voice)
            #expect(voice.activeSegmentID == SegmentID("seg-\(round)"))
            #expect(voice.floorBadge == .open)
            await voice.endVoiceMode()
            let exited = await waitUntil {
                if case .text = voice.mode { return true }
                return false
            }
            #expect(exited)
        }

        #expect(factory.mocks.count == 3)
        for mock in factory.mocks {
            #expect(mock.startCount == 1)
            #expect(mock.stopCount == 1)
        }
        let aborts = await daemon.stopCount
        let commands = await daemon.promptCalls
        #expect(aborts == 0)
        #expect(commands.isEmpty)
        #expect(voice.lastError == nil)
        #expect(voice.invariantViolations.isEmpty)
    }

    // MARK: Typed composer bypasses ForegroundVoice (I12)

    @Test func typedComposerDuringVoiceBypassesForeground() async {
        let daemon = FakeTextDaemon()
        let factory = MockForegroundFactory()
        let voice = makeController(daemon: daemon, factory: factory)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)

        await voice.submitTypedComposer("Hello exact bytes")

        let dispatched = await waitUntilAsync { await daemon.promptCalls.count == 1 }
        #expect(dispatched)
        let calls = await daemon.promptCalls
        let hidden = await daemon.promptHiddenContexts
        // Byte-identical: same text, plain prompt, no voice envelope.
        #expect(calls.map(\.text) == ["Hello exact bytes"])
        #expect(calls.map(\.asFollowUp) == [false])
        #expect(hidden.count == 1 && hidden[0] == nil)

        // The foreground voice never saw the typed message.
        #expect(factory.lastMock?.submissionTexts.isEmpty == true)
        #expect(factory.lastMock?.speakCount == 0)
        let aborts = await daemon.stopCount
        #expect(aborts == 0)
    }

    // MARK: External session confirmation (P4)

    @Test func externalSessionEntryNeedsOneTimeConfirmation() async {
        let daemon = FakeTextDaemon()
        let factory = MockForegroundFactory()
        let voice = makeController(daemon: daemon, factory: factory)
        await voice.start()
        await daemon.emit(.connected)

        // First request on an external session: confirmation, no entry.
        await voice.requestVoiceMode(externalSession: true)
        #expect(voice.pendingEntryConfirmation)
        #expect(!voice.isVoiceActive)
        #expect(factory.mocks.isEmpty)

        // Declining keeps Text Mode.
        voice.cancelVoiceModeEntry()
        #expect(!voice.pendingEntryConfirmation)
        #expect(factory.mocks.isEmpty)

        // Second request: confirmation again, then the user confirms.
        await voice.requestVoiceMode(externalSession: true)
        #expect(voice.pendingEntryConfirmation)
        await voice.confirmVoiceModeEntry()
        await waitUntil { voice.isVoiceActive }
        #expect(!voice.pendingEntryConfirmation)

        // One-time: after the segment ends, re-entry needs no confirmation.
        await voice.endVoiceMode()
        await waitUntil {
            if case .text = voice.mode { return true }
            return false
        }
        await voice.requestVoiceMode(externalSession: true)
        #expect(!voice.pendingEntryConfirmation)
        await waitUntil { voice.isVoiceActive }
        #expect(factory.mocks.count == 2)
    }

    // MARK: Soft autonomy gate (P5)

    @Test func softGateDefaultsOnAndReachesForegroundInstructions() async {
        let daemon = FakeTextDaemon()
        let factory = MockForegroundFactory()
        let voice = makeController(daemon: daemon, factory: factory)
        await voice.start()
        await daemon.emit(.connected)

        #expect(voice.askBeforeWrite)

        await enterVoice(voice)
        #expect(factory.instructions.count == 1)
        #expect(factory.instructions[0].contains("Autonomy soft gate"))
        #expect(factory.instructions[0].contains(CallPrompts.foregroundVoiceSystemPrompt))

        voice.setAskBeforeWrite(false)
        #expect(!voice.askBeforeWrite)
        await voice.endVoiceMode()
        await waitUntil {
            if case .text = voice.mode { return true }
            return false
        }

        // The changed gate applies from the next segment start.
        await enterVoice(voice)
        #expect(factory.instructions.count == 2)
        #expect(factory.instructions[1].contains("no extra confirmation"))
    }

    // MARK: Announcement loop through the digester (A3, I4, I5)

    @Test func workerFinalIsSpokenThroughDigesterAfterQuietWindow() async {
        let daemon = FakeTextDaemon()
        let factory = MockForegroundFactory()
        let voice = makeController(daemon: daemon, factory: factory, digester: MockDigester())
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)

        // Typed-as-speech -> start_task -> held -> settle window -> prompt.
        await voice.submitSimulatedSpeech("Summarize the deploy notes")
        await waitUntil { voice.isHoldingDispatch }
        await waitUntilAsync { await daemon.promptCalls.count == 1 }

        // The dispatched turn ends; the distilled final is spoken (after the post-ack
        // quiet window) through the out-of-band digester.
        await daemon.emit(.turnStarted(turnID: TurnID("wturn-9"), wokenBy: .userTurn(turnID: TurnID("turn-9"))))
        await daemon.emitMessage(role: .assistant, text: "Reading the deploy notes.")
        await daemon.emit(.turnEnded(turnID: TurnID("wturn-9"), finalText: "Summary: two fixes shipped today."))

        let spoken = await waitUntilAsync(timeout: 8) {
            factory.lastMock?.speakCount == 1
        }
        #expect(spoken)
        let records = factory.lastMock?.speakRecords ?? []
        #expect(records.count == 1)
        #expect(records[0].kind == .final)
        #expect(records[0].text == "Digested: Summary: two fixes shipped today.")

        // After the typed-mode caption drains, the floor reopens (I4 delivered).
        let reopened = await waitUntil(timeout: 8) { voice.floorBadge == .open }
        #expect(reopened)
        let aborts = await daemon.stopCount
        #expect(aborts == 0)
        #expect(voice.invariantViolations.isEmpty)
    }

    // MARK: Missing configuration (P5: zero hardcoded endpoints)

    @Test func unconfiguredLiveControllerAsksForConfigurationInsteadOfErroring() async throws {
        // No-op when the developer machine exports PRIME_CALL_* (the controller
        // would then be configured through the environment fallback).
        guard VoiceModeEnvironment.chatEndpoint() == nil else { return }
        let service = DaemonClient(
            clientId: "prime-call-test",
            configuration: DaemonClient.Configuration(socket: .path("/nonexistent-prime-call-test.sock"))
        )
        // A hermetic settings store: fresh defaults, no config file, no env.
        let settings = SettingsStore(
            defaults: UserDefaults(suiteName: "voice-wiring-\(UUID().uuidString)")!,
            configFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("absent-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent("config.json"),
            environment: { [:] }
        )
        let voice = VoiceModeController.live(sessionID: SessionID("session-alpha"), service: service, settings: settings)

        #expect(voice.needsConfiguration)
        await voice.requestVoiceMode(externalSession: false)

        // The UI opens Settings in response to the notice; the user never sees
        // raw environment-variable names, and no error is surfaced.
        #expect(!voice.isVoiceActive)
        #expect(voice.pendingConfigurationNotice)
        #expect(voice.lastError == nil)

        voice.clearConfigurationNotice()
        #expect(!voice.pendingConfigurationNotice)
    }
}