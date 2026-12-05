import AppKit
import Foundation
import Observation
import os

import AudioIO
import CallCore
import DaemonKit
import VoiceProviders

// MARK: - Typed-speech foreground seam (M3)

/// Delivery channel for foreground-voice events: the provider (or a test mock) emits
/// through `send`; the controller serializes everything onto one ordered queue.
/// A class (not a bare closure) so provider factories can keep it without escape
/// gymnastics.
public final class ForegroundEventChannel: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<ForegroundEvent>.Continuation?

    public init() {}

    /// Opens the ordered event stream; call once when the coordinator starts.
    public func open() -> AsyncStream<ForegroundEvent> {
        lock.lock()
        defer { lock.unlock() }
        let (stream, continuation) = AsyncStream<ForegroundEvent>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation
        return stream
    }

    /// Closes the stream; further sends are dropped.
    public func close() {
        lock.lock()
        defer { lock.unlock() }
        continuation?.finish()
        continuation = nil
    }

    /// Emits one foreground event, in call order.
    public func send(_ event: ForegroundEvent) {
        lock.lock()
        defer { lock.unlock() }
        continuation?.yield(event)
    }
}

/// A foreground voice that also accepts typed input as if it were finalized speech
/// (M3 typed-as-speech). `TextForegroundProvider` conforms; tests inject a mock.
public protocol TypedSpeechForegroundVoice: ForegroundVoiceProtocol {
    /// Typed-as-speech input: treated exactly like a finalized ASR transcript.
    @discardableResult
    func submitTypedUtterance(_ text: String) async throws -> UtteranceID
}

extension TextForegroundProvider: TypedSpeechForegroundVoice {}

// MARK: - Environment configuration (zero hardcoded endpoints)

/// User-supplied foreground-voice configuration (requirements P5, A1: no default
/// endpoint, key, or model ships in this package). The app reads the same variable
/// names as `prime-call-probe voice-sim --live`.
public enum VoiceModeEnvironment {
    public static let llmURLVariable = "PRIME_CALL_LLM_URL"
    public static let apiKeyVariable = "PRIME_CALL_API_KEY"
    public static let llmModelVariable = "PRIME_CALL_LLM_MODEL"

    /// The Chat Completions endpoint from the environment, or `nil` when the URL or
    /// model is unset. An unset API key passes through as empty (a local gateway may
    /// need no key); real keys belong in the macOS Keychain (P5, M6).
    public static func chatEndpoint() -> HTTPChatEndpoint? {
        let environment = ProcessInfo.processInfo.environment
        guard
            let urlText = environment[llmURLVariable],
            let url = URL(string: urlText),
            url.scheme != nil,
            let model = environment[llmModelVariable], !model.isEmpty
        else { return nil }
        let apiKey = environment[apiKeyVariable] ?? ""
        return HTTPChatEndpoint(baseURL: url, apiKey: apiKey, model: model)
    }
}

/// Entry failures surfaced to the UI.
public enum VoiceModeError: Error, Equatable, LocalizedError {
    /// The foreground-voice endpoint is not configured.
    case missingConfiguration

    public var errorDescription: String? {
        switch self {
        case .missingConfiguration:
            return "Voice Mode is not configured. Open Settings (⌘,) to set the provider, base URL, and model."
        }
    }
}

// MARK: - Push-to-talk hold sources

/// Where a push-to-talk hold comes from (issue #34): the in-app Spacebar, the
/// global ⌥Space hotkey, or the on-screen hold button. Holds are tracked as a
/// SET of sources — press Space, then the button: releasing one leaves the
/// other's hold running; the hold ends when the last source releases.
public enum PushToTalkSource: String, Sendable, Hashable {
    /// The local Spacebar monitor (app focused).
    case spacebar
    /// The global ⌥Space Carbon hotkey (any app focused).
    case globalHotkey
    /// The on-screen hold-to-talk button (mouse or trackpad).
    case onScreenButton
}

// MARK: - Floor badge

/// The live Floor state shown in the Voice Bar (P3).
public enum FloorBadge: Equatable, Sendable {
    case inactive
    case open
    case listening
    case thinking
    case speaking

    public var label: String {
        switch self {
        case .inactive: return "Inactive"
        case .open: return "Open"
        case .listening: return "Listening"
        case .thinking: return "Thinking"
        case .speaking: return "Speaking"
        }
    }
}

// MARK: - Voice Mode coordinator

/// The Voice Mode coordinator (issue #13, requirements A2, A3, P1, P5): the runtime
/// that owns `CallState` + `CallReducer` for the attached session and executes the
/// reducer's effects against the real seams.
///
/// - Every input (UI, foreground, worker, timer) is serialized onto the main actor
///   and stamped with the injected clock before reaching the pure reducer (A2).
/// - `CallEffect.daemonCommand` maps onto `TextDaemonService` (`prompt` /
///   `followUp` / `steer` / `abort`), always with user provenance (I7).
/// - Announcements run through the out-of-band digester before `speak` (A3, I7).
/// - Typed-as-speech (M3): `submitSimulatedSpeech` drives the exact same
///   `ForegroundVoice` seam a microphone would — the P2 loop without audio hardware.
/// - Typed composer messages go through `.ui(composerSubmitted)` and are dispatched
///   byte-identical with no voice envelope and no foreground involvement (I12).
/// - Exit emits zero `.abort` (I13), flushes a held dispatch (I14), and converts an
///   unprocessed utterance into a composer draft (I15).
///
/// With a live `VoiceAudioWiring` (the `.live` factory for the F1/F2 providers),
/// mic PCM flows capture → `sendUserAudio`, provider frames flow back through the
/// epoch-gated player, and `playbackDrained` — the only source of `delivered`
/// (I4) — comes from the pipeline once the last queued sample has rendered.
/// Without audio wiring (typed runs, tests) the caption finishing IS playback
/// draining, simulated when the provider finishes streaming an utterance.
@MainActor @Observable
public final class VoiceModeController {
    // MARK: Observable projections (the UI reads only these)

    public private(set) var mode: Mode = .text
    public private(set) var workerState: WorkerState = .offline
    public private(set) var floorBadge: FloorBadge = .inactive
    public private(set) var activeSegmentID: SegmentID?
    public private(set) var providerID: String?
    /// Live captions of both sides (P3 trust guardrail).
    public private(set) var lastUserCaption: String?
    public private(set) var lastAgentCaption: String?
    /// A held dispatch is waiting out the 1.2 s settle window (A4).
    public private(set) var isHoldingDispatch = false
    /// Soft autonomy gate (P5): default ask-before-write. The hint rides the
    /// voice envelope of voice-origin worker commands (issue #36), not the
    /// foreground prompt.
    public private(set) var askBeforeWrite = true
    /// One-time entry confirmation for an external session (P4).
    public private(set) var pendingEntryConfirmation = false
    /// Unprocessed speech converted on exit (I15); the composer adopts it.
    public private(set) var pendingComposerDraft: String?
    public private(set) var lastError: String?
    /// Voice-sidecar records kept this app run (the on-disk JSONL lands with the
    /// flight recorder in M6).
    public private(set) var sidecarRecordCount = 0
    /// The voice-sidecar records kept this app run, in order (read access for
    /// tests and tooling; includes the issue #35 latency stamps).
    public var recordedSidecarRecords: [VoiceSidecarRecord] { sidecarRecords }
    /// Invariant violations observed after reducer steps (A5; empty in a healthy run).
    public private(set) var invariantViolations: [String] = []
    /// Soft mic mute (issue #17): while muted, typed-as-speech is refused exactly
    /// like a muted microphone would refuse capture; the real mic gate lands with
    /// the AudioIO wiring.
    public private(set) var isMicMuted = false
    /// True while a push-to-talk hold is live (any source held, or the short
    /// capture tail after the last release): the capture gate is open and the
    /// floor is the user's.
    public private(set) var isPushToTalkActive = false
    /// How Voice Mode captures the microphone. Push-to-talk is the default:
    /// the capture gate stays closed except while the key is held, and the
    /// pipeline's automatic VAD / barge-in verdicts are ignored, so speaker
    /// audio and ambient alerts can never interrupt the agent.
    public var inputMode: VoiceInputMode = .pushToTalk {
        didSet { syncSettleWindowToInputMode() }
    }
    /// True when neither settings (config file / UserDefaults) nor the
    /// `PRIME_CALL_*` environment provide a usable provider URL + model. The
    /// UI reacts by opening Settings instead of entering Voice Mode.
    public var needsConfiguration: Bool {
        guard let settings else { return false }
        return VoiceRuntime.resolve(settings: settings) == nil
    }
    /// Set when Voice Mode was requested while unconfigured; the UI opens the
    /// Settings sheet with a configuration banner in response.
    public private(set) var pendingConfigurationNotice = false
    /// The utterance the agent is currently streaming or draining, for the
    /// Interrupt button's armed state (barge-in, I3). It stays armed after
    /// `agentSpeechEnded` — the tail is still playing — and is disarmed only by
    /// `playbackDrained` (I4), a barge-in truncation, or leaving Voice Mode.
    public private(set) var activeAgentUtteranceID: UtteranceID?
    /// Compact TaskBoard projection for the Voice Bar and the floating pill.
    public private(set) var taskBoardEntries: [TaskBoardEntry] = []
    /// Timeline speech marks projected from the in-memory sidecar (issue #17),
    /// rendered as badges in the transcript when present.
    public private(set) var speechMarks: [TimelineSpeechMark] = []
    /// The text actually spoken per announcement utterance (issue #36): the
    /// digested text handed to `speak` (a re-offer's reminder included), kept
    /// until the announcement drains — the sidecar record and the assistant
    /// message appended to the provider conversation carry this text, not the
    /// raw distilled worker text.
    @ObservationIgnored private var spokenAnnouncementText: [UtteranceID: String] = [:]
    @ObservationIgnored private var spokenAnnouncementOrder: [UtteranceID] = []
    private static let spokenAnnouncementCapacity = 32
    /// The board the live foreground provider already carries (issue #36
    /// review N5): board pushes are skipped while the live board is unchanged,
    /// so an unchanged board costs no provider round trip. Reset to the start
    /// board of each segment.
    @ObservationIgnored private var lastPushedBoard: TaskBoard?

