/// The on-disk flight recorder (requirements A2, A7): one `DebugLog` per app
/// run appends the voice sidecar (`voice.jsonl`), a debug event log
/// (`debug.jsonl`), and — when the user opts in — the raw PCM of each
/// utterance sent to STT, all under the session's log folder:
///
/// ```
/// <root>/sessions/<sessionId>/voice.jsonl     one `VoiceSidecarRecord` per line
/// <root>/sessions/<sessionId>/debug.jsonl     one JSON event object per line
/// <root>/sessions/<sessionId>/audio/<id>.wav  optional utterance captures
/// ```
///
/// `<root>` is `~/Library/Application Support/PrimeCall` by default
/// (overridable via `PRIME_CALL_LOG_DIR`). Nothing here ever logs API keys,
/// Authorization headers, or audio bytes into `debug.jsonl` — the JSON lines
/// carry only the fields call sites pass in, and request lines carry the
/// endpoint host exactly as the user configured it.
///
/// Concurrency: every write happens on one private serial queue (utility
/// QoS), so callers never block the main actor or an audio path; `log(_:_:)`
/// is fire-and-forget and `flush()` is the explicit barrier tests await.
/// The type stays within CallCore's rules: Foundation only, no networking,
/// no audio, and time comes from an injectable `now` closure.

import Foundation

public final class DebugLog: @unchecked Sendable {
    /// Environment variable overriding the log root (tests point it at a
    /// temporary directory).
    public static let logDirectoryVariable = "PRIME_CALL_LOG_DIR"

    /// Days a session log folder survives; older folders are deleted at app
    /// start (`pruneSessions(olderThanDays:)`).
    public static let sessionRetentionDays = 14

    // MARK: Root resolution

