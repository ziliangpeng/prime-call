import AppKit
import Foundation
import Testing

import CallCore
import DaemonKit
import VoiceProviders

@testable import PrimeCall

// MARK: - Fixtures

private func makeDefaults() -> UserDefaults {
    UserDefaults(suiteName: "push-to-talk-\(UUID().uuidString)")!
}

private func absentConfigURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("push-to-talk-absent-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("config.json")
}

private func makeConfigDirectory() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("push-to-talk-\(UUID().uuidString)", isDirectory: true)
}

/// Synthetic speech / silence frames (24 kHz mono PCM16), like the AudioIO
/// tests: 10 ms each.
private func speechFrame(_ amplitude: Double) -> [Int16] {
    (0..<240).map { i in
        Int16(amplitude * 32768 * sin(2 * .pi * 440 * Double(i) / 24_000))
    }
}

/// A loud speech-like chunk of any length (24 kHz mono PCM16).
private func speechChunk(sampleCount: Int) -> [Int16] {
    (0..<sampleCount).map { i in
        Int16(0.05 * 32768 * sin(2 * .pi * 440 * Double(i % 240) / 24_000))
    }
}

private func quietFrame() -> [Int16] {
    (0..<240).map { _ in Int16(8) }
}

private func pcmData(_ frames: [[Int16]]) -> Data {
    frames.flatMap { $0 }.withUnsafeBufferPointer { Data(buffer: $0) }
}

/// Scriptable audio foreground: records `sendUserAudio` PCM, can hold an agent
/// utterance open (no `agentSpeechEnded`) so a streaming reply is
/// deterministically interrupt-able, and answers captured speech like the real
/// F1/F2 providers do. Issue #34 additions: `hangUserAudio` suspends the turn
/// mid-flight until `cancelCurrentTurn` (a deterministic in-flight turn),
/// `dieAfterSpeechStart` reproduces the A1 limitation (the provider emits
/// `agentSpeechStarted` and then dies), and `suspendTruncate` parks the
/// interrupt round trip until the test releases it.
private final class PushToTalkMockForeground: TypedSpeechForegroundVoice, AudioForegroundVoice, CancellableForegroundVoice, @unchecked Sendable {
    let providerID = "ptt-mock"
    let capabilities = ForegroundCapabilities(
        supportsTruncation: true,
        supportsOutOfBandResponses: true,
        supportsHiddenPrefixMessages: false
    )

    private let lock = NSLock()
    let channel: ForegroundEventChannel
    /// Holds the typed utterance's agent reply open (no `agentSpeechEnded`)
    /// until it is truncated: a streaming utterance stays interrupt-able with
    /// zero timing dependence.
    var holdUtteranceOpen = false
    /// Artificial delay inside `truncate`, simulating a real provider round
    /// trip so a release can be scripted to arrive mid-barge-in.
    var truncateDelay: Duration = .zero
    /// Parks `truncate` on a continuation until `releaseSuspendedTruncates()`
    /// (a fully deterministic interrupt-in-flight, no real waiting).
    var suspendTruncate = false
    /// When set, `sendUserAudio` emits `userSpeechFinal` and then suspends
    /// until `cancelCurrentTurn()` — the turn is in flight (STT/chat/TTS),
    /// exactly like the real providers.
    var hangUserAudio = false
    /// When set, `sendUserAudio` emits `userSpeechFinal` +
    /// `agentSpeechStarted` and then suspends until `cancelCurrentTurn()` —
    /// the A1 limitation: the provider started speech and died without audio
    /// or `agentSpeechEnded`.
    var dieAfterSpeechStart = false

    private var submissions: [Data] = []
    private var truncates: [UtteranceID] = []
    private var turnCancellations = 0
    private var turnFinishedEvents: [UtteranceID] = []
    private var truncateWaiters: [CheckedContinuation<Void, Never>] = []
    private var userAudioWaiters: [CheckedContinuation<Void, Never>] = []
    private var spokenCount = 0