    public var isVoiceActive: Bool {
        if case .voice = mode { return true }
        return false
    }

    /// The Voice Bar is visible from the entry request until the exit completes.
    public var showsVoiceBar: Bool {
        if case .text = mode { return false }
        return true
    }

    // MARK: Wiring

    private let service: any TextDaemonService
    private let clock: any ClockProtocol
    private let digester: (any DigesterProtocol)?
    /// User settings the coordinator resolves Voice configuration and the
    /// soft gate from (nil in tests that inject their own foreground factory).
    private let settings: SettingsStore?
    /// The live audio loop (mic capture + playback); nil in typed-only setups.
    private let audio: VoiceAudioWiring?
    private let makeForeground: @MainActor (_ instructions: String, _ channel: ForegroundEventChannel) throws -> any TypedSpeechForegroundVoice
    /// Flight recorder (A7): appends the voice sidecar and the debug event
    /// log to the session's folder under the log root. `nil` in tests that
    /// inject their own foreground factory without one.
    private let debugLog: DebugLog?

    private var state = CallState()
    private var reducer: CallReducer
    private var sessionID: SessionID
    private var foreground: (any TypedSpeechForegroundVoice)?
    /// Sessions whose external-entry confirmation was given (one prompt per session
    /// per app run, P4).
    private var confirmedExternalSessions: Set<SessionID> = []
    /// Events the runtime itself generated while executing a step's effects (the
    /// typed-mode `playbackDrained` simulation and foreground entry failures).
    private var deferredEvents: [CallEvent] = []

    @ObservationIgnored private let channel = ForegroundEventChannel()
    /// The voice-sidecar records kept this app run (the on-disk JSONL lands with
    /// the flight recorder); `speechMarks` is the timeline projection of these.
    @ObservationIgnored private var sidecarRecords: [VoiceSidecarRecord] = []
    @ObservationIgnored private var started = false
    @ObservationIgnored nonisolated(unsafe) private var foregroundTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var workerTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var audioTask: Task<Void, Never>?
    @ObservationIgnored private var timerTasks: [TimerKind: [Task<Void, Never>]] = [:]

    // MARK: Push-to-talk hold state (issue #34)

    /// Sources whose key is currently down. A hold is live while this set is
    /// non-empty; releasing one source of several never ends the hold.
    @ObservationIgnored private var heldSources: Set<PushToTalkSource> = []
    /// The current hold's token: bumped on every new hold and every hold end,
    /// so a stale tail or cap path can never clobber a newer hold (each
    /// release closes its own press).
    @ObservationIgnored private var holdToken = 0
    /// When the current hold began (the reducer clock; measures the minimum
    /// hold so a quick tap means "interrupt only", never a submission).
    @ObservationIgnored private var holdStartedAt: Timestamp?
    /// Capture tail after key-up: how long the gate stays open so the final
    /// syllable lands before collect (issue #34). Injectable so tests run it
    /// at zero.
    @ObservationIgnored var pushToTalkTailMilliseconds: Int64 = 250
    /// The tail wait itself (issue #34): injectable so tests drive the tail
    /// deterministically (park on a continuation) instead of a wall-clock
    /// sleep. The default is the real sleep for `milliseconds`.
    @ObservationIgnored var pushToTalkTailWaiter: @MainActor (_ milliseconds: Int64) async -> Void = { milliseconds in
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }
    /// Observer ending every hold when the app resigns active (a key-up
    /// delivered elsewhere must not strand an open gate, issue #34).
    @ObservationIgnored nonisolated(unsafe) private var resignActiveObserver: NSObjectProtocol?

    // MARK: Latency stamps & immediate feedback (issue #35)

    /// The "got it" tick on push-to-talk release / speech end (issue #35): a
    /// short local tone that never goes through `EpochPlayer` or the Floor.
    /// Injectable so tests record it instead of playing audio; `nil` (typed
    /// runs, tests) plays nothing.
    @ObservationIgnored private let ackTick: (() -> Void)?
    /// Warms the API connection on Voice entry (issue #35): one cheap request
    /// to the API base so the first real turn does not pay TLS setup.
    /// Injectable; `nil` (typed runs, tests) warms nothing.
    @ObservationIgnored private let connectionWarmer: (@Sendable (URL) async -> Void)?
    @ObservationIgnored nonisolated(unsafe) private var connectionWarmupTask: Task<Void, Never>?
    /// Debug log for the per-turn latency summary line (issue #35).
    @ObservationIgnored private let latencyLog = Logger(subsystem: "prime-call", category: "voice-latency")

    /// True from submitting captured speech until its transcript lands
    /// (`userSpeechFinal`) or the turn ends: the badge shows "Thinking" for
    /// that window instead of "Open", so feedback is immediate (issue #35).
    @ObservationIgnored private var isAwaitingTranscription = false
    /// When the current submission's speech ended (push-to-talk release or
    /// VAD end, issue #35): the anchor of the per-stage latency stamps. Held
    /// until the next `userSpeechFinal` / `turnFinished` claims or drops it.
    @ObservationIgnored private var pendingSpeechEndAt: Timestamp?
    /// Per-stage latency measurements of the current (and, until finalized,
    /// recently finished) user turns, keyed by utterance id (issue #35).
    @ObservationIgnored private var turnLatencies: [UtteranceID: TurnLatencyMeasurements] = [:]
    /// Creation order of `turnLatencies` entries (issue #35), so the capacity
    /// backstop drops the oldest.
    @ObservationIgnored private var turnLatencyOrder: [UtteranceID] = []
    /// Bound on retained latency entries (issue #35): one per user turn,
    /// finalized on drain/turn end; the cap is a backstop for turns whose
    /// terminal events were lost.
    private static let turnLatencyCapacity = 8

    /// The per-stage timestamps of one user turn (issue #35; part 2 adds the
    /// real chat-first-token stage).
    private struct TurnLatencyMeasurements {
        var speechEndAt: Timestamp?
        var sttDoneAt: Timestamp?
        var chatFirstTokenAt: Timestamp?
        var chatDoneAt: Timestamp?
        var ttsFirstByteAt: Timestamp?
        var firstFrameRenderedAt: Timestamp?
    }

    /// Push-to-talk ends the turn explicitly at key release, so its held
    /// dispatches leave at once; hands-free keeps the 1.2 s settle window
    /// (A4, issue #35).
    private func syncSettleWindowToInputMode() {
        reducer.settleWindowMilliseconds = inputMode == .pushToTalk
            ? 0
            : CallReducer.defaultSettleWindowMilliseconds
    }

