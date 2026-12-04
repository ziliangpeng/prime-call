import Testing
import Foundation
@testable import CallCore

// MARK: - SplitMix64: the only random source (issue #10)
//
// Deterministic PRNG (SplitMix64). The fuzz harness uses zero
// `SystemRandomNumberGenerator`: every seed fully determines its event stream, and a
// failing seed reproduces byte-exactly.

/// SplitMix64: sequential-seed friendly, deterministic, tiny. Not cryptographic.
struct SplitMix64: Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform integer in `range`.
    mutating func int(in range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.count))
    }

    /// Uniform integer in `range`, as milliseconds.
    mutating func ms(in range: ClosedRange<Int>) -> Int64 {
        Int64(int(in: range))
    }

    /// True with probability `numerator / denominator`.
    mutating func chance(_ numerator: Int, _ denominator: Int) -> Bool {
        int(in: 0...(denominator - 1)) < numerator
    }

    /// Picks a value by weight; every candidate must have a positive total.
    mutating func pickWeighted<Value>(_ candidates: [(weight: Int, value: Value)]) -> Value {
        let total = candidates.reduce(0) { $0 + $1.weight }
        var roll = Int(next() % UInt64(total))
        for candidate in candidates where candidate.weight > 0 {
            if roll < candidate.weight { return candidate.value }
            roll -= candidate.weight
        }
        return candidates.last!.value
    }

    /// Picks a uniform element.
    mutating func pick<Element>(_ elements: [Element]) -> Element {
        elements[int(in: 0...(elements.count - 1))]
    }
}

// MARK: - Fuzz world

/// One pending event in the fuzz world's virtual timeline. `order` breaks timestamp
/// ties deterministically (scheduling order); `chain` names the follow-up chain the
/// event belongs to ("fg utterance" or "worker:turn"), so a truncate or flush can
/// cancel the rest of that chain.
private struct FuzzPendingEvent {
    let at: Int64
    let order: Double
    let event: CallEvent
    let chain: String?
}

/// Synthetic content vocabulary for fuzz texts (all synthetic, unique per counter).
private enum FuzzText {
    static let phrases = [
        "rebuild the index", "summarize the thread", "check the logs",
        "draft the memo", "run the tests", "tidy the workspace",
        "review the diff", "plan the rollout",
    ]

    static func request(_ n: Int, _ phrase: String) -> String {
        "Fuzz request \(n): \(phrase)"
    }
}

/// The seeded interleaving fuzz world (issue #10).
///
/// Simulates a realistic runtime around the pure reducer: a user (mode switches,
/// speech, barge-ins, typed input, Stop), the foreground voice provider (streaming
/// lifecycles, tool calls, entry failures, connection drops), the daemon (turn
/// chains, tracked-child wakeups, unsolicited heartbeats, outages, replayed event
/// prefixes), and the timer queue. All interleaving decisions come from the injected
/// `SplitMix64`; the wall clock is never read and nothing ever sleeps.
///
/// Realism constraints that keep the stream inside the daemon/ provider contracts
/// (so a violation is a reducer bug, not an impossible input):
/// - each worker turn starts once, appends at least one transcript message before it
///   ends (per-turn transcript watermarks advance), and ends once;
/// - transcript sequence numbers are strictly increasing; a "replay" re-emits an
///   exact recorded prefix of worker content events (the I8 reconnect case);
/// - worker lifecycle events (connected/disconnected/reconnecting/stalled) are never
///   replayed and carry distinct reasons;
/// - the foreground streams one response at a time, and user speech during agent
///   playback goes through the two-stage barge-in.
struct FuzzRuntime {
    var harness = CallHarness()
    private var rng: SplitMix64
    private var clockMs: Int64 = 0
    private var pending: [FuzzPendingEvent] = []
    private var nextOrder = 0.0
    private let maxSteps: Int