    init(channel: ForegroundEventChannel) {
        self.channel = channel
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var audioSubmissions: [Data] {
        withLock { submissions }
    }

    var truncatedUtterances: [UtteranceID] {
        withLock { truncates }
    }

    /// How often the in-flight turn was cancelled outright (issue #34).
    var turnCancellationCount: Int {
        withLock { turnCancellations }
    }

    /// The utterance ids of every emitted `turnFinished`, in order.
    var turnFinishedUtterances: [UtteranceID] {
        withLock { turnFinishedEvents }
    }

    /// True while a `sendUserAudio` call is parked mid-turn.
    var userAudioInFlight: Bool {
        withLock { !userAudioWaiters.isEmpty }
    }

    /// True once a `truncate` call is parked on the gate (the interrupt round
    /// trip is provably in flight).
    var isTruncateParked: Bool {
        withLock { !truncateWaiters.isEmpty }
    }

    /// Releases every parked `truncate` (deterministic interrupt completion).
    func releaseSuspendedTruncates() {
        let waiters = withLock {
            let waiters = truncateWaiters
            truncateWaiters = []
            return waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func start(sessionID: SessionID, segmentID: SegmentID, board: TaskBoard) async throws {
        channel.send(.connected(providerID: providerID))
    }

    func stop() async {
        channel.send(.disconnected(reason: nil))
    }

    func sendUserSpeech(utteranceID: UtteranceID, transcript: String) async throws {}

    func speak(utteranceID: UtteranceID, text: String, kind: UtteranceKind) async throws {}

    func truncate(utteranceID: UtteranceID) async throws {
        if suspendTruncate {
            await withCheckedContinuation { continuation in
                let parked: Bool = withLock {
                    if suspendTruncate {
                        truncateWaiters.append(continuation)
                        return true
                    }
                    return false
                }
                if !parked { continuation.resume() }
            }
        } else if truncateDelay > .zero {
            try? await Task.sleep(for: truncateDelay)
        }
        withLock { truncates.append(utteranceID) }
    }

    /// Issue #34: the press-cancels rule. A parked turn resumes, emits its
    /// terminal `turnFinished` exactly once (like the real providers), and
    /// never emits the reply it was generating.
    func cancelCurrentTurn() async {
        let waiters = withLock {
            turnCancellations += 1
            let waiters = userAudioWaiters
            userAudioWaiters = []
            return waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    @discardableResult
    func submitTypedUtterance(_ text: String) async throws -> UtteranceID {
        let utteranceID = UtteranceID("typed-1")
        channel.send(.userSpeechFinal(utteranceID: utteranceID, transcript: text))
        channel.send(.chatCompleted(utteranceID: utteranceID))
        channel.send(.agentSpeechStarted(utteranceID: utteranceID, kind: .smallTalk))
        channel.send(.agentSpeechDelta(utteranceID: utteranceID, text: "On it."))
        if !holdUtteranceOpen {
            channel.send(.agentSpeechEnded(utteranceID: utteranceID))
        }
        return utteranceID
    }

    @discardableResult
    func sendUserAudio(_ pcm24k: Data) async throws -> UtteranceID {
        let utteranceID = withLock {
            spokenCount += 1
            return UtteranceID("spoken-\(spokenCount)")
        }
        withLock { submissions.append(pcm24k) }
        if hangUserAudio || dieAfterSpeechStart {
            channel.send(.userSpeechFinal(utteranceID: utteranceID, transcript: "hello there"))
            if dieAfterSpeechStart {
                channel.send(.agentSpeechStarted(utteranceID: utteranceID, kind: .smallTalk))
            }
            await withCheckedContinuation { continuation in
                let parked: Bool = withLock {
                    if hangUserAudio || dieAfterSpeechStart {
                        userAudioWaiters.append(continuation)
                        return true
                    }
                    return false
                }
                if !parked { continuation.resume() }
            }
            // Cancelled mid-turn: the terminal event, exactly once, and no
            // reply (the real providers emit it from the cancel itself).
            withLock { turnFinishedEvents.append(utteranceID) }
            channel.send(.turnFinished(utteranceID: utteranceID, spoke: dieAfterSpeechStart))
        }
        return utteranceID
    }
}

// MARK: - Settings defaults

/// Push-to-talk is the default voice input mode, and the mode round-trips
/// through the config file (issue: push-to-talk default input mode).
@MainActor
@Suite
struct PushToTalkSettingsTests {

    @Test func freshStoreDefaultsToPushToTalk() {
        let store = SettingsStore(
            defaults: makeDefaults(),
            configFileURL: absentConfigURL(),
            environment: { [:] }
        )
        #expect(store.inputMode == .pushToTalk)
        #expect(VoiceInputMode.allCases == [.pushToTalk, .handsFree])
        #expect(VoiceInputMode.pushToTalk.rawValue == "push-to-talk")
        #expect(VoiceInputMode.handsFree.rawValue == "hands-free")
    }

    @Test func inputModePersistsToConfigFileAndReloads() throws {
        let directory = makeConfigDirectory()
        let url = directory.appendingPathComponent("config.json")

        let store = SettingsStore(
            defaults: makeDefaults(),
            configFileURL: url,
            environment: { [:] }
        )
        #expect(store.inputMode == .pushToTalk)
        store.inputMode = .handsFree

        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("\"inputMode\" : \"hands-free\""))

        let reloaded = SettingsStore(
            defaults: makeDefaults(),
            configFileURL: url,
            environment: { [:] }
        )
        #expect(reloaded.inputMode == .handsFree)

        // Clearing back to push-to-talk persists the default too.
        reloaded.inputMode = .pushToTalk
        let again = SettingsStore(
            defaults: makeDefaults(),
            configFileURL: url,
            environment: { [:] }
        )
        #expect(again.inputMode == .pushToTalk)
    }

    @Test func configFileValueWinsOverDefault() throws {
        let directory = makeConfigDirectory()
        let url = directory.appendingPathComponent("config.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let json = #"{"inputMode": "hands-free"}"#
        try Data(json.utf8).write(to: url)

        let store = SettingsStore(
            defaults: makeDefaults(),
            configFileURL: url,
            environment: { [:] }
        )
        #expect(store.inputMode == .handsFree)
    }
}

// MARK: - Controller push-to-talk behavior

/// The push-to-talk input mode over the offline audio loop (issue #34):
/// automatic VAD / barge-in events are ignored, a hold barges in cleanly and
/// sends exactly the captured PCM (pre-roll + held + tail), frames outside a
/// hold feed only the rolling pre-roll, and hands-free keeps the automatic
/// loop. The reducer clock is virtual, so hold durations (the 350 ms minimum)
/// are scripted, never slept.
@MainActor
@Suite(.serialized)
struct PushToTalkControllerTests {

    /// Records the local "got it" tick (issue #35): the injectable ack-tick
    /// closure bumps a lock-guarded counter instead of playing a tone.
    final class TickRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var countStorage = 0

        func record() {
            lock.lock()
            countStorage += 1
            lock.unlock()
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return countStorage
        }
    }

    /// Holds the mock the controller's foreground factory built (the factory
    /// runs only when a segment starts, so the mock exists after entry).
    private final class MockBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: PushToTalkMockForeground?

        var mock: PushToTalkMockForeground? {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }

        func store(_ foreground: PushToTalkMockForeground) {
            lock.lock()
            defer { lock.unlock() }
            stored = foreground
        }
    }

    private func makeController(
        daemon: FakeTextDaemon,
        wiring: VoiceAudioWiring,
        inputMode: VoiceInputMode = .pushToTalk,
        holdUtteranceOpen: Bool = false
    ) -> (VoiceModeController, MockBox, VirtualClock, TickRecorder) {
        let box = MockBox()
        let clock = VirtualClock()
        let ticks = TickRecorder()
        let controller = VoiceModeController(
            sessionID: SessionID("session-alpha"),
            service: daemon,
            clock: clock,
            settings: nil,
            audio: wiring,
            ackTick: { ticks.record() },
            makeForeground: { _, channel in
                let foreground = PushToTalkMockForeground(channel: channel)
                foreground.holdUtteranceOpen = holdUtteranceOpen
                box.store(foreground)
                return foreground
            }
        )
        controller.inputMode = inputMode
        // The capture tail is exercised in its own test; zero elsewhere keeps
        // every other test synchronous.
        controller.pushToTalkTailMilliseconds = 0
        return (controller, box, clock, ticks)
    }

    @discardableResult
    private func enterVoice(_ voice: VoiceModeController) async -> Bool {
        await voice.requestVoiceMode(externalSession: false)
        let active = await waitUntil { voice.isVoiceActive }
        #expect(active)
        return active
    }

    // MARK: Automatic events are ignored (no self-interruption)

    @Test func pushToTalkIgnoresPipelineVADAndBargeInEvents() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box, clock, _) = makeController(daemon: daemon, wiring: wiring, holdUtteranceOpen: true)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        let mock = try #require(box.mock)

        // A streaming agent reply: the floor is the agent's and the utterance
        // stays armed (interrupt-able) — the playback epoch arms the barge-in
        // detector in the pipeline.
        await voice.submitSimulatedSpeech("Draft the release notes")
        let speaking = await waitUntil { voice.floorBadge == .speaking && voice.activeAgentUtteranceID != nil }
        #expect(speaking)
        let utteranceID = voice.activeAgentUtteranceID

        // 400 ms of loud mic audio: the offline chain emits speechOnset,
        // bargeInTentative (80 ms), and bargeInConfirmed (150 ms) — all of
        // which push-to-talk must ignore. Speaker echo / ambient alerts can
        // never interrupt the agent.
        for _ in 0..<40 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        // 700 ms of silence crosses the VAD hangover: speechEnded fires too.
        for _ in 0..<80 { wiring.pipeline.ingestCapturedFrame(quietFrame()) }

        // Give the (filtered) events a moment to (not) land.
        try? await Task.sleep(for: .milliseconds(150))

        // The agent was never interrupted, never truncated, never flushed.
        #expect(voice.activeAgentUtteranceID == utteranceID, "the streaming utterance stays armed")
        #expect(mock.truncatedUtterances.isEmpty, "no truncation from speaker echo")
        #expect(voice.floorBadge == .speaking, "the floor stays the agent's")
        #expect(mock.audioSubmissions.isEmpty, "no mic PCM was treated as user speech")
        // The capture gate is closed outside a hold: nothing was buffered
        // (the loud frames only fed the rolling pre-roll).
        #expect(wiring.micBuffer.sampleCount == 0)
        #expect(voice.isPushToTalkActive == false)
        #expect(voice.invariantViolations.isEmpty)

        await voice.endVoiceMode()
    }

    // MARK: Hold: barge-in, capture, exact PCM dispatch

    @Test func beginPushToTalkInterruptsAgentAndEndSendsExactPCM() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box, clock, _) = makeController(daemon: daemon, wiring: wiring, holdUtteranceOpen: true)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        let mock = try #require(box.mock)

