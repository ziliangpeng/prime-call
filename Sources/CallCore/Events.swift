/// Normalized events, effects, and the daemon command vocabulary (requirements A2, A3;
/// issue #8).
///
/// Every input — audio, foreground voice, worker (daemon), timer, UI — enters the
/// serialized queue as a `CallEvent` wrapped in a `TimestampedEvent` (A2). The pure
/// reducer answers with `[CallEffect]`. Everything is `Sendable`, `Equatable`, and
/// `Codable` so the flight recorder and JSONL scenario replay can capture it byte-exact.

// MARK: - Daemon command vocabulary

/// Raw daemon verbs the coordinator may issue (A3 maps the three foreground tools onto
/// these; the foreground never speaks raw verbs).
///
/// `envelope` is the PR2 voice envelope (issue #36): non-`nil` only for voice-origin
/// commands, delivered as hidden daemon context so the Background Agent knows it is
/// on a call. Typed messages always carry `nil` (I12).
public enum DaemonCommand: Equatable, Sendable, Codable {
    /// Start a new task (`start_task` while Idle).
    case prompt(text: String, envelope: String?)
    /// Queue work on a running worker (`start_task` while Running).
    case followUp(text: String, envelope: String?)
    /// Redirect a running worker (`update_task` while Running).
    case steer(text: String, envelope: String?)
    /// Cancel the running task (`cancel_task` while Running).
    case abort
}

// MARK: - Audio events (normalized; frames stay in AudioIO, A6)

public enum AudioEvent: Equatable, Sendable, Codable {
    /// Local VAD onset: user speech started, audio streaming begins.
    case speechOnset
    /// Two-stage barge-in, stage 1: tentative speech ducks playback (−12 dB, A6).
    case bargeInTentative
    /// Two-stage barge-in, stage 2: confirmed speech flushes and cancels playback (A6, I3).
    case bargeInConfirmed
    /// End of user speech (hangover elapsed); the transcript is finalized separately.
    case speechEnded
    /// Playback of `utteranceID` fully drained — the only source of `delivered` (I4).
    case playbackDrained(utteranceID: UtteranceID)
    /// Playback of `utteranceID` ended early because the playback FIFO hit its
    /// overflow bound and dropped the tail (issue #34: an overflow must never
    /// count as full delivery — the announcement is recovered like an
    /// interrupted one, not marked delivered).
    case playbackOverflowed(utteranceID: UtteranceID)
    /// Audio route changed; the engine rebuild happens in `AudioIO` (A6).
    case routeChanged
}

// MARK: - Foreground voice events

public enum ForegroundEvent: Equatable, Sendable, Codable {
    case connected(providerID: String)
    case disconnected(reason: String?)
    /// Final speech-to-text transcript of one user utterance.
    case userSpeechFinal(utteranceID: UtteranceID, transcript: String)
    /// The provider started streaming an agent utterance.
    case agentSpeechStarted(utteranceID: UtteranceID, kind: UtteranceKind)
    /// A text delta of a streaming agent utterance.
    case agentSpeechDelta(utteranceID: UtteranceID, text: String)
    /// The provider finished streaming an agent utterance.
    case agentSpeechEnded(utteranceID: UtteranceID)
    /// A foreground tool call (user intent, A3). Arguments are raw JSON text.
    case toolCall(name: String, argumentsJSON: String)
    /// A foreground tool result; every tool returns immediately (I9).
    case toolResult(name: String, status: String)
    case error(message: String)
    /// The first streamed chunk of one user turn's chat reply arrived (issue
    /// #35 part 2: the real chat-first-token stamp; `chatCompleted` remains
    /// the full-reply signal). Purely observational: no reducer state change.
    case chatFirstToken(utteranceID: UtteranceID)
    /// The chat stage of one user turn completed — the model reply (content
    /// and tool calls) is fully received, before any TTS or speech emission
    /// (issue #35 latency stamps). Purely observational: no reducer state
    /// change.
    case chatCompleted(utteranceID: UtteranceID)
    /// One user turn ended without the agent saying anything (issue #34:
    /// terminal event so a failed or silent turn cannot leave the Floor
    /// stuck in `.thinking`). `spoke` is true when the agent produced any
    /// speech for this turn (audio that is playing or draining already).
    /// Emitted exactly once per `sendUserAudio` / `submitTypedUtterance`,
    /// on success and on throw.
    case turnFinished(utteranceID: UtteranceID, spoke: Bool)
    /// The announcement `speak` call threw (issue #34): the coordinator
    /// synthesizes this when `speak` fails, so the scheduler can clear the
    /// grant, re-queue durable items, and reopen the Floor.
    case speakFailed(utteranceID: UtteranceID)
}