    // World counters and bookkeeping.
    private var fgUtteranceN = 0
    private var workerTurnN = 0
    private var transcriptSeq: Int64 = 0
    private var messageN = 0
    private var childN = 0
    private var textN = 0
    private var outageN = 0
    private var phraseN = 0
    private var openTurns: [TurnID] = []
    private var workerHistory: [WorkerEvent] = []
    /// The foreground user turn currently in flight (issue #34): set when its
    /// `userSpeechFinal` was applied, cleared by its `turnFinished`. The
    /// press-cancels rule cancels its pending replies.
    private var activeTurnUtterance: UtteranceID?
    /// The pending reply chain ids of the in-flight foreground turn.
    private var activeTurnReplyChains: [String] = []
    private(set) var appliedSteps = 0
    private(set) var trace: [(at: Int64, event: CallEvent)] = []
    /// Issue #34 invariant tracking: when the Floor first became stuck without
    /// audio (`.thinking`, or a silent `.agent`), in virtual ms.
    private var floorStuckSinceMs: Int64?
    /// Issue #34 invariant violations across the run (empty in a healthy run).
    private(set) var floorStuckViolations: [String] = []

    init(seed: UInt64) {
        rng = SplitMix64(seed: seed)
        maxSteps = 40 + rng.int(in: 0...20)
    }

    /// Runs the world until `maxSteps` events have been applied to the reducer.
    mutating func run() async {
        enqueue(at: 0, .worker(.connected))
        while appliedSteps < maxSteps {
            advanceClock()
            fireDueTimers()
            act()
            await drain()
        }
    }

    // MARK: Clock

    private mutating func advanceClock() {
        clockMs += rng.ms(in: 30...400)
        // Medium jumps let speech TTLs, milestone spacing, and settle windows elapse.
        if rng.chance(3, 100) {
            clockMs += rng.ms(in: 2_000...20_000)
        }
        // Rare large jumps reach the 55-minute rollover window.
        if rng.chance(1, 120) {
            clockMs += rng.ms(in: 30...70) * 60_000
        }
    }

    private mutating func fireDueTimers() {
        let due = harness.timerQueue.dueTimers(at: ts(clockMs))
        for event in due {
            enqueue(at: event.at.millisecondsSinceEpoch, event.event)
        }
    }

    // MARK: Pending timeline

    private mutating func enqueue(at: Int64, _ event: CallEvent, chain: String? = nil) {
        nextOrder += 1
        insert(FuzzPendingEvent(at: at, order: nextOrder, event: event, chain: chain))
    }

    private mutating func insert(_ entry: FuzzPendingEvent) {
        if let index = pending.firstIndex(where: { ($0.at, $0.order) > (entry.at, entry.order) }) {
            pending.insert(entry, at: index)
        } else {
            pending.append(entry)
        }
    }

    /// Cancels every pending event of a chain (a truncated/flushed stream stops).
    private mutating func cancelChain(_ chain: String) {
        pending.removeAll { $0.chain == chain }
    }

    // MARK: Actions

    private enum Action {
        case enterVoice, exitVoice, typedComposer, stopPressed
        case speakTurn, bargeIn
        case workerContent, heartbeatTurn, workerOutage, replayPrefix
        case foregroundDrop, noise
        case pushToTalkPress
    }

    private mutating func act() {
        switch pickAction() {
        case .enterVoice:
            enqueue(at: clockMs, .ui(.voiceModeRequested))
        case .exitVoice:
            enqueue(at: clockMs, .ui(.textModeRequested))
        case .typedComposer:
            let text = FuzzText.request(textN, nextPhrase())
            textN += 1
            enqueue(at: clockMs, .ui(.composerSubmitted(text: text)))
        case .stopPressed:
            enqueue(at: clockMs, .ui(.stopPressed))
        case .speakTurn:
            speakTurn()
        case .bargeIn:
            bargeIn()
        case .workerContent:
            workerContent()
        case .heartbeatTurn:
            heartbeatTurn()
        case .workerOutage:
            workerOutage()
        case .replayPrefix:
            replayPrefix()
        case .foregroundDrop:
            foregroundDrop()
        case .noise:
            noise()
        case .pushToTalkPress:
            pushToTalkPress()
        }
    }

