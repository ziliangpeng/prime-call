import AppKit
import Foundation
import SwiftUI
import Testing

import CallCore

@testable import PrimeCall

// MARK: - Helpers

/// A concurrency-safe counter for handler-firing assertions.
final class Tap: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [Int] = []

    func add(_ value: Int) {
        lock.lock()
        counts.append(value)
        lock.unlock()
    }

    var total: Int {
        lock.lock()
        defer { lock.unlock() }
        return counts.reduce(0, +)
    }
}

// MARK: - Mock registrar (headless: no Carbon, no accessibility permissions)

/// Records registrations and lets tests fire press/release callbacks on demand.
final class MockHotkeyRegistrar: HotkeyRegistrar, @unchecked Sendable {
    struct Registration: Equatable {
        let id: UInt32
        let keyCode: UInt32
        let modifiers: UInt32
    }

    private let lock = NSLock()
    private var registrations: [Registration] = []
    private var handlers: [UInt32: (press: @Sendable () -> Void, release: @Sendable () -> Void)] = [:]
    private var unregisterCalls: [UInt32] = []
    /// When false, the next register call is rejected (a system-wide conflict).
    var nextResult = true

    func register(
        id: UInt32,
        binding: HotkeyBinding,
        onPress: @escaping @Sendable () -> Void,
        onRelease: (@Sendable () -> Void)?
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard nextResult else { return false }
        registrations.append(Registration(id: id, keyCode: binding.keyCode, modifiers: binding.modifiers))
        handlers[id] = (onPress, onRelease ?? {})
        return true
    }

    func unregister(id: UInt32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        unregisterCalls.append(id)
        guard handlers.removeValue(forKey: id) != nil else { return false }
        return true
    }

    // MARK: Test surface

    func firePress(id: UInt32) {
        lock.lock()
        let handler = handlers[id]
        lock.unlock()
        handler?.press()
    }

    func fireRelease(id: UInt32) {
        lock.lock()
        let handler = handlers[id]
        lock.unlock()
        handler?.release()
    }

    var liveIDs: [UInt32] {
        lock.lock()
        defer { lock.unlock() }
        return Array(handlers.keys)
    }

    var recordedRegistrations: [Registration] {
        lock.lock()
        defer { lock.unlock() }
        return registrations
    }

    var recordedUnregisterCalls: [UInt32] {
        lock.lock()
        defer { lock.unlock() }
        return unregisterCalls
    }
}

// MARK: - M6 part 2: pill and hotkeys (issue #17)

@MainActor
@Suite
struct M6PillAndHotkeysTests {

    // MARK: Global hotkeys: register / dispatch / unregister

    @Test func hotkeysRegisterWithDefaultBindings() throws {
        let mock = MockHotkeyRegistrar()
        let hotkeys = GlobalHotkeys(registrar: mock)

        try hotkeys.enable(.toggleMute, onPress: {})
        try hotkeys.enable(.toggleVoiceMode, onPress: {})
        try hotkeys.enable(
            .pushToTalk,
            onPress: {},
            onRelease: {}
        )

        let defaults = Dictionary(uniqueKeysWithValues: HotkeyAction.allCases.map { ($0.carbonID, $0.defaultBinding) })
        #expect(mock.recordedRegistrations.count == 3)
        for registration in mock.recordedRegistrations {
            let binding = defaults[registration.id]
            #expect(binding?.keyCode == registration.keyCode)
            #expect(binding?.modifiers == registration.modifiers)
        }
        #expect(hotkeys.isEnabled(.pushToTalk))
        #expect(hotkeys.isEnabled(.toggleMute))
        #expect(hotkeys.isEnabled(.toggleVoiceMode))
    }

    @Test func hotkeyActionsHaveDistinctIDsAndBindings() {
        #expect(Set(HotkeyAction.allCases.map(\.carbonID)) == Set([1, 2, 3]))
        let bindings = HotkeyAction.allCases.map(\.defaultBinding)
        #expect(Set(bindings.map { "\($0.keyCode)-\($0.modifiers)" }).count == bindings.count)
        #expect(!bindings.contains { $0.keyCode == 0 })
    }

    @Test func hotkeysDispatchPressAndReleaseToHandlers() throws {
        let mock = MockHotkeyRegistrar()
        let hotkeys = GlobalHotkeys(registrar: mock)

        // Press and release observed through concurrency-safe counters (dispatch
        // runs synchronously when the registrar fires on the main thread).
        let presses = Tap()
        let releases = Tap()
        try hotkeys.enable(
            .pushToTalk,
            onPress: { presses.add(1) },
            onRelease: { releases.add(1) }
        )
        try hotkeys.enable(
            .toggleMute,
            onPress: { presses.add(10) }
        )

        mock.firePress(id: HotkeyAction.pushToTalk.carbonID)
        mock.fireRelease(id: HotkeyAction.pushToTalk.carbonID)
        #expect(presses.total == 1)
        #expect(releases.total == 1)

        // An action enabled without a release handler ignores key-up.
        mock.fireRelease(id: HotkeyAction.toggleMute.carbonID)
        #expect(releases.total == 1)
    }

