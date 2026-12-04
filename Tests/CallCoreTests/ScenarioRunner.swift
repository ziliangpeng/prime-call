import Foundation
@testable import CallCore

// MARK: - Scenario JSONL format (issue #10)
//
// One event per line, timestamps in virtual milliseconds since the scenario epoch:
//
//     {"t": 0,    "worker": {"connected": {}}}
//     {"t": 100,  "ui":     {"voiceModeRequested": {}}}
//     {"t": 900,  "fg":     {"userSpeechFinal": {"utteranceID": "fg-1", "transcript": "..."} } }
//     {"t": 2200, "timer":  {"settleWindowElapsed": {}}}
//     {"t": 5200, "audio":  {"playbackDrained": {"utteranceID": "utt-1"}}}
//
// Category keys: `ui`, `audio`, `fg` (foreground), `worker`, `timer`. Payloads are
// exactly the `Codable` shape of the corresponding `CallCore` event enum (cases with
// one unlabeled payload, like `transcriptAppended`, nest it under `_0`). Lines may
// alternatively use the native `TimestampedEvent` encoding (what the flight recorder
// will emit), so recorded traces replay through the same runner.

/// A scenario line decoded from the friendly JSONL form: `{"t": <ms>, "<category>": {...}}`.
struct ScenarioLine: Decodable {
    let t: Int64
    let event: ScenarioEvent

    private enum CodingKeys: String, CodingKey {
        case t
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        t = try c.decode(Int64.self, forKey: .t)
        // The category key lives at the top level of the line, next to `t`; the
        // event decoder builds its own container over the same object and ignores
        // the extra `t` key.
        event = try ScenarioEvent(from: decoder)
    }
}

/// The friendly mirror of `CallEvent`: same cases, single-key payload encoding
/// without the wrapper `CallEvent`'s synthesized codec produces.
enum ScenarioEvent: Decodable {
    case audio(AudioEvent)
    case foreground(ForegroundEvent)
    case worker(WorkerEvent)
    case timer(TimerEvent)
    case ui(UIEvent)

    var callEvent: CallEvent {
        switch self {
        case .audio(let e): .audio(e)
        case .foreground(let e): .foreground(e)
        case .worker(let e): .worker(e)
        case .timer(let e): .timer(e)
        case .ui(let e): .ui(e)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case audio, foreground = "fg", worker, timer, ui
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let e = try c.decodeIfPresent(AudioEvent.self, forKey: .audio) {
            self = .audio(e)
        } else if let e = try c.decodeIfPresent(ForegroundEvent.self, forKey: .foreground) {
            self = .foreground(e)
        } else if let e = try c.decodeIfPresent(WorkerEvent.self, forKey: .worker) {
            self = .worker(e)
        } else if let e = try c.decodeIfPresent(TimerEvent.self, forKey: .timer) {
            self = .timer(e)
        } else if let e = try c.decodeIfPresent(UIEvent.self, forKey: .ui) {
            self = .ui(e)
        } else {
            throw ScenarioDecodeError(line: "", problem: .unknownCategory)
        }
    }
}

/// A scenario JSONL decoding failure.
struct ScenarioDecodeError: Error, Equatable {
    enum Problem: String, Equatable {
        case blankLine
        case malformedJSON
        case unknownCategory
        case notAScenarioLine
    }

    let line: String
    let problem: Problem
}

// MARK: - CallHarness: reducer + fakes + invariants

/// Drives the pure reducer one event at a time (issue #10).
///
/// For every step it:
/// 1. emits the playback frames currently on the air through `FakeAudio`'s epoch
///    gate (I1) and captures the pre-transition runtime facts into a
///    `TransitionObservation`;
/// 2. runs `CallReducer.reduce`;
/// 3. runs `InvariantChecker.check` (I1-I15) on the transition;
/// 4. routes every effect into the fakes, the virtual timer queue, and the sidecar
///    log, and tracks which foreground response is in flight (I2) and which playback
///    is on the air (I1).
struct CallHarness {
    var state = CallState()
    var reducer = CallReducer(sessionID: SessionID("session-alpha"))
    let clock = VirtualClock()
    let daemon = FakeDaemon()
    let foreground = FakeForeground()
    let audio = FakeAudio()
    var timerQueue = VirtualTimerQueue()

    private(set) var effectsLog: [CallEffect] = []
    private(set) var violations: [InvariantViolation] = []
    private(set) var sidecarLog: [VoiceSidecarRecord] = []
    private(set) var stepCount = 0
    private(set) var lastStepEffects: [CallEffect] = []
    /// True when the last step's `.foregroundStart` was refused by the fake
    /// (scripted entry failure the runtime must surface as a disconnect).
    private(set) var lastStartFailed = false
    /// The utterance the foreground provider is currently streaming (I2).
    private(set) var streamingResponse: UtteranceID?
    /// The utterance whose playback frames are currently on the air (I1).
    private(set) var playingUtterance: UtteranceID?

