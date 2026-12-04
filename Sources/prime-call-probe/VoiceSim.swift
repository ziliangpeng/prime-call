import Foundation

import CallCore
import DaemonKit
import VoiceProviders

/// `prime-call-probe voice-sim` (issue #13, M3): the typed-as-speech Voice Mode loop.
///
/// - `--scripted` (default): a fully deterministic, offline trace through the real
///   `CallReducer` and a scripted stand-in for `TextForegroundProvider` — enter
///   mid-run, typed-as-speech dispatch through the 1.2 s settle window, exit
///   mid-flight with a flushed steer and zero aborts, and three clean re-entries.
///   Zero network, zero audio.
/// - `--live`: the same loop against the local daemon and the REAL text-LLM
///   foreground provider + digester, configured via PRIME_CALL_LLM_URL /
///   PRIME_CALL_API_KEY / PRIME_CALL_LLM_MODEL, on a throwaway session this probe
///   creates and then detaches from. Never touches a pre-existing session.
///
/// The app's `VoiceModeController` is the production home of this runtime; the probe
/// keeps its own compact mirror so the CLI stays a spike tool.
enum VoiceSim {
    static func run(_ arguments: [String]) async -> Int32 {
        var options = Options()
        guard parseOptions(arguments, into: &options) else {
            printUsage()
            return 2
        }
        if options.live {
            return await runLive(options)
        }
        return runScripted()
    }

    // MARK: - CLI

    struct Options {
        var live = false
        var utterance = "Start a task: read the README file in the current directory and give me a one-sentence summary."
        /// Seconds to wait for the dispatched turn to end before exiting mid-flight.
        var turnTimeout: TimeInterval = 120
        var socketPath: String?
        var sessionModel: String?
    }

    static let llmURLVariable = "PRIME_CALL_LLM_URL"
    static let apiKeyVariable = "PRIME_CALL_API_KEY"
    static let llmModelVariable = "PRIME_CALL_LLM_MODEL"

    private static func parseOptions(_ arguments: [String], into options: inout Options) -> Bool {
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--scripted":
                options.live = false
            case "--live":
                options.live = true
            case "--utterance":
                guard index + 1 < arguments.count else { return false }
                index += 1
                options.utterance = arguments[index]
            case "--timeout":
                guard index + 1 < arguments.count,
                      let seconds = Double(arguments[index + 1]), seconds > 0 else { return false }
                index += 1
                options.turnTimeout = seconds
            case "--socket":
                guard index + 1 < arguments.count else { return false }
                index += 1
                options.socketPath = arguments[index]
            case "--model":
                guard index + 1 < arguments.count else { return false }
                index += 1
                options.sessionModel = arguments[index]
            default:
                return false
            }
            index += 1
        }
        return true
    }

    static func printUsage() {
        print("""
        voice-sim - typed-as-speech Voice Mode loop (M3, issue #13)

        USAGE: prime-call-probe voice-sim [--scripted]
               prime-call-probe voice-sim --live [options]

        Modes:
          --scripted  Deterministic offline trace (enter mid-run, typed-as-speech,
                      exit mid-flight, re-enter 3x) through the real CallReducer and
                      a scripted foreground provider. Zero network. Default.
          --live      Same loop against the local daemon and the real text-LLM
                      foreground provider on a throwaway session. Requires
                      \(llmURLVariable), \(apiKeyVariable), and \(llmModelVariable).

        Live options:
          --utterance <text>  The typed-as-speech utterance to submit.
          --timeout <seconds> Wait for the dispatched turn to end before exiting
                              mid-flight (default 120).
          --socket <path>     Daemon socket path (default: discover).
          --model <p/m>       provider/model for the throwaway session.
        """)
    }
}

// MARK: - Checks

/// One pass/fail line of the summary.
private struct Check: CustomStringConvertible {
    let name: String
    let passed: Bool
    let detail: String

    var description: String {
        (passed ? "  [ PASS ] " : "  [ FAIL ] ") + name + " — " + detail
    }
}

private func report(_ title: String, _ checks: [Check]) -> Int32 {
    print(title)
    print("")
    for check in checks { print(check.description) }
    let failed = checks.filter { !$0.passed }.count
    print("")
    print("\(checks.count - failed)/\(checks.count) checks passed" + (failed == 0 ? "" : ", \(failed) FAILED"))
    return failed == 0 ? 0 : 1
}

/// Ordered foreground-event pipe: the provider emits, the live harness drains.
private final class EventPipe: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<ForegroundEvent>.Continuation?

    func open() -> AsyncStream<ForegroundEvent> {
        lock.lock()
        defer { lock.unlock() }
        let (stream, continuation) = AsyncStream<ForegroundEvent>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation
        return stream
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        continuation?.finish()
        continuation = nil
    }

    func send(_ event: ForegroundEvent) {
        lock.lock()
        defer { lock.unlock() }
        continuation?.yield(event)
    }
}

// MARK: - Scripted run (deterministic, zero network)