    /// A push-to-talk press (issue #34 A2): the hold begins immediately and
    /// its release is always scheduled — like the real controller, a press
    /// without its release never occurs. The press cancels whatever the agent
    /// had in flight (decided from the Floor), so the world cancels the
    /// active turn's pending replies when it sees the cancel effect.
    private mutating func pushToTalkPress() {
        // The played position of the interrupted utterance at press time
        // (issue #36): unknown when nothing is on the air, otherwise the
        // harness's honest played counter — sometimes past the 1 s
        // re-offer threshold, sometimes below it.
        let played: Int64?
        if harness.playingUtterance != nil, rng.chance(3, 4) {
            played = rng.chance(1, 2)
                ? rng.ms(in: 1_200...8_000)
                : rng.ms(in: 0...900)
        } else {
            played = nil
        }
        enqueue(at: clockMs, .ui(.pushToTalkPressed(interruptPlayedMilliseconds: played)))
        enqueue(at: clockMs + rng.ms(in: 60...1_200), .ui(.pushToTalkReleased))
    }

    private mutating func pickAction() -> Action {
        var candidates: [(weight: Int, value: Action)] = []
        var modeIsText = false
        var modeIsVoiceLike = false
        if case .text = harness.state.session.mode { modeIsText = true }
        if case .voice = harness.state.session.mode { modeIsVoiceLike = true }
        if case .enteringVoice = harness.state.session.mode { modeIsVoiceLike = true }
        var workerBusy = false
        switch harness.state.session.worker {
        case .running, .steerPending, .aborting: workerBusy = true
        default: break
        }

        if modeIsText { candidates.append((3, .enterVoice)) }
        if modeIsVoiceLike { candidates.append((3, .exitVoice)) }
        candidates.append((4, .typedComposer))
        if workerBusy { candidates.append((2, .stopPressed)) }
        if modeIsVoiceLike { candidates.append((8, .speakTurn)) }
        if modeIsVoiceLike, harness.streamingResponse != nil { candidates.append((4, .bargeIn)) }
        candidates.append((3, .workerContent))
        candidates.append((3, .heartbeatTurn))
        candidates.append((2, .workerOutage))
        if !workerHistory.isEmpty { candidates.append((4, .replayPrefix)) }
        if modeIsVoiceLike { candidates.append((2, .foregroundDrop)) }
        candidates.append((2, .noise))
        if modeIsVoiceLike { candidates.append((3, .pushToTalkPress)) }

        return rng.pickWeighted(candidates)
    }

    /// User speech: onset, final transcript, hangover end. Speech that starts while
    /// the agent is playing goes through the two-stage barge-in (A6).
    private mutating func speakTurn() {
        let utterance = UtteranceID("fg-\(nextFgUtterance())")
        let transcript = FuzzText.request(textN, nextPhrase())
        textN += 1
        if harness.playingUtterance != nil {
            enqueue(at: clockMs, .audio(.bargeInTentative))
            enqueue(at: clockMs + rng.ms(in: 60...250), .audio(.bargeInConfirmed))
        } else {
            enqueue(at: clockMs, .audio(.speechOnset))
        }
        let finalAt = clockMs + rng.ms(in: 300...700)
        enqueue(at: finalAt, .foreground(.userSpeechFinal(utteranceID: utterance, transcript: transcript)))
        enqueue(at: finalAt + rng.ms(in: 40...90), .audio(.speechEnded))
    }

    /// A hard barge-in while the agent streams; the user sometimes follows up.
    private mutating func bargeIn() {
        enqueue(at: clockMs, .audio(.bargeInTentative))
        enqueue(at: clockMs + rng.ms(in: 60...250), .audio(.bargeInConfirmed))
        if rng.chance(6, 10) {
            let utterance = UtteranceID("fg-\(nextFgUtterance())")
            let transcript = FuzzText.request(textN, nextPhrase())
            textN += 1
            let finalAt = clockMs + rng.ms(in: 300...700)
            enqueue(at: finalAt, .foreground(.userSpeechFinal(utteranceID: utterance, transcript: transcript)))
            enqueue(at: finalAt + rng.ms(in: 40...90), .audio(.speechEnded))
        }
    }