        await voice.submitSimulatedSpeech("Draft the release notes")
        let speaking = await waitUntil { voice.floorBadge == .speaking && voice.activeAgentUtteranceID != nil }
        #expect(speaking)
        let utteranceID = try #require(voice.activeAgentUtteranceID)

        // Press: the streaming reply is barged into at once — flushed and
        // truncated (I3) — and the hold begins. The gate opens synchronously
        // with the press, so audio from press time on is captured, including
        // anything that arrives while the interrupt round trip is in flight.
        await voice.beginPushToTalk(source: .spacebar)
        #expect(voice.isPushToTalkActive)
        #expect(voice.activeAgentUtteranceID == nil, "the utterance disarmed on barge-in")
        #expect(mock.truncatedUtterances == [utteranceID])

        // Held speech: 400 ms of loud frames (the minimum hold). The gate is
        // open, so the buffer holds exactly these frames.
        var heldFrames: [[Int16]] = []
        for _ in 0..<40 {
            let frame = speechFrame(0.05)
            heldFrames.append(frame)
            wiring.pipeline.ingestCapturedFrame(frame)
        }
        #expect(wiring.micBuffer.sampleCount == 40 * 240)
        // A valid hold lasts 400 ms on the virtual clock.
        clock.advance(byMilliseconds: 400)

        // Release: the gate closes and the exact captured PCM is dispatched
        // to the provider as one finalized utterance.
        await voice.endPushToTalk(source: .spacebar)
        #expect(!voice.isPushToTalkActive)
        #expect(mock.audioSubmissions == [pcmData(heldFrames)], "the exact captured PCM reached sendUserAudio")

        // Frames after the release are discarded (they only feed the next
        // hold's pre-roll).
        for _ in 0..<5 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        #expect(wiring.micBuffer.sampleCount == 0)
        #expect(mock.audioSubmissions.count == 1)
        #expect(voice.invariantViolations.isEmpty)

