import Foundation

import CallCore
import DaemonKit
import VoiceProviders

// MARK: - Headless audio

/// Speaks text with the macOS `say` command and converts it to the 24 kHz mono PCM16 the
/// push-to-talk path submits to speech-to-text.
enum E2ESpeechSynthesizer {
    enum Failure: Error, CustomStringConvertible {
        case toolFailed(String, Int32)
        case badWAV

        var description: String {
            switch self {
            case .toolFailed(let tool, let status): return "\(tool) exited with status \(status)"
            case .badWAV: return "converted audio is not a PCM WAV file"
            }
        }
    }

    static let sampleRate = 24_000
    /// Silence around the speech, like the capture lead-in and tail of a real hold.
    static let leadSilenceMilliseconds = 150
    static let tailSilenceMilliseconds = 250

    static func synthesize(text: String, wordsPerMinute: Int) async throws -> Data {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("prime-call-e2e-say-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let aiff = directory.appendingPathComponent("speech.aiff")
        let wav = directory.appendingPathComponent("speech.wav")
        try await run("/usr/bin/say", ["-r", String(wordsPerMinute), "-o", aiff.path, "--", text])
        try await run("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@\(sampleRate)", "-c", "1", aiff.path, wav.path])
        let speech = try pcm(fromWAV: Data(contentsOf: wav))
        let lead = Data(count: sampleRate * 2 * leadSilenceMilliseconds / 1_000)
        let tail = Data(count: sampleRate * 2 * tailSilenceMilliseconds / 1_000)
        return lead + speech + tail
    }

    /// The payload of the `data` chunk of a RIFF/WAVE file (header padding chunks are skipped).
    static func pcm(fromWAV wav: Data) throws -> Data {
        let bytes = [UInt8](wav)
        guard bytes.count >= 12, bytes[0..<4].elementsEqual("RIFF".utf8), bytes[8..<12].elementsEqual("WAVE".utf8) else {
            throw Failure.badWAV
        }
        var offset = 12
        while offset + 8 <= bytes.count {
            let identifier = bytes[offset..<offset + 4]
            let size = Int(bytes[offset + 4]) | Int(bytes[offset + 5]) << 8
                | Int(bytes[offset + 6]) << 16 | Int(bytes[offset + 7]) << 24
            let body = offset + 8
            if identifier.elementsEqual("data".utf8) {
                return Data(bytes[body..<min(body + size, bytes.count)])
            }
            offset = body + size + (size % 2)
        }
        throw Failure.badWAV
    }

    private static func run(_ executable: String, _ arguments: [String]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { finished in
                if finished.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: Failure.toolFailed(
                        URL(fileURLWithPath: executable).lastPathComponent,
                        finished.terminationStatus
                    ))
                }
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

/// Headless stand-in for the speaker: records when each utterance's first audio frame arrived
/// and how much audio it carried, and reports `playbackDrained` once the stream ends.
final class E2EPlaybackSink: @unchecked Sendable {
    struct Record: Equatable, Sendable {
        var bytes = 0
        var chunks = 0
        var firstFrameAt: Date?
        var drainedAt: Date?

        /// Duration of the received audio (24 kHz PCM16 mono).
        var audioMilliseconds: Int { bytes * 1_000 / (E2ESpeechSynthesizer.sampleRate * 2) }
    }

    private let lock = NSLock()
    private var records: [UtteranceID: Record] = [:]
    private var dropped: Set<UtteranceID> = []
    private let realtime: Bool
    private let onDrained: @Sendable (UtteranceID) -> Void

    /// `realtime`: drain after the audio's own duration (counted from the first frame)
    /// instead of at once.
    init(realtime: Bool, onDrained: @escaping @Sendable (UtteranceID) -> Void) {
        self.realtime = realtime
        self.onDrained = onDrained
    }

    func enqueue(utteranceID: UtteranceID, pcm: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard !dropped.contains(utteranceID) else { return }
        var record = records[utteranceID] ?? Record()
        if record.firstFrameAt == nil { record.firstFrameAt = Date() }
        record.bytes += pcm.count
        record.chunks += 1
        records[utteranceID] = record
    }