    /// Tracked-child bookkeeping and tracked-child-woken turns (A4 milestones).
    private mutating func workerContent() {
        let tracked = harness.state.session.trackedChildren
        if tracked.isEmpty {
            let child = ChildID("child-\(childN)")
            childN += 1
            enqueue(at: clockMs, .worker(.childSpawned(childID: child, taskID: lastTaskID)))
            return
        }
        let roll = rng.int(in: 0...9)
        let child = rng.pick(tracked).childID
        if roll < 4 {
            enqueue(at: clockMs, .worker(.childProgress(childID: child)))
        } else if roll < 7 {
            enqueue(at: clockMs, .worker(.childCompleted(childID: child)))
        } else {
            scheduleWorkerTurn(wokenBy: .trackedChild(childID: child), at: clockMs)
        }
    }

    /// An unrelated self-woken turn (standing heartbeat) — suppressed in Voice Mode.
    private mutating func heartbeatTurn() {
        let turn = TurnID("wturn-\(nextWorkerTurn())")
        enqueue(at: clockMs, .worker(.turnStarted(turnID: turn, wokenBy: .unsolicited(trigger: "heartbeat"))), chain: workerChain(turn))
        appendTranscriptMessage(turn: turn, at: clockMs + rng.ms(in: 100...500), text: "Heartbeat: still alive.")
        enqueue(
            at: clockMs + rng.ms(in: 300...1_500),
            .worker(.turnEnded(turnID: turn, finalText: "Heartbeat check \(workerTurnN) complete.")),
            chain: workerChain(turn)
        )
        openTurns.append(turn)
    }

    /// A daemon outage and recovery with a distinct reason.
    private mutating func workerOutage() {
        outageN += 1
        enqueue(at: clockMs, .worker(.disconnected(reason: "outage #\(outageN)")))
        enqueue(at: clockMs + rng.ms(in: 20...80), .worker(.reconnecting))
        enqueue(at: clockMs + rng.ms(in: 80...400), .worker(.connected))
    }

    /// Replays an exact recorded prefix of worker content events (the reconnect
    /// replay case, I8): transcript messages re-arrive with duplicate sequence
    /// numbers, turn starts re-arrive, turn ends re-arrive.
    private mutating func replayPrefix() {
        let count = min(workerHistory.count, rng.int(in: 1...6))
        for (index, event) in workerHistory.prefix(count).enumerated() {
            enqueue(at: clockMs + Int64(index), .worker(event))
        }
    }

    /// The foreground provider drops the connection mid-segment (A2 reconnect).
    private mutating func foregroundDrop() {
        outageN += 1
        enqueue(at: clockMs, .foreground(.disconnected(reason: "provider drop #\(outageN)")))
    }

    private mutating func noise() {
        switch rng.int(in: 0...4) {
        case 0: enqueue(at: clockMs, .ui(.pillTapped))
        case 1: enqueue(at: clockMs, .audio(.routeChanged))
        case 2: enqueue(at: clockMs, .audio(.speechEnded))
        case 3: enqueue(at: clockMs, .worker(.queueDepth(depth: 0)))
        default: enqueue(at: clockMs, .timer(.quietWindowElapsed))
        }
    }

    // MARK: Worker turn chains

    private mutating func scheduleWorkerTurn(wokenBy: WakeReason, at start: Int64) {
        let turn = TurnID("wturn-\(nextWorkerTurn())")
        enqueue(at: start + rng.ms(in: 50...400), .worker(.turnStarted(turnID: turn, wokenBy: wokenBy)), chain: workerChain(turn))
        var cursor = start
        let notes = rng.int(in: 1...3)
        for _ in 0..<notes {
            cursor += rng.ms(in: 200...800)
            appendTranscriptMessage(turn: turn, at: cursor, text: "Fuzz note \(messageN).")
        }
        var finalText = "Turn \(workerTurnN) finished: \(nextPhrase())."
        if rng.chance(1, 5) { finalText = "Turn \(workerTurnN) finished: which option do you prefer?" }
        enqueue(
            at: cursor + rng.ms(in: 300...1_500),
            .worker(.turnEnded(turnID: turn, finalText: finalText)),
            chain: workerChain(turn)
        )
        openTurns.append(turn)
    }

