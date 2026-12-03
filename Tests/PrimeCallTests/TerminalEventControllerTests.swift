import Foundation
import Testing

import CallCore
import DaemonKit

@testable import AudioIO
@testable import PrimeCall

// MARK: - Fixtures (issue #34)

private struct FakeCaptureError: Error, Equatable {
    static let denied = FakeCaptureError()
}

/// An offline wiring whose `startCapture` always throws (denied microphone,
/// busy device) — the entry-failure path of issue #34.
private final class FailingCaptureWiring: VoiceAudioWiring, @unchecked Sendable {
    init() throws {
        let micBuffer = MicCaptureBuffer()
        let pipeline = try AudioPipeline(
            config: .init(mode: .offline),
            onCapturedFrame: { micBuffer.append($0) }
        )
        super.init(pipeline: pipeline, micBuffer: micBuffer)
    }

    override func startCapture() async throws {
        throw FakeCaptureError.denied
    }
}

/// A typed-speech foreground whose `speak` throws for the first
/// `failFirstNSpeaks` calls, then answers like the real providers do (the
/// agent-speech triplet; without audio wiring the caption drain IS the
/// playback drain).
private final class FlakySpeakForeground: TypedSpeechForegroundVoice, @unchecked Sendable {
    let providerID = "flaky-speak-voice"
    let capabilities = ForegroundCapabilities(
        supportsTruncation: true,
        supportsOutOfBandResponses: true,
        supportsHiddenPrefixMessages: false
    )

    private let lock = NSLock()
    private let channel: ForegroundEventChannel
    private var speakAttemptsStorage = 0
    private var speakFailuresLeft: Int

    init(channel: ForegroundEventChannel, failFirstNSpeaks: Int) {
        self.channel = channel
        self.speakFailuresLeft = failFirstNSpeaks
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var speakAttempts: Int {
        withLock { speakAttemptsStorage }
    }

    func start(sessionID: SessionID, segmentID: SegmentID, board: TaskBoard) async throws {
        channel.send(.connected(providerID: providerID))
    }

    func stop() async {
        channel.send(.disconnected(reason: nil))
    }

    func sendUserSpeech(utteranceID: UtteranceID, transcript: String) async throws {}

    func speak(utteranceID: UtteranceID, text: String, kind: UtteranceKind) async throws {
        let fail = withLock { () -> Bool in
            speakAttemptsStorage += 1
            if speakFailuresLeft > 0 {
                speakFailuresLeft -= 1
                return true
            }
            return false
        }
        if fail {
            throw FakeServiceError(what: "tts unavailable")
        }
        channel.send(.agentSpeechStarted(utteranceID: utteranceID, kind: kind))
        channel.send(.agentSpeechDelta(utteranceID: utteranceID, text: text))
        channel.send(.agentSpeechEnded(utteranceID: utteranceID))
    }

    func truncate(utteranceID: UtteranceID) async throws {}

    @discardableResult
    func submitTypedUtterance(_ text: String) async throws -> UtteranceID {
        let utteranceID = UtteranceID("typed-flaky")
        channel.send(.userSpeechFinal(utteranceID: utteranceID, transcript: text))
        return utteranceID
    }
}

/// Holds the mock the controller's foreground factory built (the factory runs
/// only when a segment starts).
private final class MockSpeakBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: FlakySpeakForeground?

    var mock: FlakySpeakForeground? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func store(_ foreground: FlakySpeakForeground) {
        lock.lock()
        defer { lock.unlock() }
        stored = foreground
    }
}

// MARK: - Tests (issue #34)

/// Terminal-event recovery at the coordinator level (issue #34): a denied
/// microphone exits Voice Mode with a visible error instead of a silent,
/// stuck segment; a failed announcement `speak` clears the grant, re-queues
/// the durable item, and never mutes later announcements.
@MainActor
struct TerminalEventControllerTests {

    @Test func startCaptureFailureExitsToTextModeWithVisibleError() async throws {
        let wiring = try FailingCaptureWiring()
        let daemon = FakeTextDaemon()
        let factory = MockForegroundFactory()
        let voice = VoiceModeController(
            sessionID: SessionID("session-alpha"),
            service: daemon,
            settings: nil,
            audio: wiring,
            makeForeground: { instructions, channel in
                try factory.make(instructions, channel)
            }
        )
        await voice.start()
        await daemon.emit(.connected)

        await voice.requestVoiceMode(externalSession: false)

        // Entry fails on the microphone: the segment exits to Text Mode with
        // a visible error; the Floor is never stuck.
        let exited = await waitUntil(timeout: 6) {
            if case .text = voice.mode { return true }
            return false
        }
        #expect(exited, "a failed startCapture exits to Text Mode")
        #expect(voice.floorBadge == .inactive)
        #expect(voice.lastError?.contains("Microphone unavailable") == true)
        #expect(!voice.isVoiceActive)
        #expect(voice.invariantViolations.isEmpty)

        // The provider that did connect is stopped again (clean entry cancel).
        let stopped = await waitUntil { factory.lastMock?.stopCount ?? 0 >= 1 }
        #expect(stopped)
        await voice.shutdown()
    }

    @Test func failedAnnouncementSpeakIsRetriedAndStillDelivered() async {
        let daemon = FakeTextDaemon()
        let mockBox = MockSpeakBox()
        let voice = VoiceModeController(
            sessionID: SessionID("session-alpha"),
            service: daemon,
            settings: nil,
            makeForeground: { _, channel in
                let foreground = FlakySpeakForeground(channel: channel, failFirstNSpeaks: 1)
                mockBox.store(foreground)
                return foreground
            }
        )
        await voice.start()
        await daemon.emit(.connected)
        await voice.requestVoiceMode(externalSession: false)
        let active = await waitUntil { voice.isVoiceActive }
        #expect(active)

        // A worker final distills into a durable announcement.
        await daemon.emit(.turnStarted(turnID: TurnID("wturn-1"), wokenBy: .userTurn(turnID: TurnID("turn-1"))))
        await daemon.emitMessage(role: .assistant, text: "Working on it.")
        await daemon.emit(.turnEnded(turnID: TurnID("wturn-1"), finalText: "Summary: the deploy finished."))

        // First speak throws -> speakFailed -> the grant clears and the floor
        // reopens without waiting for any watchdog.
        let firstFailed = await waitUntilAsync(timeout: 8) { await mockBox.mock?.speakAttempts == 1 }
        #expect(firstFailed, "the first speak attempt happened")
        let recovered = await waitUntil(timeout: 8) { voice.floorBadge == .open }
        #expect(recovered, "speakFailed reopened the floor without the watchdog")

        // The durable item is re-queued and spoken on the next open floor;
        // the drain (typed-mode caption) delivers it (I4).
        let retried = await waitUntilAsync(timeout: 10) { await mockBox.mock?.speakAttempts == 2 }
        #expect(retried, "the announcement was retried")
        let delivered = await waitUntil(timeout: 10) { voice.floorBadge == .open }
        #expect(delivered)
        #expect(voice.invariantViolations.isEmpty)
        await voice.endVoiceMode()
        await voice.shutdown()
    }
}
