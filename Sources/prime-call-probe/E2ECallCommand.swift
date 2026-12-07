import Foundation

import CallCore
import DaemonKit
import VoiceProviders

/// `prime-call-probe e2e-call`: a headless, multi-turn, end-to-end Prime Call session.
///
/// Everything between the user's mouth and the speaker is real except the audio hardware:
/// the local `prime-agent` daemon (a throwaway session), the F2 HTTP voice provider
/// (real STT, streaming chat, streaming TTS against the user's configured endpoint), the
/// `CallReducer`, the HTTP digester and the flight recorder. Each turn's text is spoken
/// with the macOS `say` command, converted to 24 kHz mono PCM16 and pushed through the
/// push-to-talk path; the TTS stream lands in a headless playback sink.
enum E2ECall {
    @MainActor
    static func run(_ arguments: [String]) async -> Int32 {
        let options: E2ECallOptions
        switch E2ECallOptions.parse(arguments) {
        case .help:
            print(E2ECallOptions.usage)
            return 0
        case .failure(let message):
            FileHandle.standardError.write(Data("e2e-call: \(message)\n\n\(E2ECallOptions.usage)\n".utf8))
            return 2
        case .run(let parsed):
            options = parsed
        }

        let turns: [E2ETurnSpec]
        let config: E2EResolvedConfig
        do {
            turns = try E2ETurnSpec.load(path: options.turnsFile)
            config = try E2EConfigLoader.resolve(
                configPath: options.configPath,
                environment: ProcessInfo.processInfo.environment
            )
        } catch {
            FileHandle.standardError.write(Data("e2e-call: \(error)\n".utf8))
            return 2
        }

        let outDir = options.outDir.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("prime-call-e2e-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let cwd = options.cwd.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("prime-call-e2e-cwd-\(UUID().uuidString.prefix(8))", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        } catch {
            FileHandle.standardError.write(Data("e2e-call: cannot create directories: \(error)\n".utf8))
            return 1
        }

        let socket: DaemonClient.Configuration.SocketSource = options.socketPath.map { .path($0) } ?? .discover()
        var clientConfiguration = DaemonClient.Configuration(socket: socket)
        clientConfiguration.reconnect = false
        let client = DaemonClient(clientId: "prime-call-probe-e2e", configuration: clientConfiguration)
        let rate = options.speechRate
        let runner = E2ECallRunner(
            config: config,
            options: options,
            outDir: outDir,
            cwd: cwd,
            client: client,
            transport: URLSessionHTTPTransport(),
            synthesize: { text in try await E2ESpeechSynthesizer.synthesize(text: text, wordsPerMinute: rate) },
            log: { print($0) }
        )

        let summary: E2ESummary
        do {
            summary = try await runner.run(turns: turns)
        } catch {
            FileHandle.standardError.write(Data("e2e-call failed: \(error)\n".utf8))
            return 1
        }

        let summaryURL = outDir.appendingPathComponent("summary.json")
        do {
            try summary.encoded().write(to: summaryURL, options: .atomic)
        } catch {
            FileHandle.standardError.write(Data("e2e-call: cannot write summary.json: \(error)\n".utf8))
            return 1
        }
        print("")
        print(E2ETable.render(summary))
        print("")
        print("summary: \(summaryURL.path)")
        print("debug:   \(outDir.appendingPathComponent("debug.jsonl").path)")
        print("voice:   \(outDir.appendingPathComponent("voice.jsonl").path)")
        return summary.passed ? 0 : 1
    }
}

// MARK: - Options

struct E2ECallOptions: Equatable {
    enum Parsed: Equatable {
        case help
        case failure(String)
        case run(E2ECallOptions)
    }

    var turnsFile = ""
    var cwd: String?
    var outDir: String?
    var model: String?
    var configPath: String?
    var speechRate = 180
    var socketPath: String?
    var keepSession = false
    var realtimePlayback = false

    static let usage = """
    e2e-call - headless end-to-end voice call against the real daemon and voice endpoint

    USAGE: prime-call-probe e2e-call --turns-file <turns.json> [options]

    Turns file: a JSON array; each turn is
      {"say": "text to speak", "expect": "foreground" | "worker_announcement", "timeoutSec": 120}
    "expect" defaults to "foreground" (wait until the reply has played) and "timeoutSec" to 120.
    "worker_announcement" also waits for the worker's turn to end and its spoken final to drain.

    Options:
      --turns-file <path>   The turns JSON (required).
      --cwd <dir>           Working directory of the throwaway session (default: a fresh temp dir).
      --out-dir <dir>       Where summary.json, debug.jsonl and voice.jsonl go (default: a temp dir).
      --model <p/m>         provider/model of the worker session.
      --config <path>       config.json (default: PRIME_CALL_CONFIG, else ~/.config/prime-call/config.json;
                            PRIME_CALL_LLM_URL / PRIME_CALL_LLM_MODEL / PRIME_CALL_API_KEY fill gaps).
      --speech-rate <wpm>   Speaking rate of `say` (default 180).
      --socket <path>       Daemon socket path (default: discover).
      --keep-session        Do not kill and delete the throwaway session afterwards.
      --realtime-playback   Drain each utterance after its audio duration instead of at once.
      --help                Show this help.

    Needs macOS `say` and `afconvert`. Exit code 0 only when every turn passes, no invariant
    is violated and Voice Mode ends with zero aborts.
    """