    func endUtterance(utteranceID: UtteranceID) {
        lock.lock()
        guard !dropped.contains(utteranceID) else {
            lock.unlock()
            return
        }
        let record = records[utteranceID] ?? Record()
        lock.unlock()
        var remaining = 0
        if realtime, let first = record.firstFrameAt {
            remaining = max(0, record.audioMilliseconds - Int(Date().timeIntervalSince(first) * 1_000))
        }
        let finish: @Sendable () -> Void = { [self] in
            lock.lock()
            guard !dropped.contains(utteranceID) else {
                lock.unlock()
                return
            }
            var current = records[utteranceID] ?? Record()
            current.drainedAt = Date()
            records[utteranceID] = current
            lock.unlock()
            onDrained(utteranceID)
        }
        if remaining > 0 {
            Task {
                try? await Task.sleep(for: .milliseconds(remaining))
                finish()
            }
        } else {
            finish()
        }
    }

    /// A truncated or flushed utterance: later frames and its end are ignored.
    func drop(utteranceID: UtteranceID) {
        lock.lock()
        defer { lock.unlock() }
        dropped.insert(utteranceID)
    }

    func record(_ utteranceID: UtteranceID) -> Record? {
        lock.lock()
        defer { lock.unlock() }
        return records[utteranceID]
    }
}

/// Ordered foreground-event pipe that stamps each event with its emission time.
final class E2EForegroundPipe: @unchecked Sendable {
    struct Item: Sendable {
        let event: ForegroundEvent
        let at: Date
    }

    private let lock = NSLock()
    private var continuation: AsyncStream<Item>.Continuation?

    func open() -> AsyncStream<Item> {
        lock.lock()
        defer { lock.unlock() }
        let (stream, continuation) = AsyncStream<Item>.makeStream(bufferingPolicy: .unbounded)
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
        continuation?.yield(Item(event: event, at: Date()))
    }
}

// MARK: - Runner

private struct E2EAnnouncementTrace {
    let turnIndex: Int
    let utteranceID: UtteranceID
    let kind: UtteranceKind
    let spokenText: String
    var drained = false
}

private struct E2ETurnTrace {
    let index: Int
    let spec: E2ETurnSpec
    var times = E2ETurnTimes()
    var utteranceID: UtteranceID?
    var sttTranscript: String?
    var replyText: String?
    var toolCalls: [E2EToolCall] = []
    var dispatched = false
    var sendDone = false
    var sendFailed = false
    var turnFinished = false
    var spoke = false
    var replyDrained = false
    var workerEnded = false
    var workerFinalText: String?
    var errors: [String] = []
}

enum E2ERunnerFailure: Error, CustomStringConvertible {
    case sessionSetup(String)

    var description: String {
        switch self {
        case .sessionSetup(let message): return message
        }
    }
}

/// The headless Voice Mode runtime: the same reducer loop `VoiceModeController` runs in the app
/// (event intake, effect execution, digester, live context, flight recorder), with the speaker
/// replaced by `E2EPlaybackSink` and the microphone by synthesized speech.
@MainActor
final class E2ECallRunner {
    private let config: E2EResolvedConfig
    private let options: E2ECallOptions
    private let outDir: URL
    private let cwd: URL
    private let client: DaemonClient
    private let transport: HTTPTransport
    private let clock: any ClockProtocol
    private let synthesize: @Sendable (String) async throws -> Data
    private let log: @Sendable (String) -> Void

    private var state = CallState()
    private var reducer: CallReducer
    private var sessionID = SessionID("pending")
    private var activeSessionID = ""
    private var sessionFile: String?
    private var debugLog: DebugLog?
    private var logRoot: URL { outDir.appendingPathComponent("log-root", isDirectory: true) }
    private var foreground: F2HTTPVoiceProvider?
    private var digester: HTTPForegroundDigester?
    private var lastPushedBoard: TaskBoard?
    private var deferredEvents: [CallEvent] = []
    private var timerTasks: [TimerKind: [Task<Void, Never>]] = [:]
    private var pumpTasks: [Task<Void, Never>] = []
    private var spokenAnnouncementText: [UtteranceID: String] = [:]

    private let pipe = E2EForegroundPipe()
    private var sink: E2EPlaybackSink!

    private var invariantViolations: [String] = []
    private var abortCount = 0
    private var errors: [String] = []
    private var backendTranscript: [E2ETranscriptEntry] = []
    private var announcements: [E2EAnnouncementTrace] = []
    private var workerTurnEndedCount = 0
    private var turn: E2ETurnTrace?

