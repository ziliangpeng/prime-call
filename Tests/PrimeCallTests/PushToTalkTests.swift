import AppKit
import Foundation
import Testing

import CallCore
import DaemonKit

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

private func quietFrame() -> [Int16] {
    (0..<240).map { _ in Int16(8) }
}

private func pcmData(_ frames: [[Int16]]) -> Data {
    frames.flatMap { $0 }.withUnsafeBufferPointer { Data(buffer: $0) }
}

/// Scriptable audio foreground: records `sendUserAudio` PCM, can hold an agent
/// utterance open (no `agentSpeechEnded`) so a streaming reply is
/// deterministically interrupt-able, and answers captured speech like the real
/// F1/F2 providers do.
private final class PushToTalkMockForeground: TypedSpeechForegroundVoice, AudioForegroundVoice, @unchecked Sendable {
    let providerID = "ptt-mock"
    let capabilities = ForegroundCapabilities(
        supportsTruncation: true,
        supportsOutOfBandResponses: true,
        supportsHiddenPrefixMessages: false
    )

    private let lock = NSLock()
    private let channel: ForegroundEventChannel
    /// Holds the typed utterance's agent reply open (no `agentSpeechEnded`)
    /// until it is truncated: a streaming utterance stays interrupt-able with
    /// zero timing dependence.
    var holdUtteranceOpen = false
    /// Artificial delay inside `truncate`, simulating a real provider round
    /// trip so a release can be scripted to arrive mid-barge-in.
    var truncateDelay: Duration = .zero

    private var submissions: [Data] = []
    private var truncates: [UtteranceID] = []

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

    func start(sessionID: SessionID, segmentID: SegmentID, board: TaskBoard) async throws {
        channel.send(.connected(providerID: providerID))
    }

    func stop() async {
        channel.send(.disconnected(reason: nil))
    }

    func sendUserSpeech(utteranceID: UtteranceID, transcript: String) async throws {}

    func speak(utteranceID: UtteranceID, text: String, kind: UtteranceKind) async throws {}

    func truncate(utteranceID: UtteranceID) async throws {
        if truncateDelay > .zero {
            try? await Task.sleep(for: truncateDelay)
        }
        withLock { truncates.append(utteranceID) }
    }

    @discardableResult
    func submitTypedUtterance(_ text: String) async throws -> UtteranceID {
        let utteranceID = UtteranceID("typed-1")
        channel.send(.userSpeechFinal(utteranceID: utteranceID, transcript: text))
        channel.send(.agentSpeechStarted(utteranceID: utteranceID, kind: .smallTalk))
        channel.send(.agentSpeechDelta(utteranceID: utteranceID, text: "On it."))
        if !holdUtteranceOpen {
            channel.send(.agentSpeechEnded(utteranceID: utteranceID))
        }
        return utteranceID
    }

    @discardableResult
    func sendUserAudio(_ pcm24k: Data) async throws -> UtteranceID {
        withLock { submissions.append(pcm24k) }
        return UtteranceID("spoken-1")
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

/// The push-to-talk input mode over the offline audio loop (issue: default
/// voice input mode): automatic VAD / barge-in events are ignored, a hold
/// barges in cleanly and sends exactly the captured PCM, frames outside a
/// hold are discarded, and hands-free keeps the automatic loop.
@MainActor
struct PushToTalkControllerTests {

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
    ) -> (VoiceModeController, MockBox) {
        let box = MockBox()
        let controller = VoiceModeController(
            sessionID: SessionID("session-alpha"),
            service: daemon,
            settings: nil,
            audio: wiring,
            makeForeground: { _, channel in
                let foreground = PushToTalkMockForeground(channel: channel)
                foreground.holdUtteranceOpen = holdUtteranceOpen
                box.store(foreground)
                return foreground
            }
        )
        controller.inputMode = inputMode
        return (controller, box)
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
        let (voice, box) = makeController(daemon: daemon, wiring: wiring, holdUtteranceOpen: true)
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
        // The capture gate is closed outside a hold: nothing was buffered.
        #expect(wiring.micBuffer.sampleCount == 0)
        #expect(voice.isPushToTalkActive == false)
        #expect(voice.invariantViolations.isEmpty)

        await voice.endVoiceMode()
    }

    // MARK: Hold: barge-in, capture, exact PCM dispatch

    @Test func beginPushToTalkInterruptsAgentAndEndSendsExactPCM() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box) = makeController(daemon: daemon, wiring: wiring, holdUtteranceOpen: true)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        let mock = try #require(box.mock)

        await voice.submitSimulatedSpeech("Draft the release notes")
        let speaking = await waitUntil { voice.floorBadge == .speaking && voice.activeAgentUtteranceID != nil }
        #expect(speaking)
        let utteranceID = try #require(voice.activeAgentUtteranceID)

        // Press: the streaming reply is barged into at once — flushed and
        // truncated (I3) — and the hold begins.
        await voice.beginPushToTalk()
        #expect(voice.isPushToTalkActive)
        #expect(voice.activeAgentUtteranceID == nil, "the utterance disarmed on barge-in")
        #expect(mock.truncatedUtterances == [utteranceID])

        // Held speech: 150 ms of loud frames. The gate is open, so the buffer
        // holds exactly these frames (the VAD events they trigger are ignored).
        var heldFrames: [[Int16]] = []
        for _ in 0..<15 {
            let frame = speechFrame(0.05)
            heldFrames.append(frame)
            wiring.pipeline.ingestCapturedFrame(frame)
        }
        #expect(wiring.micBuffer.sampleCount == 15 * 240)