    /// The log root: an explicit URL, then `PRIME_CALL_LOG_DIR`, then
    /// `~/Library/Application Support/PrimeCall` (derived from the home
    /// directory at runtime — nothing is hardcoded).
    public static func resolvedRoot(
        explicit: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let explicit { return explicit }
        if
            let path = environment[logDirectoryVariable],
            !path.isEmpty
        {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("PrimeCall", isDirectory: true)
    }

    /// Deletes session folders older than the retention window. The cutoff
    /// uses the folder's creation date, so a folder written today but created
    /// long ago still counts as old only by its own clock.
    public static func pruneSessions(
        root: URL,
        olderThanDays days: Int = DebugLog.sessionRetentionDays,
        now: Date = Date()
    ) {
        let sessions = root.appendingPathComponent("sessions", isDirectory: true)
        guard
            let children = try? FileManager.default.contentsOfDirectory(
                at: sessions,
                includingPropertiesForKeys: [.creationDateKey]
            )
        else { return }
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        for child in children {
            guard
                let values = try? child.resourceValues(forKeys: [.creationDateKey, .isDirectoryKey]),
                values.isDirectory == true,
                let created = values.creationDate,
                created < cutoff
            else { continue }
            try? FileManager.default.removeItem(at: child)
        }
    }

    // MARK: Instance

    private let queue = DispatchQueue(label: "prime-call.debug-log", qos: .utility)
    private let root: URL
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var _enabled = true
    private var _savesUtteranceAudio = false

    /// The active session's folder name (lock-guarded: read synchronously by
    /// `utteranceAudioURL`, written by `bind`).
    private let nameLock = NSLock()
    private var _sessionDirectoryName: String

    /// State confined to `queue`.
    private var debugHandle: FileHandle?
    private var sidecarHandle: FileHandle?
    private let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    /// Whether `debug.jsonl` lines are written. The voice sidecar is always
    /// written — it is the session's persistent record (A2), not a debug aid.
    public var isEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _enabled
        }
        set {
            lock.lock()
            _enabled = newValue
            lock.unlock()
        }
    }

    /// Whether each utterance sent to STT is also saved as a WAV under
    /// `audio/`. Off by default; the user opts in from Settings.
    public var savesUtteranceAudio: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _savesUtteranceAudio
        }
        set {
            lock.lock()
            _savesUtteranceAudio = newValue
            lock.unlock()
        }
    }

    public init(
        root: URL,
        sessionID: SessionID,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.root = root
        self.now = now
        self._sessionDirectoryName = Self.sessionDirectoryName(for: sessionID)
        // The app's own folder; created eagerly so "Reveal Logs in Finder"
        // has somewhere to go even before the first session writes.
        try? FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true,
            attributes: [FileAttributeKey.posixPermissions: 0o700]
        )
    }

    /// Rebinds the log to another session's folder (the controller switches
    /// sessions in Text Mode). Pending writes for the old session finish
    /// first — rebinding runs on the same serial queue.
    public func bind(sessionID: SessionID) {
        let name = Self.sessionDirectoryName(for: sessionID)
        queue.async { [self] in
            guard name != sessionDirectoryName else { return }
            closeHandles()
            nameLock.lock()
            _sessionDirectoryName = name
            nameLock.unlock()
        }
    }

    // MARK: Debug event log

    /// Appends one JSON object line to `debug.jsonl`: the ISO-8601
    /// millisecond timestamp, the `kind`, and the caller's fields. A no-op
    /// while `isEnabled` is false. Never blocks the caller.
    public func log(_ kind: String, _ fields: [String: String] = [:]) {
        guard isEnabled else { return }
        queue.async { [self] in
            var object = fields
            object["ts"] = isoFormatter.string(from: now())
            object["kind"] = kind
            guard let data = try? encoder.encode(object) else { return }
            write(data, handle: &debugHandle, file: "debug.jsonl")
        }
    }

    /// One reducer step (issue: flight recorder): the event and the effects
    /// it produced, as compact JSON, so a later reader sees exactly what the
    /// state machine did — in order, with payloads.
    public func logReducerStep(event: CallEvent, effects: [CallEffect]) {
        guard isEnabled else { return }
        queue.async { [self] in
            var object: [String: String] = [:]
            object["ts"] = isoFormatter.string(from: now())
            object["kind"] = "reducer"
            if let data = try? encoder.encode(event) {
                object["event"] = String(decoding: data, as: UTF8.self)
            }
            if let data = try? encoder.encode(effects) {
                object["effects"] = String(decoding: data, as: UTF8.self)
            }
            guard let data = try? encoder.encode(object) else { return }
            write(data, handle: &debugHandle, file: "debug.jsonl")
        }
    }

    // MARK: Voice sidecar

    /// Appends one record to `voice.jsonl` (A2). Always written, regardless
    /// of `isEnabled` — the sidecar is the session record, not a debug aid.
    public func appendSidecar(_ record: VoiceSidecarRecord) {
        queue.async { [self] in
            guard var line = try? VoiceSidecar.encodeLine(record) else { return }
            line += "\n"
            write(Data(line.utf8), handle: &sidecarHandle, file: "voice.jsonl")
        }
    }

    // MARK: Utterance audio capture

    /// Where one utterance's WAV would live (pure path math, no I/O).
    public func utteranceAudioURL(utteranceID: UtteranceID) -> URL {
        sessionDirectory()
            .appendingPathComponent("audio", isDirectory: true)
            .appendingPathComponent(Self.wavFileName(for: utteranceID))
    }

    /// Saves one utterance's PCM (mono 16-bit, `sampleRate` Hz) as a WAV
    /// under `audio/` and logs the file name — but only while
    /// `savesUtteranceAudio` is on. Returns the URL the WAV will land at, or
    /// `nil` when capture is off.
    @discardableResult
    public func saveUtteranceAudio(
        utteranceID: UtteranceID,
        pcm16: Data,
        sampleRate: Int = 24_000
    ) -> URL? {
        guard savesUtteranceAudio, !pcm16.isEmpty else { return nil }
        let url = utteranceAudioURL(utteranceID: utteranceID)
        let wav = Self.wav(pcm16: pcm16, sampleRate: sampleRate)
        let fileName = url.lastPathComponent
        queue.async { [self] in
            do {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true,
                    attributes: [FileAttributeKey.posixPermissions: 0o700]
                )
                try wav.write(to: url, options: [.atomic])
                try FileManager.default.setAttributes(
                    [FileAttributeKey.posixPermissions: 0o600],
                    ofItemAtPath: url.path
                )
            } catch {
                return
            }
            var object: [String: String] = [
                "utteranceID": utteranceID.rawValue,
                "file": fileName,
            ]
            object["ts"] = isoFormatter.string(from: now())
            object["kind"] = "stt.audioSaved"
            if let data = try? encoder.encode(object) {
                write(data, handle: &debugHandle, file: "debug.jsonl")
            }
        }
        return url
    }

    // MARK: Flush

    /// Waits until every queued write has left the serial queue. Tests await
    /// this instead of sleeping; the app never needs it (each line is
    /// flushed to disk as it is written).
    public func flush() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { continuation.resume() }
        }
    }

    // MARK: Internals (queue-confined)

    private var sessionDirectoryName: String {
        nameLock.lock()
        defer { nameLock.unlock() }
        return _sessionDirectoryName
    }

    private func sessionDirectory() -> URL {
        root
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent(sessionDirectoryName, isDirectory: true)
    }

    private func write(_ data: Data, handle: inout FileHandle?, file name: String) {
        do {
            if handle == nil {
                let url = sessionDirectory().appendingPathComponent(name)
                try FileManager.default.createDirectory(
                    at: sessionDirectory(),
                    withIntermediateDirectories: true,
                    attributes: [FileAttributeKey.posixPermissions: 0o700]
                )
                FileManager.default.createFile(
                    atPath: url.path,
                    contents: nil,
                    attributes: [FileAttributeKey.posixPermissions: 0o600]
                )
                handle = try FileHandle(forWritingTo: url)
                try handle?.seekToEnd()
            }
            var line = data
            line.append(0x0A)
            try handle?.write(contentsOf: line)
            // One line = one durable write: a crash mid-turn never loses the
            // events that preceded it.
            try handle?.synchronize()
        } catch {
            // A dead log must never take the voice path down: drop the
            // handle so the next line retries from scratch.
            try? handle?.close()
            handle = nil
        }
    }

    private func closeHandles() {
        try? debugHandle?.close()
        try? sidecarHandle?.close()
        debugHandle = nil
        sidecarHandle = nil
    }

    deinit {
        closeHandles()
    }

    // MARK: Path safety

    /// Maps an identifier onto a safe single path component: anything
    /// outside `[A-Za-z0-9._-]` collapses to `_`, the result is truncated,
    /// and an empty result falls back to `fallback`. A hostile id can never
    /// escape its folder.
    public static func safePathComponent(_ raw: String, fallback: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "._-")
        let mapped = String(String.UnicodeScalarView(
            raw.unicodeScalars.map { allowed.contains($0) ? $0 : "_" }
        ))
        let trimmed = String(mapped.prefix(128))
        return trimmed.isEmpty ? fallback : trimmed
    }

    public static func sessionDirectoryName(for sessionID: SessionID) -> String {
        safePathComponent(sessionID.rawValue, fallback: "session")
    }

    static func wavFileName(for utteranceID: UtteranceID) -> String {
        let mapped = safePathComponent(utteranceID.rawValue, fallback: "utterance")
            .replacingOccurrences(of: ".", with: "_")
        return "\(mapped).wav"
    }

    /// A canonical 44-byte-header mono 16-bit WAV wrapping raw PCM.
    static func wav(pcm16: Data, sampleRate: Int) -> Data {
        let byteRate = UInt32(sampleRate * 2)
        let dataSize = UInt32(pcm16.count)
        var header = Data(capacity: 44)
        header.append(contentsOf: Array("RIFF".utf8))
        header.appendLE(UInt32(36) + dataSize)
        header.append(contentsOf: Array("WAVE".utf8))
        header.append(contentsOf: Array("fmt ".utf8))
        header.appendLE(UInt32(16))            // PCM chunk size
        header.appendLE(UInt16(1))             // PCM format
        header.appendLE(UInt16(1))             // mono
        header.appendLE(UInt32(sampleRate))
        header.appendLE(byteRate)
        header.appendLE(UInt16(2))             // block align
        header.appendLE(UInt16(16))            // bits per sample
        header.append(contentsOf: Array("data".utf8))
        header.appendLE(dataSize)
        var wav = header
        wav.append(pcm16)
        return wav
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8(value >> 8))
    }

    mutating func appendLE(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8(value >> 24))
    }
}
