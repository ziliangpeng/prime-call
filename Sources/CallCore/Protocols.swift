/// Injected seams (requirements A1; issue #8).
///
/// `CallCore` talks to the outside world — time, the foreground voice provider, the
/// daemon, the audio engine, the digester — only through these protocols, so the core
/// stays pure, deterministic, and testable with fakes and a virtual clock. Concrete
/// implementations live in `VoiceProviders`, `DaemonKit`, and `AudioIO`.

import Foundation

// MARK: - Clock

/// Wall-clock seam (A1): the core never reads time directly; tests inject a virtual
/// clock and replay time exactly.
public protocol ClockProtocol: Sendable {
    func now() -> Timestamp
}

/// The real clock, used by the app shell — never inside reducer logic or tests.
public struct SystemClock: ClockProtocol {
    public init() {}

    public func now() -> Timestamp {
        Timestamp(millisecondsSinceEpoch: Int64(Date.now.timeIntervalSince1970 * 1000))
    }
}

/// A virtual clock for tests and deterministic replay: starts at an epoch and only
/// moves when the test advances it.
public final class VirtualClock: ClockProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Timestamp

    public init(startingAt: Timestamp = .zero) {
        current = startingAt
    }

    public func now() -> Timestamp {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    /// Advances the virtual time by `milliseconds` and returns the new timestamp.
    @discardableResult
    public func advance(byMilliseconds milliseconds: Int64) -> Timestamp {
        lock.lock()
        defer { lock.unlock() }
        current = current.adding(milliseconds)
        return current
    }
}

// MARK: - Foreground voice provider

/// Capability flags a foreground voice provider reports (A3, provider priority pc-001).
public struct ForegroundCapabilities: Sendable, Equatable, Codable {
    /// The provider can truncate an in-flight response (barge-in mid-utterance).
    public var supportsTruncation: Bool
    /// The provider supports out-of-band responses with `conversation: "none"`
    /// for digested speech (A3, S2 check 7).
    public var supportsOutOfBandResponses: Bool
    /// The provider accepts hidden prefix messages, so the PR2 envelope needs no
    /// visible header line.
    public var supportsHiddenPrefixMessages: Bool

    public init(
        supportsTruncation: Bool,
        supportsOutOfBandResponses: Bool,
        supportsHiddenPrefixMessages: Bool
    ) {
        self.supportsTruncation = supportsTruncation
        self.supportsOutOfBandResponses = supportsOutOfBandResponses
        self.supportsHiddenPrefixMessages = supportsHiddenPrefixMessages
    }
}

/// A foreground voice whose model context tracks the live session (issue #36):
/// the system message is rebuilt from the live TaskBoard before every chat
/// request, and each delivered announcement is appended to the conversation as
/// an assistant message carrying the text that was actually spoken — so later
/// turns can refer to what the agent said aloud and answer status questions
/// from the live board.
public protocol LiveContextForegroundVoice: ForegroundVoiceProtocol {
    /// The live TaskBoard changed: rebuild the system message (or its board
    /// section) from it before the next model turn. Called by the coordinator
    /// right before every user-speech submission, so every chat request sees
    /// the current board.
    func boardUpdated(board: TaskBoard) async

    /// One announcement finished draining (I4: delivered): providers with a
    /// conversation history append `text` — the digested, actually-spoken
    /// text — as an assistant message. Out-of-band speech never touched the
    /// history, so this is the only way it enters the model's context.
    func announcementSpoken(utteranceID: UtteranceID, text: String, kind: UtteranceKind) async
}

/// The pluggable foreground voice engine (A3). `CallCoordinator` alone owns the
/// Floor; the server never auto-creates a response.
public protocol ForegroundVoiceProtocol: Sendable {
    /// Stable identifier of the provider dialect, for example `f1-realtime`.
    var providerID: String { get }
    var capabilities: ForegroundCapabilities { get }

    /// Unified start path (A2): initial entry, re-entry, 60-minute rollover, and
    /// foreground reconnect all take exactly this call with a fresh catch-up board.
    func start(sessionID: SessionID, segmentID: SegmentID, board: TaskBoard) async throws

    func stop() async

    /// Streams one finalized user utterance to the provider.
    func sendUserSpeech(utteranceID: UtteranceID, transcript: String) async throws

    /// Announcement speech. Implementations must run it with `tools: none` (A3, I7).
    func speak(utteranceID: UtteranceID, text: String, kind: UtteranceKind) async throws

    /// Truncates an in-flight response (barge-in).
    func truncate(utteranceID: UtteranceID) async throws
}

// MARK: - Daemon client

/// The `prime-agent.daemon` v7 Unix-socket client seam (A1). Concrete framing lives
/// in `DaemonKit`; the core sees only connect/disconnect/send.
public protocol DaemonClientProtocol: Sendable {
    func connect() async throws
    func disconnect() async
    func send(_ command: DaemonCommand) async throws
}

// MARK: - Audio engine

/// The audio control-plane seam (A6). Real-time audio frames never cross this
/// boundary — they stay inside `AudioIO` on its real-time threads.
public protocol AudioEngineProtocol: Sendable {
    /// Enables voice processing and starts mic capture. No-op-safe: called once per
    /// voice segment.
    func startCapture() async throws

    /// Stops mic capture (I11: in Text mode, zero mic capture).
    func stopCapture() async

    /// Ducks playback by `decibels` (tentative barge-in, A6).
    func duckPlayback(decibels: Double) async

    /// Flushes and cancels playback of `utteranceID` (confirmed barge-in, I3).
    func flushPlayback(utteranceID: UtteranceID) async

    /// Sets the atomic playback epoch: frames are accepted only while
    /// `frame.uttId == epoch` (I1).
    func setPlaybackEpoch(utteranceID: UtteranceID) async
}

// MARK: - Digester

/// The speech-text generator for worker output (A3). The Background Agent never
/// receives `SPOKEN:`/`QUESTION:` format rules; speech text is generated on the
/// foreground side by the digester (out-of-band response or a small text LLM).
public protocol DigesterProtocol: Sendable {
    /// Returns the spoken text for one worker transcript message, grounded in the
    /// current TaskBoard.
    func speechText(for message: TranscriptMessage, board: TaskBoard) async -> String
}