    private mutating func appendTranscriptMessage(turn: TurnID, at: Timestamp, text: String) {
        appendTranscriptMessage(turn: turn, at: at.millisecondsSinceEpoch, text: text)
    }

    private mutating func appendTranscriptMessage(turn: TurnID, at milliseconds: Int64, text: String) {
        transcriptSeq += 1
        messageN += 1
        enqueue(
            at: milliseconds,
            .worker(.transcriptAppended(TranscriptMessage(
                id: MessageID("msg-\(messageN)"),
                seq: transcriptSeq,
                role: .assistant,
                text: text,
                taskID: lastTaskID,
                turnID: turn,
                at: ts(milliseconds)
            ))),
            chain: workerChain(turn)
        )
    }

    // MARK: Drain: apply events, then run the follow-up hooks

    private mutating func drain() async {
        while appliedSteps < maxSteps, let entry = pending.first, entry.at <= clockMs {
            pending.removeFirst()
            let effects = await harness.step(ts(entry.at), entry.event)
            appliedSteps += 1
            trace.append((entry.at, entry.event))
            if let workerEvent = workerContentOf(entry.event) {
                workerHistory.append(workerEvent)
            }
            afterStep(entry: entry, effects: effects)
            checkFloorStuckInvariant(at: entry.at)
        }
    }

    /// Issue #34 fuzz invariant: the Floor never stays non-open for more than
    /// `CallReducer.floorStuckMilliseconds` virtual milliseconds without
    /// audio. "Stuck" means `.thinking`, or `.agent` whose audio never
    /// started (the silent digest/TTS phase); `.user` (the user is talking),
    /// `.draining` and a playing `.agent` are legitimate non-open states, and
    /// user speech resets the clock (the user is being served). Both the
    /// terminal events (`turnFinished`, `speakFailed`, `playbackDrained`) and
    /// the `floorStuck` watchdog backstop keep this bound.
    private mutating func checkFloorStuckInvariant(at nowMs: Int64) {
        var stuck = false
        if let voice = harness.state.voice {
            switch voice.floor {
            case .thinking:
                stuck = true
            case .agent:
                stuck = harness.playingUtterance == nil
            case .open, .user, .draining:
                stuck = false
            }
        }
        if !stuck {
            floorStuckSinceMs = nil
            return
        }
        if floorStuckSinceMs == nil {
            floorStuckSinceMs = nowMs
        }
        let bound = CallReducer.floorStuckMilliseconds
        if nowMs - floorStuckSinceMs! > bound {
            floorStuckViolations.append(
                "Floor stuck without audio for \(nowMs - floorStuckSinceMs!) ms (bound \(bound) ms), floor=\(String(describing: harness.state.voice?.floor)), since=\(floorStuckSinceMs!) ms"
            )
        }
    }

    private func workerContentOf(_ event: CallEvent) -> WorkerEvent? {
        if case .worker(let workerEvent) = event {
            switch workerEvent {
            case .transcriptAppended, .turnStarted, .turnEnded,
                 .childSpawned, .childProgress, .childCompleted:
                return workerEvent
            default:
                return nil
            }
        }
        return nil
    }