    public init(
        sessionID: SessionID,
        service: any TextDaemonService,
        clock: any ClockProtocol = SystemClock(),
        digester: (any DigesterProtocol)? = nil,
        settings: SettingsStore? = nil,
        audio: VoiceAudioWiring? = nil,
        ackTick: (() -> Void)? = nil,
        connectionWarmer: (@Sendable (URL) async -> Void)? = nil,
        debugLog: DebugLog? = nil,
        makeForeground: @escaping @MainActor (_ instructions: String, _ channel: ForegroundEventChannel) throws -> any TypedSpeechForegroundVoice
    ) {
        self.sessionID = sessionID
        self.service = service
        self.clock = clock
        self.digester = digester
        self.settings = settings
        self.audio = audio
        self.ackTick = ackTick
        self.connectionWarmer = connectionWarmer
        self.debugLog = debugLog
        self.makeForeground = makeForeground
        self.reducer = CallReducer(sessionID: sessionID)
        // The soft gate follows the settings on startup (P5): "Full" disables
        // the gate hint; ask-before-write and read-only both keep it on. The
        // hint rides the voice envelope (issue #36), so the level lands on
        // the reducer, not the foreground prompt.
        if let settings {
            applySoftGateMode(settings.softGateMode)
            inputMode = settings.inputMode
        }
        // Property observers do not fire during init (issue #35): sync the
        // settle window to the input mode explicitly.
        syncSettleWindowToInputMode()
        debugLog?.bind(sessionID: sessionID)
    }