    init(
        config: E2EResolvedConfig,
        options: E2ECallOptions,
        outDir: URL,
        cwd: URL,
        client: DaemonClient,
        transport: HTTPTransport,
        clock: any ClockProtocol = SystemClock(),
        synthesize: @escaping @Sendable (String) async throws -> Data,
        log: @escaping @Sendable (String) -> Void
    ) {
        self.config = config
        self.options = options
        self.outDir = outDir
        self.cwd = cwd
        self.client = client
        self.transport = transport
        self.clock = clock
        self.synthesize = synthesize
        self.log = log
        self.reducer = CallReducer(sessionID: SessionID("pending"))
    }

    // MARK: Run

    func run(turns: [E2ETurnSpec]) async throws -> E2ESummary {
        let started = Date()
        sink = E2EPlaybackSink(realtime: options.realtimePlayback) { [weak self] utteranceID in
            Task { @MainActor [weak self] in
                await self?.process(.audio(.playbackDrained(utteranceID: utteranceID)))
            }
        }

        // Subscribe before connecting so the daemon's `connected` event is not missed.
        let workerEvents = await client.events()
        _ = await client.helloInfo()
        try await client.connect()
        do {
            var provider: String?
            var model: String?
            if let sessionModel = options.model {
                if let slash = sessionModel.firstIndex(of: "/") {
                    provider = String(sessionModel[sessionModel.startIndex..<slash])
                    model = String(sessionModel[sessionModel.index(after: slash)...])
                } else {
                    model = sessionModel
                }
            }
            let created = try await client.createSession(cwd: cwd.path, provider: provider, model: model)
            activeSessionID = created.activeSessionId
            sessionFile = created.sessionFile
            _ = try await client.attach(to: created.activeSessionId)
        } catch {
            await client.disconnect()
            throw E2ERunnerFailure.sessionSetup("cannot create a throwaway daemon session: \(error)")
        }
        sessionID = SessionID(activeSessionID)
        reducer = CallReducer(sessionID: sessionID)
        reducer.settleWindowMilliseconds = 0
        reducer.autonomyLevel = config.autonomy
        let debugLog = DebugLog(root: logRoot, sessionID: sessionID)
        self.debugLog = debugLog
        digester = HTTPForegroundDigester(
            endpoint: HTTPChatEndpoint(baseURL: config.apiBase, apiKey: config.apiKey, model: config.model),
            transport: transport
        )
        log("session \(activeSessionID) in \(cwd.path)")

        let foregroundStream = pipe.open()
        pumpTasks.append(Task { [weak self] in
            for await item in foregroundStream {
                guard let self else { break }
                await self.process(.foreground(item.event), receivedAt: item.at)
            }
        })
        pumpTasks.append(Task { [weak self] in
            for await event in workerEvents {
                guard let self else { break }
                await self.process(.worker(event))
            }
        })

        var results: [E2ETurnResult] = []
        await enterVoiceMode()
        if isVoiceActive {
            for (offset, spec) in turns.enumerated() {
                results.append(await runTurn(spec, index: offset + 1))
            }
        } else {
            errors.append("Voice Mode did not start")
        }
        let exitedCleanly = await exitVoiceMode()
        await shutdown()

        return E2ESummary(
            sessionId: activeSessionID,
            cwd: cwd.path,
            provider: F2HTTPVoiceProvider.providerIdentifier,
            chatModel: config.model,
            sttModel: config.sttModel,
            ttsModel: config.ttsModel,
            startedAt: ISO8601DateFormatter().string(from: started),
            totalDurationMs: Int64(Date().timeIntervalSince(started) * 1_000),
            turns: results,
            backendTranscript: backendTranscript,
            invariantViolations: invariantViolations,
            abortCount: abortCount,
            exitedCleanly: exitedCleanly,
            errors: errors
        )
    }

    private var isVoiceActive: Bool {
        if case .voice = state.session.mode { return true }
        return false
    }

    private var floorIsOpen: Bool { state.voice?.floor == .open }

    private func enterVoiceMode() async {
        await process(.ui(.voiceModeRequested))
        _ = await waitUntil(timeout: 20) { isVoiceActive }
    }

    /// Ends Voice Mode like the Voice Bar does: zero aborts, then Text Mode.
    private func exitVoiceMode() async -> Bool {
        guard isVoiceActive || state.session.mode == .enteringVoice else {
            if case .text = state.session.mode { return abortCount == 0 }
            return false
        }
        await process(.ui(.textModeRequested))
        let reachedText = await waitUntil(timeout: 10) {
            if case .text = state.session.mode { return true }
            return false
        }
        return reachedText && abortCount == 0
    }