/// Scripted stand-in for `TextForegroundProvider`: the same seam shape (start / stop /
/// speak / truncate / typed-as-speech), driven synchronously so the offline trace is
/// byte-deterministic. Every call returns the events the real provider would emit.
private final class ScriptedForeground: @unchecked Sendable {
    enum TurnStyle: Equatable {
        /// Spoken acknowledgement first, then the intent tool call (the order the real
        /// provider emits when one reply carries both).
        case toolAndAck(tool: String)
        /// `userSpeechFinal` only — speech still being processed when the user exits.
        case silent
    }

    private let lock = NSLock()
    private var style: TurnStyle = .toolAndAck(tool: "start_task")
    private var utteranceCount = 0

    private(set) var starts: [(segmentID: SegmentID, board: TaskBoard)] = []
    private(set) var stops = 0
    private(set) var submissions: [String] = []
    private(set) var speaks: [(utteranceID: UtteranceID, text: String, kind: UtteranceKind)] = []
    private(set) var truncates: [UtteranceID] = []

    let providerID = "scripted-typed-voice"

    func setStyle(_ style: TurnStyle) {
        lock.lock()
        defer { lock.unlock() }
        self.style = style
    }

    // MARK: Seam cores (synchronous; return the emitted events)

    func start(sessionID: SessionID, segmentID: SegmentID, board: TaskBoard) -> [ForegroundEvent] {
        lock.lock()
        defer { lock.unlock() }
        starts.append((segmentID, board))
        return [.connected(providerID: providerID)]
    }

    func stop() -> [ForegroundEvent] {
        lock.lock()
        defer { lock.unlock() }
        stops += 1
        return [.disconnected(reason: nil)]
    }

    func speak(utteranceID: UtteranceID, text: String, kind: UtteranceKind) -> [ForegroundEvent] {
        lock.lock()
        defer { lock.unlock() }
        speaks.append((utteranceID, text, kind))
        return [
            .agentSpeechStarted(utteranceID: utteranceID, kind: kind),
            .agentSpeechDelta(utteranceID: utteranceID, text: text),
            .agentSpeechEnded(utteranceID: utteranceID),
        ]
    }

    func truncate(utteranceID: UtteranceID) {
        lock.lock()
        defer { lock.unlock() }
        truncates.append(utteranceID)
    }