    @Test func hotkeysUnregisterOnDisableAndStopDispatching() throws {
        let mock = MockHotkeyRegistrar()
        let hotkeys = GlobalHotkeys(registrar: mock)

        let presses = Tap()
        try hotkeys.enable(.toggleMute, onPress: { presses.add(1) })
        #expect(mock.liveIDs == [HotkeyAction.toggleMute.carbonID])

        hotkeys.disable(.toggleMute)
        #expect(!hotkeys.isEnabled(.toggleMute))
        #expect(mock.recordedUnregisterCalls.contains(HotkeyAction.toggleMute.carbonID))
        #expect(mock.liveIDs.isEmpty)

        // After unregistering, Carbon (the mock) would not deliver anything.
        mock.firePress(id: HotkeyAction.toggleMute.carbonID)
        #expect(presses.total == 0)

        // Disabling an unregistered action stays quiet (no throw, no crash).
        hotkeys.disable(.toggleMute)
        #expect(mock.recordedUnregisterCalls.count == 2)
    }

    @Test func hotkeysDisableAllUnregistersEverything() throws {
        let mock = MockHotkeyRegistrar()
        let hotkeys = GlobalHotkeys(registrar: mock)
        for action in HotkeyAction.allCases {
            try hotkeys.enable(action, onPress: {})
        }
        #expect(mock.liveIDs.count == 3)

        hotkeys.disableAll()
        #expect(mock.liveIDs.isEmpty)
        #expect(hotkeys.activeActions.isEmpty)
    }

    @Test func enableFailsCleanlyWhenRegistrarRejects() {
        let mock = MockHotkeyRegistrar()
        mock.nextResult = false
        let hotkeys = GlobalHotkeys(registrar: mock)

        do {
            try hotkeys.enable(.toggleVoiceMode, onPress: {})
            Issue.record("enable should throw when the registrar rejects the combo")
        } catch let error as GlobalHotkeys.RegistrationError {
            #expect(error.action == .toggleVoiceMode)
        } catch {
            Issue.record("unexpected error type: \(error)")
        }
        #expect(!hotkeys.isEnabled(.toggleVoiceMode))
        #expect(!hotkeys.activeActions.contains(.toggleVoiceMode))
    }

    @Test func hotkeysUnregisterEverythingOnDeinit() throws {
        let mock = MockHotkeyRegistrar()
        weak var weakHotkeys: GlobalHotkeys?

        var hotkeys: GlobalHotkeys? = GlobalHotkeys(registrar: mock)
        weakHotkeys = hotkeys
        try hotkeys?.enable(.toggleMute, onPress: {})
        try hotkeys?.enable(.toggleVoiceMode, onPress: {})
        #expect(mock.liveIDs.count == 2)

        hotkeys = nil
        #expect(weakHotkeys == nil)
        // Deinit cleaned every registration up.
        #expect(mock.liveIDs.isEmpty)
        #expect(mock.recordedUnregisterCalls.count == 2)
    }

    @Test func customBindingsOverrideDefaults() throws {
        let mock = MockHotkeyRegistrar()
        // keyCode 0x28 (Return), Carbon optionKey mask (1 << 11).
        let custom = HotkeyBinding(keyCode: 0x28, modifiers: 1 << 11)
        let hotkeys = GlobalHotkeys(
            registrar: mock,
            bindings: [.toggleMute: custom]
        )

        try hotkeys.enable(.toggleMute, onPress: {})
        #expect(mock.recordedRegistrations.count == 1)
        #expect(mock.recordedRegistrations[0].keyCode == custom.keyCode)
        #expect(mock.recordedRegistrations[0].modifiers == custom.modifiers)
    }

    // MARK: Floating pill: panel configuration