    /// Event-driven and effect-driven follow-ups: the world reacts exactly like the
    /// real runtime would (provider streams, daemon turns, provider connect).
    private mutating func afterStep(entry: FuzzPendingEvent, effects: [CallEffect]) {
        let at = entry.at

        // Event hooks.
        switch entry.event {
        case .foreground(.userSpeechFinal(let utteranceID, let transcript)):
            respondToUserSpeech(utteranceID: utteranceID, transcript: transcript, at: at)
        case .foreground(.agentSpeechStarted(let utteranceID, _)):
            enqueue(
                at: at + rng.ms(in: 150...600),
                .foreground(.agentSpeechEnded(utteranceID: utteranceID)),
                chain: utteranceID.rawValue
            )
        case .foreground(.agentSpeechEnded(let utteranceID)):
            enqueue(
                at: at + rng.ms(in: 100...400),
                .audio(.playbackDrained(utteranceID: utteranceID)),
                chain: utteranceID.rawValue
            )
        case .worker(.turnStarted):
            // Coordinator contract: arm the first liveness beat when a turn runs.
            if !harness.timerQueue.isArmed(kind: .livenessBeat) {
                harness.timerQueue.schedule(TimerRequest(
                    kind: .livenessBeat,
                    fireAt: ts(at + 25_000)
                ))
            }
        case .worker(.turnEnded(let turnID, _)):
            openTurns.removeAll { $0 == turnID }
            cancelChain(workerChain(turnID))
        case .foreground(.turnFinished(let utteranceID, _)):
            if activeTurnUtterance == utteranceID {
                activeTurnUtterance = nil
                activeTurnReplyChains = []
            }
        default:
            break
        }

        // Effect hooks.
        for effect in effects {
            switch effect {
            case .foregroundStart:
                if harness.lastStartFailed {
                    enqueue(at: at + rng.ms(in: 10...40), .foreground(.disconnected(reason: "entry failed: provider refused")))
                } else {
                    enqueue(at: at + rng.ms(in: 5...50), .foreground(.connected(providerID: "fake-voice")))
                }
            case .speak(let utteranceID, _, let kind):
                enqueue(
                    at: at + rng.ms(in: 30...90),
                    .foreground(.agentSpeechStarted(utteranceID: utteranceID, kind: kind)),
                    chain: utteranceID.rawValue
                )
            case .daemonCommand(let turnID, let command):
                switch command {
                case .prompt, .followUp, .steer:
                    scheduleWorkerTurn(wokenBy: .userTurn(turnID: turnID), at: at)
                case .abort:
                    if let open = openTurns.first {
                        // Each abort lands with its own final text, like a real
                        // daemon turn end (identical text + watermark would be an
                        // I8 duplicate by definition).
                        textN += 1
                        enqueue(
                            at: at + rng.ms(in: 100...400),
                            .worker(.turnEnded(turnID: open, finalText: "Cancelled by the user (request \(textN)).")),
                            chain: workerChain(open)
                        )
                    }
                    enqueue(at: at + rng.ms(in: 150...500), .worker(.queueDepth(depth: 0)))
                }
            case .truncate(let utteranceID):
                cancelChain(utteranceID.rawValue)
            case .flushPlayback(let utteranceID):
                cancelChain(utteranceID.rawValue)
            case .cancelForegroundTurn:
                // The press-cancels rule (issue #34): the in-flight turn's
                // pending replies never arrive. Its `turnFinished` still
                // does — exactly once, like the real providers (it is
                // unchained).
                for chain in activeTurnReplyChains {
                    cancelChain(chain)
                }
                activeTurnReplyChains = []
            case .foregroundStop:
                // The provider connection is gone: every foreground stream dies,
                // worker turns keep running.
                pending.removeAll { entry in
                    guard let chain = entry.chain else { return false }
                    return !chain.hasPrefix("worker:")
                }
            default:
                break
            }
        }
    }