    /// Typed-as-speech: exactly the event run a real HTTP exchange drives.
    func submitTypedUtterance(_ text: String) -> [ForegroundEvent] {
        lock.lock()
        defer { lock.unlock() }
        submissions.append(text)
        utteranceCount += 1
        let utteranceID = UtteranceID("typed_\(utteranceCount)")
        var events: [ForegroundEvent] = [
            .userSpeechFinal(utteranceID: utteranceID, transcript: text),
        ]
        switch style {
        case .toolAndAck(let tool):
            events.append(.agentSpeechStarted(utteranceID: utteranceID, kind: .smallTalk))
            events.append(.agentSpeechDelta(utteranceID: utteranceID, text: "On it."))
            events.append(.agentSpeechEnded(utteranceID: utteranceID))
            events.append(.toolCall(name: tool, argumentsJSON: Self.argumentsJSON(instruction: text)))
            events.append(.toolResult(name: tool, status: "dispatched"))
        case .silent:
            break
        }
        return events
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

/// Deterministic timer bookkeeping for the scripted trace (the same semantics as the
/// reducer's one-shot timer requests).
private struct ScriptedTimerQueue {
    private var pending: [(request: TimerRequest, sequence: Int)] = []
    private var nextSequence = 0

    mutating func apply(_ effects: [CallEffect]) {
        for effect in effects {
            switch effect {
            case .scheduleTimer(let request):
                schedule(request)
            case .cancelTimer(let kind):
                cancel(kind: kind)
            default:
                break
            }
        }
    }

    mutating func schedule(_ request: TimerRequest) {
        pending.append((request, nextSequence))
        nextSequence += 1
    }

    mutating func cancel(kind: TimerKind) {
        pending.removeAll { $0.request.kind == kind }
    }

    func isArmed(kind: TimerKind) -> Bool {
        pending.contains { $0.request.kind == kind }
    }

    /// Pops the earliest timer due at or before `limit`, if any.
    mutating func popNextDue(atOrBefore limit: Int64) -> (fireAt: Int64, event: TimerEvent)? {
        var best: (request: TimerRequest, sequence: Int, index: Int)?
        for (index, entry) in pending.enumerated() {
            guard let fireAt = entry.request.fireAt, fireAt.millisecondsSinceEpoch <= limit else { continue }
            if let current = best {
                let entryKey = (fireAt, entry.sequence)
                let currentKey = (current.request.fireAt!, current.sequence)
                if entryKey < currentKey {
                    best = (entry.request, entry.sequence, index)
                }
            } else {
                best = (entry.request, entry.sequence, index)
            }
        }
        guard let entry = best else { return nil }
        pending.remove(at: entry.index)
        return (entry.request.fireAt!.millisecondsSinceEpoch, Self.event(for: entry.request))
    }

    private static func event(for request: TimerRequest) -> TimerEvent {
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
}

/// The scripted trace driver: the real `CallReducer` + the scripted foreground +
/// recorded daemon commands + drained timers, at explicit virtual timestamps.
private final class ScriptedRun: @unchecked Sendable {
    let sessionID = SessionID("session-alpha")
    var state = CallState()
    var reducer: CallReducer
    let foreground = ScriptedForeground()
    private var timers = ScriptedTimerQueue()
    private(set) var nowMilliseconds: Int64 = 0

    private(set) var daemonCommands: [(turnID: TurnID, command: DaemonCommand)] = []
    private(set) var violations: [InvariantViolation] = []
    private(set) var sidecarRecords = 0

    init() {
        reducer = CallReducer(sessionID: sessionID)
    }

    // MARK: Stepping

    /// Steps one event plus everything it emits or defers, in order.
    func step(_ at: Int64, _ event: CallEvent) {
        var queue = [(at, event)]
        while let (time, next) = queue.first {
            queue.removeFirst()
            nowMilliseconds = max(nowMilliseconds, time)
            let (deferred, emitted) = stepOne(TimestampedEvent(at: Timestamp(millisecondsSinceEpoch: time), event: next), next)
            queue.append(contentsOf: deferred.map { (time, $0) })
            queue.append(contentsOf: emitted.map { (time, CallEvent.foreground($0)) })
        }
    }

    private func stepOne(_ timestamped: TimestampedEvent, _ event: CallEvent) -> (deferred: [CallEvent], emitted: [ForegroundEvent]) {
        let previous = state
        let (nextState, nextReducer, effects) = CallReducer.reduce(
            state: state,
            reducer: reducer,
            event: timestamped
        )
        state = nextState
        reducer = nextReducer
        violations.append(contentsOf: InvariantChecker.check(
            previous: previous,
            event: timestamped,
            next: nextState,
            effects: effects
        ))

        var deferred: [CallEvent] = []
        if case .foreground(let foregroundEvent) = event, case .agentSpeechEnded(let utteranceID) = foregroundEvent {
            // Typed mode: the caption finishing IS playback draining (I4's only
            // `delivered` source, simulated for the offline run).
            deferred.append(.audio(.playbackDrained(utteranceID: utteranceID)))
        }
        if case .worker(.turnStarted) = event, isVoiceActive, !timers.isArmed(kind: .livenessBeat) {
            // Runtime contract (A4): the coordinator arms the first liveness beat;
            // the reducer re-arms the ramp itself.
            timers.schedule(TimerRequest(
                kind: .livenessBeat,
                fireAt: timestamped.at.adding(SpeechQueueScheduler.livenessBackoffMilliseconds[0])
            ))
        }

        timers.apply(effects)
        var emitted: [ForegroundEvent] = []
        for effect in effects {
            switch effect {
            case .daemonCommand(let turnID, let command):
                daemonCommands.append((turnID, command))
            case .foregroundStart(_, let segmentID, let board):
                emitted.append(contentsOf: foreground.start(
                    sessionID: sessionID,
                    segmentID: segmentID,
                    board: board
                ))
            case .foregroundStop:
                emitted.append(contentsOf: foreground.stop())
            case .speak(let utteranceID, let text, let kind):
                emitted.append(contentsOf: foreground.speak(utteranceID: utteranceID, text: text, kind: kind))
            case .truncate(let utteranceID):
                foreground.truncate(utteranceID: utteranceID)
            case .cancelForegroundTurn:
                break // the scripted foreground has no in-flight turn task
            case .sidecarAppend:
                sidecarRecords += 1
            case .startCapture, .stopCapture, .duckPlayback, .flushPlayback, .setPlaybackEpoch:
                break // typed mode: no audio hardware (M4)
            case .scheduleTimer, .cancelTimer:
                break // handled through `timers.apply`
            }
        }
        return (deferred, emitted)
    }

    // MARK: Driving

    var isVoiceActive: Bool {
        if case .voice = state.session.mode { return true }
        return false
    }

    var abortCommandCount: Int {
        daemonCommands.filter { entry in
            if case .abort = entry.command { return true }
            return false
        }.count
    }

    /// Submits typed-as-speech and steps everything the scripted provider emits, in
    /// order, spaced 10 ms apart from `at`.
    func speech(_ at: Int64, style: ScriptedForeground.TurnStyle, _ text: String) {
        foreground.setStyle(style)
        var offset: Int64 = 0
        for event in foreground.submitTypedUtterance(text) {
            step(at + offset, .foreground(event))
            offset += 10
        }
    }

    /// Advances virtual time, firing every timer that comes due, in order.
    func advance(to target: Int64) {
        while let due = timers.popNextDue(atOrBefore: target) {
            step(due.fireAt, .timer(due.event))
        }
        nowMilliseconds = max(nowMilliseconds, target)
    }
}

// MARK: - Scripted trace

private func runScripted() -> Int32 {
    let run = ScriptedRun()
    let speechText = "Please summarize the deploy notes."
    let updateText = "Also check the logs for errors."
    let silentText = "One more thing about the logs."
    let typedText = "Typed while in voice mode"

    // --- Enter mid-run (seg-1): a worker turn is already running.
    run.step(0, .worker(.connected))
    run.step(50, .worker(.turnStarted(turnID: TurnID("wturn-1"), wokenBy: .userTurn(turnID: TurnID("seed")))))
    run.step(100, .ui(.voiceModeRequested))
    let enteredMidRun = run.isVoiceActive
    let entryFloorOpen: Bool
    if case .voice(let segment) = run.state.session.mode, run.state.voice?.floor == .open {
        entryFloorOpen = segment == SegmentID("seg-1")
    } else {
        entryFloorOpen = false
    }
    let entryStarts = run.foreground.starts.count
    let entryDetail = "mode voice(seg-1)=\(enteredMidRun), floor open=\(entryFloorOpen), starts=\(entryStarts)"

    // --- Typed-as-speech: acknowledgement, then start_task, held for the settle
    // window; nothing reaches the daemon before it elapses.
    run.speech(500, style: .toolAndAck(tool: "start_task"), speechText)
    let heldAfterToolCall = run.state.voice?.heldDispatch != nil
    run.advance(to: 1_700)
    let commandsBeforeSettle = run.daemonCommands.count
    let nothingBeforeSettle = commandsBeforeSettle == 0

    // --- The settle window elapses: the held start_task lands as a follow-up
    // (the pre-entry turn is still running).
    run.advance(to: 1_800)
    let dispatchCommands = run.daemonCommands
    let dispatchedAfterSettle = dispatchCommands.count == 1
    let dispatchedAsFollowUp: Bool
    if case .followUp(let text, _)? = dispatchCommands.first?.command, text == speechText {
        dispatchedAsFollowUp = true
    } else {
        dispatchedAsFollowUp = false
    }

    // --- The worker turn ends; the distilled final is spoken after the post-ack
    // quiet window and marked delivered only via playbackDrained (I4).
    run.step(2_000, .worker(.transcriptAppended(TranscriptMessage(
        id: MessageID("msg-1"),
        seq: 1,
        role: .assistant,
        text: "Reading the deploy notes.",
        taskID: TaskID("task-1"),
        turnID: TurnID("wturn-1"),
        at: Timestamp(millisecondsSinceEpoch: 2_000)
    ))))
    run.step(2_200, .worker(.turnEnded(turnID: TurnID("wturn-1"), finalText: "Summary: two fixes shipped today.")))
    run.advance(to: 5_000)
    let announcementSpoken = run.foreground.speaks.count == 1
    let announcementKind = run.foreground.speaks.first?.kind
    // Delivered announcements leave the queue (I4); the drain is what marks them, and
    // it also appends the voice-only sidecar record.
    let announcementQueueDrained = run.state.voice?.speechQueue.announcements.allSatisfy {
        $0.delivery == .pending || $0.delivery == .notSpoken || $0.delivery == .expired
    } ?? false
    let sidecarBeforeExit = run.sidecarRecords

    // --- Exit mid-flight: a second turn runs, an update_task is held, and the user
    // exits inside the settle window — the dispatch flushes as a steer, and the
    // worker is never aborted (I13/I14).
    run.step(5_100, .worker(.turnStarted(turnID: TurnID("wturn-2"), wokenBy: .userTurn(turnID: TurnID("seed-2")))))
    run.speech(5_300, style: .toolAndAck(tool: "update_task"), updateText)
    let secondHoldPresent = run.state.voice?.heldDispatch != nil
    run.step(5_400, .ui(.textModeRequested))
    let exitedCleanly: Bool
    if case .text = run.state.session.mode { exitedCleanly = true } else { exitedCleanly = false }
    let steerCommands = run.daemonCommands.filter { entry in
        if case .steer(let text, _) = entry.command, text == updateText { return true }
        return false
    }
    let foregroundStopsAfterExit = run.foreground.stops
    run.advance(to: 7_000)
    let lateDispatchCount = run.daemonCommands.count - dispatchCommands.count - steerCommands.count
    let noLateDispatch = lateDispatchCount == 0

    // --- Re-entry 1 (seg-2): silent speech is still unprocessed at exit, so it
    // becomes a composer draft (I15) — never silently lost.
    run.step(7_100, .ui(.voiceModeRequested))
    run.speech(7_300, style: .silent, silentText)
    run.step(7_500, .ui(.textModeRequested))
    let draftRecovered = run.reducer.pendingComposerDraft == silentText
    let draftAtExit = run.reducer.pendingComposerDraft

    // --- Re-entry 2 (seg-3): a typed composer message during Voice Mode bypasses
    // ForegroundVoice entirely and lands byte-identical (I12).
    run.step(7_800, .worker(.turnEnded(turnID: TurnID("wturn-2"), finalText: "Logs checked: no errors.")))
    run.step(8_000, .ui(.voiceModeRequested))
    let submissionsBeforeTyped = run.foreground.submissions.count
    let speaksBeforeTyped = run.foreground.speaks.count
    run.step(8_200, .ui(.composerSubmitted(text: typedText)))
    let typedCommands = run.daemonCommands.filter { entry in
        if case .prompt(let text, _) = entry.command, text == typedText { return true }
        return false
    }
    let typedBypassedForeground =
        run.foreground.submissions.count == submissionsBeforeTyped
        && run.foreground.speaks.count == speaksBeforeTyped
    run.step(8_400, .ui(.textModeRequested))

    // --- Re-entry 3 (seg-4): plain enter/exit cycle.
    run.step(8_700, .ui(.voiceModeRequested))
    run.step(8_900, .ui(.textModeRequested))

    let segments = run.foreground.starts.map(\.segmentID)
    let finalModeIsText: Bool
    if case .text = run.state.session.mode { finalModeIsText = true } else { finalModeIsText = false }

    let checks: [Check] = [
        Check(
            name: "enter mid-run",
            passed: enteredMidRun && entryFloorOpen && entryStarts == 1,
            detail: entryDetail
        ),
        Check(
            name: "typed-as-speech holds start_task",
            passed: heldAfterToolCall && nothingBeforeSettle,
            detail: "held=\(heldAfterToolCall), daemon commands before the window elapsed: \(commandsBeforeSettle)"
        ),
        Check(
            name: "settle window dispatches follow-up byte-identical",
            passed: dispatchedAfterSettle && dispatchedAsFollowUp,
            detail: dispatchCommands.count == 1
                ? "one command after 1.2 s, followUp=\(dispatchedAsFollowUp)"
                : "\(dispatchCommands.count) commands at settle"
        ),
        Check(
            name: "worker final spoken and delivered (I4/I5)",
            passed: announcementSpoken && announcementKind == .final && announcementQueueDrained && sidecarBeforeExit >= 2,
            detail: "spoke \(run.foreground.speaks.count), kind \(announcementKind.map { $0.rawValue } ?? "none"), queue drained=\(announcementQueueDrained), sidecar records=\(sidecarBeforeExit)"
        ),
        Check(
            name: "exit mid-flight flushes held dispatch as steer (I14)",
            passed: secondHoldPresent && steerCommands.count == 1 && noLateDispatch,
            detail: "steer=\(steerCommands.count), late dispatches=\(lateDispatchCount)"
        ),
        Check(
            name: "exit emits zero abort and stops foreground (I13)",
            passed: run.abortCommandCount == 0 && exitedCleanly && foregroundStopsAfterExit >= 1,
            detail: "aborts=\(run.abortCommandCount), mode text=\(exitedCleanly), stops=\(run.foreground.stops)"
        ),
        Check(
            name: "unprocessed speech becomes composer draft (I15)",
            passed: draftRecovered,
            detail: "draft at exit=\"\(draftAtExit ?? "nil")\""
        ),
        Check(
            name: "typed composer bypasses ForegroundVoice (I12)",
            passed: typedCommands.count == 1 && typedBypassedForeground,
            detail: "prompt=\(typedCommands.count), foreground submissions/speaks unchanged=\(typedBypassedForeground)"
        ),
        Check(
            name: "re-enter 3x cleanly",
            passed: segments.count == 4
                && segments == [SegmentID("seg-1"), SegmentID("seg-2"), SegmentID("seg-3"), SegmentID("seg-4")]
                && run.foreground.stops == 4
                && finalModeIsText,
            detail: "segments \(segments.map(\.rawValue)), stops=\(run.foreground.stops), final mode text=\(finalModeIsText)"
        ),
        Check(
            name: "invariants I1–I15 hold across the whole trace",
            passed: run.violations.isEmpty,
            detail: run.violations.isEmpty ? "no violations" : "\(run.violations.count) violations, first: \(run.violations[0])"
        ),
    ]

    return report("voice-sim (scripted) — deterministic typed-as-speech trace (issue #13)", checks)
}

// MARK: - Live run

/// The probe's live coordinator mirror: the same reducer loop `VoiceModeController`
/// runs in the app, compact and single-purpose — step events (UI, foreground, worker,
/// timer), execute effects against the real daemon client and the real text-LLM
/// foreground provider + digester, and log everything with elapsed time.
private final class LiveVoiceSim: @unchecked Sendable {
    let started = Date()
    private let lock = NSLock()

    /// Synchronous scoped locking (NSLock is unavailable directly inside async
    /// contexts under Swift 6 concurrency checking).
    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var state = CallState()
    var reducer: CallReducer
    let sessionID: SessionID

    let client: DaemonClient
    let foreground: TextForegroundProvider
    let digester: HTTPForegroundDigester

    private(set) var daemonCommands: [(turnID: TurnID, command: DaemonCommand)] = []
    private(set) var violations: [InvariantViolation] = []
    private var timerTasks: [TimerKind: [Task<Void, Never>]] = [:]
    private var pending: [CallEvent] = []
    private var sawTurnEndStorage = false
    private var foregroundStoppedStorage = false

    init(
        sessionID: SessionID,
        client: DaemonClient,
        foreground: TextForegroundProvider,
        digester: HTTPForegroundDigester
    ) {
        self.sessionID = sessionID
        self.client = client
        self.foreground = foreground
        self.digester = digester
        self.reducer = CallReducer(sessionID: sessionID)
    }

    // MARK: Observations for the driver

    var dispatchedCommandCount: Int {
        withLock { daemonCommands.count }
    }

    var modeIsText: Bool {
        withLock {
            if case .text = state.session.mode { return true }
            return false
        }
    }

    var abortCommandCount: Int {
        withLock {
            daemonCommands.filter { entry in
                if case .abort = entry.command { return true }
                return false
            }.count
        }
    }

    var pendingComposerDraft: String? {
        withLock { reducer.pendingComposerDraft }
    }

    var sawTurnEnd: Bool {
        withLock { sawTurnEndStorage }
    }

    var foregroundStopped: Bool {
        withLock { foregroundStoppedStorage }
    }

    func log(_ text: String) {
        let elapsed = Date().timeIntervalSince(started)
        print(String(format: "[%7.2f] %@", elapsed, text))
    }

    // MARK: Event intake (called from the pump tasks and timers)

    func enqueue(_ event: CallEvent) {
        withLock { pending.append(event) }
    }

    /// Drains every pending event plus everything a step defers.
    func drain() async {
        while true {
            let batch = withLock {
                let batch = pending
                pending.removeAll()
                return batch
            }
            guard !batch.isEmpty else { return }
            for event in batch {
                await step(event)
            }
        }
    }

    /// Submits typed-as-speech through the real provider — the exact seam a
    /// microphone's finalized transcript would take.
    func submitTypedUtterance(_ text: String) async throws -> UtteranceID {
        try await foreground.submitTypedUtterance(text)
    }

    private func step(_ event: CallEvent) async {
        var queue = [event]
        while let next = queue.first {
            queue.removeFirst()
            queue.append(contentsOf: await stepOne(next))
        }
    }

    private func stepOne(_ event: CallEvent) async -> [CallEvent] {
        let timestamped = TimestampedEvent(
            at: Timestamp(millisecondsSinceEpoch: Int64(Date().timeIntervalSince1970 * 1000)),
            event: event
        )
        let previous = state
        let (nextState, nextReducer, effects) = CallReducer.reduce(
            state: state,
            reducer: reducer,
            event: timestamped
        )
        state = nextState
        reducer = nextReducer
        withLock {
            violations.append(contentsOf: InvariantChecker.check(
                previous: previous,
                event: timestamped,
                next: nextState,
                effects: effects
            ))
        }

        var deferred: [CallEvent] = []
        switch event {
        case .foreground(let foregroundEvent):
            log("fg      | \(describe(foregroundEvent))")
            if case .agentSpeechEnded(let utteranceID) = foregroundEvent {
                // Typed mode: the caption finishing IS playback draining (I4).
                deferred.append(.audio(.playbackDrained(utteranceID: utteranceID)))
            }
        case .worker(let workerEvent):
            log("worker  | \(describe(workerEvent))")
            if case .turnEnded = workerEvent {
                withLock { sawTurnEndStorage = true }
            }
        case .timer(let timerEvent):
            log("timer   | \(describe(timerEvent))")
        case .ui, .audio:
            break
        }

        for effect in effects {
            await execute(effect)
        }
        return deferred
    }

    private func execute(_ effect: CallEffect) async {
        switch effect {
        case .daemonCommand(let turnID, let command):
            log("daemon  | -> \(describe(command))")
            do {
                switch command {
                case .prompt(let text, let envelope):
                    _ = try await client.prompt(
                        text,
                        asFollowUp: false,
                        hiddenContext: envelope.map(DaemonClient.envelopeMessage)
                    )
                case .followUp(let text, let envelope):
                    _ = try await client.prompt(
                        text,
                        asFollowUp: true,
                        hiddenContext: envelope.map(DaemonClient.envelopeMessage)
                    )
                case .steer(let text, let envelope):
                    if let envelope {
                        try await client.appendCustomMessage(DaemonClient.envelopeMessage(envelope))
                    }
                    _ = try await client.steer(text)
                case .abort:
                    try await client.stop()
                }
                withLock { daemonCommands.append((turnID, command)) }
            } catch {
                log("daemon  | command FAILED: \(error)")
            }

        case .foregroundStart(_, let segmentID, let board):
            do {
                try await foreground.start(sessionID: sessionID, segmentID: segmentID, board: board)
                log("fg      | started (segment \(segmentID.rawValue))")
            } catch {
                log("fg      | start FAILED: \(error)")
                enqueue(.foreground(.error(message: "\(error)")))
            }

        case .foregroundStop:
            await foreground.stop()
            withLock { foregroundStoppedStorage = true }
            log("fg      | stopped")

        case .speak(let utteranceID, let text, let kind):
            let snapshot = withLock {
                (state.voice?.speechQueue.announcements.first { $0.id == utteranceID }, state.voice?.taskBoard ?? TaskBoard())
            }
            let (announcement, board) = snapshot
            var spokenText = text
            if let announcement {
                let message = TranscriptMessage(
                    id: MessageID(utteranceID.rawValue),
                    seq: announcement.asOfSeq,
                    role: .assistant,
                    text: text,
                    at: announcement.createdAt
                )
                spokenText = await digester.speechText(for: message, board: board)
            }
            log("speak   | [\(kind.rawValue)] \(spokenText)")
            try? await foreground.speak(utteranceID: utteranceID, text: spokenText, kind: kind)

        case .truncate(let utteranceID):
            try? await foreground.truncate(utteranceID: utteranceID)

        case .cancelForegroundTurn:
            // A push-to-talk press cancelled the in-flight turn (issue #34);
            // providers that support outright cancellation stop it here.
            if let cancellable = foreground as? any CancellableForegroundVoice {
                await cancellable.cancelCurrentTurn()
            }

        case .scheduleTimer(let request):
            armTimer(request)

        case .cancelTimer(let kind):
            let tasks = withLock { timerTasks.removeValue(forKey: kind) ?? [] }
            for task in tasks { task.cancel() }

        case .startCapture, .stopCapture, .duckPlayback, .flushPlayback, .setPlaybackEpoch:
            break // typed mode: no audio hardware (M4)

        case .sidecarAppend:
            break // the on-disk sidecar lands with the flight recorder (M6)
        }
    }

    private func armTimer(_ request: TimerRequest) {
        guard let fireAt = request.fireAt else { return }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let delay = max(0, fireAt.millisecondsSinceEpoch - now)
        let task = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .milliseconds(delay))
            }
            guard !Task.isCancelled else { return }
            self?.enqueue(.timer(Self.timerEvent(for: request)))
        }
        withLock { timerTasks[request.kind, default: []].append(task) }
    }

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