    init() {}

    /// Replays one event at virtual time `at` and returns the emitted effects.
    @discardableResult
    mutating func step(_ at: Timestamp, _ event: CallEvent) async -> [CallEffect] {
        let previous = state
        let timestamped = TimestampedEvent(at: at, event: event)
        if at.millisecondsSinceEpoch > clock.now().millisecondsSinceEpoch {
            clock.advance(byMilliseconds: at.millisecondsSinceEpoch - clock.now().millisecondsSinceEpoch)
        }

        // Frames on the air before the transition, through the epoch gate (I1).
        var observation = TransitionObservation()
        if let playing = playingUtterance {
            if audio.emitPlaybackFrames(utteranceID: playing) {
                observation.emittedPlaybackEpochs = [playing]
            } else if let epoch = audio.activeEpoch {
                violations.append(InvariantViolation(
                    invariant: .i1,
                    message: "Playback frames for \(playing) refused: active epoch is \(epoch)"
                ))
            } else {
                violations.append(InvariantViolation(
                    invariant: .i1,
                    message: "Playback frames for \(playing) refused: no active epoch"
                ))
            }
        }
        observation.activeAudioEpoch = audio.activeEpoch
        observation.responseInFlight = streamingResponse != nil

        // Reduce.
        let (nextState, nextReducer, effects) = CallReducer.reduce(
            state: state,
            reducer: reducer,
            event: timestamped
        )
        state = nextState
        reducer = nextReducer
        lastStepEffects = effects

        // Runtime-fact latencies for this transition: the coordinator emits flush and
        // truncate in the same step as the confirmed barge-in (0 ms), the provider
        // acknowledges tools immediately (I9), and the truncate report is the honest
        // played position (I3).
        if case .audio(.bargeInConfirmed) = event, effects.contains(where: {
            if case .flushPlayback = $0 { return true }
            return false
        }) {
            observation.flushLatencyMilliseconds = 0
        }
        if case .foreground(.toolCall) = event {
            observation.toolAckLatencyMilliseconds = 0
        }
        for effect in effects {
            if case .truncate(let utteranceID) = effect {
                observation.truncateReportedMilliseconds = audio.playedMilliseconds(utteranceID: utteranceID)
                observation.actualPlayedMilliseconds = audio.playedMilliseconds(utteranceID: utteranceID)
            }
        }

        violations.append(contentsOf: InvariantChecker.check(
            previous: previous,
            event: timestamped,
            next: nextState,
            effects: effects,
            observation: observation
        ))

        await applyEffects(effects)
        trackPlaybackWindows(event: event, effects: effects)
        effectsLog.append(contentsOf: effects)
        stepCount += 1
        return effects
    }

    // MARK: Effect routing

    private mutating func applyEffects(_ effects: [CallEffect]) async {
        timerQueue.apply(effects)
        for effect in effects {
            switch effect {
            case .daemonCommand(let turnID, let command):
                daemon.record(turnID: turnID, command: command)
            case .cancelForegroundTurn:
                break // no provider task in the harness; the fuzz world reacts in afterStep
            case .foregroundStart(let sessionID, let segmentID, let board):
                lastStartFailed = false
                do {
                    try await foreground.start(sessionID: sessionID, segmentID: segmentID, board: board)
                } catch {
                    lastStartFailed = true
                }
            case .foregroundStop:
                await foreground.stop()
                streamingResponse = nil
                playingUtterance = nil
            case .speak(let utteranceID, let text, let kind):
                try? await foreground.speak(utteranceID: utteranceID, text: text, kind: kind)
                streamingResponse = utteranceID
            case .truncate(let utteranceID):
                try? await foreground.truncate(utteranceID: utteranceID)
                if streamingResponse == utteranceID { streamingResponse = nil }
                if playingUtterance == utteranceID { playingUtterance = nil }
            case .startCapture:
                try? await audio.startCapture()
            case .stopCapture:
                await audio.stopCapture()
            case .duckPlayback(let decibels):
                await audio.duckPlayback(decibels: decibels)
            case .flushPlayback(let utteranceID):
                await audio.flushPlayback(utteranceID: utteranceID)
                if playingUtterance == utteranceID { playingUtterance = nil }
            case .setPlaybackEpoch(let utteranceID):
                await audio.setPlaybackEpoch(utteranceID: utteranceID)
            case .sidecarAppend(let record):
                sidecarLog.append(record)
            case .scheduleTimer, .cancelTimer:
                break
            }
        }
    }