    private func shutdown() async {
        for task in pumpTasks { task.cancel() }
        pumpTasks = []
        pipe.close()
        for kind in TimerKind.allCases { cancelTimers(kind: kind) }
        if let provider = foreground {
            foreground = nil
            await provider.stop()
        }
        try? await client.detach()
        if !options.keepSession {
            await cleanUpSession()
        }
        await client.disconnect()
        if let debugLog {
            await debugLog.flush()
            collectLogs()
        }
    }

    private func cleanUpSession() async {
        do {
            _ = try await client.sendCommand("kill", ["activeSessionId": activeSessionID], timeout: 60)
            if let sessionFile {
                _ = try await client.sendCommand("delete_saved_session", ["sessionPath": sessionFile], timeout: 30)
            }
        } catch {
            log("cleanup warning: \(error)")
        }
    }

    /// `DebugLog` writes below `<root>/sessions/<id>/`; the harness exposes the two files in `outDir`.
    private func collectLogs() {
        let sessionDirectory = logRoot
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent(DebugLog.sessionDirectoryName(for: sessionID), isDirectory: true)
        for name in ["debug.jsonl", "voice.jsonl"] {
            let source = sessionDirectory.appendingPathComponent(name)
            let destination = outDir.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: destination)
            try? FileManager.default.moveItem(at: source, to: destination)
        }
        try? FileManager.default.removeItem(at: logRoot)
    }

    // MARK: One turn

    private func runTurn(_ spec: E2ETurnSpec, index: Int) async -> E2ETurnResult {
        // Let any orientation or leftover announcement finish: a press would interrupt it.
        _ = await waitUntil(timeout: 15) { floorIsOpen }
        var trace = E2ETurnTrace(index: index, spec: spec)
        log("turn \(index): say \"\(spec.say)\" (expect \(spec.expect.rawValue))")

        let pcm: Data
        do {
            pcm = try await synthesize(spec.say)
        } catch {
            trace.errors.append("speech synthesis failed: \(error)")
            return finalize(trace, timedOut: false)
        }
        guard pcm.count >= Self.minimumPCMBytes, Self.hasSpeechEnergy(pcm) else {
            trace.errors.append("synthesized audio is too short or silent (\(pcm.count) bytes)")
            return finalize(trace, timedOut: false)
        }
        turn = trace

        // The push-to-talk path: press, release, then the captured PCM goes to the provider.
        debugLog?.log("ptt.press", ["source": "e2e"])
        await process(.ui(.pushToTalkPressed(interruptPlayedMilliseconds: nil)))
        debugLog?.log("ptt.release", ["source": "e2e"])
        turn?.times.speechEnd = Self.milliseconds(Date())
        await process(.ui(.pushToTalkReleased))
        guard let provider = foreground else {
            turn?.errors.append("voice provider is not running")
            return finalize(turn ?? trace, timedOut: false)
        }
        await syncBoardToForeground()
        let sending = Task { @MainActor [weak self] in
            do {
                _ = try await provider.sendUserAudio(pcm)
            } catch {
                self?.turn?.errors.append("sendUserAudio failed: \(error)")
                self?.turn?.sendFailed = true
            }
            self?.turn?.sendDone = true
        }

        let completed = await waitUntil(timeout: spec.timeoutSec) { turnIsComplete() }
        if !completed { sending.cancel() }
        return finalize(turn ?? trace, timedOut: !completed)
    }

    private func turnIsComplete() -> Bool {
        guard let turn, turn.sendDone else { return false }
        if turn.sendFailed { return true }
        guard turn.turnFinished, !turn.spoke || turn.replyDrained, floorIsOpen else { return false }
        guard turn.spec.expect == .workerAnnouncement else { return true }
        guard turn.dispatched else { return true }
        return turn.workerEnded && announcements.contains {
            $0.turnIndex == turn.index && ($0.kind == .final || $0.kind == .error) && $0.drained
        }
    }