    // MARK: Descriptions

    private func describe(_ event: ForegroundEvent) -> String {
        switch event {
        case .connected(let providerID): return "connected (\(providerID))"
        case .disconnected(let reason): return "disconnected (\(reason ?? "clean"))"
        case .userSpeechFinal(_, let transcript): return "heard: \"\(transcript)\""
        case .agentSpeechStarted(_, let kind): return "speech started [\(kind.rawValue)]"
        case .agentSpeechDelta(_, let text): return "speaking: \"\(String(text.prefix(160)))\""
        case .agentSpeechEnded: return "speech ended"
        case .chatFirstToken(let utteranceID): return "chat first token \(utteranceID.rawValue)"
        case .chatCompleted(let utteranceID): return "chat completed \(utteranceID.rawValue)"
        case .turnFinished(_, let spoke): return "turn finished (spoke: \(spoke))"
        case .speakFailed(let utteranceID): return "speak failed \(utteranceID.rawValue)"
        case .toolCall(let name, let argumentsJSON): return "toolCall \(name) \(String(argumentsJSON.prefix(200)))"
        case .toolResult(let name, let status): return "toolResult \(name) -> \(status)"
        case .error(let message): return "error: \(message)"
        }
    }

    private func describe(_ event: WorkerEvent) -> String {
        switch event {
        case .connected: return "connected"
        case .disconnected(let reason): return "disconnected (\(reason ?? "?"))"
        case .transcriptAppended(let message):
            return "transcript[\(message.seq)] \(message.role.rawValue): \"\(String(message.text.prefix(120)))\""
        case .turnStarted(let turnID, _): return "turn started \(turnID.rawValue)"
        case .turnEnded(_, let finalText): return "turn ended: \"\(String(finalText.prefix(160)))\""
        case .queueDepth(let depth): return "queue depth \(depth)"
        case .childSpawned(let childID, _): return "child spawned \(childID.rawValue)"
        case .childProgress(let childID): return "child progress \(childID.rawValue)"
        case .childCompleted(let childID): return "child completed \(childID.rawValue)"
        case .stalled: return "stalled"
        case .reconnecting: return "reconnecting"
        }
    }