    /// Mirrors the foreground/audio lifecycle onto the harness's playback windows.
    /// Only transitions the reducer actually accepted (it owns the floor) open a
    /// playback window; events it ignored (for example a late agent lifecycle event
    /// after the segment ended) never put frames on the air.
    private mutating func trackPlaybackWindows(event: CallEvent, effects: [CallEffect]) {
        switch event {
        case .foreground(.agentSpeechStarted(let utteranceID, _)):
            var accepted = false
            if case .agent(let activeID, _) = state.voice?.floor, activeID == utteranceID {
                accepted = true
            }
            if accepted {
                streamingResponse = utteranceID
                playingUtterance = utteranceID
            }
        case .foreground(.agentSpeechEnded(let utteranceID)):
            if streamingResponse == utteranceID { streamingResponse = nil }
        case .audio(.playbackDrained(let utteranceID)):
            if playingUtterance == utteranceID { playingUtterance = nil }
        default:
            break
        }
    }
}

// MARK: - Scenario runner

/// Loads and replays JSONL scenario fixtures through `CallHarness`.
enum ScenarioRunner {
    static let scenarioNames: [String] = [
        "01-enter-mid-run",
        "02-exit-mid-flight",
        "03-reenter-3x",
        "04-barge-in-and-reoffer",
        "05-settle-window-void",
        "06-typed-passthrough-in-voice",
        "07-tracked-child-vs-heartbeat",
        "08-reconnect-and-rollover",
    ]

    /// Decodes one JSONL line into a `TimestampedEvent`. Accepts the friendly
    /// scenario form and the native `TimestampedEvent` codec form.
    static func decodeLine(_ raw: String) throws -> TimestampedEvent {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            throw ScenarioDecodeError(line: raw, problem: .blankLine)
        }
        guard let data = trimmed.data(using: .utf8) else {
            throw ScenarioDecodeError(line: raw, problem: .malformedJSON)
        }
        if let line = try? JSONDecoder().decode(ScenarioLine.self, from: data) {
            return TimestampedEvent(
                at: Timestamp(millisecondsSinceEpoch: line.t),
                event: line.event.callEvent
            )
        }
        if let event = try? JSONDecoder().decode(TimestampedEvent.self, from: data) {
            return event
        }
        throw ScenarioDecodeError(line: raw, problem: .notAScenarioLine)
    }

    /// Loads a scenario fixture from `Tests/CallCoreTests/Fixtures/Scenarios/<name>.jsonl`
    /// (SwiftPM copies the directory's contents into the test bundle under
    /// `Scenarios/`).
    static func load(_ name: String) throws -> [TimestampedEvent] {
        guard let url = Bundle.module.url(
            forResource: name,
            withExtension: "jsonl",
            subdirectory: "Scenarios"
        ) else {
            throw ScenarioDecodeError(line: name, problem: .notAScenarioLine)
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        return try text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0) }
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { try decodeLine($0) }
    }

    /// Replays a scenario through a fresh harness, asserting nothing here — the
    /// caller inspects the returned harness (state, effects, violations).
    static func replay(_ name: String) async throws -> CallHarness {
        var harness = CallHarness()
        for event in try load(name) {
            _ = await harness.step(event.at, event.event)
        }
        return harness
    }
}

// MARK: - Shared effect filters

func daemonCommands(in effects: [CallEffect]) -> [(turnID: TurnID, command: DaemonCommand)] {
    effects.compactMap { eff in
        if case .daemonCommand(let turnID, let command) = eff { return (turnID, command) }
        return nil
    }
}

func speakRequests(in effects: [CallEffect]) -> [(utteranceID: UtteranceID, text: String, kind: UtteranceKind)] {
    effects.compactMap { eff in
        if case .speak(let utteranceID, let text, let kind) = eff { return (utteranceID, text, kind) }
        return nil
    }
}

func segmentStartRecords(in effects: [CallEffect]) -> [VoiceSidecarRecord.SegmentStart] {
    effects.compactMap { eff in
        if case .sidecarAppend(.segmentStart(let record)) = eff { return record }
        return nil
    }
}

func segmentEndRecords(in effects: [CallEffect]) -> [VoiceSidecarRecord.SegmentEnd] {
    effects.compactMap { eff in
        if case .sidecarAppend(.segmentEnd(let record)) = eff { return record }
        return nil
    }
}

func voiceOnlyRecords(in effects: [CallEffect]) -> [VoiceSidecarRecord.VoiceOnlyMessage] {
    effects.compactMap { eff in
        if case .sidecarAppend(.voiceOnlyMessage(let record)) = eff { return record }
        return nil
    }
}

func userUtteranceRecordsIn(_ effects: [CallEffect]) -> [VoiceSidecarRecord.UserUtterance] {
    effects.compactMap { eff in
        if case .sidecarAppend(.userUtterance(let record)) = eff { return record }
        return nil
    }
}