        await voice.endVoiceMode()
    }

    @Test func prerollIsPrependedOnPressButNotDuringAgentAudio() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box, clock, _) = makeController(daemon: daemon, wiring: wiring, holdUtteranceOpen: true)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        let mock = try #require(box.mock)

        // 100 ms of speech while the gate is closed: it lands in the rolling
        // pre-roll only — nothing is captured yet.
        var prerollFrames: [[Int16]] = []
        for _ in 0..<10 {
            let frame = speechFrame(0.05)
            prerollFrames.append(frame)
            wiring.pipeline.ingestCapturedFrame(frame)
        }
        #expect(wiring.micBuffer.sampleCount == 0)
        #expect(wiring.micBuffer.prerollSampleCount == 10 * 240)

        // A hold right after: the pre-roll is prepended, so the first
        // syllable spoken at press time is not clipped (issue #34).
        await voice.beginPushToTalk(source: .spacebar)
        var heldFrames: [[Int16]] = []
        for _ in 0..<40 {
            let frame = speechFrame(0.05)
            heldFrames.append(frame)
            wiring.pipeline.ingestCapturedFrame(frame)
        }
        clock.advance(byMilliseconds: 400)
        await voice.endPushToTalk(source: .spacebar)
        #expect(mock.audioSubmissions == [pcmData(prerollFrames + heldFrames)],
                "pre-roll + held audio is submitted as one utterance")

        // Now the agent is speaking (floor `.agent`, audio streaming): a
        // press must NOT prepend the pre-roll — it would contain the agent's
        // own voice.
        await voice.submitSimulatedSpeech("Another report")
        let speaking = await waitUntil { voice.activeAgentUtteranceID != nil }
        #expect(speaking)
        for _ in 0..<10 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        #expect(wiring.micBuffer.prerollSampleCount > 0, "the pre-roll rolls while the gate is closed")
        await voice.beginPushToTalk(source: .spacebar)
        #expect(wiring.micBuffer.sampleCount == 0, "no pre-roll while agent audio was playing at press")
        await voice.endPushToTalk(source: .spacebar)
        #expect(mock.audioSubmissions.count == 1)
        #expect(voice.invariantViolations.isEmpty)

        await voice.endVoiceMode()
    }

    @Test func shortTapsAreInterruptOnlyAndSendNothing() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box, clock, _) = makeController(daemon: daemon, wiring: wiring)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        let mock = try #require(box.mock)

        // A tap under the 350 ms minimum with real speech energy: it
        // interrupts (the reducer step ran) but nothing is sent (issue #34).
        await voice.beginPushToTalk(source: .spacebar)
        for _ in 0..<20 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        await voice.endPushToTalk(source: .spacebar)

        #expect(!voice.isPushToTalkActive)
        #expect(mock.audioSubmissions.isEmpty, "taps under 350 ms never submit")
        #expect(wiring.micBuffer.sampleCount == 0)
        #expect(voice.invariantViolations.isEmpty)

        await voice.endVoiceMode()
    }

    @Test func silentHoldIsDroppedByTheEnergyCheck() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box, clock, _) = makeController(daemon: daemon, wiring: wiring)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        let mock = try #require(box.mock)

        // A long hold of pure near-silence: above the minimum PCM, but the
        // energy check drops it — STT on noise invents words (issue #34).
        await voice.beginPushToTalk(source: .spacebar)
        for _ in 0..<40 { wiring.pipeline.ingestCapturedFrame(quietFrame()) }
        clock.advance(byMilliseconds: 400)
        await voice.endPushToTalk(source: .spacebar)

        #expect(!voice.isPushToTalkActive)
        #expect(mock.audioSubmissions.isEmpty, "silent holds never submit")
        #expect(voice.invariantViolations.isEmpty)

        await voice.endVoiceMode()
    }

    // MARK: Guards

    @Test func pushToTalkGuardsMuteModeAndReentry() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box, clock, _) = makeController(daemon: daemon, wiring: wiring)
        await voice.start()
        await daemon.emit(.connected)

        // Outside Voice Mode: a no-op.
        await voice.beginPushToTalk(source: .spacebar)
        #expect(!voice.isPushToTalkActive)
        // endPushToTalk without a hold: a no-op (and no foreground exists yet).
        await voice.endPushToTalk(source: .spacebar)
        #expect(box.mock?.audioSubmissions.isEmpty ?? true)

        await enterVoice(voice)
        let mock = try #require(box.mock)

        // Muted: a hold is refused exactly like muted speech.
        voice.setMicMuted(true)
        await voice.beginPushToTalk(source: .spacebar)
        #expect(!voice.isPushToTalkActive)
        voice.setMicMuted(false)

        // A re-press from the same source while already holding: a no-op that
        // neither re-arms nor wipes captured audio.
        await voice.beginPushToTalk(source: .spacebar)
        #expect(voice.isPushToTalkActive)
        for _ in 0..<10 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        await voice.beginPushToTalk(source: .spacebar)
        #expect(voice.isPushToTalkActive)
        #expect(wiring.micBuffer.sampleCount == 10 * 240, "captured audio was not wiped")
        clock.advance(byMilliseconds: 400)
        for _ in 0..<30 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        await voice.endPushToTalk(source: .spacebar)
        #expect(mock.audioSubmissions.count == 1)

        await voice.endVoiceMode()
    }

    @Test func exitingVoiceModeReleasesHoldAndClosesGate() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box, clock, _) = makeController(daemon: daemon, wiring: wiring)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        let mock = try #require(box.mock)

        await voice.beginPushToTalk(source: .spacebar)
        #expect(voice.isPushToTalkActive)
        for _ in 0..<10 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }

        // Exit mid-hold: the hold releases, the gate closes, and the buffered
        // audio is never sent (the segment ended, I11: no mic retention).
        await voice.endVoiceMode()
        let exited = await waitUntil {
            if case .text = voice.mode { return true }
            return false
        }
        #expect(exited)
        #expect(!voice.isPushToTalkActive)
        for _ in 0..<5 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        #expect(wiring.micBuffer.sampleCount == 0)
        #expect(mock.audioSubmissions.isEmpty)
    }

    @Test func foregroundDisconnectDuringHoldEndsItAndDiscardsAudio() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box, clock, _) = makeController(daemon: daemon, wiring: wiring)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        let mock = try #require(box.mock)

        await voice.beginPushToTalk(source: .spacebar)
        #expect(voice.isPushToTalkActive)
        for _ in 0..<10 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }

        // A foreground disconnect (the reconnect/rollover path, A2) lands
        // mid-hold: the hold ends with the segment at once — gate closed,
        // flags cleared — and its audio is discarded, nothing is sent
        // (issue #34: every exit path ends the hold).
        mock.channel.send(.disconnected(reason: "provider drop"))
        let holdEnded = await waitUntil { !voice.isPushToTalkActive }
        #expect(holdEnded, "the hold ended with the segment")
        #expect(wiring.micBuffer.sampleCount == 0)
        #expect(mock.audioSubmissions.isEmpty)
        #expect(voice.invariantViolations.isEmpty)

        await voice.endVoiceMode()
    }

    // MARK: Press/release race (quick-tap): the hold arms before any await

    @Test func quickTapDuringSlowBargeInNeverLeavesTheGateOpen() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box, clock, _) = makeController(daemon: daemon, wiring: wiring, holdUtteranceOpen: true)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        let mock = try #require(box.mock)

        await voice.submitSimulatedSpeech("Draft the release notes")
        let speaking = await waitUntil { voice.floorBadge == .speaking && voice.activeAgentUtteranceID != nil }
        #expect(speaking)

        // A parked provider truncate: the barge-in round trip stays in flight
        // until the test releases it, so a quick tap's release provably
        // arrives mid-begin with zero timing dependence.
        mock.suspendTruncate = true
        let beginTask = Task { await voice.beginPushToTalk(source: .spacebar) }

        // The hold arms synchronously, before the interrupt round trip.
        let armed = await waitUntil { voice.isPushToTalkActive }
        #expect(armed, "the hold is armed before the barge-in await")

        // The truncate round trip is provably in flight (parked), and the
        // release arrives while it still is.
        let parked = await waitUntil { mock.isTruncateParked }
        #expect(parked, "the interrupt round trip is in flight")
        await voice.endPushToTalk(source: .spacebar)
        #expect(!voice.isPushToTalkActive)
        #expect(wiring.micBuffer.sampleCount == 0, "a quick tap's gate is closed synchronously at release")
        mock.releaseSuspendedTruncates()
        await beginTask.value
        #expect(!voice.isPushToTalkActive, "no stuck hold after the quick tap")

        // The gate is closed and stays closed; the barge-in did complete and
        // the (empty) tap never dispatched anything.
        for _ in 0..<5 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        #expect(wiring.micBuffer.sampleCount == 0)
        #expect(mock.truncatedUtterances.count == 1)
        #expect(mock.audioSubmissions.isEmpty)
        #expect(voice.invariantViolations.isEmpty)

        await voice.endVoiceMode()
    }

    @Test func twoSourcesHeldOneReleasedHoldContinues() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box, clock, _) = makeController(daemon: daemon, wiring: wiring)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        let mock = try #require(box.mock)

        // Two input paths press nearly simultaneously (Spacebar + ⌥Space):
        // one hold, both sources tracked.
        await voice.beginPushToTalk(source: .spacebar)
        #expect(voice.isPushToTalkActive)
        await voice.beginPushToTalk(source: .globalHotkey)
        #expect(voice.isPushToTalkActive, "still the same single hold")

        // 120 ms of speech captured, not wiped by the second press.
        var heldFrames: [[Int16]] = []
        for _ in 0..<12 {
            let frame = speechFrame(0.05)
            heldFrames.append(frame)
            wiring.pipeline.ingestCapturedFrame(frame)
        }
        #expect(wiring.micBuffer.sampleCount == 12 * 240, "captured audio was not wiped")

        // Releasing ONE source never ends the hold: the gate stays open and
        // capture continues.
        await voice.endPushToTalk(source: .spacebar)
        #expect(voice.isPushToTalkActive, "the button source keeps the hold")
        for _ in 0..<28 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        #expect(wiring.micBuffer.sampleCount == 40 * 240)

        // The last release ends the hold and submits everything.
        clock.advance(byMilliseconds: 400)
        await voice.endPushToTalk(source: .globalHotkey)
        #expect(!voice.isPushToTalkActive)
        #expect(mock.audioSubmissions.count == 1, "one hold, one dispatch")
        #expect(voice.invariantViolations.isEmpty)

        await voice.endVoiceMode()
    }

    // MARK: The 60 s cap ends the hold and submits from the start

    @Test func sixtySecondCapEndsHoldAndSubmitsFromTheStart() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box, clock, _) = makeController(daemon: daemon, wiring: wiring)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        let mock = try #require(box.mock)

        await voice.beginPushToTalk(source: .spacebar)
        #expect(voice.isPushToTalkActive)

        // 60 s of speech (the mic buffer's hard cap), ingested as a few large
        // chunks: the cap trips inside the final append; the cap handler hops
        // to the main actor and ends the hold.
        let firstFrame = speechChunk(sampleCount: 240)
        wiring.pipeline.ingestCapturedFrame(firstFrame)
        for _ in 0..<5 {
            wiring.pipeline.ingestCapturedFrame(speechChunk(sampleCount: 288_000))
        }

        // The cap ended the hold and submitted the audio from its start (the
        // FIRST frame is intact — the start is never dropped, issue #34).
        let ended = await yieldUntil { !voice.isPushToTalkActive && !mock.audioSubmissions.isEmpty }
        #expect(ended)
        let submitted = try #require(mock.audioSubmissions.first)
        #expect(submitted.count >= MicCapTests.sampleLimitBytes)
        let submittedFirst = submitted.withUnsafeBytes { $0.load(as: Int16.self) }
        #expect(submittedFirst == firstFrame.first, "the submission starts at the hold's first sample")

        // Frames after the cap are discarded; the still-held key's later
        // release finds an empty hold (no second submission).
        for _ in 0..<5 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        await voice.endPushToTalk(source: .spacebar)
        #expect(mock.audioSubmissions.count == 1)
        #expect(voice.invariantViolations.isEmpty)

        await voice.endVoiceMode()
    }

    // MARK: Press during .thinking: the in-flight turn is cancelled

    @Test func pressDuringThinkingCancelsInFlightTurnAndItsReplyNeverPlays() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box, clock, _) = makeController(daemon: daemon, wiring: wiring)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        let mock = try #require(box.mock)

        // Hold #1 submits speech; the provider hangs mid-turn (STT done,
        // chat in flight): the floor is `.thinking` with the turn armed. The
        // release runs as its own task — a real provider turn takes seconds
        // and the press must land while it is in flight.
        mock.hangUserAudio = true
        await voice.beginPushToTalk(source: .spacebar)
        for _ in 0..<40 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        clock.advance(byMilliseconds: 400)
        let releaseTask = Task { await voice.endPushToTalk(source: .spacebar) }
        // Wait for the transcript to have landed (the reducer's `.thinking`),
        // not just the badge: since issue #35 the badge flips to Thinking at
        // release, before any transcript exists.
        let transcribed = await yieldUntil { voice.lastUserCaption == "hello there" }
        #expect(transcribed, "the transcript landed and the floor is .thinking while the turn is in flight")
        let inFlight = await yieldUntil { mock.userAudioInFlight }
        #expect(inFlight)

        // Press: the in-flight turn is cancelled at once (the reducer's
        // press step), the floor is the user's, and no reply ever plays.
        // (Both presses emit the cancel effect: the first found nothing in
        // flight, this one lands on the hung turn.)
        await voice.beginPushToTalk(source: .spacebar)
        #expect(mock.turnCancellationCount == 2, "the in-flight turn was cancelled by the press")
        #expect(voice.floorBadge == .listening, "the press takes the floor")
        let finished = await yieldUntil { mock.turnFinishedUtterances.count == 1 }
        #expect(finished, "the cancelled turn emitted turnFinished exactly once")
        #expect(mock.truncatedUtterances.isEmpty || mock.truncatedUtterances == [UtteranceID("spoken-1")])

        // The press's own hold ends as a quick tap: nothing more is sent.
        await voice.endPushToTalk(source: .spacebar)
        await releaseTask.value
        #expect(!voice.isPushToTalkActive)
        #expect(mock.audioSubmissions.count == 1)
        #expect(voice.invariantViolations.isEmpty)

        await voice.endVoiceMode()
    }

    @Test func providerDiedAfterAgentSpeechStartedPressRecoversTheFloor() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box, clock, _) = makeController(daemon: daemon, wiring: wiring)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        let mock = try #require(box.mock)

        // The A1 limitation, reproduced: the provider emitted
        // agentSpeechStarted and then died — no audio, no agentSpeechEnded,
        // no turnFinished. The floor sits in `.agent`.
        mock.dieAfterSpeechStart = true
        await voice.beginPushToTalk(source: .spacebar)
        for _ in 0..<40 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        clock.advance(byMilliseconds: 400)
        let releaseTask = Task { await voice.endPushToTalk(source: .spacebar) }
        let stuck = await yieldUntil { voice.floorBadge == .speaking && mock.userAudioInFlight }
        #expect(stuck, "the floor is stuck in .agent with the dead turn in flight")

        // A press recovers it: the dead turn is cancelled (turnFinished
        // exactly once), the utterance is truncated and flushed, the floor is
        // the user's.
        await voice.beginPushToTalk(source: .spacebar)
        #expect(mock.turnCancellationCount == 2, "the dead turn was cancelled by the press")
        #expect(voice.floorBadge == .listening)
        let finished = await yieldUntil { mock.turnFinishedUtterances.count == 1 }
        #expect(finished)
        #expect(mock.truncatedUtterances.contains(UtteranceID("spoken-1")))

        await voice.endPushToTalk(source: .spacebar)
        await releaseTask.value
        #expect(!voice.isPushToTalkActive)
        #expect(mock.audioSubmissions.count == 1)
        #expect(voice.invariantViolations.isEmpty)

        await voice.endVoiceMode()
    }

    // MARK: The capture tail after key-up

    /// A gate the injected tail waiter parks on: the tail is open until the
    /// test releases it, with zero wall-clock dependence (review nit 5).
    private final class TailGate: @unchecked Sendable {
        private let lock = NSLock()
        private var waiters: [CheckedContinuation<Void, Never>] = []

        var isParked: Bool {
            lock.lock()
            defer { lock.unlock() }
            return !waiters.isEmpty
        }

        func park() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                waiters.append(continuation)
                lock.unlock()
            }
        }

        func open() {
            lock.lock()
            let parked = waiters
            waiters.removeAll()
            lock.unlock()
            for waiter in parked { waiter.resume() }
        }
    }

    @Test func releaseKeepsCapturingTheTailBeforeCollect() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box, clock, _) = makeController(daemon: daemon, wiring: wiring)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        let mock = try #require(box.mock)

        // A real-length tail, but driven through an injected waiter: the
        // gate provably stays open until the test says the tail is over.
        let tailGate = TailGate()
        voice.pushToTalkTailMilliseconds = 150
        voice.pushToTalkTailWaiter = { _ in await tailGate.park() }
        await voice.beginPushToTalk(source: .spacebar)
        var heldFrames: [[Int16]] = []
        for _ in 0..<40 {
            let frame = speechFrame(0.05)
            heldFrames.append(frame)
            wiring.pipeline.ingestCapturedFrame(frame)
        }
        clock.advance(byMilliseconds: 400)

        // The release parks in the tail; frames landing after key-up (the
        // final syllable) are still captured — the gate closes only after
        // the tail.
        let releaseTask = Task { await voice.endPushToTalk(source: .spacebar) }
        let parked = await yieldUntil { tailGate.isParked }
        #expect(parked, "the release is parked in the capture tail")
        for _ in 0..<15 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        tailGate.open()
        await releaseTask.value

        #expect(!voice.isPushToTalkActive)
        #expect(mock.audioSubmissions.count == 1)
        #expect(mock.audioSubmissions.first?.count == 55 * 240 * 2,
                "held + tail audio was submitted")
        #expect(voice.invariantViolations.isEmpty)

        await voice.endVoiceMode()
    }

    // MARK: The energy check tolerates clipped audio (review blocker)

    @Test func hasSpeechEnergyToleratesFullScaleNegativeSamples() {
        // A clipped mic produces Int16.min (-32768): full-scale energy, never
        // an Int16 overflow trap (issue #34 review blocker).
        let clipped = withUnsafeBytes(of: Int16.min.littleEndian) { Data($0) }
        #expect(clipped.count == 2)
        #expect(VoiceModeController.hasSpeechEnergy(clipped))

        var loud = Data()
        for _ in 0..<240 {
            loud.append(contentsOf: withUnsafeBytes(of: Int16(-30_000).littleEndian) { Data($0) })
        }
        #expect(VoiceModeController.hasSpeechEnergy(loud))

        // Pure near-silence still fails the check.
        var quiet = Data()
        for _ in 0..<240 {
            quiet.append(contentsOf: withUnsafeBytes(of: Int16(8).littleEndian) { Data($0) })
        }
        #expect(!VoiceModeController.hasSpeechEnergy(quiet))
    }

    // MARK: Hands-free unchanged

    @Test func handsFreeStillForwardsAutomaticVADEvents() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box, clock, _) = makeController(daemon: daemon, wiring: wiring, inputMode: .handsFree)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        let mock = try #require(box.mock)

        // The classic hands-free loop: onset after 30 ms of loud audio, end
        // after 600 ms of silence, then the buffered PCM goes to the provider.
        for _ in 0..<3 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        for _ in 0..<80 { wiring.pipeline.ingestCapturedFrame(quietFrame()) }

        let submitted = await waitUntil(timeout: 6) { !(mock.audioSubmissions.isEmpty) }
        #expect(submitted, "VAD speechEnded submitted the buffered mic PCM")
        #expect((mock.audioSubmissions.first ?? Data()).count > 0)
        #expect(voice.invariantViolations.isEmpty)

        await voice.endVoiceMode()
    }

    // MARK: Immediate feedback on release (issue #35)

    @Test func releaseWithSpeechPlaysTheTickAndShowsThinkingImmediately() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box, clock, ticks) = makeController(daemon: daemon, wiring: wiring)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        _ = try #require(box.mock)

        // A real hold with speech: press, 400 ms of loud audio, release.
        await voice.beginPushToTalk(source: .spacebar)
        for _ in 0..<40 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        clock.advance(byMilliseconds: 400)
        #expect(ticks.count == 0, "no tick while the key is held")
        await voice.endPushToTalk(source: .spacebar)

        // The tick and the "Thinking" badge land at once — the STT round
        // trip has not even started (the mock emits no transcript).
        #expect(ticks.count == 1, "the got-it tick played on release")
        #expect(voice.floorBadge == .thinking, "the badge shows Thinking before any transcript")
        #expect(voice.isPushToTalkActive == false)
        #expect(voice.invariantViolations.isEmpty)

        await voice.endVoiceMode()
    }

    @Test func quickTapPlaysNoTickAndReopensTheFloor() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box, clock, ticks) = makeController(daemon: daemon, wiring: wiring)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        _ = try #require(box.mock)

        // A 100 ms tap: interrupt only — no submission, no tick, no Thinking.
        await voice.beginPushToTalk(source: .spacebar)
        for _ in 0..<10 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        clock.advance(byMilliseconds: 100)
        await voice.endPushToTalk(source: .spacebar)

        #expect(ticks.count == 0, "an interrupt-only tap never ticks")
        #expect(voice.floorBadge == .open, "the floor reopens without Thinking")

        await voice.endVoiceMode()
    }

    @Test func handsFreeSpeechEndPlaysTheTick() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box, _, ticks) = makeController(
            daemon: daemon,
            wiring: wiring,
            inputMode: .handsFree
        )
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        _ = try #require(box.mock)

        // The classic hands-free loop: onset, then silence crosses the
        // hangover — speech end ticks and shows Thinking immediately.
        for _ in 0..<3 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        for _ in 0..<80 { wiring.pipeline.ingestCapturedFrame(quietFrame()) }

        let ticked = await waitUntil(timeout: 6) { ticks.count == 1 }
        #expect(ticked, "the got-it tick played on speech end")
        #expect(voice.floorBadge == .thinking, "the badge shows Thinking before any transcript")
        #expect(voice.invariantViolations.isEmpty)

        await voice.endVoiceMode()
    }

    @Test func pipelineEventFilterForwardsOnlyDrainAndRouteChangeInPushToTalk() {
        let f = { VoiceModeController.forwardsPipelineAudioEvent($0, inputMode: $1) }
        // Push-to-talk: everything automatic is ignored.
        #expect(!f(.speechOnset, .pushToTalk))
        #expect(!f(.speechEnded, .pushToTalk))
        #expect(!f(.bargeInTentative, .pushToTalk))
        #expect(!f(.bargeInConfirmed, .pushToTalk))
        #expect(f(.playbackDrained(utteranceID: UtteranceID("u1")), .pushToTalk))
        #expect(f(.routeChanged, .pushToTalk))

        // Hands-free: everything is forwarded as before.
        #expect(f(.speechOnset, .handsFree))
        #expect(f(.speechEnded, .handsFree))
        #expect(f(.bargeInTentative, .handsFree))
        #expect(f(.bargeInConfirmed, .handsFree))
        #expect(f(.playbackDrained(utteranceID: UtteranceID("u1")), .handsFree))
        #expect(f(.routeChanged, .handsFree))
    }

}