// MARK: - Worker (daemon) events

public enum WorkerEvent: Equatable, Sendable, Codable {
    case connected
    case disconnected(reason: String?)
    /// A message was appended to the daemon transcript.
    case transcriptAppended(TranscriptMessage)
    /// A worker turn started; `wokenBy` classifies milestone vs unsolicited (A4).
    case turnStarted(turnID: TurnID, wokenBy: WakeReason)
    /// A worker turn ended with its final text.
    case turnEnded(turnID: TurnID, finalText: String)
    /// Current daemon queue depth.
    case queueDepth(depth: Int)
    /// The worker spawned a child subagent (tracked when a task is running, A4).
    case childSpawned(childID: ChildID, taskID: TaskID?)
    /// A tracked child made progress.
    case childProgress(childID: ChildID)
    /// A tracked child finished.
    case childCompleted(childID: ChildID)
    /// The worker appears stalled.
    case stalled
    /// The daemon connection is being re-established.
    case reconnecting
}

// MARK: - Timer events

public enum TimerEvent: Equatable, Sendable, Codable {
    /// The held dispatch's settle window elapsed (A4, I10).
    case settleWindowElapsed
    /// A non-durable announcement's speech TTL expired (A4).
    case speechTTLExpired(utteranceID: UtteranceID)
    /// A liveness beat fired while a task is running (A4 backoff).
    case livenessBeat
    /// The quiet window after a dispatch ack elapsed (A4).
    case quietWindowElapsed
    /// The open-floor minimum delay elapsed — an announcement may start (A4).
    case openFloorElapsed
    /// The 60-minute segment rollover is due (A2).
    case rolloverDue(segmentID: SegmentID)
    /// The Floor was stuck without audio (issue #34): `.thinking` or a
    /// silent `.agent` for ~20 s. Backstop for lost terminal events; the
    /// payload is the utterance id the watchdog was armed for (`nil` when
    /// it was armed before the turn id was known).
    case floorStuckElapsed(utteranceID: UtteranceID?)
}

// MARK: - UI events

public enum UIEvent: Equatable, Sendable, Codable {
    case voiceModeRequested
    case textModeRequested
    /// Composer message. Sent byte-identical in both modes with no voice envelope (I12).
    case composerSubmitted(text: String)
    case stopPressed
    case pillTapped
    /// A push-to-talk key went down (Space, ⌥Space, or the on-screen button;
    /// issue #34). The user takes the Floor, and whatever the agent had in
    /// flight — a turn in `.thinking`, an announcement in its silent
    /// digest/TTS phase, or playing audio — is cancelled from the Floor
    /// state. In hands-free mode this event never occurs (VAD onset covers
    /// it). `interruptPlayedMilliseconds` is how much of the interrupted
    /// agent utterance's audio had actually played at press time (issue #36:
    /// a final interrupted after >1 s of playback is not re-offered);
    /// `nil` when there is no live playback side to ask (typed runs).
    case pushToTalkPressed(interruptPlayedMilliseconds: Int64?)
    /// The last held push-to-talk source went up. If the hold produced
    /// submittable audio, the provider's `userSpeechFinal` follows; a tap
    /// below the minimum hold interrupted only and never submits.
    case pushToTalkReleased
}

// MARK: - The unified event type

