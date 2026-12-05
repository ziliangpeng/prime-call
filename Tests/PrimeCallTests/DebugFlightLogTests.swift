import Foundation
import Testing

import CallCore
import DaemonKit

@testable import PrimeCall

/// Controller-level flight-recorder tests (A7): one scripted typed-as-speech
/// turn over the real `CallReducer`, the scripted daemon, and the mock
/// foreground must persist the voice sidecar and the debug event log to the
/// session's folder — with the dispatch envelope, and with no key material.

@MainActor
struct DebugFlightLogTests {
    private func makeRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("flight-log-\(UUID().uuidString)", isDirectory: true)
    }

    private func sessionFolder(_ root: URL) -> URL {
        root
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent("session-alpha", isDirectory: true)
    }

    private func readDebugLines(_ root: URL) throws -> [[String: String]] {
        let text = try String(
            contentsOf: sessionFolder(root).appendingPathComponent("debug.jsonl"),
            encoding: .utf8
        )
        return try text.split(separator: "\n").map { line in
            try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: String]
        }
    }

    @Test func scriptedVoiceTurnPersistsSidecarAndDebugLog() async throws {
        let root = makeRoot()
        let debugLog = DebugLog(root: root, sessionID: SessionID("session-alpha"))
        let daemon = FakeTextDaemon()
        let factory = MockForegroundFactory()
        let voice = VoiceModeController(
            sessionID: SessionID("session-alpha"),
            service: daemon,
            digester: MockDigester(),
            debugLog: debugLog,
            makeForeground: { instructions, channel in
                try factory.make(instructions, channel)
            }
        )
        // Push-to-talk runs the settle window at zero, so the held dispatch
        // leaves at once and the test never waits on wall-clock time.
        voice.inputMode = .pushToTalk
        await voice.start()
        await daemon.emit(.connected)
        await voice.requestVoiceMode(externalSession: false)
        #expect(await waitUntil { voice.isVoiceActive })

        await voice.submitSimulatedSpeech("Write a haiku about sea shells")
        let dispatched = await waitUntilAsync { await daemon.promptCalls.count == 1 }
        #expect(dispatched)

        await voice.endVoiceMode()
        guard case .text = voice.mode else {
            Issue.record("voice mode should have ended")
            return
        }

        // The writer's explicit barrier: everything queued is on disk.
        await debugLog.flush()

        // The sidecar round-trips and carries the segment boundaries plus the
        // dispatched utterance (I15).
        let sidecarText = try String(
            contentsOf: sessionFolder(root).appendingPathComponent("voice.jsonl"),
            encoding: .utf8
        )
        let records = try VoiceSidecar.decodeLines(sidecarText)
        #expect(records.contains { record in
            if case .segmentStart(let start) = record { return start.reason == .initialEntry }
            return false
        })
        #expect(records.contains { record in
            if case .segmentEnd(let end) = record { return end.reason == .userExit }
            return false
        })
        #expect(records.contains { record in
            if case .userUtterance(let utterance) = record {
                return utterance.transcript == "Write a haiku about sea shells"
            }
            return false
        })

        // The debug log covers the turn's milestones.
        let lines = try readDebugLines(root)
        let kinds = lines.map { $0["kind"] ?? "" }
        for expected in [
            "segment.start",
            "segment.end",
            "reducer",
            "floor",
            "playback.start",
            "playback.end",
            "worker.command",
            "latency",
        ] {
            #expect(kinds.contains(expected), "missing debug kind \(expected)")
        }

        // The dispatch line carries the Heard text and the full hidden-context
        // envelope (issue #36) — not just the command name.
        let command = try #require(lines.first { $0["kind"] == "worker.command" })
        #expect(command["command"] == "prompt")
        #expect(command["turnID"]?.isEmpty == false)
        #expect(command["text"] == "Write a haiku about sea shells")
        let envelope = try #require(command["envelope"])
        #expect(envelope != "none")
        #expect(envelope.contains("Heard:"))  // the verbatim transcript rides the envelope (issue #36)

        // Reducer lines carry the event and effects as JSON.
        let reducer = try #require(lines.first { $0["kind"] == "reducer" })
        #expect(reducer["event"]?.isEmpty == false)
        #expect(reducer["effects"]?.isEmpty == false)

        // Nothing secret ever reaches the log.
        let fullText = try String(
            contentsOf: sessionFolder(root).appendingPathComponent("debug.jsonl"),
            encoding: .utf8
        )
        #expect(!fullText.contains("Authorization"))
        #expect(!fullText.contains("Bearer"))
    }

    // MARK: Settings toggles

    private func makeConfigURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("flight-log-config-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    @Test func debugTogglesDefaultAndPersist() throws {
        let url = makeConfigURL()
        let defaults = UserDefaults(suiteName: "flight-log-\(UUID().uuidString)")!
        let store = SettingsStore(defaults: defaults, configFileURL: url)

        // Defaults: debug log on, utterance audio off.
        #expect(store.debugLogEnabled)
        #expect(!store.saveUtteranceAudio)

        // Edits persist to the config file (owner-only, like every field).
        store.debugLogEnabled = false
        store.saveUtteranceAudio = true
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("\"debugLog\" : false"))
        #expect(text.contains("\"saveUtteranceAudio\" : true"))

        // A fresh store reads the same values back.
        let reloaded = SettingsStore(defaults: UserDefaults(suiteName: "flight-log-\(UUID().uuidString)")!, configFileURL: url)
        #expect(!reloaded.debugLogEnabled)
        #expect(reloaded.saveUtteranceAudio)
    }
}