    private func finalize(_ finished: E2ETurnTrace, timedOut: Bool) -> E2ETurnResult {
        var trace = finished
        turn = nil
        let spec = trace.spec
        if timedOut {
            trace.errors.append("timed out after \(Int(spec.timeoutSec)) s")
        }
        if !timedOut, trace.sttTranscript == nil, trace.errors.isEmpty {
            trace.errors.append("no speech-to-text transcript")
        }
        if !timedOut, spec.expect == .workerAnnouncement, !trace.dispatched, !trace.sendFailed {
            trace.errors.append("expected a worker dispatch, but the foreground did not call a task tool")
        }
        let own = announcements.filter { $0.turnIndex == trace.index }
        let final = own.last { $0.kind == .final || $0.kind == .error }
        let board = (state.voice?.taskBoard.entries ?? []).map {
            E2EBoardEntry(title: $0.title, phase: $0.phase.rawValue, summary: String($0.summary.prefix(300)))
        }
        let latencies = trace.times.latencies
        recordLatency(trace)
        return E2ETurnResult(
            index: trace.index,
            expect: spec.expect.rawValue,
            intendedText: spec.say,
            sttTranscript: trace.sttTranscript,
            sttMatchNote: E2EMatch.note(intended: spec.say, heard: trace.sttTranscript),
            foregroundReplyText: trace.replyText,
            toolCalls: trace.toolCalls,
            dispatchedToWorker: trace.dispatched,
            workerFinalText: trace.workerFinalText,
            announcementSpokenText: final?.spokenText,
            announcements: own.map { E2EAnnouncement(kind: $0.kind.rawValue, spokenText: $0.spokenText, drained: $0.drained) },
            taskBoardAfterTurn: board,
            latenciesMs: latencies,
            timedOut: timedOut,
            errors: trace.errors
        )
    }

    /// The per-stage stamps in the sidecar and one summary line in the debug log, like the app writes.
    private func recordLatency(_ trace: E2ETurnTrace) {
        guard let utteranceID = trace.utteranceID, let segmentID = state.voice?.segmentID else { return }
        let latencies = trace.times.latencies
        let stamps: [(VoiceSidecarRecord.LatencyStamp.Kind, Int64?)] = [
            (.speechEndToSTTDone, latencies.speechEndToSTTDone),
            (.sttDoneToChatFirstToken, latencies.sttDoneToChatFirstToken),
            (.sttDoneToChatDone, latencies.sttDoneToChatDone),
            (.chatDoneToTTSFirstByte, latencies.chatDoneToTTSFirstByte),
            (.ttsFirstByteToFirstFrame, latencies.ttsFirstByteToFirstFrame),
            (.speechEndToFirstFrame, latencies.speechEndToFirstFrame),
        ]
        for (kind, value) in stamps {
            guard let value else { continue }
            appendSidecarRecord(.latencyStamp(VoiceSidecarRecord.LatencyStamp(
                segmentID: segmentID,
                utteranceID: utteranceID,
                kind: kind,
                milliseconds: value,
                at: clock.now()
            )))
        }
        func text(_ value: Int64?) -> String { value.map(String.init) ?? "-" }
        debugLog?.log("latency", [
            "utteranceID": utteranceID.rawValue,
            "speechEndToSTTDone": text(latencies.speechEndToSTTDone),
            "sttDoneToChatFirstToken": text(latencies.sttDoneToChatFirstToken),
            "sttDoneToChatDone": text(latencies.sttDoneToChatDone),
            "chatDoneToTTSFirstByte": text(latencies.chatDoneToTTSFirstByte),
            "ttsFirstByteToFirstFrame": text(latencies.ttsFirstByteToFirstFrame),
            "speechEndToFirstFrame": text(latencies.speechEndToFirstFrame),
            "workerDurationMs": text(latencies.workerDurationMs),
            "endToEndTurnMs": text(latencies.endToEndTurnMs),
        ])
    }

    /// The push-to-talk submit checks of the app: at least 350 ms of audio with real energy.
    static let minimumPCMBytes = 16_800
    static let speechEnergyThreshold: Int32 = 512

    static func hasSpeechEnergy(_ pcm: Data) -> Bool {
        var peak: Int32 = 0
        pcm.withUnsafeBytes { raw in
            for sample in raw.bindMemory(to: Int16.self) {
                peak = max(peak, abs(Int32(sample)))
            }
        }
        return peak >= speechEnergyThreshold
    }