/// One normalized input event (A2).
public enum CallEvent: Equatable, Sendable, Codable {
    case audio(AudioEvent)
    case foreground(ForegroundEvent)
    case worker(WorkerEvent)
    case timer(TimerEvent)
    case ui(UIEvent)
}

/// Every input enters the serialized queue wrapped with its arrival timestamp (A2).
/// The reducer reads time only from here and the injected clock — never directly.
public struct TimestampedEvent: Equatable, Sendable, Codable {
    public let at: Timestamp
    public let event: CallEvent

    public init(at: Timestamp, event: CallEvent) {
        self.at = at
        self.event = event
    }
}

// MARK: - Timers the reducer may request

/// Timer categories the reducer can schedule or cancel.
public enum TimerKind: String, Equatable, Sendable, Codable, CaseIterable {
    case settleWindow
    case speechTTL
    case livenessBeat
    case quietWindow
    case openFloor
    case rollover
    /// Backstop watchdog for a Floor stuck without audio (issue #34): armed
    /// when the Floor becomes `.thinking` or a granted announcement enters
    /// its silent digest/TTS phase; cancelled the moment agent audio starts
    /// (a long reply is legal, not stuck).
    case floorStuck
}

/// A timer request: one-shot (`fireAt`) or recurring (`everyMilliseconds`).
public struct TimerRequest: Equatable, Sendable, Codable {
    public let kind: TimerKind
    /// One-shot fire time; `nil` for recurring timers.
    public let fireAt: Timestamp?
    /// Recurring interval in milliseconds; `nil` for one-shot timers.
    public let everyMilliseconds: Int64?
    /// Payload: the announcement whose speech TTL is tracked.
    public let utteranceID: UtteranceID?
    /// Payload: the segment whose rollover is tracked.
    public let segmentID: SegmentID?

    public init(
        kind: TimerKind,
        fireAt: Timestamp? = nil,
        everyMilliseconds: Int64? = nil,
        utteranceID: UtteranceID? = nil,
        segmentID: SegmentID? = nil
    ) {
        self.kind = kind
        self.fireAt = fireAt
        self.everyMilliseconds = everyMilliseconds
        self.utteranceID = utteranceID
        self.segmentID = segmentID
    }
}

// MARK: - Effects

/// One command the reducer emits to the runtime (A2). Worker commands always carry
/// their user-provenance `turnID` (I7); announcement speech always runs with
/// `tools: none` on the provider (A3, I7).
public enum CallEffect: Equatable, Sendable, Codable {
    /// A daemon command traced to a user turn or UI action (I7).
    case daemonCommand(turnID: TurnID, command: DaemonCommand)
    /// Unified start path (A2): every segment (re)start takes exactly this effect.
    case foregroundStart(sessionID: SessionID, segmentID: SegmentID, board: TaskBoard)
    case foregroundStop
    /// Announcement speech; providers must run it with `tools: none` (A3).
    case speak(utteranceID: UtteranceID, text: String, kind: UtteranceKind)
    /// Truncate an in-flight provider response (barge-in).
    case truncate(utteranceID: UtteranceID)
    /// Cancel the provider's in-flight user turn outright (issue #34): the
    /// turn task is cancelled — which cancels its in-flight URLSession
    /// requests — any missing `tool` results are appended synchronously so
    /// the conversation history stays valid, and the cancelled turn still
    /// emits exactly one `turnFinished`. A push-to-talk press always emits
    /// this; a no-op when no turn is in flight.
    case cancelForegroundTurn
    // Audio control plane (frames stay inside AudioIO, A6).
    case startCapture
    case stopCapture
    case duckPlayback(decibels: Double)
    /// Flush and cancel playback of an older utterance (I3, clean interrupt).
    case flushPlayback(utteranceID: UtteranceID)
    /// Set the atomic playback epoch: frames are accepted only for this utterance (I1).
    case setPlaybackEpoch(utteranceID: UtteranceID)
    /// Append one record to the voice sidecar JSONL (A2).
    case sidecarAppend(VoiceSidecarRecord)
    case scheduleTimer(TimerRequest)
    case cancelTimer(TimerKind)
}