    static func parse(_ arguments: [String]) -> Parsed {
        var options = E2ECallOptions()
        var index = 0
        func value(_ flag: String) -> String? {
            guard index + 1 < arguments.count else { return nil }
            index += 1
            return arguments[index]
        }
        while index < arguments.count {
            let flag = arguments[index]
            switch flag {
            case "--help", "-h":
                return .help
            case "--keep-session":
                options.keepSession = true
            case "--realtime-playback":
                options.realtimePlayback = true
            case "--turns-file", "--cwd", "--out-dir", "--model", "--config", "--socket":
                guard let text = value(flag), !text.isEmpty else { return .failure("\(flag) needs a value") }
                switch flag {
                case "--turns-file": options.turnsFile = text
                case "--cwd": options.cwd = text
                case "--out-dir": options.outDir = text
                case "--model": options.model = text
                case "--config": options.configPath = text
                default: options.socketPath = text
                }
            case "--speech-rate":
                guard let text = value(flag), let rate = Int(text), (60...400).contains(rate) else {
                    return .failure("--speech-rate needs a number between 60 and 400")
                }
                options.speechRate = rate
            default:
                return .failure("unknown option \(flag)")
            }
            index += 1
        }
        guard !options.turnsFile.isEmpty else { return .failure("--turns-file is required") }
        return .run(options)
    }
}

// MARK: - Turns

struct E2ETurnSpec: Codable, Equatable, Sendable {
    enum Expect: String, Codable, Sendable {
        case foreground
        case workerAnnouncement = "worker_announcement"
    }

    var say: String
    var expect: Expect
    var timeoutSec: Double

    init(say: String, expect: Expect = .foreground, timeoutSec: Double = 120) {
        self.say = say
        self.expect = expect
        self.timeoutSec = timeoutSec
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        say = try container.decode(String.self, forKey: .say)
        expect = try container.decodeIfPresent(Expect.self, forKey: .expect) ?? .foreground
        timeoutSec = try container.decodeIfPresent(Double.self, forKey: .timeoutSec) ?? 120
    }

    enum Failure: Error, CustomStringConvertible, Equatable {
        case unreadable(String)
        case invalid(String)

        var description: String {
            switch self {
            case .unreadable(let message), .invalid(let message): return message
            }
        }
    }

    static func load(path: String) throws -> [E2ETurnSpec] {
        guard let data = FileManager.default.contents(atPath: path) else {
            throw Failure.unreadable("cannot read turns file \(path)")
        }
        return try parse(data)
    }

    static func parse(_ data: Data) throws -> [E2ETurnSpec] {
        let turns: [E2ETurnSpec]
        do {
            turns = try JSONDecoder().decode([E2ETurnSpec].self, from: data)
        } catch {
            throw Failure.invalid("turns file is not a valid turn array: \(error)")
        }
        guard !turns.isEmpty else { throw Failure.invalid("turns file has no turns") }
        for (index, turn) in turns.enumerated() {
            guard !turn.say.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Failure.invalid("turn \(index + 1): \"say\" is empty")
            }
            guard turn.timeoutSec > 0 else {
                throw Failure.invalid("turn \(index + 1): \"timeoutSec\" must be positive")
            }
        }
        return turns
    }
}

// MARK: - Configuration

/// The voice configuration the harness runs with (same schema and precedence as the app's
/// `SettingsStore`: config file per field, then the `PRIME_CALL_*` environment).
struct E2EResolvedConfig: Equatable, Sendable {
    var apiBase: URL
    var apiKey: String
    var model: String
    var sttModel: String
    var ttsModel: String
    var voice: String
    var autonomy: CallPrompts.AutonomyLevel
    /// The `provider` value of the file; the harness always drives the F2 HTTP provider.
    var configuredProvider: String?
}

enum E2EConfigLoader {
    struct File: Codable {
        var provider: String?
        var baseURL: String?
        var model: String?
        var sttModel: String?
        var ttsModel: String?
        var voice: String?
        var apiKey: String?
        var softGateMode: String?
    }

    enum Failure: Error, CustomStringConvertible, Equatable {
        case message(String)
        var description: String {
            switch self {
            case .message(let text): return text
            }
        }
    }