    private func describe(_ event: TimerEvent) -> String {
        switch event {
        case .settleWindowElapsed: return "settleWindowElapsed"
        case .speechTTLExpired(let utteranceID): return "speechTTLExpired \(utteranceID.rawValue)"
        case .livenessBeat: return "livenessBeat"
        case .quietWindowElapsed: return "quietWindowElapsed"
        case .openFloorElapsed: return "openFloorElapsed"
        case .rolloverDue(let segmentID): return "rolloverDue \(segmentID.rawValue)"
        case .floorStuckElapsed(let utteranceID): return "floorStuckElapsed \(utteranceID?.rawValue ?? "-")"
        }
    }

    private func describe(_ command: DaemonCommand) -> String {
        switch command {
        case .prompt(let text, let envelope):
            return "prompt \(envelope == nil ? "" : "(voice) ")\(String(text.prefix(120)))"
        case .followUp(let text, let envelope):
            return "followUp \(envelope == nil ? "" : "(voice) ")\(String(text.prefix(120)))"
        case .steer(let text, let envelope):
            return "steer \(envelope == nil ? "" : "(voice) ")\(String(text.prefix(120)))"
        case .abort: return "abort"
        }
    }
}

private func liveEndpoint() -> HTTPChatEndpoint? {
    let environment = ProcessInfo.processInfo.environment
    guard
        let urlText = environment[VoiceSim.llmURLVariable],
        let url = URL(string: urlText),
        url.scheme != nil,
        let model = environment[VoiceSim.llmModelVariable], !model.isEmpty
    else {
        return nil
    }
    return HTTPChatEndpoint(
        baseURL: url,
        apiKey: environment[VoiceSim.apiKeyVariable] ?? "",
        model: model
    )
}

