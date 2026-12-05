import CallCore
import Foundation
import Testing

/// `DebugLog` unit tests (A7 flight recorder): sidecar persistence, JSONL
/// shape, permissions, utterance-audio capture, session rebinding, root
/// resolution, and retention pruning — all against temporary directories.

@Suite struct DebugLogTests {
    private func makeRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("debug-log-\(UUID().uuidString)", isDirectory: true)
    }

    private func sessionFolder(_ root: URL, name: String = "session-alpha") -> URL {
        root
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
    }

    private func readLines(_ url: URL) throws -> [[String: String]] {
        let text = try String(contentsOf: url, encoding: .utf8)
        return try text.split(separator: "\n").map { line in
            let object = try #require(
                JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: String]
            )
            return object
        }
    }

    // MARK: Sidecar

    @Test func sidecarLinesRoundTripDecode() async throws {
        let root = makeRoot()
        let log = DebugLog(root: root, sessionID: SessionID("session-alpha"))
        let start = VoiceSidecarRecord.segmentStart(VoiceSidecarRecord.SegmentStart(
            segmentID: SegmentID("seg-1"),
            sessionID: SessionID("session-alpha"),
            reason: .initialEntry,
            startedAt: Timestamp(millisecondsSinceEpoch: 1_000)
        ))
        let end = VoiceSidecarRecord.segmentEnd(VoiceSidecarRecord.SegmentEnd(
            segmentID: SegmentID("seg-1"),
            reason: .userExit,
            endedAt: Timestamp(millisecondsSinceEpoch: 2_000)
        ))
        log.appendSidecar(start)
        log.appendSidecar(end)
        await log.flush()

        let text = try String(
            contentsOf: sessionFolder(root).appendingPathComponent("voice.jsonl"),
            encoding: .utf8
        )
        #expect(try VoiceSidecar.decodeLines(text) == [start, end])
    }

    // MARK: Debug JSONL

    @Test func debugLinesAreValidJSONWithTimestampAndKind() async throws {
        let root = makeRoot()
        let log = DebugLog(
            root: root,
            sessionID: SessionID("session-alpha"),
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        log.log("ptt.press", ["source": "spacebar"])
        log.log("floor", ["from": "open", "to": "user"])
        await log.flush()

        let lines = try readLines(sessionFolder(root).appendingPathComponent("debug.jsonl"))
        #expect(lines.map { $0["kind"] } == ["ptt.press", "floor"])
        #expect(lines.map { $0["source"] } == ["spacebar", nil])
        #expect(lines.map { $0["from"] } == [nil, "open"])
        for line in lines {
            let ts = try #require(line["ts"])
            #expect(ts == "2023-11-14T22:13:20.000Z")
        }
    }

    @Test func reducerStepLinesCarryEventAndEffectsJSON() async throws {
        let root = makeRoot()
        let log = DebugLog(root: root, sessionID: SessionID("session-alpha"))
        log.logReducerStep(
            event: .audio(.speechOnset),
            effects: [.startCapture, .setPlaybackEpoch(utteranceID: UtteranceID("spoken_1"))]
        )
        await log.flush()

        let line = try #require(try readLines(sessionFolder(root).appendingPathComponent("debug.jsonl")).first)
        #expect(line["kind"] == "reducer")
        let event = try #require(line["event"])
        #expect(event.contains("speechOnset"))
        let effects = try #require(line["effects"])
        #expect(effects.contains("startCapture"))
        #expect(effects.contains("spoken_1"))
    }

    @Test func disabledLogStillWritesTheSidecar() async throws {
        let root = makeRoot()
        let log = DebugLog(root: root, sessionID: SessionID("session-alpha"))
        log.isEnabled = false
        log.log("ptt.press")
        let start = VoiceSidecarRecord.segmentStart(VoiceSidecarRecord.SegmentStart(
            segmentID: SegmentID("seg-1"),
            sessionID: SessionID("session-alpha"),
            reason: .initialEntry,
            startedAt: Timestamp(millisecondsSinceEpoch: 1_000)
        ))
        log.appendSidecar(start)
        await log.flush()

        #expect(!FileManager.default.fileExists(
            atPath: sessionFolder(root).appendingPathComponent("debug.jsonl").path
        ))
        let text = try String(
            contentsOf: sessionFolder(root).appendingPathComponent("voice.jsonl"),
            encoding: .utf8
        )
        #expect(try VoiceSidecar.decodeLines(text) == [start])
    }

    @Test func filesAndFoldersAreOwnerOnly() async throws {
        let root = makeRoot()
        let log = DebugLog(root: root, sessionID: SessionID("session-alpha"))
        log.log("ptt.press")
        log.appendSidecar(.segmentStart(VoiceSidecarRecord.SegmentStart(
            segmentID: SegmentID("seg-1"),
            sessionID: SessionID("session-alpha"),
            reason: .initialEntry,
            startedAt: Timestamp(millisecondsSinceEpoch: 1_000)
        )))
        await log.flush()

        let folder = sessionFolder(root)
        let folderPermissions = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
        #expect(folderPermissions == 0o700)
        for name in ["debug.jsonl", "voice.jsonl"] {
            let permissions = try FileManager.default.attributesOfItem(
                atPath: folder.appendingPathComponent(name).path
            )[.posixPermissions] as? Int
            try #require(permissions != nil)
            #expect(permissions == 0o600, "\(name) is owner-only")
        }
    }

    // MARK: Utterance audio

    @Test func utteranceAudioWrittenOnlyWhenCaptureIsOn() async throws {
        let root = makeRoot()
        let log = DebugLog(
            root: root,
            sessionID: SessionID("session-alpha"),
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        let pcm = Data([0x01, 0x02, 0x03, 0x04])

        // Off by default: nothing is written and no URL is returned.
        #expect(log.saveUtteranceAudio(utteranceID: UtteranceID("spoken_1"), pcm16: pcm) == nil)
        await log.flush()
        #expect(!FileManager.default.fileExists(atPath: sessionFolder(root).appendingPathComponent("audio").path))

        // On: a canonical WAV lands under audio/, and the file name is logged.
        log.savesUtteranceAudio = true
        let url = try #require(log.saveUtteranceAudio(utteranceID: UtteranceID("spoken_1"), pcm16: pcm))
        await log.flush()
        #expect(url == sessionFolder(root).appendingPathComponent("audio").appendingPathComponent("1700000000000_spoken_1.wav"))
        let wav = try Data(contentsOf: url)
        #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
        #expect(String(decoding: wav.subdata(in: 8..<12), as: UTF8.self) == "WAVE")
        let sampleRate = [UInt8](wav.subdata(in: 24..<28))
        #expect(sampleRate == [0xC0, 0x5D, 0x00, 0x00])  // 24,000 Hz little-endian
        #expect(wav.count == 44 + pcm.count)
        let line = try #require(try readLines(sessionFolder(root).appendingPathComponent("debug.jsonl")).last)
        #expect(line["kind"] == "stt.audioSaved")
        #expect(line["file"] == "1700000000000_spoken_1.wav")
    }

    @Test func sameUtteranceIDInALaterSegmentDoesNotOverwriteTheEarlierWAV() async throws {
        let root = makeRoot()
        let clock = Locked(Date(timeIntervalSince1970: 1_700_000_000))
        let log = DebugLog(root: root, sessionID: SessionID("session-alpha"), now: { clock.value })
        log.savesUtteranceAudio = true
        let first = try #require(log.saveUtteranceAudio(utteranceID: UtteranceID("spoken_1"), pcm16: Data([1, 2])))
        await log.flush()
        clock.value = Date(timeIntervalSince1970: 1_700_000_060)
        let second = try #require(log.saveUtteranceAudio(utteranceID: UtteranceID("spoken_1"), pcm16: Data([3, 4])))
        await log.flush()

        #expect(first != second)
        #expect(try Data(contentsOf: first).suffix(2) == Data([1, 2]))
        #expect(try Data(contentsOf: second).suffix(2) == Data([3, 4]))
    }

    // MARK: Re-open never truncates

    @Test func reopeningTheLogAppendsInsteadOfTruncating() async throws {
        let root = makeRoot()
        let id = SessionID("session-alpha")
        func record(_ segment: String) -> VoiceSidecarRecord {
            .segmentEnd(VoiceSidecarRecord.SegmentEnd(
                segmentID: SegmentID(segment),
                reason: .userExit,
                endedAt: Timestamp(millisecondsSinceEpoch: 2_000)
            ))
        }

        let first = DebugLog(root: root, sessionID: id)
        first.log("line.one")
        first.appendSidecar(record("seg-1"))
        await first.flush()

        // A relaunch: a brand-new DebugLog on the same root and session.
        let second = DebugLog(root: root, sessionID: id)
        second.log("line.two")
        second.appendSidecar(record("seg-2"))
        // A session switch A→B→A re-opens the handles too.
        second.bind(sessionID: SessionID("session-beta"))
        second.bind(sessionID: id)
        second.log("line.three")
        await second.flush()

        let debug = try readLines(sessionFolder(root).appendingPathComponent("debug.jsonl"))
        #expect(debug.map { $0["kind"] } == ["line.one", "line.two", "line.three"])
        let sidecar = try String(
            contentsOf: sessionFolder(root).appendingPathComponent("voice.jsonl"),
            encoding: .utf8
        )
        #expect(try VoiceSidecar.decodeLines(sidecar) == [record("seg-1"), record("seg-2")])
    }

    // MARK: Secret scrubbing

    @Test func errorFieldsAreScrubbedOfSecrets() async throws {
        let root = makeRoot()
        let log = DebugLog(root: root, sessionID: SessionID("session-alpha"))
        log.log("stt.error", [
            "utteranceID": "spoken_1",
            "error": "transportFailed(https://user:pw@gateway.example.com/v1/audio?api_key=FAKE-KEY-123&model=x) Authorization: Bearer FAKE-TOKEN-456",
        ])
        log.log("chat.error", ["error": #"{"error":"bad key","api_key": "FAKE-KEY-789"}"#])
        await log.flush()

        let text = try String(
            contentsOf: sessionFolder(root).appendingPathComponent("debug.jsonl"),
            encoding: .utf8
        )
        for secret in ["FAKE-KEY-123", "FAKE-TOKEN-456", "FAKE-KEY-789", "user:pw"] {
            #expect(!text.contains(secret), "\(secret) leaked")
        }
        let lines = try readLines(sessionFolder(root).appendingPathComponent("debug.jsonl"))
        #expect(lines[0]["error"]?.contains("gateway.example.com/v1/audio") == true)
        #expect(lines[0]["utteranceID"] == "spoken_1")
    }

    // MARK: Session rebinding

    @Test func bindSwitchesTheSessionFolder() async throws {
        let root = makeRoot()
        let log = DebugLog(root: root, sessionID: SessionID("session-alpha"))
        log.log("ptt.press")
        log.bind(sessionID: SessionID("session-beta"))
        log.log("ptt.release")
        await log.flush()

        let alpha = try readLines(sessionFolder(root).appendingPathComponent("debug.jsonl"))
        #expect(alpha.map { $0["kind"] } == ["ptt.press"])
        let beta = try readLines(sessionFolder(root, name: "session-beta").appendingPathComponent("debug.jsonl"))
        #expect(beta.map { $0["kind"] } == ["ptt.release"])
    }

    // MARK: Path safety + root resolution

    @Test func sessionFolderNamesAreSanitized() {
        #expect(DebugLog.sessionDirectoryName(for: SessionID("../etc/passwd")) == ".._etc_passwd")
        // "." and ".." must never name the sessions folder or the log root.
        #expect(DebugLog.sessionDirectoryName(for: SessionID("..")) == "session")
        #expect(DebugLog.sessionDirectoryName(for: SessionID(".")) == "session")
        let at = Date(timeIntervalSince1970: 1)
        let log = DebugLog(root: makeRoot(), sessionID: SessionID(".."))
        #expect(log.utteranceAudioURL(utteranceID: UtteranceID(".."), at: at).lastPathComponent == "1000_utterance.wav")
        #expect(log.utteranceAudioURL(utteranceID: UtteranceID("../x"), at: at).lastPathComponent == "1000____x.wav")
        #expect(log.utteranceAudioURL(utteranceID: UtteranceID("."), at: at).deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "session")
        // Unicode letters are safe single path components and stay readable.
        #expect(DebugLog.sessionDirectoryName(for: SessionID("日本語")) == "日本語")
        #expect(DebugLog.sessionDirectoryName(for: SessionID("")) == "session")
        let long = String(repeating: "a", count: 500)
        #expect(DebugLog.sessionDirectoryName(for: SessionID(long)).count == 128)
    }

    @Test func resolvedRootHonorsEnvironmentOverride() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let expectedDefault = home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("PrimeCall", isDirectory: true)
        #expect(DebugLog.resolvedRoot(environment: [:]) == expectedDefault)

        let override = URL(fileURLWithPath: "/tmp/prime-call-logs", isDirectory: true)
        #expect(DebugLog.resolvedRoot(environment: ["PRIME_CALL_LOG_DIR": "/tmp/prime-call-logs"]) == override)

        let explicit = URL(fileURLWithPath: "/tmp/explicit", isDirectory: true)
        #expect(DebugLog.resolvedRoot(explicit: explicit, environment: ["PRIME_CALL_LOG_DIR": "/tmp/x"]) == explicit)
    }

    // MARK: Retention

    @Test func pruneSessionsKeepsRecentlyWrittenFoldersCreatedLongAgo() throws {
        let root = makeRoot()
        let sessions = root.appendingPathComponent("sessions", isDirectory: true)
        let active = sessions.appendingPathComponent("session-active", isDirectory: true)
        let stale = sessions.appendingPathComponent("session-stale", isDirectory: true)
        for folder in [active, stale] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("x\n".utf8).write(to: folder.appendingPathComponent("debug.jsonl"))
        }
        let long = Date(timeIntervalSinceNow: -40 * 86_400)
        // Both folders were created long ago; only `active` was written recently.
        for path in [active.path, stale.path, active.appendingPathComponent("debug.jsonl").path, stale.appendingPathComponent("debug.jsonl").path] {
            try FileManager.default.setAttributes([.creationDate: long, .modificationDate: long], ofItemAtPath: path)
        }
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -3_600)],
            ofItemAtPath: active.appendingPathComponent("debug.jsonl").path
        )

        DebugLog.pruneSessions(root: root)
        #expect(FileManager.default.fileExists(atPath: active.path))
        #expect(!FileManager.default.fileExists(atPath: stale.path))
    }

    @Test func pruneSessionsDeletesOnlyOldFolders() throws {
        let root = makeRoot()
        let sessions = root.appendingPathComponent("sessions", isDirectory: true)
        let old = sessions.appendingPathComponent("session-old", isDirectory: true)
        let fresh = sessions.appendingPathComponent("session-fresh", isDirectory: true)
        for folder in [old, fresh] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -20 * 86_400)],
            ofItemAtPath: old.path
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -86_400)],
            ofItemAtPath: fresh.path
        )

        DebugLog.pruneSessions(root: root)
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))
    }
}

/// A tiny lock-guarded box so a test can advance an injected clock.
private final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