    /// The foreground provider answers one finalized user utterance: a tool call, a
    /// direct spoken answer, or (rarely) nothing. No provider is connected outside
    /// Voice Mode, so an utterance the reducer ignored gets no response.
    private mutating func respondToUserSpeech(utteranceID: UtteranceID, transcript: String, at: Int64) {
        guard case .voice = harness.state.session.mode else {
            _ = utteranceID
            return
        }
        // This is now the in-flight foreground turn (issue #34): a later
        // press's cancel effect stops its pending replies.
        activeTurnUtterance = utteranceID
        activeTurnReplyChains = []
        let roll = rng.int(in: 0...99)
        let arguments: (name: String, json: String)
        switch roll {
        case 0..<35:
            arguments = ("start_task", #"{"instruction": "\#(transcript)"}"#)
        case 35..<45:
            arguments = ("update_task", #"{"instruction": "also \#(transcript)"}"#)
        case 45..<50:
            arguments = ("cancel_task", "{}")
        default:
            // The status tools are gone (issue #36): the provider either
            // dispatches work or answers directly from the live board.
            arguments = ("", "")
        }
        var spoke = false
        if !arguments.name.isEmpty {
            enqueue(
                at: at + rng.ms(in: 40...120),
                .foreground(.toolCall(name: arguments.name, argumentsJSON: arguments.json))
            )
            // The provider often confirms the tool call out loud (tools: none).
            if rng.chance(6, 10) {
                spoke = true
                let ack = UtteranceID("fg-\(nextFgUtterance())")
                activeTurnReplyChains.append(ack.rawValue)
                enqueue(
                    at: at + rng.ms(in: 80...250),
                    .foreground(.agentSpeechStarted(utteranceID: ack, kind: .smallTalk)),
                    chain: ack.rawValue
                )
            }
        } else if roll < 90 {
            // A direct spoken answer from the foreground voice itself.
            spoke = true
            let answer = UtteranceID("fg-\(nextFgUtterance())")
            activeTurnReplyChains.append(answer.rawValue)
            enqueue(
                at: at + rng.ms(in: 60...150),
                .foreground(.agentSpeechStarted(utteranceID: answer, kind: .smallTalk)),
                chain: answer.rawValue
            )
        }
        // Every turn ends with exactly one terminal event (issue #34), like
        // the real providers — unchained, so a truncation of the reply chain
        // can never swallow it and leave the Floor stuck.
        enqueue(
            at: at + rng.ms(in: 400...900),
            .foreground(.turnFinished(utteranceID: utteranceID, spoke: spoke))
        )
    }

    // MARK: Helpers

    private mutating func nextFgUtterance() -> Int {
        fgUtteranceN += 1
        return fgUtteranceN
    }

    private mutating func nextWorkerTurn() -> Int {
        workerTurnN += 1
        return workerTurnN
    }

    private mutating func nextPhrase() -> String {
        phraseN += 1
        return FuzzText.phrases[phraseN % FuzzText.phrases.count]
    }

    private var lastTaskID: TaskID? {
        harness.state.session.tasks.last(where: { $0.phase == .created || $0.phase == .running })?.id
            ?? harness.state.session.tasks.last?.id
    }

    private func workerChain(_ turn: TurnID) -> String {
        "worker:\(turn.rawValue)"
    }

    /// A compact, complete reproduction report for a failing seed.
    func reproductionReport() -> String {
        var lines = ["seed failed with \(harness.violations.count) violation(s) and \(floorStuckViolations.count) floor-stuck violation(s):"]
        for violation in harness.violations {
            lines.append("  \(violation)")
        }
        for violation in floorStuckViolations {
            lines.append("  [floor-stuck] \(violation)")
        }
        lines.append("applied \(appliedSteps) events (trace):")
        let encoder = JSONEncoder()
        for (index, item) in trace.enumerated() {
            let encoded = (try? encoder.encode(TimestampedEvent(at: ts(item.at), event: item.event)))
                .map { String(decoding: $0, as: UTF8.self) } ?? String(describing: item.event)
            lines.append("  \(index). t=\(item.at) \(encoded)")
        }
        return lines.joined(separator: "\n")
    }
}

private func ts(_ ms: Int64) -> Timestamp {
    Timestamp(millisecondsSinceEpoch: ms)
}

// MARK: - Fuzz tests

@Suite struct FuzzTests {

    static let seedCount = 2_000

    /// The seeded interleaving fuzz suite: 2,000 seeds, each 40-60 interleaved
    /// events across UI, audio, foreground, worker, timers, disconnects, barge-ins,
    /// mode switches, and transcript replays. `InvariantChecker` (I1-I15) runs after
    /// EVERY step; a failing seed prints its full reproduction trace.
    @Test func seededInterleavingFuzzAcrossTwoThousandSeedsYieldsZeroViolations() async {
        let started = DispatchTime.now()
        var failures: [String] = []
        var totalEvents = 0
        for seed in 0..<Self.seedCount {
            var runtime = FuzzRuntime(seed: UInt64(seed))
            await runtime.run()
            totalEvents += runtime.appliedSteps
            if !runtime.harness.violations.isEmpty || !runtime.floorStuckViolations.isEmpty {
                failures.append("seed \(seed):\n\(runtime.reproductionReport())")
            }
        }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000_000
        print(String(format: "fuzz: %d seeds, %d events, %.2fs total", Self.seedCount, totalEvents, elapsed))
        if !failures.isEmpty {
            let report = (["fuzz failures (reproduce a seed by running FuzzRuntime(seed:) alone):"]
                + failures.prefix(5)).joined(separator: "\n---\n")
            Issue.record(Comment(stringLiteral: report))
        }
        #expect(failures.isEmpty)
    }

    /// Same seed, same world: the fuzz is fully deterministic.
    @Test func fuzzIsDeterministicAcrossRunsOfTheSameSeed() async {
        var first = FuzzRuntime(seed: 42)
        await first.run()
        var second = FuzzRuntime(seed: 42)
        await second.run()

        #expect(first.harness.violations.isEmpty)
        #expect(second.harness.violations.isEmpty)
        #expect(first.floorStuckViolations.isEmpty)
        #expect(second.floorStuckViolations.isEmpty)
        #expect(first.harness.state == second.harness.state)
        #expect(first.harness.effectsLog == second.harness.effectsLog)
        #expect(first.harness.reducer == second.harness.reducer)
        #expect(first.trace.count == second.trace.count)
    }

    /// Sanity: the seeds actually exercise the machine — voice segments, worker
    /// commands, speech grants, playback flushes, turn cancels, push-to-talk
    /// presses, and transcript replay dedup all happen across the suite.
    @Test func fuzzSeedsExerciseVoiceSegmentsCommandsSpeechAndReplayDedup() async {
        var sawForegroundStart = false
        var sawDaemonCommand = false
        var sawSpeak = false
        var sawFlush = false
        var sawReplayedSeq = false
        var sawCancelForegroundTurn = false
        var sawPushToTalkPress = false
        var sawPushToTalkRelease = false
        for seed in 0..<64 {
            var runtime = FuzzRuntime(seed: UInt64(seed))
            await runtime.run()
            for effect in runtime.harness.effectsLog {
                switch effect {
                case .foregroundStart: sawForegroundStart = true
                case .daemonCommand: sawDaemonCommand = true
                case .speak: sawSpeak = true
                case .flushPlayback: sawFlush = true
                case .cancelForegroundTurn: sawCancelForegroundTurn = true
                default: break
                }
            }
            for item in runtime.trace {
                switch item.event {
                case .ui(.pushToTalkPressed): sawPushToTalkPress = true
                case .ui(.pushToTalkReleased): sawPushToTalkRelease = true
                default: break
                }
            }
            // A replayed transcript prefix arrives with a sequence number the
            // reducer has already seen (I8 reconnect dedup).
            var distinctSeqs: Set<Int64> = []
            for item in runtime.trace {
                if case .worker(.transcriptAppended(let message)) = item.event {
                    if distinctSeqs.contains(message.seq) { sawReplayedSeq = true }
                    distinctSeqs.insert(message.seq)
                }
            }
        }
        #expect(sawForegroundStart)
        #expect(sawDaemonCommand)
        #expect(sawSpeak)
        #expect(sawFlush)
        #expect(sawReplayedSeq)
        #expect(sawCancelForegroundTurn)
        #expect(sawPushToTalkPress)
        #expect(sawPushToTalkRelease)
    }
}
