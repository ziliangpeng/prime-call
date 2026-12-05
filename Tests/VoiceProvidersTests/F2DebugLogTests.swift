import CallCore
import Foundation
import Testing
@testable import VoiceProviders

/// F2 debug-log coverage (A7 flight recorder) over the scripted mock HTTP
/// transport: one full spoken turn must leave the expected `debug.jsonl`
/// kinds behind, never the API key or Authorization header, and the optional
/// utterance WAV only when the toggle is on. All endpoints and values are
/// synthetic (example.com / test fixtures).

private func debugEndpoint(path: String) -> F2ServiceEndpoint {
    F2ServiceEndpoint(
        baseURL: URL(string: "https://api.example.com/v1")!,
        model: "\(path)-test-model",
        path: path
    )
}

private func debugConfiguration() -> F2HTTPConfiguration {
    F2HTTPConfiguration(
        apiKey: "test-key",
        stt: debugEndpoint(path: "/audio/transcriptions"),
        chat: debugEndpoint(path: "/chat/completions"),
        tts: debugEndpoint(path: "/audio/speech"),
        ttsVoice: "verse"
    )
}

private func sttJSON(_ text: String) -> HTTPResponse {
    .json(#"{"text": "\#(text)"}"#)
}

private func chatToolResponse(id: String, name: String, arguments: String) -> HTTPResponse {
    let data = try! JSONSerialization.data(withJSONObject: [
        "choices": [[
            "message": [
                "tool_calls": [[
                    "id": id,
                    "type": "function",
                    "function": ["name": name, "arguments": arguments],
                ]],
            ],
        ]],
    ])
    return HTTPResponse(statusCode: 200, body: data)
}

private func makeDebugLog(root: URL) -> DebugLog {
    DebugLog(root: root, sessionID: SessionID("sess_alpha"))
}

private func debugLines(_ root: URL) throws -> [[String: String]] {
    let url = root
        .appendingPathComponent("sessions", isDirectory: true)
        .appendingPathComponent("sess_alpha", isDirectory: true)
        .appendingPathComponent("debug.jsonl")
    let text = try String(contentsOf: url, encoding: .utf8)
    return try text.split(separator: "\n").map { line in
        try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: String]
    }
}

@Suite struct F2DebugLogTests {
    private func makeRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("f2-debug-log-\(UUID().uuidString)", isDirectory: true)
    }

    /// One scripted spoken turn (STT → tool-call chat → canned ack TTS).
    private func runScriptedTurn(
        debugLog: DebugLog,
        saveAudio: Bool
    ) async throws {
        debugLog.savesUtteranceAudio = saveAudio
        let mock = MockHTTPTransport()
        let events = EventLog()
        let provider = F2HTTPVoiceProvider(
            configuration: debugConfiguration(),
            transport: mock,
            onEvent: { events.append($0) },
            debugLog: debugLog
        )
        try await provider.start(
            sessionID: SessionID("sess_alpha"),
            segmentID: SegmentID("seg_1"),
            board: TaskBoard()
        )
        mock.enqueue(sttJSON("Please build the demo page."))
        mock.enqueue(chatToolResponse(
            id: "call_1",
            name: "start_task",
            arguments: #"{"instruction":"Build the demo page.","title":"Demo"}"#
        ))
        mock.enqueue(HTTPResponse(statusCode: 200, body: Data(count: 9_600)))

        _ = try await provider.sendUserAudio(Data(count: 43_200))
        await debugLog.flush()
    }

    @Test func scriptedTurnWritesTheExpectedDebugKinds() async throws {
        let root = makeRoot()
        try await runScriptedTurn(debugLog: makeDebugLog(root: root), saveAudio: false)

        let lines = try debugLines(root)
        let kinds = lines.map { $0["kind"] ?? "" }
        for expected in [
            "stt.request",
            "stt.result",
            "chat.request",
            "chat.completed",
            "chat.toolCall",
            "chat.cannedAck",
            "tts.request",
            "tts.done",
        ] {
            #expect(kinds.contains(expected), "missing debug kind \(expected)")
        }

        // The STT request line carries the endpoint as configured — host,
        // path, model, byte count — and the transcript line carries the text.
        let sttRequest = try #require(lines.first { $0["kind"] == "stt.request" })
        #expect(sttRequest["host"] == "api.example.com")
        #expect(sttRequest["path"] == "/v1/audio/transcriptions")
        #expect(sttRequest["model"] == "/audio/transcriptions-test-model")
        #expect(sttRequest["bytes"] == "43200")
        let sttResult = try #require(lines.first { $0["kind"] == "stt.result" })
        #expect(sttResult["text"] == "Please build the demo page.")

        // The chat request line carries the model, the message count, the
        // pinned prompt version, and the user text.
        let chatRequest = try #require(lines.first { $0["kind"] == "chat.request" })
        #expect(chatRequest["model"] == "/chat/completions-test-model")
        #expect(chatRequest["messages"] == "2")
        #expect(chatRequest["promptVersion"] == "\(CallPrompts.foregroundVoicePromptVersion)")
        #expect(chatRequest["userText"] == "Please build the demo page.")
        let toolCall = try #require(lines.first { $0["kind"] == "chat.toolCall" })
        #expect(toolCall["name"] == "start_task")
        #expect(toolCall["arguments"] == #"{"instruction":"Build the demo page.","title":"Demo"}"#)

        // The TTS lines carry the spoken text, voice, and byte count.
        let ttsRequest = try #require(lines.first { $0["kind"] == "tts.request" })
        #expect(ttsRequest["voice"] == "verse")
        let ttsDone = try #require(lines.first { $0["kind"] == "tts.done" })
        #expect(ttsDone["bytes"] == "9600")
    }

    @Test func debugLogNeverContainsTheAPIKeyOrAuthorizationHeader() async throws {
        let root = makeRoot()
        try await runScriptedTurn(debugLog: makeDebugLog(root: root), saveAudio: true)

        let url = root
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent("sess_alpha", isDirectory: true)
            .appendingPathComponent("debug.jsonl")
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(!text.contains("test-key"))
        #expect(!text.contains("Authorization"))
        #expect(!text.contains("Bearer"))
    }

    @Test func utteranceAudioWrittenOnlyWhenTheToggleIsOn() async throws {
        // Off: no audio folder, no stt.audioSaved line.
        let offRoot = makeRoot()
        try await runScriptedTurn(debugLog: makeDebugLog(root: offRoot), saveAudio: false)
        let offLines = try debugLines(offRoot)
        #expect(!offLines.contains { $0["kind"] == "stt.audioSaved" })
        let offAudio = offRoot
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent("sess_alpha", isDirectory: true)
            .appendingPathComponent("audio")
        #expect(!FileManager.default.fileExists(atPath: offAudio.path))

        // On: the exact PCM sent to STT lands as a WAV.
        let onRoot = makeRoot()
        try await runScriptedTurn(debugLog: makeDebugLog(root: onRoot), saveAudio: true)
        let audioDirectory = onRoot
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent("sess_alpha", isDirectory: true)
            .appendingPathComponent("audio")
        let onLines = try debugLines(onRoot)
        let saved = try #require(onLines.first { $0["kind"] == "stt.audioSaved" })
        // Captures are named `<timestamp-ms>_<utteranceID>.wav`.
        let fileName = try #require(saved["file"])
        #expect(fileName.hasSuffix("_spoken_1.wav"))
        let wav = try Data(contentsOf: audioDirectory.appendingPathComponent(fileName))
        #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
        #expect(wav.count == 44 + 43_200)
    }
}