        // Release: the gate closes and the exact captured PCM is dispatched
        // to the provider as one finalized utterance.
        await voice.endPushToTalk()
        #expect(!voice.isPushToTalkActive)
        #expect(mock.audioSubmissions == [pcmData(heldFrames)], "the exact captured PCM reached sendUserAudio")

        // Frames after the release are discarded.
        for _ in 0..<5 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        #expect(wiring.micBuffer.sampleCount == 0)
        #expect(mock.audioSubmissions.count == 1)
        #expect(voice.invariantViolations.isEmpty)

        await voice.endVoiceMode()
    }

    @Test func shortHoldsAreDropped() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box) = makeController(daemon: daemon, wiring: wiring)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        let mock = try #require(box.mock)

        // 20 ms of audio: below the 100 ms minimum — an accidental tap.
        await voice.beginPushToTalk()
        for _ in 0..<2 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        await voice.endPushToTalk()

        #expect(!voice.isPushToTalkActive)
        #expect(mock.audioSubmissions.isEmpty, "holds under 100 ms are dropped")
        #expect(wiring.micBuffer.sampleCount == 0)
        #expect(voice.invariantViolations.isEmpty)

        await voice.endVoiceMode()
    }

    // MARK: Guards

    @Test func pushToTalkGuardsMuteModeAndReentry() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box) = makeController(daemon: daemon, wiring: wiring)
        await voice.start()
        await daemon.emit(.connected)

        // Outside Voice Mode: a no-op.
        await voice.beginPushToTalk()
        #expect(!voice.isPushToTalkActive)
        // endPushToTalk without a hold: a no-op (and no foreground exists yet).
        await voice.endPushToTalk()
        #expect(box.mock?.audioSubmissions.isEmpty ?? true)

        await enterVoice(voice)
        let mock = try #require(box.mock)

        // Muted: a hold is refused exactly like muted speech.
        voice.setMicMuted(true)
        await voice.beginPushToTalk()
        #expect(!voice.isPushToTalkActive)
        voice.setMicMuted(false)

        // A second begin while already holding changes nothing.
        await voice.beginPushToTalk()
        #expect(voice.isPushToTalkActive)
        for _ in 0..<10 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        await voice.beginPushToTalk()
        #expect(voice.isPushToTalkActive)
        await voice.endPushToTalk()
        #expect(mock.audioSubmissions.count == 1)

        await voice.endVoiceMode()
    }

    @Test func exitingVoiceModeReleasesHoldAndClosesGate() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box) = makeController(daemon: daemon, wiring: wiring)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        let mock = try #require(box.mock)

        await voice.beginPushToTalk()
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

    // MARK: Press/release race (B3): the hold arms before any await

    @Test func quickTapDuringSlowBargeInNeverLeavesTheGateOpen() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box) = makeController(daemon: daemon, wiring: wiring, holdUtteranceOpen: true)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        let mock = try #require(box.mock)

        await voice.submitSimulatedSpeech("Draft the release notes")
        let speaking = await waitUntil { voice.floorBadge == .speaking && voice.activeAgentUtteranceID != nil }
        #expect(speaking)

        // A slow provider truncate: the barge-in round trip stays in flight
        // long enough for a quick tap's release to arrive mid-begin.
        mock.truncateDelay = .milliseconds(300)
        let beginTask = Task { await voice.beginPushToTalk() }

        // The hold arms synchronously, before the truncate round trip.
        let armed = await waitUntil { voice.isPushToTalkActive }
        #expect(armed, "the hold is armed before the barge-in await")

        // The release arrives while the truncate is still in flight.
        await voice.endPushToTalk()
        #expect(!voice.isPushToTalkActive)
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

    @Test func concurrentBeginsArmOnlyOnceAndNeverWipeCapturedAudio() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box) = makeController(daemon: daemon, wiring: wiring, holdUtteranceOpen: true)
        await voice.start()
        await daemon.emit(.connected)
        await enterVoice(voice)
        let mock = try #require(box.mock)
        mock.truncateDelay = .milliseconds(300)

        await voice.submitSimulatedSpeech("Draft the release notes")
        let speaking = await waitUntil { voice.floorBadge == .speaking && voice.activeAgentUtteranceID != nil }
        #expect(speaking)

        // Two input paths press nearly simultaneously (Spacebar + ⌥Space or
        // the on-screen button): the second must not re-arm or reset.
        let first = Task { await voice.beginPushToTalk() }
        let armed = await waitUntil { voice.isPushToTalkActive }
        #expect(armed)
        await voice.beginPushToTalk()
        #expect(voice.isPushToTalkActive, "still the same single hold")

        // 120 ms of speech (12 frames) captured, not wiped by the second press.
        for _ in 0..<12 { wiring.pipeline.ingestCapturedFrame(speechFrame(0.05)) }
        #expect(wiring.micBuffer.sampleCount == 12 * 240, "captured audio was not wiped")

        await voice.endPushToTalk()
        await first.value
        #expect(!voice.isPushToTalkActive)
        #expect(mock.audioSubmissions.count == 1, "one hold, one dispatch")
        #expect(voice.invariantViolations.isEmpty)

        await voice.endVoiceMode()
    }

    // MARK: Hands-free unchanged

    @Test func handsFreeStillForwardsAutomaticVADEvents() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let daemon = FakeTextDaemon()
        let (voice, box) = makeController(daemon: daemon, wiring: wiring, inputMode: .handsFree)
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