    static func resolve(
        configPath: String?,
        environment: [String: String],
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> E2EResolvedConfig {
        let explicit = configPath ?? environment["PRIME_CALL_CONFIG"].flatMap { $0.isEmpty ? nil : $0 }
        let url = explicit.map { URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent(".config/prime-call/config.json")
        var file = File()
        if let data = FileManager.default.contents(atPath: url.path) {
            do {
                file = try JSONDecoder().decode(File.self, from: data)
            } catch {
                throw Failure.message("config file is not valid JSON: \(error)")
            }
        } else if configPath != nil {
            throw Failure.message("cannot read config file \(url.path)")
        }

        func pick(_ value: String?, _ variable: String) -> String {
            let fromFile = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !fromFile.isEmpty { return fromFile }
            return environment[variable]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let baseText = pick(file.baseURL, "PRIME_CALL_LLM_URL")
        let model = pick(file.model, "PRIME_CALL_LLM_MODEL")
        guard !baseText.isEmpty, !model.isEmpty else {
            throw Failure.message(
                "no voice endpoint configured: set baseURL and model in the config file, "
                    + "or PRIME_CALL_LLM_URL and PRIME_CALL_LLM_MODEL"
            )
        }
        guard let apiBase = normalizedAPIBase(baseText) else {
            throw Failure.message("the configured base URL is not a valid http(s) URL")
        }
        let sttModel = file.sttModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let ttsModel = file.ttsModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fileKey = file.apiKey ?? ""
        let autonomy: CallPrompts.AutonomyLevel = switch file.softGateMode {
        case "read-only", "readOnly": .readOnly
        case "full": .full
        default: .askBeforeWrite
        }
        return E2EResolvedConfig(
            apiBase: apiBase,
            apiKey: fileKey.isEmpty ? (environment["PRIME_CALL_API_KEY"] ?? "") : fileKey,
            model: model,
            sttModel: sttModel.isEmpty ? model : sttModel,
            ttsModel: ttsModel.isEmpty ? model : ttsModel,
            voice: file.voice ?? "",
            autonomy: autonomy,
            configuredProvider: file.provider
        )
    }

    /// Trims slashes and a trailing `/chat/completions`, so a full chat URL and an API base both work.
    static func normalizedAPIBase(_ text: String) -> URL? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        if trimmed.lowercased().hasSuffix("/chat/completions") {
            trimmed.removeLast("/chat/completions".count)
        }
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }
}

// MARK: - Summary

struct E2ELatencies: Codable, Equatable, Sendable {
    var speechEndToSTTDone: Int64?
    var sttDoneToChatFirstToken: Int64?
    var sttDoneToChatDone: Int64?
    var chatDoneToTTSFirstByte: Int64?
    var ttsFirstByteToFirstFrame: Int64?
    var speechEndToFirstFrame: Int64?
    var workerDurationMs: Int64?
    var endToEndTurnMs: Int64?
}

/// Millisecond timestamps of one turn's stages; `nil` when a stage never happened.
struct E2ETurnTimes: Equatable, Sendable {
    var speechEnd: Int64?
    var sttDone: Int64?
    var chatFirstToken: Int64?
    var chatDone: Int64?
    var ttsFirstByte: Int64?
    var firstFrame: Int64?
    var workerStart: Int64?
    var workerEnd: Int64?
    /// When the turn's last spoken utterance (reply, or the worker's final) finished playing.
    var lastSpokenDrained: Int64?

    var latencies: E2ELatencies {
        func span(_ from: Int64?, _ to: Int64?) -> Int64? {
            guard let from, let to else { return nil }
            return to - from
        }
        return E2ELatencies(
            speechEndToSTTDone: span(speechEnd, sttDone),
            sttDoneToChatFirstToken: span(sttDone, chatFirstToken),
            sttDoneToChatDone: span(sttDone, chatDone),
            chatDoneToTTSFirstByte: span(chatDone, ttsFirstByte),
            ttsFirstByteToFirstFrame: span(ttsFirstByte, firstFrame),
            speechEndToFirstFrame: span(speechEnd, firstFrame),
            workerDurationMs: span(workerStart, workerEnd),
            endToEndTurnMs: span(speechEnd, lastSpokenDrained)
        )
    }
}

struct E2EToolCall: Codable, Equatable, Sendable {
    var name: String
    var arguments: String
}

struct E2EAnnouncement: Codable, Equatable, Sendable {
    var kind: String
    var spokenText: String
    var drained: Bool
}

struct E2EBoardEntry: Codable, Equatable, Sendable {
    var title: String
    var phase: String
    var summary: String
}

struct E2ETranscriptEntry: Codable, Equatable, Sendable {
    var seq: Int64
    var role: String
    var text: String
}

struct E2ETurnResult: Codable, Equatable, Sendable {
    var index: Int
    var expect: String
    var intendedText: String
    var sttTranscript: String?
    var sttMatchNote: String
    var foregroundReplyText: String?
    var toolCalls: [E2EToolCall]
    var dispatchedToWorker: Bool
    var workerFinalText: String?
    var announcementSpokenText: String?
    var announcements: [E2EAnnouncement]
    var taskBoardAfterTurn: [E2EBoardEntry]
    var latenciesMs: E2ELatencies
    var timedOut: Bool
    var errors: [String]

    var passed: Bool {
        !timedOut && errors.isEmpty && sttTranscript != nil
            && (expect != E2ETurnSpec.Expect.workerAnnouncement.rawValue || announcementSpokenText != nil)
    }
}

struct E2ESummary: Codable, Equatable, Sendable {
    var sessionId: String
    var cwd: String
    var provider: String
    var chatModel: String
    var sttModel: String
    var ttsModel: String
    var startedAt: String
    var totalDurationMs: Int64
    var turns: [E2ETurnResult]
    var backendTranscript: [E2ETranscriptEntry]
    var invariantViolations: [String]
    var abortCount: Int
    var exitedCleanly: Bool
    var errors: [String]

    var passed: Bool {
        turns.allSatisfy(\.passed) && invariantViolations.isEmpty && abortCount == 0
            && exitedCleanly && errors.isEmpty
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

// MARK: - Transcript match and table

enum E2EMatch {
    /// Word error rate of `heard` against `intended`, ignoring case and punctuation.
    static func wordErrorRate(intended: String, heard: String) -> Double {
        let reference = words(intended)
        let hypothesis = words(heard)
        guard !reference.isEmpty else { return hypothesis.isEmpty ? 0 : 1 }
        var previous = Array(0...hypothesis.count)
        for (i, word) in reference.enumerated() {
            var row = [i + 1]
            for (j, other) in hypothesis.enumerated() {
                row.append(min(previous[j + 1] + 1, row[j] + 1, previous[j] + (word == other ? 0 : 1)))
            }
            previous = row
        }
        return Double(previous[hypothesis.count]) / Double(reference.count)
    }

    static func note(intended: String, heard: String?) -> String {
        guard let heard else { return "no transcript" }
        let rate = wordErrorRate(intended: intended, heard: heard)
        let percent = Int((rate * 100).rounded())
        if rate == 0 { return "exact" }
        return rate <= 0.25 ? "close (wer \(percent)%)" : "differs (wer \(percent)%)"
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" })
            .map(String.init)
    }
}

enum E2ETable {
    static func render(_ summary: E2ESummary) -> String {
        func cell(_ value: Int64?) -> String { value.map(String.init) ?? "-" }
        var lines = [
            "turn  expect               stt        dispatch  speechEnd->frame  e2e(ms)  worker(ms)  result",
        ]
        for turn in summary.turns {
            let expect = turn.expect.padding(toLength: 19, withPad: " ", startingAt: 0)
            let stt = (turn.sttTranscript == nil ? "none" : String(turn.sttMatchNote.prefix(9)))
                .padding(toLength: 9, withPad: " ", startingAt: 0)
            let latencies = turn.latenciesMs
            lines.append(
                "\(String(turn.index).padding(toLength: 4, withPad: " ", startingAt: 0))  \(expect)  \(stt)  "
                    + "\((turn.dispatchedToWorker ? "yes" : "no").padding(toLength: 8, withPad: " ", startingAt: 0))  "
                    + "\(cell(latencies.speechEndToFirstFrame).padding(toLength: 16, withPad: " ", startingAt: 0))  "
                    + "\(cell(latencies.endToEndTurnMs).padding(toLength: 7, withPad: " ", startingAt: 0))  "
                    + "\(cell(latencies.workerDurationMs).padding(toLength: 10, withPad: " ", startingAt: 0))  "
                    + (turn.passed ? "PASS" : "FAIL" + (turn.timedOut ? " (timeout)" : ""))
            )
            for error in turn.errors { lines.append("      error: \(error)") }
        }
        lines.append("")
        lines.append("invariants I1-I15: \(summary.invariantViolations.isEmpty ? "no violations" : "\(summary.invariantViolations.count) violation(s)")")
        for violation in summary.invariantViolations.prefix(5) { lines.append("  \(violation)") }
        lines.append("voice mode exit: aborts=\(summary.abortCount), clean=\(summary.exitedCleanly)")
        for error in summary.errors { lines.append("error: \(error)") }
        lines.append("session \(summary.sessionId): \(summary.turns.filter(\.passed).count)/\(summary.turns.count) turns passed in \(summary.totalDurationMs) ms -> \(summary.passed ? "PASS" : "FAIL")")
        return lines.joined(separator: "\n")
    }
}
