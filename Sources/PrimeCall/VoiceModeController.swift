import AppKit
import Foundation
import Observation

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
    /// Soft autonomy gate (P5): prompt-level, default ask-before-write.
    public private(set) var askBeforeWrite = true
    /// One-time entry confirmation for an external session (P4).
    public private(set) var pendingEntryConfirmation = false
    /// Unprocessed speech converted on exit (I15); the composer adopts it.
    public private(set) var pendingComposerDraft: String?
    public private(set) var lastError: String?
    /// Voice-sidecar records kept this app run (the on-disk JSONL lands with the
    /// flight recorder in M6).
    public private(set) var sidecarRecordCount = 0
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
    public var inputMode: VoiceInputMode = .pushToTalk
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

    public init(
        sessionID: SessionID,
        service: any TextDaemonService,
        clock: any ClockProtocol = SystemClock(),
        digester: (any DigesterProtocol)? = nil,
        settings: SettingsStore? = nil,
        audio: VoiceAudioWiring? = nil,
        makeForeground: @escaping @MainActor (_ instructions: String, _ channel: ForegroundEventChannel) throws -> any TypedSpeechForegroundVoice
    ) {
        self.sessionID = sessionID
        self.service = service
        self.clock = clock
        self.digester = digester
        self.settings = settings
        self.audio = audio
        self.makeForeground = makeForeground
        self.reducer = CallReducer(sessionID: sessionID)
        // The soft gate follows the settings on startup (P5): "Full" disables
        // the ask-before-write hint; ask-before-write and read-only both keep
        // it on (the strictest prompt-level gate available).
        if let settings {
            askBeforeWrite = settings.softGateMode != .full
            inputMode = settings.inputMode
        }
    }

    deinit {
        foregroundTask?.cancel()
        workerTask?.cancel()
        audioTask?.cancel()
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
        foregroundTask = nil
        workerTask = nil
        audioTask = nil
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
        state = CallState()
        reducer = CallReducer(sessionID: sessionID)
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
            askBeforeWrite = settings.softGateMode != .full
            inputMode = settings.inputMode
        }
        await process(.ui(.voiceModeRequested))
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
        lastUserCaption = text
        do {
            try await foreground.submitTypedUtterance(text)
        } catch {
            lastError = Self.describe(error)
        }
    }

    /// One captured spoken utterance (VAD onset → end): the buffered mic PCM goes
    /// to the provider through the exact `sendUserAudio` seam (F1 realtime /
    /// F2 HTTP STT), which emits `userSpeechFinal` like any finalized ASR would.
    private func submitCapturedSpeech() async {
        guard let provider = foreground as? any AudioForegroundVoice else { return }
        // Collect always, so buffered mic audio never accumulates; muted speech
        // is refused, not queued (the same rule the typed path follows).
        let pcm = audio?.micBuffer.collect() ?? Data()
        guard !pcm.isEmpty, !isMicMuted else { return }
        do {
            try await provider.sendUserAudio(pcm)
        } catch {
            lastError = Self.describe(error)
        }
    }

    /// A composer message submitted while Voice Mode is active. It enters the reducer
    /// as `.composerSubmitted` and is dispatched byte-identical with no voice envelope
    /// and no foreground involvement (I12).
    public func submitTypedComposer(_ text: String) async {
        guard !text.isEmpty else { return }
        await process(.ui(.composerSubmitted(text: text)))
    }

    /// Toggles the soft autonomy gate (P5). The gate hint is baked into the
    /// foreground instructions, so a change applies from the next segment start.
    public func setAskBeforeWrite(_ enabled: Bool) {
        askBeforeWrite = enabled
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
        await process(.ui(.pushToTalkPressed))
    }

    /// Ends one source's hold (key up, button release, or a force-release
    /// from a lifecycle observer). The LAST release ends the hold: short taps
    /// close the gate synchronously (interrupt only), longer holds keep
    /// capturing the ~250 ms tail, then collect and submit exactly what was
    /// captured. A release for a source that is not held is a no-op — each
    /// release closes its own press.
    public func endPushToTalk(source: PushToTalkSource) async {
        guard heldSources.contains(source) else { return }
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
            audio?.micBuffer.setCaptureGate(false)
            // Discard the tap's audio but keep the pre-roll rolling for the
            // next press.
            _ = audio?.micBuffer.collect()
            isPushToTalkActive = false
            holdToken &+= 1
            await process(.ui(.pushToTalkReleased))
            return
        }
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
        guard !isMicMuted else { return }
        guard pcm.count >= Self.pushToTalkMinimumPCMBytes, Self.hasSpeechEnergy(pcm) else { return }
        guard let provider = foreground as? any AudioForegroundVoice else {
            // The user spoke but there is no audio-capable provider to send
            // to (segment ending, typed-only provider): surface it instead of
            // silently dropping the hold.
            lastError = "Voice provider is not accepting audio right now."
            return
        }
        do {
            try await provider.sendUserAudio(pcm)
        } catch {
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
            await submitCapturedSpeech()
        }

        // Typed-mode captions track both sides of the conversation (P3).
        if case .foreground(let foregroundEvent) = timestamped.event {
            switch foregroundEvent {
            case .userSpeechFinal(_, let transcript):
                lastUserCaption = transcript
            case .agentSpeechDelta(_, let text):
                lastAgentCaption = text
            case .agentSpeechStarted(let utteranceID, _):
                // A late-arriving start (for example racing the exit transition)
                // must not re-arm an utterance in Text Mode.
                if case .voice = state.session.mode {
                    activeAgentUtteranceID = utteranceID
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
        if case .audio(.playbackDrained(let utteranceID)) = timestamped.event,
           activeAgentUtteranceID == utteranceID {
            activeAgentUtteranceID = nil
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
    }

    // MARK: Effect execution

    private func execute(_ effects: [CallEffect]) async {
        for effect in effects {
            switch effect {
            case .daemonCommand(_, let command):
                await sendDaemonCommand(command)

            case .foregroundStart(_, let segmentID, let board):
                do {
                    let provider = try makeForeground(foregroundInstructions(), channel)
                    foreground = provider
                    providerID = provider.providerID
                    try await provider.start(sessionID: sessionID, segmentID: segmentID, board: board)
                } catch {
                    let description = Self.describe(error)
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
                let provider = foreground
                foreground = nil
                providerID = nil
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
                if let audio, let realtime = foreground as? OpenAIRealtimeProvider {
                    await realtime.updatePlayedMilliseconds(
                        utteranceID: utteranceID,
                        playedMilliseconds: Int(audio.playedMilliseconds(utteranceID: utteranceID))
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

            case .sidecarAppend(let record):
                sidecarRecordCount += 1
                sidecarRecords.append(record)
                speechMarks = SpeechMarkProjection.project(sidecarRecords)

            case .scheduleTimer(let request):
                armTimer(request)

            case .cancelTimer(let kind):
                cancelTimers(kind: kind)
            }
        }
    }

    /// Maps a reducer daemon command onto the typed daemon surface (A3: the
    /// foreground never speaks raw verbs). `abort` follows P6 —
    /// `abort_and_clear_queue` plus `resume_queue` — which is exactly
    /// `TextDaemonService.stop()`.
    private func sendDaemonCommand(_ command: DaemonCommand) async {
        do {
            switch command {
            case .prompt(let text):
                _ = try await service.prompt(text, asFollowUp: false, hiddenContext: nil)
            case .followUp(let text):
                _ = try await service.prompt(text, asFollowUp: true, hiddenContext: nil)
            case .steer(let text):
                _ = try await service.steer(text)
            case .abort:
                try await service.stop()
            }
            lastError = nil
        } catch {
            lastError = Self.describe(error)
        }
    }

    /// One announcement: digest the distilled worker text out-of-band (A3), then
    /// speak it with tools disabled (I7). Digester failures fall back to the raw
    /// distilled text so finals are never silently dropped (I5).
    private func speakAnnouncement(utteranceID: UtteranceID, text: String, kind: UtteranceKind) async {
        guard let foreground else { return }
        var spokenText = text
        // Digester priority: the live F1 provider digests out-of-band over its
        // own realtime session, then an injected digester (tests), then the
        // HTTP digester resolved from settings (T1/F2).
        let activeDigester = (foreground as? any DigesterProtocol)
            ?? digester
            ?? settings.flatMap { VoiceRuntime.httpDigester(settings: $0) }
        if let activeDigester,
           let voice = state.voice,
           let announcement = voice.speechQueue.announcements.first(where: { $0.id == utteranceID }) {
            let message = TranscriptMessage(
                id: MessageID(utteranceID.rawValue),
                seq: announcement.asOfSeq,
                role: .assistant,
                text: text,
                at: announcement.createdAt
            )
            spokenText = await activeDigester.speechText(for: message, board: voice.taskBoard)
        }
        do {
            try await foreground.speak(utteranceID: utteranceID, text: spokenText, kind: kind)
        } catch {
            // A failed announcement speak must not strand the grant or mute
            // every later announcement (issue #34): the reducer clears
            // `inFlight`, re-queues the durable item (bounded retries), and
            // reopens the Floor.
            lastError = Self.describe(error)
            deferredEvents.append(.foreground(.speakFailed(utteranceID: utteranceID)))
        }
    }

    /// PR1 instructions plus the soft-gate hint for the segment being started (P5:
    /// prompt-level only — the daemon protocol has no hard permission intercept).
    private func foregroundInstructions() -> String {
        let gateLine = askBeforeWrite
            ? "Autonomy soft gate: ask the user before starting or updating any task that writes files or runs destructive commands; for anything else, dispatch immediately."
            : "Autonomy soft gate: none — no extra confirmation is required before writes."
        return CallPrompts.foregroundVoiceSystemPrompt + "\n\n" + gateLine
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
        return VoiceModeController(
            sessionID: sessionID,
            service: service,
            settings: settings,
            audio: audio,
            makeForeground: { instructions, channel in
                guard let configuration = VoiceRuntime.resolve(settings: settings) else {
                    throw VoiceModeError.missingConfiguration
                }
                return try VoiceRuntime.makeForegroundProvider(
                    configuration: configuration,
                    instructions: instructions,
                    channel: channel,
                    audio: audio
                )
            }
        )
    }
}