    deinit {
        foregroundTask?.cancel()
        workerTask?.cancel()
        audioTask?.cancel()
        connectionWarmupTask?.cancel()
        for tasks in timerTasks.values {
            for task in tasks { task.cancel() }
        }
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
        }
    }

    // MARK: Lifecycle

    /// Subscribes to the daemon event stream and opens the foreground event channel.
    /// Idempotent: the window's `.task` may re-run.
    public func start() async {
        guard !started else { return }
        started = true

        // The 60 s hold cap ends the hold and submits from the start (issue
        // #34): the mic buffer fires on the capture thread, so hop to the
        // main actor.
        audio?.micBuffer.onHoldCapReached = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.handleHoldCapReached()
            }
        }
        installResignActiveObserver()

        let stream = channel.open()
        foregroundTask = Task { [weak self] in
            for await event in stream {
                guard let self else { break }
                await self.process(.foreground(event))
            }
        }
        workerTask = Task { [weak self] in
            guard let service = self?.service else { return }
            let events = await service.events()
            for await event in events {
                guard let self else { break }
                await self.process(.worker(event))
            }
        }
        if let audio {
            audioTask = Task { [weak self] in
                for await event in audio.pipeline.events {
                    guard let self else { break }
                    // Push-to-talk: the pipeline's automatic VAD / barge-in
                    // verdicts never reach the reducer — only playback drains
                    // and route changes pass through.
                    guard Self.forwardsPipelineAudioEvent(event, inputMode: self.inputMode) else {
                        continue
                    }
                    // A drain of an utterance whose FIFO overflowed is NOT a
                    // full delivery (issue #34, I4): report it as truncated so
                    // the reducer recovers the announcement instead of
                    // marking it delivered.
                    if case .playbackDrained(let utteranceID) = event,
                       audio.consumeOverflow(utteranceID: utteranceID) {
                        self.debugLog?.log("playback.overflow", ["utteranceID": utteranceID.rawValue])
                        await self.process(.audio(.playbackOverflowed(utteranceID: utteranceID)))
                        continue
                    }
                    await self.process(.audio(event))
                }
            }
        }
    }

    /// Ends every hold when the app resigns active (issue #34): a key-up
    /// delivered to another app must not strand an open capture gate. The
    /// hold ends like a release — tail, then submit — exactly as the
    /// Spacebar monitor's own force-release does for its key.
    private func installResignActiveObserver() {
        guard resignActiveObserver == nil else { return }
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard Thread.isMainThread else { return }
            Task { @MainActor [weak self] in
                await self?.releaseAllHeldSources()
            }
        }
    }

    public func shutdown() async {
        foregroundTask?.cancel()
        workerTask?.cancel()
        audioTask?.cancel()
        connectionWarmupTask?.cancel()
        foregroundTask = nil
        workerTask = nil
        audioTask = nil
        connectionWarmupTask = nil
        if let observer = resignActiveObserver {
            NotificationCenter.default.removeObserver(observer)
            resignActiveObserver = nil
        }
        // The mic indicator turns off immediately, even at app teardown.
        await audio?.stopCapture()
        channel.close()
        cancelAllTimers()
        let provider = foreground
        foreground = nil
        await provider?.stop()
        started = false
    }

    /// Rebinds the coordinator to another session (P3: the switcher is locked while
    /// in Voice Mode, so this only ever runs from Text Mode).
    public func switchSession(to newSessionID: String) async {
        guard case .text = state.session.mode else { return }
        guard newSessionID != sessionID.rawValue else { return }
        sessionID = SessionID(newSessionID)
        debugLog?.bind(sessionID: sessionID)
        state = CallState()
        reducer = CallReducer(sessionID: sessionID)
        syncSettleWindowToInputMode()
        deferredEvents.removeAll()
        cancelAllTimers()
        foreground = nil
        providerID = nil
        pendingComposerDraft = nil
        lastUserCaption = nil
        lastAgentCaption = nil
        activeSegmentID = nil
        isHoldingDispatch = false
        isMicMuted = false
        endHoldDiscardingAudio()
        activeAgentUtteranceID = nil
        taskBoardEntries = []
        speechMarks = []
        sidecarRecords = []
        spokenAnnouncementText = [:]
        spokenAnnouncementOrder = []
        lastPushedBoard = nil
        turnLatencies = [:]
        turnLatencyOrder = []
        pendingSpeechEndAt = nil
        isAwaitingTranscription = false
        updateProjections()
    }

    // MARK: UI actions

    /// Requests Voice Mode. An external (not created by Prime Call) session needs a
    /// one-time confirmation first (P4) so voice input cannot accidentally steer an
    /// unrelated standing session.
    public func requestVoiceMode(externalSession: Bool) async {
        guard case .text = state.session.mode else { return }
        if needsConfiguration {
            // Unconfigured: the UI opens Settings (⌘,). The user never sees raw
            // environment-variable names.
            pendingConfigurationNotice = true
            return
        }
        if externalSession, !confirmedExternalSessions.contains(sessionID) {
            pendingEntryConfirmation = true
            return
        }
        pendingEntryConfirmation = false
        // The soft gate and the input mode follow the settings each time a
        // segment starts.
        if let settings {
            applySoftGateMode(settings.softGateMode)
            inputMode = settings.inputMode
        }
        await process(.ui(.voiceModeRequested))
    }

    /// The soft-gate level from settings (issue #36): the observable flag for
    /// the UI, and the autonomy level the reducer stamps onto every
    /// voice-origin worker command's envelope.
    private func applySoftGateMode(_ mode: SoftGateMode) {
        askBeforeWrite = mode != .full
        reducer.autonomyLevel = switch mode {
        case .askBeforeWrite: .askBeforeWrite
        case .readOnly: .readOnly
        case .full: .full
        }
    }

    /// Clears the unconfigured notice once the UI has opened Settings.
    public func clearConfigurationNotice() {
        pendingConfigurationNotice = false
    }

    /// The user confirmed entry on an external session.
    public func confirmVoiceModeEntry() async {
        guard pendingEntryConfirmation else { return }
        pendingEntryConfirmation = false
        confirmedExternalSessions.insert(sessionID)
        await process(.ui(.voiceModeRequested))
    }

    /// The user declined entry on an external session.
    public func cancelVoiceModeEntry() {
        pendingEntryConfirmation = false
    }

    /// Ends Voice Mode: zero `.abort`, held dispatch flushed, unprocessed speech
    /// becomes a composer draft (I13/I14/I15). A held push-to-talk key releases
    /// with the segment: the hold ends at once, its audio is discarded, and the
    /// capture gate closes (issue #34).
    public func endVoiceMode() async {
        endHoldDiscardingAudio()
        await process(.ui(.textModeRequested))
    }

    /// Typed-as-speech (M3): the text runs through the exact `ForegroundVoice` seam a
    /// finalized ASR transcript would (`userSpeechFinal` → intent tools → spoken
    /// acknowledgement), without any microphone.
    public func submitSimulatedSpeech(_ text: String) async {
        guard !text.isEmpty, isVoiceActive, !isMicMuted, let foreground else { return }
        await syncBoardToForeground()
        lastUserCaption = text
        // The typed equivalent of speech end (issue #35): the latency anchor
        // of the turn this submission starts.
        pendingSpeechEndAt = clock.now()
        do {
            try await foreground.submitTypedUtterance(text)
        } catch {
            debugLog?.log("error", ["stage": "submitTypedUtterance", "error": Self.describe(error)])
            pendingSpeechEndAt = nil
            lastError = Self.describe(error)
        }
    }

    /// One captured spoken utterance (VAD onset → end): the buffered mic PCM goes
    /// to the provider through the exact `sendUserAudio` seam (F1 realtime /
    /// F2 HTTP STT), which emits `userSpeechFinal` like any finalized ASR would.
    private func submitCapturedSpeech() async {
        guard let provider = foreground as? any AudioForegroundVoice else {
            pendingSpeechEndAt = nil
            return
        }
        // Collect always, so buffered mic audio never accumulates; muted speech
        // is refused, not queued (the same rule the typed path follows).
        let pcm = audio?.micBuffer.collect() ?? Data()
        guard !pcm.isEmpty, !isMicMuted else {
            pendingSpeechEndAt = nil
            return
        }
        // Speech ended and will reach the provider: immediate tick and
        // "Thinking" (issue #35) — the badge override holds until the
        // transcript lands.
        debugLog?.log("ackTick", ["bytes": "\(pcm.count)"])
        ackTick?()
        isAwaitingTranscription = true
        await syncBoardToForeground()
        do {
            try await provider.sendUserAudio(pcm)
        } catch {
            debugLog?.log("error", ["stage": "sendUserAudio", "error": Self.describe(error)])
            pendingSpeechEndAt = nil
            isAwaitingTranscription = false
            lastError = Self.describe(error)
        }
    }

    /// Pushes the live TaskBoard to the foreground provider (issue #36): every
    /// chat request — typed-as-speech or captured audio — rebuilds its system
    /// message from the current board first, so status questions are answered
    /// from the live state. An unchanged board is skipped (the provider already
    /// carries it — no round trip); no-op for providers without live-context
    /// support.
    private func syncBoardToForeground() async {
        guard let live = foreground as? any LiveContextForegroundVoice else { return }
        let board = state.voice?.taskBoard
            ?? CallReducer.buildTaskBoard(from: state.session)
        guard board != lastPushedBoard else { return }
        lastPushedBoard = board
        await live.boardUpdated(board: board)
    }

    /// A composer message submitted while Voice Mode is active. It enters the reducer
    /// as `.composerSubmitted` and is dispatched byte-identical with no voice envelope
    /// and no foreground involvement (I12).
    public func submitTypedComposer(_ text: String) async {
        guard !text.isEmpty else { return }
        await process(.ui(.composerSubmitted(text: text)))
    }

    /// Toggles the soft autonomy gate (P5). The hint rides the voice envelope
    /// (issue #36), so a change applies to the very next voice dispatch — no
    /// segment restart needed.
    public func setAskBeforeWrite(_ enabled: Bool) {
        askBeforeWrite = enabled
        reducer.autonomyLevel = enabled ? .askBeforeWrite : .full
    }

    /// Toggles the mic mute (issue #17): muted speech is refused, not queued.
    public func setMicMuted(_ muted: Bool) {
        isMicMuted = muted
    }

    /// Interrupt (barge-in, I3): the confirmed barge-in audio event runs through
    /// the reducer, which flushes playback, truncates the streaming utterance, and
    /// hands the floor back to the user.
    public func interruptSpeaking() async {
        guard isVoiceActive else { return }
        await process(.audio(.bargeInConfirmed))
    }

    // MARK: Push-to-talk (default input mode)

    /// Which pipeline audio events reach the reducer. Hands-free forwards
    /// everything the VAD / barge-in chain emits. Push-to-talk forwards only
    /// `.playbackDrained` (I4) and `.routeChanged` (the engine rebuild) —
    /// speaker echo and ambient alerts can never interrupt the agent.
    static func forwardsPipelineAudioEvent(_ event: AudioEvent, inputMode: VoiceInputMode) -> Bool {
        guard inputMode == .pushToTalk else { return true }
        switch event {
        case .playbackDrained, .routeChanged: return true
        default: return false
        }
    }

    /// Minimum hold (issue #34): 350 ms. A shorter press is an accidental tap
    /// and means "interrupt only" — a useful gesture, never a submission.
    static let pushToTalkMinimumHoldMilliseconds: Int64 = 350
    /// Minimum captured PCM (bytes) for a submitted hold: 350 ms of 24 kHz
    /// mono PCM16 (16,800 bytes) — consistent with the minimum hold.
    static let pushToTalkMinimumPCMBytes = 16_800
    /// Peak-amplitude floor for a submitted hold (issue #34, the simple
    /// energy check): a hold that captured only near-silence is dropped like
    /// a short tap — STT on noise invents words.
    static let pushToTalkSpeechEnergyThreshold: Int16 = 512

    /// True when the captured PCM's peak amplitude clears the energy floor.
    /// Magnitudes are compared in `Int32`: a clipped sample (`Int16.min`,
    /// -32768) must count as full-scale energy, not trap the app.
    static func hasSpeechEnergy(_ pcm: Data) -> Bool {
        var peak: Int32 = 0
        pcm.withUnsafeBytes { raw in
            for sample in raw.bindMemory(to: Int16.self) {
                let magnitude = abs(Int32(sample))
                if magnitude > peak { peak = magnitude }
            }
        }
        return peak >= Int32(pushToTalkSpeechEnergyThreshold)
    }

    /// Begins a push-to-talk hold from one source (Space / ⌥Space down, or
    /// the on-screen button pressed; issue #34). The hold arms synchronously —
    /// source set, hold token, gate open (with the rolling ~300 ms pre-roll,
    /// unless agent audio was playing at press time), flag set — before the
    /// first `await`, so a quick tap's release can never race past the arming
    /// and leave the gate stuck open. The interrupt itself (I3: flush
    /// playback, truncate, cancel the in-flight turn) runs as the reducer's
    /// `.pushToTalkPressed` step next; audio captured during it is the user's
    /// speech from press time on, which is exactly what should be captured.
    public func beginPushToTalk(source: PushToTalkSource) async {
        guard isVoiceActive, inputMode == .pushToTalk, !isMicMuted,
              !heldSources.contains(source) else {
            return
        }
        debugLog?.log("ptt.press", ["source": source.rawValue])
        if heldSources.isEmpty {
            holdToken &+= 1
            holdStartedAt = clock.now()
            // The pre-roll would contain the agent's own voice when agent
            // audio was playing (streaming or draining) at press time: start
            // clean instead.
            audio?.micBuffer.beginHold(includePreroll: activeAgentUtteranceID == nil)
            isPushToTalkActive = true
        }
        heldSources.insert(source)
        // How much of the interrupted utterance actually played (issue #36):
        // a final interrupted after >1 s of playback is never re-offered.
        // `nil` when there is no live playback side (typed runs).
        let interruptPlayedMilliseconds = activeAgentUtteranceID.flatMap { utteranceID in
            audio.map { Int64($0.playedMilliseconds(utteranceID: utteranceID)) }
        }
        await process(.ui(.pushToTalkPressed(interruptPlayedMilliseconds: interruptPlayedMilliseconds)))
    }

    /// Ends one source's hold (key up, button release, or a force-release
    /// from a lifecycle observer). The LAST release ends the hold: short taps
    /// close the gate synchronously (interrupt only), longer holds keep
    /// capturing the ~250 ms tail, then collect and submit exactly what was
    /// captured. A release for a source that is not held is a no-op — each
    /// release closes its own press.
    public func endPushToTalk(source: PushToTalkSource) async {
        guard heldSources.contains(source) else { return }
        debugLog?.log("ptt.release", ["source": source.rawValue])
        heldSources.remove(source)
        guard heldSources.isEmpty else { return }
        await finishHold(token: holdToken, tail: true)
    }

    /// Releases every held source at once (app resigned active, issue #34):
    /// the last release runs the normal hold end — tail, then submit.
    func releaseAllHeldSources() async {
        let sources = heldSources
        for source in sources {
            await endPushToTalk(source: source)
        }
    }

    /// Ends the current hold (issue #34). `tail`: keep capturing briefly
    /// after key-up so the final syllable lands before collect; the 60 s cap
    /// path skips it (the hold is already at its bound). A quick tap below
    /// the minimum hold is an interrupt-only gesture: the gate closes
    /// synchronously right here, before any await, so a release racing the
    /// press's interrupt round trip can never leave it open.
    private func finishHold(token: Int, tail: Bool) async {
        let heldMs = holdStartedAt.map {
            clock.now().millisecondsSinceEpoch - $0.millisecondsSinceEpoch
        } ?? 0
        if tail, heldMs < Self.pushToTalkMinimumHoldMilliseconds {
            debugLog?.log("ptt.tapDiscarded", ["heldMs": "\(heldMs)"])
            audio?.micBuffer.setCaptureGate(false)
            // Discard the tap's audio but keep the pre-roll rolling for the
            // next press.
            _ = audio?.micBuffer.collect()
            isPushToTalkActive = false
            holdToken &+= 1
            await process(.ui(.pushToTalkReleased))
            return
        }
        // The key is up and the hold was real: this instant is the turn's
        // speech end — the latency anchor (issue #35) — even though the short
        // capture tail and the submit checks still follow.
        pendingSpeechEndAt = clock.now()
        if tail, pushToTalkTailMilliseconds > 0 {
            await pushToTalkTailWaiter(pushToTalkTailMilliseconds)
        }
        // A newer hold began during the tail (quick re-press): its audio
        // simply continues in the buffer; this stale end touches nothing.
        guard holdToken == token else { return }
        endCaptureGate()
        let pcm = audio?.micBuffer.collect() ?? Data()
        await process(.ui(.pushToTalkReleased))
        await submitHoldAudio(pcm)
    }

    /// The 60 s hold cap (issue #34): the mic buffer dropped nothing — it
    /// stopped storing at the bound — so the hold ends now and the full
    /// audio from its start is submitted. The still-held keys' later
    /// releases find an empty hold and are no-ops.
    private func handleHoldCapReached() async {
        guard isVoiceActive, isPushToTalkActive else { return }
        debugLog?.log("ptt.cap", [:])
        await finishHold(token: holdToken, tail: false)
    }

    /// Closes the capture gate and ends the live-hold flag.
    private func endCaptureGate() {
        audio?.micBuffer.setCaptureGate(false)
        isPushToTalkActive = false
        holdToken &+= 1
    }

    /// Submits one hold's captured PCM to the provider as a finalized
    /// utterance (issue #34): the minimum-PCM and energy checks drop taps and
    /// silent holds; a missing audio-capable provider is surfaced, not
    /// silently swallowed.
    private func submitHoldAudio(_ pcm: Data) async {
        guard !isMicMuted else {
            pendingSpeechEndAt = nil
            return
        }
        guard pcm.count >= Self.pushToTalkMinimumPCMBytes, Self.hasSpeechEnergy(pcm) else {
            debugLog?.log("ptt.discarded", [
                "bytes": "\(pcm.count)",
                "reason": pcm.count < Self.pushToTalkMinimumPCMBytes ? "too-short" : "no-speech-energy",
            ])
            pendingSpeechEndAt = nil
            return
        }
        guard let provider = foreground as? any AudioForegroundVoice else {
            // The user spoke but there is no audio-capable provider to send
            // to (segment ending, typed-only provider): surface it instead of
            // silently dropping the hold.
            pendingSpeechEndAt = nil
            lastError = "Voice provider is not accepting audio right now."
            return
        }
        // The hold will reach the provider: the local "got it" tick and the
        // "Thinking" badge land NOW, not after the STT round trip (issue #35).
        debugLog?.log("ackTick", ["bytes": "\(pcm.count)"])
        ackTick?()
        isAwaitingTranscription = true
        floorBadge = .thinking
        await syncBoardToForeground()
        do {
            try await provider.sendUserAudio(pcm)
        } catch {
            debugLog?.log("error", ["stage": "sendUserAudio", "error": Self.describe(error)])
            pendingSpeechEndAt = nil
            isAwaitingTranscription = false
            lastError = Self.describe(error)
        }
    }

    /// Ends any live hold at once, discarding its audio (issue #34, every
    /// exit path: Voice exit, session switch, rollover, reconnect): gate
    /// closed, flags cleared, nothing sent — the segment ended and no mic
    /// audio is retained (I11).
    private func endHoldDiscardingAudio() {
        guard isPushToTalkActive || !heldSources.isEmpty else { return }
        heldSources.removeAll()
        endCaptureGate()
        audio?.micBuffer.reset()
    }

    /// Hands the exit-converted draft (I15) to the composer and clears it here.
    @discardableResult
    public func adoptComposerDraft() -> String? {
        guard let draft = pendingComposerDraft else { return nil }
        pendingComposerDraft = nil
        reducer.pendingComposerDraft = nil
        return draft
    }

    // MARK: Event intake

    /// Processes one event plus everything it defers (caption-drain simulation,
    /// foreground entry failures), strictly in order.
    private func process(_ event: CallEvent) async {
        var queue = [event]
        while let next = queue.first {
            queue.removeFirst()
            let deferred = await stepOne(TimestampedEvent(at: clock.now(), event: next))
            queue.append(contentsOf: deferred)
        }
    }

    /// Runs one reducer step, updates projections, and executes the effects.
    /// Returns events the runtime itself generated (typed-mode drain, entry failure).
    private func stepOne(_ timestamped: TimestampedEvent) async -> [CallEvent] {
        let previous = state
        let (nextState, nextReducer, effects) = CallReducer.reduce(
            state: state,
            reducer: reducer,
            event: timestamped
        )
        state = nextState
        reducer = nextReducer
        deferredEvents.removeAll()

        // Flight recorder (A7): every reducer step — the event and the
        // effects it produced — plus the Floor transition when one happened.
        debugLog?.logReducerStep(event: timestamped.event, effects: effects)
        if previous.voice?.floor != nextState.voice?.floor {
            debugLog?.log("floor", [
                "from": Self.describeFloor(previous.voice?.floor),
                "to": Self.describeFloor(nextState.voice?.floor),
            ])
        }

        // Runtime contract (A4): the coordinator arms the FIRST liveness beat when a
        // worker turn starts inside Voice Mode; the reducer re-arms the ramp itself.
        if case .worker(.turnStarted) = timestamped.event,
           isVoiceActive, timerTasks[.livenessBeat] == nil {
            armTimer(TimerRequest(
                kind: .livenessBeat,
                fireAt: timestamped.at.adding(SpeechQueueScheduler.livenessBackoffMilliseconds[0])
            ))
        }

        // VAD speech end submits the buffered mic PCM to the provider as one
        // finalized utterance. (The buffer resets on capture start/stop, not
        // on onset — see `MicCaptureBuffer`.)
        if case .audio(.speechEnded) = timestamped.event, isVoiceActive {
            pendingSpeechEndAt = clock.now()
            await submitCapturedSpeech()
        }

        // Typed-mode captions track both sides of the conversation (P3).
        if case .foreground(let foregroundEvent) = timestamped.event {
            switch foregroundEvent {
            case .userSpeechFinal(let utteranceID, let transcript):
                lastUserCaption = transcript
                // The transcript landed: the "Thinking" projection is the
                // reducer's own from here on, and the latency entry this
                // turn's speech end was waiting for starts (issue #35).
                isAwaitingTranscription = false
                noteTurnStage(utteranceID: utteranceID) { entry in
                    entry.speechEndAt = pendingSpeechEndAt
                    entry.sttDoneAt = timestamped.at
                }
                pendingSpeechEndAt = nil
            case .agentSpeechDelta(_, let text):
                lastAgentCaption = text
            case .chatFirstToken(let utteranceID):
                // Latency only (issue #35 part 2): the first streamed chunk of
                // the chat reply.
                noteTurnStage(utteranceID: utteranceID) { $0.chatFirstTokenAt = timestamped.at }
            case .chatCompleted(let utteranceID):
                // Latency only (issue #35): the chat reply is complete.
                noteTurnStage(utteranceID: utteranceID) { $0.chatDoneAt = timestamped.at }
            case .agentSpeechStarted(let utteranceID, _):
                debugLog?.log("playback.start", ["utteranceID": utteranceID.rawValue])
                // A late-arriving start (for example racing the exit transition)
                // must not re-arm an utterance in Text Mode.
                if case .voice = state.session.mode {
                    activeAgentUtteranceID = utteranceID
                }
                // Latency only (issue #35 part 2): the provider emits this on
                // the FIRST streamed TTS chunk, so this is the real
                // tts-first-byte stamp.
                noteTurnStage(utteranceID: utteranceID) { $0.ttsFirstByteAt = timestamped.at }
            case .turnFinished(let utteranceID, let spoke):
                // No transcript or speech will follow for this turn: drop any
                // unclaimed speech-end stamp and finish the latency entry when
                // no audio drain can still land (issue #35).
                pendingSpeechEndAt = nil
                isAwaitingTranscription = false
                if !spoke {
                    finalizeTurnLatency(utteranceID: utteranceID, firstFrameRenderedAt: nil)
                }
            default:
                break
            }
            // With a live audio loop the pipeline reports `.playbackDrained`
            // once the last queued sample has actually rendered (I4). Without
            // one (typed run) the caption finishing IS playback draining.
            if case .agentSpeechEnded(let utteranceID) = foregroundEvent {
                if let audio {
                    audio.endUtterance(utteranceID: utteranceID)
                } else {
                    deferredEvents.append(.audio(.playbackDrained(utteranceID: utteranceID)))
                }
            }
        }
        // The utterance stays armed (interrupt-able) while it streams or drains;
        // only the drained audio event (I4) disarms it here.
        if case .audio(.playbackDrained(let utteranceID)) = timestamped.event {
            debugLog?.log("playback.end", ["utteranceID": utteranceID.rawValue])
            if activeAgentUtteranceID == utteranceID {
                activeAgentUtteranceID = nil
            }
            // The turn's last stage (issue #35): when the first sample of
            // this utterance actually rendered, stamped by the pipeline's
            // render callback.
            let firstFrame = audio?.pipeline.firstRenderedMilliseconds(utteranceID: utteranceID)
                .map { Timestamp(millisecondsSinceEpoch: $0) }
            finalizeTurnLatency(utteranceID: utteranceID, firstFrameRenderedAt: firstFrame)
        }

        updateProjections()

        for violation in InvariantChecker.check(
            previous: previous,
            event: timestamped,
            next: nextState,
            effects: effects
        ) where !invariantViolations.contains(violation.description) {
            invariantViolations.append(violation.description)
        }

        await execute(effects)
        let deferred = deferredEvents
        deferredEvents.removeAll()
        return deferred
    }

    private func updateProjections() {
        mode = state.session.mode
        workerState = state.session.worker
        activeSegmentID = state.voice?.segmentID
        isHoldingDispatch = state.voice?.heldDispatch != nil
        taskBoardEntries = state.voice?.taskBoard.entries ?? []
        if state.voice == nil {
            activeAgentUtteranceID = nil
        }
        pendingComposerDraft = reducer.pendingComposerDraft
        switch state.voice?.floor {
        case nil: floorBadge = .inactive
        case .open: floorBadge = .open
        case .user: floorBadge = .listening
        case .thinking: floorBadge = .thinking
        case .agent, .draining: floorBadge = .speaking
        }
        // Captured speech was submitted and its transcript has not landed
        // yet: the STT round trip is the wait, so the badge says "Thinking"
        // immediately (issue #35), not "Open".
        if isAwaitingTranscription, floorBadge == .open {
            floorBadge = .thinking
        }
    }

    // MARK: Latency stamps (issue #35)

    /// Records one stage timestamp into the turn's latency entry, creating it
    /// on first sight (bounded: the oldest entry drops past the capacity — a
    /// backstop for turns whose terminal events were lost).
    private func noteTurnStage(utteranceID: UtteranceID, _ update: (inout TurnLatencyMeasurements) -> Void) {
        var entry = turnLatencies[utteranceID] ?? TurnLatencyMeasurements()
        update(&entry)
        if turnLatencies[utteranceID] == nil {
            turnLatencyOrder.append(utteranceID)
            while turnLatencyOrder.count > Self.turnLatencyCapacity {
                turnLatencies.removeValue(forKey: turnLatencyOrder.removeFirst())
            }
        }
        turnLatencies[utteranceID] = entry
    }

    /// Finishes one turn's latency measurements (issue #35): appends the
    /// per-stage stamps to the voice sidecar and writes one compact summary
    /// line to the debug log. Stages without a timestamp (a turn interrupted
    /// before them, or a provider that never reports the stage) are simply
    /// absent; a no-op for utterances that were never user turns.
    private func finalizeTurnLatency(utteranceID: UtteranceID, firstFrameRenderedAt: Timestamp?) {
        guard var entry = turnLatencies.removeValue(forKey: utteranceID) else { return }
        turnLatencyOrder.removeAll { $0 == utteranceID }
        entry.firstFrameRenderedAt = firstFrameRenderedAt ?? entry.firstFrameRenderedAt
        guard let speechEnd = entry.speechEndAt else { return }
        guard let segmentID = state.voice?.segmentID else { return }

        func stage(_ from: Timestamp?, _ to: Timestamp?, _ kind: VoiceSidecarRecord.LatencyStamp.Kind) {
            guard let from, let to else { return }
            appendSidecarRecord(.latencyStamp(VoiceSidecarRecord.LatencyStamp(
                segmentID: segmentID,
                utteranceID: utteranceID,
                kind: kind,
                milliseconds: from.milliseconds(until: to),
                at: to
            )))
        }
        stage(speechEnd, entry.sttDoneAt, .speechEndToSTTDone)
        stage(entry.sttDoneAt, entry.chatFirstTokenAt, .sttDoneToChatFirstToken)
        stage(entry.sttDoneAt, entry.chatDoneAt, .sttDoneToChatDone)
        stage(entry.chatDoneAt, entry.ttsFirstByteAt, .chatDoneToTTSFirstByte)
        stage(entry.ttsFirstByteAt, entry.firstFrameRenderedAt, .ttsFirstByteToFirstFrame)
        stage(speechEnd, entry.firstFrameRenderedAt, .speechEndToFirstFrame)

        func millisecondsText(_ from: Timestamp?, _ to: Timestamp?) -> String {
            guard let from, let to else { return "-" }
            return "\(from.milliseconds(until: to))"
        }
        debugLog?.log("latency", [
            "utteranceID": utteranceID.rawValue,
            "speechEndToSTTDone": millisecondsText(speechEnd, entry.sttDoneAt),
            "sttDoneToChatFirstToken": millisecondsText(entry.sttDoneAt, entry.chatFirstTokenAt),
            "sttDoneToChatDone": millisecondsText(entry.sttDoneAt, entry.chatDoneAt),
            "chatDoneToTTSFirstByte": millisecondsText(entry.chatDoneAt, entry.ttsFirstByteAt),
            "ttsFirstByteToFirstFrame": millisecondsText(entry.ttsFirstByteAt, entry.firstFrameRenderedAt),
            "speechEndToFirstFrame": millisecondsText(speechEnd, entry.firstFrameRenderedAt),
        ])

        func milliseconds(_ from: Timestamp?, _ to: Timestamp?) -> String {
            guard let from, let to else { return "-" }
            return "\(from.milliseconds(until: to))ms"
        }
        latencyLog.notice("""
        turn \(utteranceID.rawValue, privacy: .public): \
        speechEnd→stt \(milliseconds(speechEnd, entry.sttDoneAt), privacy: .public) · \
        stt→token \(milliseconds(entry.sttDoneAt, entry.chatFirstTokenAt), privacy: .public) · \
        stt→chat \(milliseconds(entry.sttDoneAt, entry.chatDoneAt), privacy: .public) · \
        chat→tts \(milliseconds(entry.chatDoneAt, entry.ttsFirstByteAt), privacy: .public) · \
        tts→frame \(milliseconds(entry.ttsFirstByteAt, entry.firstFrameRenderedAt), privacy: .public) · \
        total \(milliseconds(speechEnd, entry.firstFrameRenderedAt), privacy: .public)
        """)
    }

    // MARK: Effect execution

    private func execute(_ effects: [CallEffect]) async {
        for effect in effects {
            switch effect {
            case .daemonCommand(let turnID, let command):
                await sendDaemonCommand(command, turnID: turnID)

            case .foregroundStart(_, let segmentID, let board):
                // The debug toggles apply per segment (Settings footer says so).
                if let settings {
                    debugLog?.isEnabled = settings.debugLogEnabled
                    debugLog?.savesUtteranceAudio = settings.saveUtteranceAudio
                }
                do {
                    let provider = try makeForeground(foregroundInstructions(), channel)
                    foreground = provider
                    providerID = provider.providerID
                    try await provider.start(sessionID: sessionID, segmentID: segmentID, board: board)
                    // The fresh segment's provider carries the start board
                    // already (issue #36 review N5).
                    lastPushedBoard = board
                    warmConnection()
                } catch {
                    let description = Self.describe(error)
                    debugLog?.log("error", ["stage": "foregroundStart", "error": description])
                    lastError = description
                    foreground = nil
                    providerID = nil
                    // Entry failure: hand it back to the reducer, which returns to
                    // Text Mode with zero worker side effects (I13).
                    deferredEvents.append(.foreground(.error(message: description)))
                }

            case .foregroundStop:
                // Segment end on every path (exit, rollover, reconnect): a
                // live hold ends with the segment, its audio discarded
                // (issue #34).
                endHoldDiscardingAudio()
                cancelConnectionWarmup()
                // No transcript can still land for a submission whose
                // segment just ended (issue #35).
                pendingSpeechEndAt = nil
                isAwaitingTranscription = false
                // Latency entries never outlive their segment (issue #35):
                // anything not yet finalized is written out as-is.
                for utteranceID in Array(turnLatencyOrder) {
                    finalizeTurnLatency(utteranceID: utteranceID, firstFrameRenderedAt: nil)
                }
                let provider = foreground
                foreground = nil
                providerID = nil
                lastPushedBoard = nil
                await provider?.stop()

            case .speak(let utteranceID, let text, let kind):
                await speakAnnouncement(utteranceID: utteranceID, text: text, kind: kind)

            case .cancelForegroundTurn:
                // A push-to-talk press always cancels the provider's
                // in-flight user turn (issue #34): STT, chat, or TTS —
                // whichever stage it is in.
                if let cancellable = foreground as? any CancellableForegroundVoice {
                    await cancellable.cancelCurrentTurn()
                }

            case .truncate(let utteranceID):
                // Exact played position for F1's audio-item truncation (I3).
                let playedMilliseconds = audio.map { Int($0.playedMilliseconds(utteranceID: utteranceID)) }
                debugLog?.log("playback.interrupted", [
                    "utteranceID": utteranceID.rawValue,
                    "playedMs": playedMilliseconds.map(String.init) ?? "-",
                ])
                if let audio, let realtime = foreground as? OpenAIRealtimeProvider {
                    await realtime.updatePlayedMilliseconds(
                        utteranceID: utteranceID,
                        playedMilliseconds: playedMilliseconds ?? 0
                    )
                }
                try? await foreground?.truncate(utteranceID: utteranceID)
                // The wiring drops the id's FIFO and ignores its late frames
                // until it is freshly granted again (issue #34, I3).
                await audio?.dropPlayback(utteranceID: utteranceID)
                if activeAgentUtteranceID == utteranceID {
                    activeAgentUtteranceID = nil
                }

            case .startCapture:
                // T1 is typed-only: no microphone permission is ever requested
                // for it. F1/F2 start the live capture loop (the reducer emits
                // this once per segment, I11 keeps Text Mode quiet).
                if let audio, settings?.provider != .t1TextForeground {
                    do {
                        audio.micBuffer.reset()
                        // Push-to-talk keeps the gate closed until the key is
                        // held; hands-free captures from the start.
                        audio.micBuffer.setCaptureGate(inputMode == .handsFree)
                        try await audio.startCapture()
                    } catch {
                        // A dead microphone (denied permission, busy device)
                        // exits to Text Mode with a visible error instead of
                        // leaving a silent, stuck Voice segment (issue #34).
                        debugLog?.log("error", [
                            "stage": "startCapture",
                            "error": Self.describe(error),
                        ])
                        lastError = "Microphone unavailable: \(Self.describe(error))"
                        deferredEvents.append(.foreground(.error(
                            message: "Microphone unavailable: \(Self.describe(error))"
                        )))
                        deferredEvents.append(.ui(.textModeRequested))
                    }
                }

            case .stopCapture:
                // Leaving Voice Mode (or a failed entry) stops capture at once,
                // so the system mic indicator turns off immediately (I11); no
                // mic audio is retained past the segment, and no playback FIFO
                // outlives it (issue #34).
                await audio?.stopCapture()
                await audio?.resetPlayback()
                audio?.micBuffer.setCaptureGate(false)
                audio?.micBuffer.reset()

            case .duckPlayback(let decibels):
                await audio?.duckPlayback(decibels: decibels)

            case .flushPlayback(let utteranceID):
                await audio?.flushPlayback(utteranceID: utteranceID)

            case .setPlaybackEpoch(let utteranceID):
                await audio?.setPlaybackEpoch(utteranceID: utteranceID)

            case .sidecarAppend(.voiceOnlyMessage(let record)):
                // A delivered announcement (I4): the sidecar and the provider
                // conversation record the text that was ACTUALLY spoken — the
                // digested text (a re-offer's reminder included), not the raw
                // distilled worker text (issue #36).
                let spokenText = spokenAnnouncementText[record.utteranceID] ?? record.text
                appendSidecarRecord(.voiceOnlyMessage(VoiceSidecarRecord.VoiceOnlyMessage(
                    segmentID: record.segmentID,
                    utteranceID: record.utteranceID,
                    kind: record.kind,
                    text: spokenText,
                    at: record.at
                )))
                spokenAnnouncementText[record.utteranceID] = nil
                spokenAnnouncementOrder.removeAll { $0 == record.utteranceID }
                if let live = foreground as? any LiveContextForegroundVoice {
                    await live.announcementSpoken(
                        utteranceID: record.utteranceID,
                        text: spokenText,
                        kind: record.kind
                    )
                }

            case .sidecarAppend(let record):
                appendSidecarRecord(record)

            case .scheduleTimer(let request):
                armTimer(request)

            case .cancelTimer(let kind):
                cancelTimers(kind: kind)
            }
        }
    }

    /// Warms the API connection on Voice entry (issue #35): one cheap request
    /// to the configured API base (HTTP providers only), so the first real
    /// turn does not pay TLS setup. Fire-and-forget — a failed or slow warmup
    /// changes nothing; the task is cancelled when the segment ends.
    private func warmConnection() {
        guard let warmer = connectionWarmer, let settings,
              let configuration = VoiceRuntime.resolve(settings: settings),
              configuration.provider != .f1Realtime else { return }
        connectionWarmupTask?.cancel()
        connectionWarmupTask = Task {
            await warmer(configuration.apiBase)
        }
    }

    private func cancelConnectionWarmup() {
        connectionWarmupTask?.cancel()
        connectionWarmupTask = nil
    }

    /// Remembers the text actually spoken for one announcement (issue #36),
    /// bounded: the entry lives until the announcement drains (or the capacity
    /// backstop drops the oldest).
    private func rememberSpokenAnnouncement(utteranceID: UtteranceID, text: String) {
        if spokenAnnouncementText[utteranceID] == nil {
            spokenAnnouncementOrder.append(utteranceID)
        }
        spokenAnnouncementText[utteranceID] = text
        while spokenAnnouncementOrder.count > Self.spokenAnnouncementCapacity {
            spokenAnnouncementText.removeValue(forKey: spokenAnnouncementOrder.removeFirst())
        }
    }

    /// Records one voice-sidecar line (flight recorder + speech marks). Used
    /// by the reducer's `.sidecarAppend` effects and the coordinator's own
    /// latency stamps (issue #35).
    private func appendSidecarRecord(_ record: VoiceSidecarRecord) {
        sidecarRecordCount += 1
        sidecarRecords.append(record)
        speechMarks = SpeechMarkProjection.project(sidecarRecords)
        debugLog?.appendSidecar(record)
        logSidecarDebugLine(record)
    }

    /// One compact debug line per sidecar record (A7): segment boundaries
    /// with their reason, deliveries, announcements, and utterance
    /// dispositions — the scannable index of the sidecar file.
    private func logSidecarDebugLine(_ record: VoiceSidecarRecord) {
        guard let debugLog else { return }
        switch record {
        case .segmentStart(let start):
            debugLog.log("segment.start", [
                "segmentID": start.segmentID.rawValue,
                "reason": start.reason.rawValue,
            ])
        case .segmentEnd(let end):
            debugLog.log("segment.end", [
                "segmentID": end.segmentID.rawValue,
                "reason": end.reason.rawValue,
            ])
        case .messageDelivery(let delivery):
            debugLog.log("delivery", [
                "messageID": delivery.messageID.rawValue,
                "utteranceID": delivery.utteranceID?.rawValue ?? "-",
                "delivery": String(describing: delivery.delivery),
            ])
        case .voiceOnlyMessage(let message):
            debugLog.log("announcement", [
                "utteranceID": message.utteranceID.rawValue,
                "kind": String(describing: message.kind),
                "text": message.text,
            ])
        case .userUtterance(let utterance):
            debugLog.log("userUtterance", [
                "utteranceID": utterance.utteranceID.rawValue,
                "disposition": String(describing: utterance.disposition),
                "transcript": utterance.transcript,
            ])
        case .latencyStamp:
            break  // the per-turn latency summary line covers the stages
        }
    }

    /// Maps a reducer daemon command onto the typed daemon surface (A3: the
    /// foreground never speaks raw verbs). `abort` follows P6 —
    /// `abort_and_clear_queue` plus `resume_queue` — which is exactly
    /// `TextDaemonService.stop()`.
    private func sendDaemonCommand(_ command: DaemonCommand, turnID: TurnID) async {
        debugLog?.log("worker.command", Self.daemonCommandLogFields(command, turnID: turnID))
        do {
            switch command {
            case .prompt(let text, let envelope):
                _ = try await service.prompt(
                    text,
                    asFollowUp: false,
                    hiddenContext: envelope.map(DaemonClient.envelopeMessage)
                )
            case .followUp(let text, let envelope):
                _ = try await service.prompt(
                    text,
                    asFollowUp: true,
                    hiddenContext: envelope.map(DaemonClient.envelopeMessage)
                )
            case .steer(let text, let envelope):
                // The steer command carries no customMessage field: a
                // voice-origin steer appends its envelope as a hidden custom
                // message first (issue #36; S1: it persists in model context
                // and starts no turn). If the append lands but the steer
                // fails, a stale envelope remains in worker context with no
                // steer behind it — accepted: it is context-only (no
                // instruction executes) and the next dispatch overwrites the
                // hint (issue #36 review N1).
                if let envelope {
                    try await service.appendCustomMessage(DaemonClient.envelopeMessage(envelope))
                }
                _ = try await service.steer(text)
            case .abort:
                try await service.stop()
            }
            lastError = nil
        } catch {
            let description = Self.describe(error)
            debugLog?.log("error", [
                "stage": "daemonCommand",
                "turnID": turnID.rawValue,
                "error": description,
            ])
            lastError = description
        }
    }

    /// The dispatch line's fields (A7): the command, its Heard text, and the
    /// full hidden-context envelope the worker receives (issue #36).
    private static func daemonCommandLogFields(_ command: DaemonCommand, turnID: TurnID) -> [String: String] {
        var fields: [String: String]
        switch command {
        case .prompt(let text, let envelope):
            fields = ["command": "prompt", "text": text, "envelope": envelope ?? "none"]
        case .followUp(let text, let envelope):
            fields = ["command": "followUp", "text": text, "envelope": envelope ?? "none"]
        case .steer(let text, let envelope):
            fields = ["command": "steer", "text": text, "envelope": envelope ?? "none"]
        case .abort:
            fields = ["command": "abort"]
        }
        fields["turnID"] = turnID.rawValue
        return fields
    }

    /// One announcement: digest the distilled worker text out-of-band (A3), then
    /// speak it with tools disabled (I7). Digester failures fall back to the raw
    /// distilled text so finals are never silently dropped (I5).
    private func speakAnnouncement(utteranceID: UtteranceID, text: String, kind: UtteranceKind) async {
        guard let foreground else { return }
        var spokenText = text
        defer { rememberSpokenAnnouncement(utteranceID: utteranceID, text: spokenText) }
        // Digester priority: the live F1 provider digests out-of-band over its
        // own realtime session, then an injected digester (tests), then the
        // HTTP digester resolved from settings (T1/F2).
        let activeDigester = (foreground as? any DigesterProtocol)
            ?? digester
            ?? settings.flatMap { VoiceRuntime.httpDigester(settings: $0) }
        // Digester skip (issue #35): locally generated text (liveness beats,
        // the connection-loss line) and finals that are already short plain
        // prose (≤ 2 sentences, no code fence, no path/URL) are spoken
        // verbatim — an LLM digest call would be pure latency.
        let announcement = state.voice?.speechQueue.announcements.first { $0.id == utteranceID }
        let needsDigest = if let announcement {
            !announcement.isCannedText
                && !(announcement.kind == .final && LocalSpokenText.isShortPlainProse(announcement.text))
        } else {
            true
        }
        if let activeDigester, needsDigest,
           let voice = state.voice,
           let announcement {
            let message = TranscriptMessage(
                id: MessageID(utteranceID.rawValue),
                seq: announcement.asOfSeq,
                role: .assistant,
                text: text,
                at: announcement.createdAt
            )
            spokenText = await activeDigester.speechText(for: message, board: voice.taskBoard)
            debugLog?.log("digest", [
                "utteranceID": utteranceID.rawValue,
                "input": text,
                "output": spokenText,
            ])
        } else {
            let mode = needsDigest
                ? "no-digester"
                : (announcement?.isCannedText == true ? "canned" : "short-plain-prose")
            debugLog?.log("digest", [
                "utteranceID": utteranceID.rawValue,
                "input": text,
                "output": text,
                "mode": mode,
            ])
        }
        do {
            try await foreground.speak(utteranceID: utteranceID, text: spokenText, kind: kind)
        } catch {
            debugLog?.log("error", [
                "stage": "speak",
                "utteranceID": utteranceID.rawValue,
                "error": Self.describe(error),
            ])
            // A failed announcement speak must not strand the grant or mute
            // every later announcement (issue #34): the reducer clears
            // `inFlight`, re-queues the durable item (bounded retries), and
            // reopens the Floor.
            lastError = Self.describe(error)
            deferredEvents.append(.foreground(.speakFailed(utteranceID: utteranceID)))
        }
    }

    /// PR1 instructions for the segment being started (P5). The autonomy soft
    /// gate no longer lives here (issue #36): it rides the per-message voice
    /// envelope of voice-origin worker commands instead, so a typed message
    /// never carries it and the foreground never blocks a dispatch to ask.
    private func foregroundInstructions() -> String {
        CallPrompts.foregroundVoiceSystemPrompt
    }

    // MARK: Timers

    private func armTimer(_ request: TimerRequest) {
        // The reducer only issues one-shot timers; recurring requests are unused.
        guard let fireAt = request.fireAt else { return }
        let delay = max(0, fireAt.millisecondsSinceEpoch - clock.now().millisecondsSinceEpoch)
        let task = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .milliseconds(delay))
            }
            guard !Task.isCancelled else { return }
            await self?.process(.timer(Self.timerEvent(for: request)))
        }
        timerTasks[request.kind, default: []].append(task)
    }

    private func cancelTimers(kind: TimerKind) {
        for task in timerTasks[kind] ?? [] { task.cancel() }
        timerTasks[kind] = nil
    }

    private func cancelAllTimers() {
        for kind in TimerKind.allCases {
            cancelTimers(kind: kind)
        }
    }

    /// Mirrors the reducer's timer vocabulary (the same mapping the test harness uses).
    private static func timerEvent(for request: TimerRequest) -> TimerEvent {
        switch request.kind {
        case .settleWindow: .settleWindowElapsed
        case .speechTTL: .speechTTLExpired(utteranceID: request.utteranceID ?? UtteranceID("unknown"))
        case .livenessBeat: .livenessBeat
        case .quietWindow: .quietWindowElapsed
        case .openFloor: .openFloorElapsed
        case .rollover: .rolloverDue(segmentID: request.segmentID ?? SegmentID("unknown"))
        case .floorStuck: .floorStuckElapsed(utteranceID: request.utteranceID)
        }
    }

    /// Compact Floor description for the debug log's transition lines.
    private static func describeFloor(_ floor: Floor?) -> String {
        switch floor {
        case nil: "none"
        case .open: "open"
        case .user: "user"
        case .thinking: "thinking"
        case .agent(let utteranceID, let kind): "agent(\(utteranceID.rawValue), \(kind))"
        case .draining: "draining"
        }
    }

    private static func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let text = localized.errorDescription {
            return text
        }
        return String(describing: error)
    }
}

