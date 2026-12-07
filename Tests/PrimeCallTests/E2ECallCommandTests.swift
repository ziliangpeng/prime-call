import Foundation
import Testing

import CallCore
import DaemonKit
import DaemonTestSupport
import VoiceProviders

@testable import prime_call_probe

// MARK: - e2e-call harness (offline)
//
// The live command needs a daemon, a voice endpoint and `say`; these tests cover its pure parts
// (options, turns, config, matching, WAV parsing, playback sink) and run the whole runner against
// a scripted daemon and a scripted HTTP transport, so `scripts/test.sh` never touches the network.

@Suite
struct E2ECallCommandTests {
    // MARK: Options

    @Test func parsesOptionsAndDefaults() {
        guard case .run(let options) = E2ECallOptions.parse([
            "--turns-file", "turns.json", "--out-dir", "out", "--cwd", "work",
            "--model", "p/m", "--config", "c.json", "--speech-rate", "150",
        ]) else {
            Issue.record("expected a run")
            return
        }
        #expect(options.turnsFile == "turns.json")
        #expect(options.outDir == "out")
        #expect(options.cwd == "work")
        #expect(options.model == "p/m")
        #expect(options.configPath == "c.json")
        #expect(options.speechRate == 150)

        guard case .run(let defaults) = E2ECallOptions.parse(["--turns-file", "t.json"]) else {
            Issue.record("expected a run")
            return
        }
        #expect(defaults.speechRate == 180)
        #expect(defaults.outDir == nil)
    }