private func runLive(_ options: VoiceSim.Options) async -> Int32 {
    guard let endpoint = liveEndpoint() else {
        FileHandle.standardError.write(
            "voice-sim --live needs \(VoiceSim.llmURLVariable), \(VoiceSim.apiKeyVariable), and \(VoiceSim.llmModelVariable) set.\n".data(using: .utf8)!
        )
        return 2
    }

    // Throwaway session in a scratch directory, created and driven only by this probe
    // (same hygiene as the S1 spike).
    let workDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("prime-call-voice-sim-\(UUID().uuidString.prefix(8))")
    do {
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    } catch {
        FileHandle.standardError.write("voice-sim --live: cannot create scratch dir: \(error)\n".data(using: .utf8)!)
        return 1
    }

    let socket: DaemonClient.Configuration.SocketSource = options.socketPath.map { .path($0) } ?? .discover()
    let client = DaemonClient(
        clientId: "prime-call-probe",
        configuration: DaemonClient.Configuration(socket: socket)
    )

    print("voice-sim (live) — typed-as-speech on a throwaway session (issue #13)")
    print("")

    do {
        try await client.connect()
        var provider: String?
        var model: String?
        if let sessionModel = options.sessionModel {
            if let slash = sessionModel.firstIndex(of: "/") {
                provider = String(sessionModel[sessionModel.startIndex..<slash])
                model = String(sessionModel[sessionModel.index(after: slash)...])
            } else {
                model = sessionModel
            }
        }
        let created = try await client.createSession(cwd: workDir.path, provider: provider, model: model)
        _ = try await client.attach(to: created.activeSessionId)
        let sessionID = SessionID(created.activeSessionId)
        print("throwaway session: \(created.activeSessionId)")
        print("")

        let instructions = CallPrompts.foregroundVoiceSystemPrompt
            + "\n\nAutonomy soft gate: ask the user before starting or updating any task that writes files or runs destructive commands; for anything else, dispatch immediately."
        let pipe = EventPipe()
        let sim = LiveVoiceSim(
            sessionID: sessionID,
            client: client,
            foreground: TextForegroundProvider(
                configuration: TextForegroundProvider.Configuration(endpoint: endpoint, instructions: instructions),
                onEvent: { pipe.send($0) }
            ),
            digester: HTTPForegroundDigester(endpoint: endpoint)
        )

        // Pumps: foreground events and daemon events into the shared queue.
        let foregroundStream = pipe.open()
        let pumpForeground = Task {
            for await event in foregroundStream {
                sim.enqueue(.foreground(event))
            }
        }
        let daemonStream = await client.events()
        let pumpDaemon = Task {
            for await event in daemonStream {
                sim.enqueue(.worker(event))
            }
        }
        defer {
            pumpForeground.cancel()
            pumpDaemon.cancel()
            pipe.close()
        }

        // Enter Voice Mode, submit the typed utterance, and wait for the dispatched
        // turn to end — or hit the timeout, in which case we exit mid-flight.
        sim.enqueue(.ui(.voiceModeRequested))
        await sim.drain()
        try await Task.sleep(for: .milliseconds(300))
        await sim.drain()

        sim.log("submitting typed utterance: \"\(options.utterance)\"")
        _ = try await sim.submitTypedUtterance(options.utterance)

        let deadline = Date().addingTimeInterval(options.turnTimeout)
        while Date() < deadline {
            await sim.drain()
            if sim.sawTurnEnd { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        await sim.drain()

        // Exit: clean by construction — zero abort, held dispatch flushed (I13/I14),
        // unprocessed speech becomes a composer draft (I15).
        sim.log("ending voice mode")
        sim.enqueue(.ui(.textModeRequested))
        await sim.drain()
        try await Task.sleep(for: .milliseconds(300))
        await sim.drain()

        let draft = sim.pendingComposerDraft
        let checks: [Check] = [
            Check(
                name: "typed-as-speech dispatched a daemon command",
                passed: sim.dispatchedCommandCount >= 1,
                detail: "\(sim.dispatchedCommandCount) command(s) after the settle window"
            ),
            Check(
                name: "exit emitted zero abort (I13)",
                passed: sim.abortCommandCount == 0,
                detail: "aborts=\(sim.abortCommandCount)"
            ),
            Check(
                name: "exit returned cleanly to Text Mode",
                passed: sim.modeIsText && sim.foregroundStopped,
                detail: "mode text=\(sim.modeIsText), foreground stopped=\(sim.foregroundStopped)"
            ),
            Check(
                name: "no unprocessed speech silently lost (I15)",
                passed: draft == nil || !draft!.isEmpty,
                detail: draft.map { "composer draft: \"\(String($0.prefix(120)))\"" } ?? "no unprocessed speech at exit"
            ),
            Check(
                name: "invariants I1–I15 hold",
                passed: sim.violations.isEmpty,
                detail: sim.violations.isEmpty ? "no violations" : "\(sim.violations.count) violations, first: \(sim.violations[0])"
            ),
        ]

        try? await client.detach()
        await client.disconnect()
        return report("voice-sim (live) summary", checks)
    } catch {
        FileHandle.standardError.write("voice-sim --live failed: \(error)\n".data(using: .utf8)!)
        try? await client.detach()
        await client.disconnect()
        return 1
    }
}