    static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return true
    }

    // MARK: Event intake

    private func process(_ event: CallEvent, receivedAt: Date = Date()) async {
        var queue: [(CallEvent, Date)] = [(event, receivedAt)]
        while let next = queue.first {
            queue.removeFirst()
            let deferred = await stepOne(
                TimestampedEvent(at: clock.now(), event: next.0),
                receivedAt: next.1
            )
            queue.append(contentsOf: deferred.map { ($0, Date()) })
        }
    }

    private func stepOne(_ timestamped: TimestampedEvent, receivedAt: Date) async -> [CallEvent] {
        let previous = state
        let (nextState, nextReducer, effects) = CallReducer.reduce(
            state: state,
            reducer: reducer,
            event: timestamped
        )
        state = nextState
        reducer = nextReducer
        deferredEvents.removeAll()

        debugLog?.logReducerStep(event: timestamped.event, effects: effects)
        if previous.voice?.floor != nextState.voice?.floor {
            debugLog?.log("floor", [
                "from": Self.describeFloor(previous.voice?.floor),
                "to": Self.describeFloor(nextState.voice?.floor),
            ])
        }

        if case .worker(.turnStarted) = timestamped.event,
           isVoiceActive, timerTasks[.livenessBeat] == nil {
            armTimer(TimerRequest(
                kind: .livenessBeat,
                fireAt: timestamped.at.adding(SpeechQueueScheduler.livenessBackoffMilliseconds[0])
            ))
        }

        switch timestamped.event {
        case .foreground(let foregroundEvent):
            observe(foregroundEvent, receivedAt: receivedAt)
            if case .agentSpeechEnded(let utteranceID) = foregroundEvent {
                sink.endUtterance(utteranceID: utteranceID)
            }
        case .worker(let workerEvent):
            observe(workerEvent, receivedAt: receivedAt)
        case .audio(.playbackDrained(let utteranceID)):
            debugLog?.log("playback.end", ["utteranceID": utteranceID.rawValue])
            observeDrained(utteranceID)
        case .audio, .timer, .ui:
            break
        }

        for violation in InvariantChecker.check(
            previous: previous,
            event: timestamped,
            next: nextState,
            effects: effects
        ) where !invariantViolations.contains(violation.description) {
            invariantViolations.append(violation.description)
        }

        await execute(effects)
        let deferred = deferredEvents
        deferredEvents.removeAll()
        return deferred
    }

    private func observe(_ event: ForegroundEvent, receivedAt: Date) {
        let at = Self.milliseconds(receivedAt)
        switch event {
        case .userSpeechFinal(let utteranceID, let transcript):
            guard turn != nil, turn?.utteranceID == nil else { return }
            turn?.utteranceID = utteranceID
            turn?.sttTranscript = transcript
            turn?.times.sttDone = at
        case .chatFirstToken(let utteranceID) where utteranceID == turn?.utteranceID:
            turn?.times.chatFirstToken = at
        case .chatCompleted(let utteranceID) where utteranceID == turn?.utteranceID:
            turn?.times.chatDone = at
        case .agentSpeechStarted(let utteranceID, _):
            debugLog?.log("playback.start", ["utteranceID": utteranceID.rawValue])
            if utteranceID == turn?.utteranceID { turn?.times.ttsFirstByte = at }
        case .agentSpeechDelta(let utteranceID, let text) where utteranceID == turn?.utteranceID:
            turn?.replyText = text
        case .toolCall(let name, let argumentsJSON):
            turn?.toolCalls.append(E2EToolCall(name: name, arguments: argumentsJSON))
        case .turnFinished(let utteranceID, let spoke) where utteranceID == turn?.utteranceID:
            turn?.turnFinished = true
            turn?.spoke = spoke
        case .error(let message):
            turn?.errors.append("provider error: \(message)")
        default:
            break
        }
    }

    private func observe(_ event: WorkerEvent, receivedAt: Date) {
        let at = Self.milliseconds(receivedAt)
        switch event {
        case .transcriptAppended(let message):
            backendTranscript.append(E2ETranscriptEntry(
                seq: message.seq,
                role: message.role.rawValue,
                text: String(message.text.prefix(400))
            ))
        case .turnStarted:
            if turn != nil, turn?.times.workerStart == nil { turn?.times.workerStart = at }
        case .turnEnded(_, let finalText):
            workerTurnEndedCount += 1
            if turn != nil {
                turn?.workerEnded = true
                turn?.times.workerEnd = at
                turn?.workerFinalText = finalText
            }
        default:
            break
        }
    }

    private func observeDrained(_ utteranceID: UtteranceID) {
        let record = sink.record(utteranceID)
        let drainedAt = record?.drainedAt.map(Self.milliseconds) ?? Self.milliseconds(Date())
        if utteranceID == turn?.utteranceID {
            turn?.replyDrained = true
            turn?.times.firstFrame = record?.firstFrameAt.map(Self.milliseconds)
            turn?.times.lastSpokenDrained = drainedAt
        }
        if let index = announcements.firstIndex(where: { $0.utteranceID == utteranceID }) {
            announcements[index].drained = true
            if announcements[index].turnIndex == turn?.index {
                turn?.times.lastSpokenDrained = drainedAt
            }
        }
    }

    // MARK: Effects

    private func execute(_ effects: [CallEffect]) async {
        for effect in effects {
            switch effect {
            case .daemonCommand(let turnID, let command):
                await sendDaemonCommand(command, turnID: turnID)

            case .foregroundStart(_, let segmentID, let board):
                let provider = makeProvider()
                foreground = provider
                do {
                    try await provider.start(sessionID: sessionID, segmentID: segmentID, board: board)
                    lastPushedBoard = board
                } catch {
                    debugLog?.log("error", ["stage": "foregroundStart", "error": "\(error)"])
                    errors.append("foreground start failed: \(error)")
                    foreground = nil
                    deferredEvents.append(.foreground(.error(message: "\(error)")))
                }

            case .foregroundStop:
                let provider = foreground
                foreground = nil
                lastPushedBoard = nil
                await provider?.stop()

            case .speak(let utteranceID, let text, let kind):
                await speakAnnouncement(utteranceID: utteranceID, text: text, kind: kind)

            case .cancelForegroundTurn:
                await foreground?.cancelCurrentTurn()

            case .truncate(let utteranceID):
                debugLog?.log("playback.interrupted", ["utteranceID": utteranceID.rawValue])
                try? await foreground?.truncate(utteranceID: utteranceID)
                sink.drop(utteranceID: utteranceID)

            case .flushPlayback(let utteranceID):
                sink.drop(utteranceID: utteranceID)

            case .startCapture, .stopCapture, .duckPlayback, .setPlaybackEpoch:
                break

            case .sidecarAppend(.voiceOnlyMessage(let record)):
                let spokenText = spokenAnnouncementText.removeValue(forKey: record.utteranceID) ?? record.text
                appendSidecarRecord(.voiceOnlyMessage(VoiceSidecarRecord.VoiceOnlyMessage(
                    segmentID: record.segmentID,
                    utteranceID: record.utteranceID,
                    kind: record.kind,
                    text: spokenText,
                    at: record.at
                )))
                await foreground?.announcementSpoken(
                    utteranceID: record.utteranceID,
                    text: spokenText,
                    kind: record.kind
                )

            case .sidecarAppend(let record):
                appendSidecarRecord(record)

            case .scheduleTimer(let request):
                armTimer(request)

            case .cancelTimer(let kind):
                cancelTimers(kind: kind)
            }
        }
    }

    private func makeProvider() -> F2HTTPVoiceProvider {
        func endpoint(_ model: String, _ path: String) -> F2ServiceEndpoint {
            F2ServiceEndpoint(baseURL: config.apiBase, model: model, path: path)
        }
        let sink = self.sink!
        return F2HTTPVoiceProvider(
            configuration: F2HTTPConfiguration(
                apiKey: config.apiKey,
                stt: endpoint(config.sttModel, "/audio/transcriptions"),
                chat: endpoint(config.model, "/chat/completions"),
                tts: endpoint(config.ttsModel, "/audio/speech"),
                ttsVoice: config.voice,
                instructions: CallPrompts.foregroundVoiceSystemPrompt
            ),
            transport: transport,
            onEvent: { [pipe] in pipe.send($0) },
            onAudioDelta: { delta in sink.enqueue(utteranceID: delta.utteranceID, pcm: delta.pcm16) },
            debugLog: debugLog
        )
    }

    /// Pushes the live TaskBoard to the provider before a turn, so status questions use current state.
    private func syncBoardToForeground() async {
        guard let provider = foreground else { return }
        let board = state.voice?.taskBoard ?? CallReducer.buildTaskBoard(from: state.session)
        guard board != lastPushedBoard else { return }
        lastPushedBoard = board
        await provider.boardUpdated(board: board)
    }

    private func sendDaemonCommand(_ command: DaemonCommand, turnID: TurnID) async {
        var fields: [String: String] = ["turnID": turnID.rawValue]
        switch command {
        case .prompt(let text, let envelope):
            fields.merge(["command": "prompt", "text": text, "envelope": envelope ?? "none"]) { $1 }
        case .followUp(let text, let envelope):
            fields.merge(["command": "followUp", "text": text, "envelope": envelope ?? "none"]) { $1 }
        case .steer(let text, let envelope):
            fields.merge(["command": "steer", "text": text, "envelope": envelope ?? "none"]) { $1 }
        case .abort:
            fields["command"] = "abort"
        }
        debugLog?.log("worker.command", fields)
        do {
            switch command {
            case .prompt(let text, let envelope):
                _ = try await client.prompt(text, asFollowUp: false, hiddenContext: envelope.map(DaemonClient.envelopeMessage))
                turn?.dispatched = true
            case .followUp(let text, let envelope):
                _ = try await client.prompt(text, asFollowUp: true, hiddenContext: envelope.map(DaemonClient.envelopeMessage))
                turn?.dispatched = true
            case .steer(let text, let envelope):
                if let envelope {
                    try await client.appendCustomMessage(DaemonClient.envelopeMessage(envelope))
                }
                _ = try await client.steer(text)
                turn?.dispatched = true
            case .abort:
                abortCount += 1
                try await client.stop()
            }
        } catch {
            debugLog?.log("error", ["stage": "daemonCommand", "turnID": turnID.rawValue, "error": "\(error)"])
            turn?.errors.append("daemon command failed: \(error)")
        }
    }

    /// One announcement: digest the worker text out-of-band, then speak it with tools disabled.
    private func speakAnnouncement(utteranceID: UtteranceID, text: String, kind: UtteranceKind) async {
        guard let foreground else { return }
        var spokenText = text
        defer {
            spokenAnnouncementText[utteranceID] = spokenText
        }
        let announcement = state.voice?.speechQueue.announcements.first { $0.id == utteranceID }
        let needsDigest = if let announcement {
            !announcement.isCannedText
                && !(announcement.kind == .final && LocalSpokenText.isShortPlainProse(announcement.text))
        } else {
            true
        }
        if let digester, needsDigest, let voice = state.voice, let announcement {
            let message = TranscriptMessage(
                id: MessageID(utteranceID.rawValue),
                seq: announcement.asOfSeq,
                role: .assistant,
                text: text,
                at: announcement.createdAt
            )
            spokenText = await digester.speechText(for: message, board: voice.taskBoard)
            debugLog?.log("digest", ["utteranceID": utteranceID.rawValue, "input": text, "output": spokenText])
        } else {
            debugLog?.log("digest", [
                "utteranceID": utteranceID.rawValue,
                "input": text,
                "output": text,
                "mode": needsDigest ? "no-digester" : "skipped",
            ])
        }
        announcements.append(E2EAnnouncementTrace(
            turnIndex: turn?.index ?? 0,
            utteranceID: utteranceID,
            kind: kind,
            spokenText: spokenText
        ))
        do {
            try await foreground.speak(utteranceID: utteranceID, text: spokenText, kind: kind)
        } catch {
            debugLog?.log("error", ["stage": "speak", "utteranceID": utteranceID.rawValue, "error": "\(error)"])
            turn?.errors.append("announcement speech failed: \(error)")
            deferredEvents.append(.foreground(.speakFailed(utteranceID: utteranceID)))
        }
    }

    private func appendSidecarRecord(_ record: VoiceSidecarRecord) {
        debugLog?.appendSidecar(record)
        switch record {
        case .segmentStart(let start):
            debugLog?.log("segment.start", ["segmentID": start.segmentID.rawValue, "reason": start.reason.rawValue])
        case .segmentEnd(let end):
            debugLog?.log("segment.end", ["segmentID": end.segmentID.rawValue, "reason": end.reason.rawValue])
        case .voiceOnlyMessage(let message):
            debugLog?.log("announcement", [
                "utteranceID": message.utteranceID.rawValue,
                "kind": message.kind.rawValue,
                "text": message.text,
            ])
        case .userUtterance(let utterance):
            debugLog?.log("userUtterance", [
                "utteranceID": utterance.utteranceID.rawValue,
                "transcript": utterance.transcript,
            ])
        case .messageDelivery, .latencyStamp:
            break
        }
    }

    // MARK: Timers

    private func armTimer(_ request: TimerRequest) {
        guard let fireAt = request.fireAt else { return }
        let delay = max(0, fireAt.millisecondsSinceEpoch - clock.now().millisecondsSinceEpoch)
        let task = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .milliseconds(delay))
            }
            guard !Task.isCancelled else { return }
            await self?.process(.timer(Self.timerEvent(for: request)))
        }
        timerTasks[request.kind, default: []].append(task)
    }

    private func cancelTimers(kind: TimerKind) {
        for task in timerTasks[kind] ?? [] { task.cancel() }
        timerTasks[kind] = nil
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

    private static func describeFloor(_ floor: Floor?) -> String {
        switch floor {
        case nil: "none"
        case .open: "open"
        case .user: "user"
        case .thinking: "thinking"
        case .agent(let utteranceID, let kind): "agent(\(utteranceID.rawValue), \(kind))"
        case .draining: "draining"
        }
    }
}