    @Test func rejectsBadOptions() {
        #expect(E2ECallOptions.parse(["--help"]) == .help)
        #expect(E2ECallOptions.parse([]) == .failure("--turns-file is required"))
        #expect(E2ECallOptions.parse(["--turns-file"]) == .failure("--turns-file needs a value"))
        #expect(E2ECallOptions.parse(["--turns-file", "t", "--bogus"]) == .failure("unknown option --bogus"))
        #expect(E2ECallOptions.parse(["--turns-file", "t", "--speech-rate", "5"])
            == .failure("--speech-rate needs a number between 60 and 400"))
    }

    // MARK: Turns

    @Test func parsesTurnsWithDefaults() throws {
        let json = #"[{"say":"Hello there"},{"say":"Run it","expect":"worker_announcement","timeoutSec":30}]"#
        let turns = try E2ETurnSpec.parse(Data(json.utf8))
        #expect(turns == [
            E2ETurnSpec(say: "Hello there", expect: .foreground, timeoutSec: 120),
            E2ETurnSpec(say: "Run it", expect: .workerAnnouncement, timeoutSec: 30),
        ])
    }

    @Test(arguments: [
        "[]",
        #"[{"say":"  "}]"#,
        #"[{"say":"x","expect":"nonsense"}]"#,
        #"[{"say":"x","timeoutSec":0}]"#,
        #"{"say":"x"}"#,
    ])
    func rejectsInvalidTurns(json: String) {
        #expect(throws: E2ETurnSpec.Failure.self) {
            try E2ETurnSpec.parse(Data(json.utf8))
        }
    }

    // MARK: Config

    private func writeConfig(_ object: [String: Any]) throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("e2e-config-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        return url.path
    }

    @Test func configFileWinsAndEnvironmentFillsGaps() throws {
        let path = try writeConfig([
            "baseURL": "https://api.example.com/v1/chat/completions/",
            "model": "chat-m",
            "ttsModel": "tts-m",
            "voice": "alto",
            "softGateMode": "read-only",
        ])
        defer { try? FileManager.default.removeItem(atPath: path) }
        let config = try E2EConfigLoader.resolve(
            configPath: path,
            environment: ["PRIME_CALL_LLM_MODEL": "env-m", "PRIME_CALL_API_KEY": "env-key"]
        )
        #expect(config.apiBase.absoluteString == "https://api.example.com/v1")
        #expect(config.model == "chat-m")
        #expect(config.sttModel == "chat-m")
        #expect(config.ttsModel == "tts-m")
        #expect(config.voice == "alto")
        #expect(config.apiKey == "env-key")
        #expect(config.autonomy == .readOnly)
    }

    @Test func configFallsBackToEnvironmentOnly() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-\(UUID().uuidString)")
        let config = try E2EConfigLoader.resolve(
            configPath: nil,
            environment: [
                "PRIME_CALL_CONFIG": missing.path,
                "PRIME_CALL_LLM_URL": "http://localhost:9000/v1",
                "PRIME_CALL_LLM_MODEL": "m",
            ],
            home: missing
        )
        #expect(config.apiBase.absoluteString == "http://localhost:9000/v1")
        #expect(config.model == "m")
        #expect(config.autonomy == .askBeforeWrite)
    }

    @Test func unconfiguredHarnessReportsWhatIsMissing() {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)")
        #expect(throws: E2EConfigLoader.Failure.self) {
            try E2EConfigLoader.resolve(configPath: nil, environment: [:], home: home)
        }
        #expect(throws: E2EConfigLoader.Failure.self) {
            try E2EConfigLoader.resolve(configPath: home.appendingPathComponent("x.json").path, environment: [:], home: home)
        }
    }

    // MARK: Matching and audio helpers

    @Test func transcriptMatchNotes() {
        #expect(E2EMatch.note(intended: "Run the report.", heard: "run the report") == "exact")
        #expect(E2EMatch.note(intended: "one two three four five", heard: "one two three four six").hasPrefix("close"))
        #expect(E2EMatch.note(intended: "alpha beta", heard: "gamma delta").hasPrefix("differs"))
        #expect(E2EMatch.note(intended: "alpha", heard: nil) == "no transcript")
    }

    @Test func wavPayloadIsExtractedPastExtraChunks() throws {
        func le32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8((value >> ($0 * 8)) & 0xff) } }
        let pcm: [UInt8] = [1, 2, 3, 4]
        var wav = Array("RIFF".utf8) + le32(0) + Array("WAVE".utf8)
        wav += Array("FLLR".utf8) + le32(3) + [0, 0, 0, 0]  // odd-sized chunk plus its pad byte
        wav += Array("data".utf8) + le32(pcm.count) + pcm
        #expect(try E2ESpeechSynthesizer.pcm(fromWAV: Data(wav)) == Data(pcm))
        #expect(throws: E2ESpeechSynthesizer.Failure.self) {
            try E2ESpeechSynthesizer.pcm(fromWAV: Data("not a wav file".utf8))
        }
    }

    @Test func playbackSinkRecordsFramesAndDrainsOnEnd() async {
        let drained = DrainRecorder()
        let sink = E2EPlaybackSink(realtime: false) { drained.add($0) }
        let utterance = UtteranceID("u1")
        sink.enqueue(utteranceID: utterance, pcm: Data(count: 4_800))
        sink.enqueue(utteranceID: utterance, pcm: Data(count: 4_800))
        let before = sink.record(utterance)
        #expect(before?.bytes == 9_600)
        #expect(before?.audioMilliseconds == 200)
        #expect(before?.firstFrameAt != nil)
        #expect(before?.drainedAt == nil)
        sink.endUtterance(utteranceID: utterance)
        #expect(drained.ids == [utterance])
        #expect(sink.record(utterance)?.drainedAt != nil)
    }

    @Test func playbackSinkIgnoresDroppedUtterances() {
        let drained = DrainRecorder()
        let sink = E2EPlaybackSink(realtime: false) { drained.add($0) }
        let utterance = UtteranceID("u2")
        sink.enqueue(utteranceID: utterance, pcm: Data(count: 4_800))
        sink.drop(utteranceID: utterance)
        sink.enqueue(utteranceID: utterance, pcm: Data(count: 4_800))
        sink.endUtterance(utteranceID: utterance)
        #expect(sink.record(utterance)?.bytes == 4_800)
        #expect(drained.ids.isEmpty)
    }

    @Test func latenciesAreDifferencesOfStageTimes() {
        let times = E2ETurnTimes(
            speechEnd: 1_000, sttDone: 1_400, chatFirstToken: 1_700, chatDone: 1_900,
            ttsFirstByte: 2_100, firstFrame: 2_150, workerStart: 2_000, workerEnd: 7_000,
            lastSpokenDrained: 9_000
        )
        let latencies = times.latencies
        #expect(latencies.speechEndToSTTDone == 400)
        #expect(latencies.sttDoneToChatFirstToken == 300)
        #expect(latencies.sttDoneToChatDone == 500)
        #expect(latencies.chatDoneToTTSFirstByte == 200)
        #expect(latencies.ttsFirstByteToFirstFrame == 50)
        #expect(latencies.speechEndToFirstFrame == 1_150)
        #expect(latencies.workerDurationMs == 5_000)
        #expect(latencies.endToEndTurnMs == 8_000)
        #expect(E2ETurnTimes().latencies == E2ELatencies())
    }

    // MARK: Whole runner against a scripted daemon and endpoint

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func runnerDrivesTwoTurnsEndToEndOffline() async throws {
        let sessionID = "session-alpha"
        let finalText = "The synthetic report is ready."
        let server = try FakeDaemonServer.start()
        defer { server.stop() }
        let commands = CommandRecorder()
        server.onCommand = { command, peer in
            commands.add(command.type)
            switch command.type {
            case "create":
                peer.respond(to: command, success: true, data: ["activeSessionId": sessionID])
            case "attach":
                peer.respond(to: command, success: true)
                peer.send(["type": "session_snapshot_begin", "activeSessionId": sessionID])
                peer.send(["type": "session_snapshot_end", "activeSessionId": sessionID, "lastEventSequence": 0])
            case "prompt":
                peer.respond(to: command, success: true)
                let script = AgentRunScript(peer: peer, sessionID: sessionID)
                script.beginRun(envelope: (command.command["customMessage"] as? JSONDictionary)?["content"] as? String)
                script.finishRun(answer: finalText, toolSteps: 0)
            default:
                peer.respond(to: command, success: true)
            }
        }
        var configuration = DaemonClient.Configuration(socket: .path(server.path))
        configuration.reconnect = false
        let client = DaemonClient(clientId: "test:e2e-call", configuration: configuration)

        let transport = E2EVoiceTransport()
        transport.transcript = "Please run the synthetic report"
        transport.enqueueChat(.startTask(
            ack: "On it.",
            instruction: "Run the synthetic report",
            title: "Synthetic report"
        ))
        let outDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("e2e-call-out-\(UUID().uuidString)", isDirectory: true)
        let cwd = FileManager.default.temporaryDirectory
            .appendingPathComponent("e2e-call-cwd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: outDir)
            try? FileManager.default.removeItem(at: cwd)
        }
        var options = E2ECallOptions()
        options.turnsFile = "unused"
        let tone = Data((0..<24_000).flatMap { index -> [UInt8] in
            let sample: Int16 = index % 2 == 0 ? 3_000 : -3_000
            return [UInt8(truncatingIfNeeded: sample), UInt8(truncatingIfNeeded: sample >> 8)]
        })
        let runner = E2ECallRunner(
            config: E2EResolvedConfig(
                apiBase: URL(string: "https://api.example.com/v1")!,
                apiKey: "test-key",
                model: "chat-m",
                sttModel: "stt-m",
                ttsModel: "tts-m",
                voice: "alto",
                autonomy: .askBeforeWrite,
                configuredProvider: nil
            ),
            options: options,
            outDir: outDir,
            cwd: cwd,
            client: client,
            transport: transport,
            synthesize: { _ in tone },
            log: { _ in }
        )

        let summary = try await runner.run(turns: [
            E2ETurnSpec(say: "Please run the synthetic report", expect: .workerAnnouncement, timeoutSec: 30),
        ])

        let turn = try #require(summary.turns.first)
        #expect(turn.errors == [])
        #expect(turn.sttTranscript == "Please run the synthetic report")
        #expect(turn.sttMatchNote == "exact")
        #expect(turn.foregroundReplyText == "On it.")
        #expect(turn.toolCalls.map(\.name) == ["start_task"])
        #expect(turn.dispatchedToWorker)
        #expect(turn.workerFinalText == finalText)
        #expect(turn.announcementSpokenText == finalText)
        #expect(turn.taskBoardAfterTurn.map(\.phase) == ["completed"])
        #expect(turn.latenciesMs.speechEndToSTTDone != nil)
        #expect(turn.latenciesMs.speechEndToFirstFrame != nil)
        #expect(turn.latenciesMs.workerDurationMs != nil)
        #expect(turn.latenciesMs.endToEndTurnMs != nil)
        #expect(!turn.timedOut)
        #expect(transport.ttsInputs == ["On it.", finalText])

        #expect(summary.sessionId == sessionID)
        #expect(summary.provider == "f2-http")
        #expect(summary.invariantViolations == [])
        #expect(summary.abortCount == 0)
        #expect(summary.exitedCleanly)
        #expect(summary.passed)
        #expect(summary.backendTranscript.contains { $0.role == "assistant" && $0.text == finalText })
        #expect(commands.types.contains("kill"))

        let debug = try String(contentsOf: outDir.appendingPathComponent("debug.jsonl"), encoding: .utf8)
        #expect(debug.contains("\"kind\":\"stt.result\""))
        #expect(debug.contains("\"kind\":\"latency\""))
        #expect(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("voice.jsonl").path))
        let decoded = try JSONDecoder().decode(E2ESummary.self, from: summary.encoded())
        #expect(decoded == summary)
        #expect(E2ETable.render(summary).contains("PASS"))
    }
}

private final class DrainRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [UtteranceID] = []

    func add(_ id: UtteranceID) {
        lock.lock()
        recorded.append(id)
        lock.unlock()
    }

    var ids: [UtteranceID] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

private final class CommandRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    func add(_ type: String) {
        lock.lock()
        recorded.append(type)
        lock.unlock()
    }

    var types: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}