/// Cooperative yielding (no wall-clock sleeps, issue #34): the main actor is
/// drained until `condition` holds — the deterministic wait for work the
/// controller itself scheduled (the hold-cap hop, provider cancellations).
@MainActor
@discardableResult
func yieldUntil(
    limit: Int = 2_000,
    _ condition: @escaping @MainActor () -> Bool
) async -> Bool {
    for _ in 0..<limit {
        if await condition() { return true }
        await Task.yield()
    }
    return await condition()
}

/// Mic-buffer bounds mirrored for the cap test (60 s at 24 kHz mono PCM16).
enum MicCapTests {
    static let sampleLimitBytes = 1_440_000 * 2
}

// MARK: - Spacebar monitor

/// The local Spacebar hold-to-talk monitor: synthetic `NSEvent`s drive the
/// classification and the press/release lifecycle.
@MainActor
struct SpacebarPushToTalkMonitorTests {

    private func keyEvent(
        type: NSEvent.EventType,
        keyCode: UInt16 = SpacebarPushToTalkMonitor.spaceKeyCode,
        modifiers: NSEvent.ModifierFlags = [],
        isARepeat: Bool = false
    ) -> NSEvent {
        NSEvent.keyEvent(
            with: type,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: " ",
            charactersIgnoringModifiers: " ",
            isARepeat: isARepeat,
            keyCode: keyCode
        )!
    }

