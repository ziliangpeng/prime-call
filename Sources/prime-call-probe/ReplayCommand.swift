import Foundation

import CallCore

// MARK: - JSONL decoding
//
// One event per line, in either of two forms:
//
//   Friendly scenario form (timestamps are virtual milliseconds):
//     {"t": 0, "worker": {"connected": {}}}
//     {"t": 900, "fg": {"userSpeechFinal": {"utteranceID": "fg-1", "transcript": "..."}}}
//   Native flight-recorder form (what `TimestampedEvent` itself encodes):
//     {"at": {"millisecondsSinceEpoch": 0}, "event": {"worker": {"connected": {}}}}

/// A replay JSONL decoding failure.
struct ReplayDecodeError: Error, Equatable {
    enum Problem: String, Equatable {
        case malformedJSON
        case notAnEventLine
    }

    let line: String
    let problem: Problem
}

/// The friendly form's line: `{"t": <ms>, "<category>": {...}}` with the same
/// category keys and payload shapes as the test scenarios.
private struct ReplayLine: Decodable {
    let t: Int64
    let event: CallEvent

    private enum CodingKeys: String, CodingKey {
        case t
        case audio, foreground = "fg", worker, timer, ui
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        t = try c.decode(Int64.self, forKey: .t)
        if let e = try c.decodeIfPresent(AudioEvent.self, forKey: .audio) {
            event = .audio(e)
        } else if let e = try c.decodeIfPresent(ForegroundEvent.self, forKey: .foreground) {
            event = .foreground(e)
        } else if let e = try c.decodeIfPresent(WorkerEvent.self, forKey: .worker) {
            event = .worker(e)
        } else if let e = try c.decodeIfPresent(TimerEvent.self, forKey: .timer) {
            event = .timer(e)
        } else if let e = try c.decodeIfPresent(UIEvent.self, forKey: .ui) {
            event = .ui(e)
        } else {
            throw ReplayDecodeError(line: "", problem: .notAnEventLine)
        }
    }
}

// MARK: - Replay engine

/// Replays events through the pure reducer and the invariant checker (I1-I15)
/// with a minimal deterministic runtime model: which playback epoch is active
/// (I1), which foreground response is streaming (I2), and which utterance has
/// frames on the air. It mirrors what the scripted test harness observes, minus
/// the fakes.
private struct ReplayEngine {
    struct RuntimeFacts {
        var activeEpoch: UtteranceID?
        var streaming: UtteranceID?
        var playing: UtteranceID?
    }

    var state = CallState()
    var reducer = CallReducer(sessionID: SessionID("session-replay"))
    var runtime = RuntimeFacts()