// MARK: - Production wiring

extension VoiceModeController {
    /// The production coordinator: all three foreground providers (T1 typed,
    /// F1 realtime, F2 HTTP) resolved from `SettingsStore` (config file →
    /// legacy defaults → `PRIME_CALL_*` environment, in that order; zero
    /// hardcoded endpoints, P5). F1/F2 run the live `AudioPipeline` mic +
    /// playback loop; T1 is typed-only, so it never requests the microphone.
    /// An unconfigured store reports `needsConfiguration`, and the UI opens
    /// Settings instead of entering Voice Mode.
    public static func live(
        sessionID: SessionID,
        service: any TextDaemonService,
        settings: SettingsStore = SettingsStore()
    ) -> VoiceModeController {
        let audio = VoiceAudioWiring.makeLive()
        // Flight recorder (A7): one DebugLog per coordinator, rooted at
        // `~/Library/Application Support/PrimeCall` (or `PRIME_CALL_LOG_DIR`),
        // rebound whenever the user switches sessions.
        let debugLog = DebugLog(root: DebugLog.resolvedRoot(), sessionID: sessionID)
        debugLog.isEnabled = settings.debugLogEnabled
        debugLog.savesUtteranceAudio = settings.saveUtteranceAudio
        return VoiceModeController(
            sessionID: sessionID,
            service: service,
            settings: settings,
            audio: audio,
            ackTick: { AckTickSound.play() },
            connectionWarmer: { apiBase in
                // One cheap request to the API base (issue #35): the response
                // is irrelevant — this only establishes (and keeps) the TLS
                // connection the first real turn will reuse.
                var request = URLRequest(url: apiBase)
                request.httpMethod = "GET"
                request.timeoutInterval = 5
                _ = try? await URLSession.shared.data(for: request)
            },
            debugLog: debugLog,
            makeForeground: { instructions, channel in
                guard let configuration = VoiceRuntime.resolve(settings: settings) else {
                    throw VoiceModeError.missingConfiguration
                }
                return try VoiceRuntime.makeForegroundProvider(
                    configuration: configuration,
                    instructions: instructions,
                    channel: channel,
                    audio: audio,
                    debugLog: debugLog
                )
            }
        )
    }
}