    @Test func classifiesPlainSpaceOnly() {
        #expect(SpacebarPushToTalkMonitor.isHoldToTalkKey(keyEvent(type: .keyDown)))
        #expect(SpacebarPushToTalkMonitor.isHoldToTalkKey(keyEvent(type: .keyDown, modifiers: .shift)))
        // Cmd/Ctrl/Option combos pass through (⌥Space is the global hotkey).
        #expect(!SpacebarPushToTalkMonitor.isHoldToTalkKey(keyEvent(type: .keyDown, modifiers: .command)))
        #expect(!SpacebarPushToTalkMonitor.isHoldToTalkKey(keyEvent(type: .keyDown, modifiers: .control)))
        #expect(!SpacebarPushToTalkMonitor.isHoldToTalkKey(keyEvent(type: .keyDown, modifiers: .option)))
        // Other keys pass through.
        #expect(!SpacebarPushToTalkMonitor.isHoldToTalkKey(keyEvent(type: .keyDown, keyCode: 0x2E)))
    }

    @Test func holdLifecycleSwallowsRepeatsAndBeeps() {
        let taps = Tap()
        let monitor = SpacebarPushToTalkMonitor(
            onPress: { taps.add(1) },
            onRelease: { taps.add(-1) }
        )
        monitor.start()
        #expect(monitor.isRunning)

        // keyDown begins the hold and is swallowed (no beep, no repeat).
        #expect(monitor.handle(keyEvent(type: .keyDown)) == nil)
        #expect(monitor.isPressActive)
        #expect(taps.total == 1)

        // Repeats and further keyDowns are swallowed but press only once.
        #expect(monitor.handle(keyEvent(type: .keyDown, isARepeat: true)) == nil)
        #expect(monitor.handle(keyEvent(type: .keyDown)) == nil)
        #expect(taps.total == 1)

        // Unrelated keys pass through untouched.
        let other = keyEvent(type: .keyDown, keyCode: 0x2E)
        #expect(monitor.handle(other) === other)
        #expect(monitor.handle(keyEvent(type: .keyDown, modifiers: .option)) != nil)

        // keyUp ends the hold and is swallowed.
        #expect(monitor.handle(keyEvent(type: .keyUp)) == nil)
        #expect(!monitor.isPressActive)
        #expect(taps.total == 0)

        // A stray keyUp without a hold is swallowed too (harmless).
        #expect(monitor.handle(keyEvent(type: .keyUp)) == nil)
        #expect(taps.total == 0)

        monitor.stop()
        #expect(!monitor.isRunning)
    }