    mutating func step(_ event: TimestampedEvent) -> [InvariantViolation] {
        let previous = state
        var violations: [InvariantViolation] = []
        var observation = TransitionObservation()

        // Frames on the air before the transition, through the epoch gate (I1).
        if let playing = runtime.playing {
            if runtime.activeEpoch == playing {
                observation.emittedPlaybackEpochs = [playing]
            } else if let epoch = runtime.activeEpoch {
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
        observation.activeAudioEpoch = runtime.activeEpoch
        observation.responseInFlight = runtime.streaming != nil

        let (nextState, nextReducer, effects) = CallReducer.reduce(
            state: state,
            reducer: reducer,
            event: event
        )

        // Runtime-fact latencies for this transition: the coordinator emits flush
        // in the same step as the confirmed barge-in (0 ms) and the foreground
        // acknowledges tools immediately (I9). This replay counts no played audio,
        // so the truncate report is the honest 0 ms (I3).
        if case .audio(.bargeInConfirmed) = event.event, effects.contains(where: { effect in
            if case .flushPlayback = effect { return true }
            return false
        }) {
            observation.flushLatencyMilliseconds = 0
        }
        if case .foreground(.toolCall) = event.event {
            observation.toolAckLatencyMilliseconds = 0
        }
        if effects.contains(where: { effect in
            if case .truncate = effect { return true }
            return false
        }) {
            observation.truncateReportedMilliseconds = 0
            observation.actualPlayedMilliseconds = 0
        }

        violations.append(contentsOf: InvariantChecker.check(
            previous: previous,
            event: event,
            next: nextState,
            effects: effects,
            observation: observation
        ))

        state = nextState
        reducer = nextReducer
        apply(event: event.event, effects: effects)
        return violations
    }

    /// Mirrors the effect routing onto the runtime model, the same lifecycle the
    /// scripted harness tracks.
    private mutating func apply(event: CallEvent, effects: [CallEffect]) {
        for effect in effects {
            switch effect {
            case .foregroundStop:
                runtime.streaming = nil
                runtime.playing = nil
            case .speak(let utteranceID, _, _):
                runtime.streaming = utteranceID
            case .truncate(let utteranceID):
                if runtime.streaming == utteranceID { runtime.streaming = nil }
                if runtime.playing == utteranceID { runtime.playing = nil }
            case .flushPlayback(let utteranceID):
                if runtime.playing == utteranceID { runtime.playing = nil }
                if runtime.activeEpoch == utteranceID { runtime.activeEpoch = nil }
            case .setPlaybackEpoch(let utteranceID):
                runtime.activeEpoch = utteranceID
            default:
                break
            }
        }
        // Only agent speech the reducer actually accepted (it owns the floor) puts
        // frames on the air; ignored lifecycle events never do.
        switch event {
        case .foreground(.agentSpeechStarted(let utteranceID, _)):
            var accepted = false
            if case .agent(let activeID, _) = state.voice?.floor, activeID == utteranceID {
                accepted = true
            }
            if accepted {
                runtime.streaming = utteranceID
                runtime.playing = utteranceID
            }
        case .foreground(.agentSpeechEnded(let utteranceID)):
            if runtime.streaming == utteranceID { runtime.streaming = nil }
        case .audio(.playbackDrained(let utteranceID)):
            if runtime.playing == utteranceID { runtime.playing = nil }
        default:
            break
        }
    }
}

// MARK: - Command

/// `prime-call-probe replay` — deterministic JSONL replay through `CallReducer`
/// and `InvariantChecker` (I1-I15). Prints a summary; exits 0 on zero violations,
/// 1 on any violation, 2 on usage or decode errors.
enum ReplayCommand {
    struct Summary: Equatable, Sendable {
        let events: Int
        let violations: [InvariantViolation]

        var exitCode: Int32 { violations.isEmpty ? 0 : 1 }
    }

    static let usage = """
    replay - replay an event JSONL trace through CallReducer + InvariantChecker (I1-I15)

    USAGE: prime-call-probe replay <file.jsonl>
           prime-call-probe replay --builtin

    The file holds one event per line in the friendly scenario form
    ({"t": <ms>, "<category>": {...}}) or the native TimestampedEvent codec
    form. Prints a per-violation list and a summary line; exits 0 when the
    trace produces zero invariant violations, 1 when it produces any, and 2
    on usage or decode errors. --builtin replays the built-in self-check
    trace instead of a file.
    """

    /// The built-in self-check trace: enter Voice Mode mid-run, catch up on the
    /// worker transcript, speak the final result, deliver it, and exit cleanly.
    static let builtinTrace = """
    {"t":0,"worker":{"connected":{}}}
    {"t":100,"ui":{"composerSubmitted":{"text":"Draft the weekly report."}}}
    {"t":300,"worker":{"turnStarted":{"turnID":"wturn-1","wokenBy":{"userTurn":{"turnID":"turn-1"}}}}}
    {"t":500,"worker":{"transcriptAppended":{"_0":{"id":"msg-1","seq":1,"role":"assistant","text":"On it — drafting the outline.","at":{"millisecondsSinceEpoch":500},"taskID":"task-1","turnID":"wturn-1"}}}}
    {"t":1000,"worker":{"childSpawned":{"childID":"child-1","taskID":"task-1"}}}
    {"t":1500,"worker":{"transcriptAppended":{"_0":{"id":"msg-2","seq":2,"role":"assistant","text":"Hidden note: compile metrics.","at":{"millisecondsSinceEpoch":1500},"taskID":"task-1","turnID":"wturn-1"}}}}
    {"t":2000,"ui":{"voiceModeRequested":{}}}
    {"t":2010,"fg":{"connected":{"providerID":"builtin-replay"}}}
    {"t":2100,"worker":{"childProgress":{"childID":"child-1"}}}
    {"t":3000,"worker":{"transcriptAppended":{"_0":{"id":"msg-3","seq":3,"role":"assistant","text":"Outline drafted; writing sections.","at":{"millisecondsSinceEpoch":3000},"taskID":"task-1","turnID":"wturn-1"}}}}
    {"t":4000,"worker":{"turnEnded":{"turnID":"wturn-1","finalText":"Draft is ready for review."}}}
    {"t":4100,"fg":{"agentSpeechStarted":{"utteranceID":"utt-1","kind":"final"}}}
    {"t":4600,"fg":{"agentSpeechEnded":{"utteranceID":"utt-1"}}}
    {"t":5200,"audio":{"playbackDrained":{"utteranceID":"utt-1"}}}
    {"t":6000,"ui":{"textModeRequested":{}}}
    """

    static func run(_ arguments: [String]) -> Int32 {
        switch arguments.first {
        case nil, "--builtin":
            do {
                return printSummary(try replay(text: builtinTrace), label: "builtin self-check trace")
            } catch {
                fail("built-in trace failed to decode: \(error)")
                return 2
            }
        case "--help", "-h":
            print(usage)
            return 0
        case let path?:
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
                fail("cannot read file: \(path)")
                return 2
            }
            do {
                return printSummary(try replay(text: text), label: path)
            } catch {
                fail("\(path): \(error)")
                return 2
            }
        }
    }

    /// Replays the built-in self-check trace; returns the summary the tests assert on.
    static func runBuiltin() throws -> Summary {
        try replay(text: builtinTrace)
    }

    /// Decodes and replays a whole JSONL trace. Blank lines are skipped.
    static func replay(text: String) throws -> Summary {
        var events: [TimestampedEvent] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            events.append(try decodeLine(String(line)))
        }
        var engine = ReplayEngine()
        var violations: [InvariantViolation] = []
        for event in events {
            violations.append(contentsOf: engine.step(event))
        }
        return Summary(events: events.count, violations: violations)
    }

    /// Decodes one JSONL line; accepts both the friendly and native forms.
    static func decodeLine(_ raw: String) throws -> TimestampedEvent {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard let data = trimmed.data(using: .utf8) else {
            throw ReplayDecodeError(line: raw, problem: .malformedJSON)
        }
        if let line = try? JSONDecoder().decode(ReplayLine.self, from: data) {
            return TimestampedEvent(at: Timestamp(millisecondsSinceEpoch: line.t), event: line.event)
        }
        if let event = try? JSONDecoder().decode(TimestampedEvent.self, from: data) {
            return event
        }
        throw ReplayDecodeError(line: raw, problem: .notAnEventLine)
    }

    @discardableResult
    private static func printSummary(_ summary: Summary, label: String) -> Int32 {
        for violation in summary.violations {
            print("violation: \(violation)")
        }
        print("replay \(label): \(summary.events) events, \(summary.violations.count) violations")
        return summary.exitCode
    }

    private static func fail(_ message: String) {
        FileHandle.standardError.write("prime-call-probe replay: \(message)\n".data(using: .utf8)!)
    }
}