    @Test func pillPanelNeverStealsFocusAndJoinsAllSpaces() {
        let controller = FloatingPillController(rootView: Text("pill"))
        let panel = controller.panel

        // Non-activating, borderless: clicking never steals focus from other apps.
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.styleMask.contains(.borderless))
        // Floats above normal windows, on every Space and in full-screen auxiliaries.
        #expect(panel.level == .floating)
        #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        // Key only when needed (text fields), and it does NOT hide on deactivate.
        #expect(panel.becomesKeyOnlyIfNeeded)
        #expect(!panel.hidesOnDeactivate)
    }

    @Test func pillPanelStaysFixedSizeAndHostingDoesNotResizeTheWindow() {
        let controller = FloatingPillController(rootView: Text("pill"))
        let panel = controller.panel

        // The hosting controller never drives the window size: its sizingOptions
        // are empty, so SwiftUI content updates cannot resize the panel.
        #expect(panel.contentViewController is NSHostingController<SwiftUI.AnyView>)
        #expect((panel.contentViewController as? NSHostingController<SwiftUI.AnyView>)?.sizingOptions.isEmpty == true)

        // A content change (floor label, task summary) must not resize the
        // panel (regression test for the NSGenericException
        // update-constraints abort).
        let hosting = panel.contentViewController as? NSHostingController<SwiftUI.AnyView>
        hosting?.rootView = AnyView(
            Text("changed content").frame(maxWidth: .infinity, maxHeight: .infinity)
        )
        #expect(panel.frame.size == NSSize(width: 620, height: 56))
    }

    @Test func pillShowsOnlyWhileVoiceModeIsActive() {
        let controller = FloatingPillController(rootView: Text("pill"))

        // Text Mode: hidden.
        #expect(!controller.isShown)

        // Voice Mode activates: shown.
        controller.setVisible(true)
        #expect(controller.isShown)

        // Re-asserting the same state is a no-op.
        controller.setVisible(true)
        #expect(controller.isShown)

        // Exit back to Text Mode: hidden again.
        controller.setVisible(false)
        #expect(!controller.isShown)
        controller.setVisible(false)
        #expect(!controller.isShown)
    }
    // MARK: Voice Mode seams the pill and hotkeys drive

    @Test func mutedTypedSpeechIsRefusedNotQueued() async {
        let daemon = FakeTextDaemon()
        let factory = MockForegroundFactory()
        let voice = VoiceModeController(
            sessionID: SessionID("session-pill"),
            service: daemon,
            makeForeground: { instructions, channel in
                try factory.make(instructions, channel)
            }
        )
        await voice.start()
        await voice.requestVoiceMode(externalSession: false)
        _ = await waitUntil { voice.isVoiceActive }

        // Muted: the typed-as-speech seam refuses the utterance entirely.
        voice.setMicMuted(true)
        await voice.submitSimulatedSpeech("while muted")
        #expect(voice.lastUserCaption != "while muted")

        // Unmuted: the same text runs through the exact foreground seam.
        voice.setMicMuted(false)
        await voice.submitSimulatedSpeech("now unmuted")
        let submitted = await waitUntil { voice.lastUserCaption == "now unmuted" }
        #expect(submitted)
        guard let mock = factory.lastMock else {
            Issue.record("no foreground mock was created")
            return
        }
        #expect(mock.submissions.contains("now unmuted"))
        #expect(!mock.submissions.contains("while muted"))
    }

    @Test func interruptSpeakingTruncatesTheStreamingUtterance() async {
        let daemon = FakeTextDaemon()
        let factory = MockForegroundFactory()
        let voice = VoiceModeController(
            sessionID: SessionID("session-pill"),
            service: daemon,
            makeForeground: { instructions, channel in
                try factory.make(instructions, channel)
            }
        )
        await voice.start()
        await voice.requestVoiceMode(externalSession: false)
        _ = await waitUntil { voice.isVoiceActive }

        // Hold the typed utterance's speech open (no `agentSpeechEnded`) so the
        // streaming utterance is deterministically still armed for Interrupt.
        factory.lastMock?.holdUtteranceOpen = true

        await voice.submitSimulatedSpeech("start something")
        let streaming = await waitUntil {
            voice.activeAgentUtteranceID != nil && voice.floorBadge == .speaking
        }
        #expect(streaming)

        await voice.interruptSpeaking()
        let interrupted = await waitUntil { voice.floorBadge == .listening }
        #expect(interrupted)
        guard let mock = factory.lastMock else {
            Issue.record("no foreground mock was created")
            return
        }
        #expect(mock.truncates.count == 1)
        // The barge-in truncation disarms the interrupted utterance.
        #expect(voice.activeAgentUtteranceID == nil)

        // Interrupt outside Voice Mode is a quiet no-op.
        await voice.endVoiceMode()
        _ = await waitUntil { !voice.isVoiceActive }
        await voice.interruptSpeaking()
        #expect(mock.truncates.count == 1)
    }

    @Test func activeUtteranceStaysArmedUntilPlaybackDrains() async {
        let daemon = FakeTextDaemon()
        let factory = MockForegroundFactory()
        let voice = VoiceModeController(
            sessionID: SessionID("session-pill"),
            service: daemon,
            makeForeground: { instructions, channel in
                try factory.make(instructions, channel)
            }
        )
        await voice.start()
        await voice.requestVoiceMode(externalSession: false)
        _ = await waitUntil { voice.isVoiceActive }

        // Default mock style: started → delta → ended → (simulated) drained, all in
        // order. The utterance must arm on start and disarm on the drained audio
        // event — not on `agentSpeechEnded`, whose tail is still playing (I4).
        // The wait needs a condition that is FALSE before the turn's speech
        // events and STABLE after the drain: "not speaking" alone is also the
        // pre-turn state, and sampling it there races the started event (the
        // pump may arm the utterance right after the poll). The agent caption
        // arrives with the delta — after the start, before the drain.
        await voice.submitSimulatedSpeech("say something")
        let settled = await waitUntil {
            voice.lastAgentCaption == "On it." && voice.floorBadge != .speaking
        }
        #expect(settled)
        #expect(voice.activeAgentUtteranceID == nil)

        // Leaving Voice Mode also disarms any lingering utterance.
        await voice.submitSimulatedSpeech("hold this one")
        _ = await waitUntil { voice.lastUserCaption == "hold this one" }
        await voice.endVoiceMode()
        _ = await waitUntil { !voice.isVoiceActive }
        #expect(voice.activeAgentUtteranceID == nil)
    }
}