    @Test func stopReleasesAnActiveHold() {
        let taps = Tap()
        let monitor = SpacebarPushToTalkMonitor(
            onPress: { taps.add(1) },
            onRelease: { taps.add(-1) }
        )
        monitor.start()
        _ = monitor.handle(keyEvent(type: .keyDown))
        #expect(monitor.isPressActive)

        // Stopping mid-hold (Voice Mode exit) releases so the gate never
        // stays open; a second stop is a no-op.
        monitor.stop()
        #expect(!monitor.isPressActive)
        #expect(taps.total == 0)
        monitor.stop()
        #expect(taps.total == 0)
    }

    @Test func startIsIdempotent() {
        let monitor = SpacebarPushToTalkMonitor(onPress: {}, onRelease: {})
        monitor.start()
        monitor.start()
        #expect(monitor.isRunning)
        monitor.stop()
        #expect(!monitor.isRunning)
    }

    // MARK: B1 — a keyUp always ends an active hold

    @Test func keyUpReleasesHoldEvenWhenTextEditingGainedFocusMidHold() {
        let taps = Tap()
        var textEditingFocused = false
        let monitor = SpacebarPushToTalkMonitor(
            onPress: { taps.add(1) },
            onRelease: { taps.add(-1) },
            textEditingHasFocus: { textEditingFocused }
        )
        monitor.start()

        // Press outside any text field: the hold begins.
        #expect(monitor.handle(keyEvent(type: .keyDown)) == nil)
        #expect(monitor.isPressActive)

        // Mid-hold the user clicks the composer (a text field gains focus).
        textEditingFocused = true
        // A keyDown in a text field still passes through (typing).
        let typed = keyEvent(type: .keyDown)
        #expect(monitor.handle(typed) === typed)
        #expect(monitor.isPressActive)

        // The keyUp must still end the hold — passing it through would leave
        // the capture gate open and later dispatch everything buffered since
        // the press.
        #expect(monitor.handle(keyEvent(type: .keyUp)) == nil)
        #expect(!monitor.isPressActive)
        #expect(taps.total == 0)

        monitor.stop()
    }

    // MARK: B2 — losing app focus / key window force-releases the hold

    @Test func appDeactivationAndKeyWindowResignReleaseActiveHold() {
        let taps = Tap()
        let monitor = SpacebarPushToTalkMonitor(
            onPress: { taps.add(1) },
            onRelease: { taps.add(-1) }
        )
        monitor.start()

        #expect(monitor.handle(keyEvent(type: .keyDown)) == nil)
        #expect(monitor.isPressActive)

        // The app loses focus (cmd-tab, clicking another app): the Space keyUp
        // goes to the other app and never reaches this monitor — the hold must
        // force-release so the capture gate cannot stay open.
        NotificationCenter.default.post(
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
        #expect(!monitor.isPressActive)
        #expect(taps.total == 0)

        // Same for key-window resignation (sheet, panel taking key).
        #expect(monitor.handle(keyEvent(type: .keyDown)) == nil)
        #expect(monitor.isPressActive)
        NotificationCenter.default.post(
            name: NSWindow.didResignKeyNotification,
            object: nil
        )
        #expect(!monitor.isPressActive)
        #expect(taps.total == 0)

        // With no active hold, the notifications are harmless no-ops.
        NotificationCenter.default.post(
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
        #expect(taps.total == 0)

        monitor.stop()
    }
}
