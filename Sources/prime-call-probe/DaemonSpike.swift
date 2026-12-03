import Foundation

import DaemonKit

/// Live spike S1 (issue #2): exercises the daemon v7 protocol against a throwaway
/// session created (and afterwards destroyed) by the probe itself. Never touches
/// any pre-existing session: every session-scoped command carries the
/// `activeSessionId` returned by our own `create`.
///
/// Scenarios (issue #2): abort family, steer latency, side questions, hidden
/// custom messages, rlm.spawn child lifecycle, second client.
enum DaemonSpike {
    static let spikeStart = Date()

    static func log(_ text: String) {
        print(String(format: "[%8.3f] %@", Date().timeIntervalSince(spikeStart), text))
    }

    /// Fatal spike error; thrown (never `exit`) so the cleanup defer still runs.
    struct SpikeFailure: Error, CustomStringConvertible {
        let description: String
    }

    static func fail(_ text: String) -> SpikeFailure {
        SpikeFailure(description: text)
    }

    struct Options {
        var socketPath: String?
        var model: String?
        var keepSession = false
        var only: [String] = []
    }

    static func run(_ arguments: [String]) -> Int32 {
        guard let options = parseOptions(arguments) else {
            printUsage()
            return 2
        }

        do {
            try runSpike(options)
            return 0
        } catch {
            FileHandle.standardError.write("daemon-spike: \(error)\n".data(using: .utf8)!)
            return 1
        }
    }

    // MARK: - CLI

    static func printUsage() {
        print("""
        daemon-spike - live prime-agent.daemon v7 protocol spike (issue #2)

        USAGE: prime-call-probe daemon-spike [options]

        Options:
          --socket <path>   Daemon socket path (default: discover via prime-agent status --json)
          --model <p/m>     provider/model for the throwaway session (default: daemon default)
          --keep            Do not kill/delete the throwaway session afterwards
          --only <name>     Run only the named scenarios (repeatable):
                            abort, steer, sideq, custom, child, second
          --help            Show this help

        The probe creates its own throwaway session in a temp directory, attaches to
        it, runs every scenario, then kills the session and deletes its saved file.
        """)
    }

    static func parseOptions(_ arguments: [String]) -> Options? {
        var options = Options()
        var iterator = arguments.makeIterator()
        while let argument = iterator.next() {
            switch argument {
            case "--help", "-h":
                return nil
            case "--socket":
                guard let value = iterator.next() else { return nil }
                options.socketPath = value
            case "--model":
                guard let value = iterator.next() else { return nil }
                options.model = value
            case "--keep":
                options.keepSession = true
            case "--only":
                guard let value = iterator.next() else { return nil }
                options.only.append(contentsOf: value.split(separator: ",").map(String.init))
            default:
                return nil
            }
        }
        return options
    }

    // MARK: - Runner

    static func runSpike(_ options: Options) throws {
        let socketPath: String
        if let explicit = options.socketPath {
            socketPath = explicit
        } else {
            socketPath = try DaemonConnection.discoverSocketPath()
        }
        log("socket: \(socketPath)")

        let connection = try DaemonConnection(socketPath: socketPath, clientId: "prime-call-probe:spike-a")
        connection.onRecord = { record in dumpRecord(record) }

        guard let hello = waitHello(connection) else {
            throw fail("daemon did not greet with daemon_hello within 15s")
        }
        log("hello: protocol=\(hello.protocolName) v\(hello.protocolVersion) schema=\(hello.schemaId ?? "?") app=\(hello.appVersion ?? "?")")
        guard hello.protocolName == CommandEnvelope.protocolName, hello.protocolVersion >= 7 else {
            throw fail("unexpected protocol \(hello.protocolName) v\(hello.protocolVersion)")
        }

        // Throwaway session: created in a temp dir, removed at the end.
        let fileManager = FileManager.default
        let workDir = fileManager.temporaryDirectory
            .appendingPathComponent("prime-call-s1-\(UUID().uuidString.prefix(8))")
        try fileManager.createDirectory(at: workDir, withIntermediateDirectories: true)

        var config: JSONDictionary = ["cwd": workDir.path]
        if let model = options.model {
            if let slash = model.firstIndex(of: "/") {
                config["provider"] = String(model[model.startIndex..<slash])
                config["model"] = String(model[model.index(after: slash)...])
            } else {
                config["model"] = model
            }
        }

        log("create: config=\(JSONText.compact(config))")
        let created = try connection.send("create", ["config": config], timeout: 240)
        guard created.success, let data = created.dataDictionary,
              let activeSessionId = data["activeSessionId"] as? String else {
            throw fail("create refused: \(created.error ?? "?") data=\(created.dataString())")
        }
        let sessionFile = data["sessionFile"] as? String
        log("created session (throwaway) file=\(sessionFile ?? "?")")

        log("attach (chunked snapshot)")
        let attached = try connection.send(
            "attach",
            ["activeSessionId": activeSessionId,
             "capabilities": ["attach_snapshot", "event_sequence", "chunked_snapshot"]],
            timeout: 120
        )
        guard attached.success else {
            throw fail("attach refused: \(attached.error ?? "?")")
        }
        _ = try connection.waitForSessionEvent("session_snapshot_end", timeout: 60)
        log("snapshot complete (frames so far: \(connection.snapshotRecords().count))")

        defer {
            if options.keepSession {
                log("cleanup skipped (--keep): session stays alive on purpose")
            } else {
                cleanup(connection: connection, activeSessionId: activeSessionId,
                        sessionFile: sessionFile, workDir: workDir)
            }
        }

        let harness = SpikeHarness(connection: connection, activeSessionId: activeSessionId)
        let wanted: Set<String> = options.only.isEmpty
            ? ["abort", "steer", "sideq", "custom", "child", "second"]
            : Set(options.only)

        if wanted.contains("abort") { try AbortScenario(harness: harness).run() }
        if wanted.contains("steer") { try SteerScenario(harness: harness).run() }
        if wanted.contains("sideq") { try SideQuestionScenario(harness: harness).run() }
        if wanted.contains("custom") { try CustomMessageScenario(harness: harness).run() }
        if wanted.contains("child") { try ChildSpawnScenario(harness: harness).run() }
        if wanted.contains("second") { try SecondClientScenario(harness: harness).run() }

        log("all requested scenarios finished")
    }

    static func waitHello(_ connection: DaemonConnection) -> DaemonHello? {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if let hello = connection.hello { return hello }
            if connection.isClosed { return nil }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return nil
    }

    static func cleanup(connection: DaemonConnection, activeSessionId: String,
                        sessionFile: String?, workDir: URL) {
        do {
            log("cleanup: kill throwaway session")
            let killed = try connection.send("kill", ["activeSessionId": activeSessionId], timeout: 60)
            log("kill response: success=\(killed.success) error=\(killed.error ?? "-")")

            var savedPath = sessionFile
            if savedPath == nil || killed.success == false {
                let listed = try? connection.send("list", ["all": true], timeout: 30)
                if let rows = listed?.dataDictionary?["sessions"] as? [JSONDictionary] {
                    savedPath = rows.first { $0["activeSessionId"] as? String == activeSessionId }?["sessionFile"] as? String
                }
            }
            if let savedPath {
                log("cleanup: delete saved session file")
                let deleted = try connection.send("delete_saved_session", ["sessionPath": savedPath], timeout: 30)
                log("delete_saved_session: success=\(deleted.success) error=\(deleted.error ?? "-")")
            } else {
                log("cleanup: no saved session file found to delete")
            }
        } catch {
            log("cleanup warning: \(error)")
        }
        try? FileManager.default.removeItem(at: workDir)
        connection.close()
        log("cleanup done")
    }

    // MARK: - Frame dumping

    static let quietFrameTypes: Set<String> = [
        "message_update", "session_snapshot_chunk", "session_snapshot_begin",
    ]

    static func dumpRecord(_ record: FrameRecord) {
        let type = record.frameType
        if quietFrameTypes.contains(type) {
            log("<-\(type) (suppressed, \(record.rawLine.count) bytes)")
            return
        }
        var line = record.rawLine
        if line.count > 2400 { line = String(line.prefix(2400)) + " …" }
        log("<- \(line)")
    }
}

// MARK: - Harness

/// Session-scoped helpers shared by all scenarios.
struct SpikeHarness {
    let connection: DaemonConnection
    let activeSessionId: String

    func log(_ text: String) { DaemonSpike.log(text) }

    @discardableResult
    func command(_ type: String, _ fields: JSONDictionary = [:], timeout: TimeInterval = 60,
                 autoResume: Bool = true) throws -> DaemonResponse {
        var scoped = fields
        scoped["activeSessionId"] = activeSessionId
        let response = try connection.send(type, scoped, timeout: timeout)
        // Any abort leaves queued session input SUSPENDED; every later prompt is
        // refused until resume_queue. Auto-resume (once) unless the caller is
        // explicitly probing the suspension.
        if type == "prompt", autoResume, !response.success,
           (response.error ?? "").contains("suspended") {
            _ = try connection.send("resume_queue", ["activeSessionId": activeSessionId], timeout: 30)
            return try connection.send(type, scoped, timeout: timeout)
        }
        return response
    }

    func state() throws -> JSONDictionary {
        let response = try command("get_state", timeout: 30)
        guard response.success, let data = response.dataDictionary else {
            throw DaemonError.refused("get_state", response.error ?? "?")
        }
        return data
    }

    /// Polls `get_state` until the predicate holds (or throws on timeout).
    func waitState(timeout: TimeInterval, label: String, where predicate: (JSONDictionary) -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try predicate(state()) { return }
            Thread.sleep(forTimeInterval: 0.4)
        }
        throw DaemonError.eventTimeout("state: \(label)")
    }

    func waitIdle(timeout: TimeInterval = 90) throws {
        try waitState(timeout: timeout, label: "idle") { state in
            (state["isStreaming"] as? Bool != true)
                && (state["isRunningTools"] as? Bool != true)
                && (state["isBashRunning"] as? Bool != true)
                && (state["isCompacting"] as? Bool != true)
        }
    }

    /// Sends a `prompt` and waits until the turn reaches tool execution. Event-based
    /// (a `tool_execution_start` record): the model typically backgrounds `sleep`
    /// inside python_repl, so the tool call itself can finish in milliseconds and
    /// polling `get_state.isRunningTools` races and loses.
    @discardableResult
    func promptWithToolWork(_ message: String, timeout: TimeInterval = 90) throws -> DaemonResponse {
        let response = try command("prompt", ["message": message])
        guard response.success else {
            throw DaemonError.refused("prompt", response.error ?? "?")
        }
        _ = try connection.waitForRecord(timeout: timeout) { record in
            guard record.activeSessionId == activeSessionId,
                  record.frameType == "tool_execution_start" else { return false }
            return true
        }
        Thread.sleep(forTimeInterval: 1.0)
        return response
    }

    /// Waits for an assistant message whose content contains the marker. Fails fast
    /// if a `turn_end` carrying an `error` arrives first (e.g. a malformed injected
    /// custom message kills the turn without any model output).
    func waitAssistantMarker(_ marker: String, timeout: TimeInterval = 120) throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let records = connection.snapshotRecords()
            if let record = records.last(where: { record in
                guard let event = record.sessionEvent,
                      event["type"] as? String == "message_end",
                      let message = WireTranscriptMessage.fromEvent(event),
                      message.role == "assistant",
                      let content = message.textContent,
                      content.contains(marker) else { return false }
                return true
            }) {
                return WireTranscriptMessage.fromEvent(record.sessionEvent!)!.textContent ?? ""
            }
            if let failure = records.last(where: { record in
                guard let event = record.sessionEvent,
                      event["type"] as? String == "turn_end",
                      let error = event["error"] as? String, !error.isEmpty else { return false }
                return true
            }) {
                throw DaemonError.eventTimeout("assistant marker \(marker) (turn failed: \((failure.sessionEvent!["error"] as? String) ?? "?"))")
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw DaemonError.eventTimeout("assistant marker \(marker)")
    }

    func eventLogSince(_ index: Int) -> [FrameRecord] {
        Array(connection.snapshotRecords().dropFirst(index))
    }

    func recordIndex() -> Int {
        connection.snapshotRecords().count
    }
}

// MARK: - S1: abort family

/// `abort`, `abort_and_clear_queue`, `abort_and_send_queued`, `clear_queue`, `get_queue`.
struct AbortScenario {
    let harness: SpikeHarness

    func run() throws {
        harness.log("=== S1: abort family ===")

        let variants: [(String, String, String, Bool)] = [
            ("plain abort + queue inspection", "LONG-DONE-1", "QUEUE-ONE", false),
            ("abort_and_clear_queue", "LONG-DONE-2", "QUEUE-TWO", false),
            ("abort_and_send_queued", "LONG-DONE-3", "QUEUE-THREE", true),
        ]
        for (name, promptMarker, queuedMarker, expectQueuedTurn) in variants {
            do {
                try runAbortWhileQueued(
                    name: name,
                    promptMarker: promptMarker,
                    queuedMarker: queuedMarker,
                    abortCommand: abortCommand(name),
                    expectQueuedTurn: expectQueuedTurn
                )
            } catch {
                harness.log("variant '\(name)' failed: \(error)")
            }
        }
    }

    func abortCommand(_ name: String) -> String {
        if name.contains("clear") { return "abort_and_clear_queue" }
        if name.contains("send_queued") { return "abort_and_send_queued" }
        return "abort"
    }

    func runAbortWhileQueued(name: String, promptMarker: String, queuedMarker: String,
                             abortCommand: String, expectQueuedTurn: Bool = false) throws {
        harness.log("--- \(name) ---")
        try harness.waitIdle()

        let baseline = sleepProcessCount()
        _ = try harness.promptWithToolWork(
            "Run exactly this bash command and wait for it to finish: sleep 6. " +
            "After it finishes, reply with exactly: \(promptMarker)"
        )
        harness.log("tool work observed; sleep processes: baseline=\(baseline) now=\(sleepProcessCount())")

        // Queue state with an empty queue, then with one queued follow-up.
        let emptyQueue = try harness.command("get_queue")
        harness.log("get_queue (empty): \(emptyQueue.success) \(emptyQueue.dataString())")

        let queued = try harness.command("prompt", [
            "message": "This is a queued follow-up. When you get to it, reply with exactly: \(queuedMarker)",
            "streamingBehavior": "followUp",
            "queueIfBusy": true,
        ])
        harness.log("queued prompt: success=\(queued.success) \(queued.dataString())")

        let oneQueue = try harness.command("get_queue")
        harness.log("get_queue (1 queued): \(oneQueue.success) \(oneQueue.dataString())")

        if abortCommand != "abort_and_send_queued" {
            // clear_queue semantics are exercised on the first two variants.
            let cleared = try harness.command("clear_queue")
            harness.log("clear_queue: \(cleared.success) \(cleared.dataString())")
            let afterClear = try harness.command("get_queue")
            harness.log("get_queue (after clear): \(afterClear.success) \(afterClear.dataString())")
            // Re-queue so the abort variant still has something queued behind it.
            _ = try harness.command("prompt", [
                "message": "This is a queued follow-up. When you get to it, reply with exactly: \(queuedMarker)",
                "streamingBehavior": "followUp",
                "queueIfBusy": true,
            ])
        }

        // Abort while the sleep tool call is still running.
        let abortStart = Date()
        let aborted = try harness.command(abortCommand, timeout: 60)
        let abortResponseLatency = Date().timeIntervalSince(abortStart)
        harness.log("\(abortCommand): success=\(aborted.success) error=\(aborted.error ?? "-") data=\(aborted.dataString()) responseLatency=\(abortResponseLatency)s")

        // What events the abort produced (stopReason aborted etc.).
        var abortEvents: [String] = []
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.25)
            abortEvents = harness.connection.snapshotRecords()
                .filter { $0.receivedAt >= abortStart }
                .map { $0.frameType }
            if abortEvents.contains(where: { $0 == "turn_end" || $0 == "agent_end" }) { break }
        }
        harness.log("events after abort: \(abortEvents.joined(separator: " "))")

        // Did the running sleep process actually die?
        Thread.sleep(forTimeInterval: 1.5)
        let after = sleepProcessCount()
        harness.log("sleep processes after abort: baseline=\(baseline) now=\(after) (running bash stopped: \(after <= baseline ? "YES" : "NO/UNCLEAR"))")

        // Session must settle back to idle.
        try harness.waitIdle(timeout: 30)
        let finalQueue = try harness.command("get_queue")
        harness.log("get_queue (post-abort): \(finalQueue.success) \(finalQueue.dataString())")

        if expectQueuedTurn {
            // The queued follow-up should now run as its own turn automatically.
            let content = try harness.waitAssistantMarker(queuedMarker, timeout: 150)
            harness.log("queued follow-up ran after abort_and_send_queued: \(content.prefix(120))")
        } else {
            // The queued message must NOT run on its own.
            let settled = (try? harness.waitAssistantMarker(queuedMarker, timeout: 12)) != nil
            harness.log("queued follow-up ran unexpectedly: \(settled ? "YES (unexpected)" : "no (expected)")")

            if abortCommand == "abort" {
                // Plain abort leaves queued input SUSPENDED: a fresh prompt is refused
                // until resume_queue. Verify the refusal, then resume and confirm the
                // queued follow-up is delivered.
                let refused = try? harness.command("prompt", ["message": "hello"], autoResume: false)
                harness.log("prompt while queue suspended: success=\(refused?.success ?? false) error=\(refused?.error ?? "?")")
                let resumed = try harness.command("resume_queue")
                harness.log("resume_queue: success=\(resumed.success) error=\(resumed.error ?? "-") data=\(resumed.dataString())")
                if let content = try? harness.waitAssistantMarker(queuedMarker, timeout: 150) {
                    harness.log("queued follow-up ran after resume_queue: \(content.prefix(120))")
                } else {
                    harness.log("queued follow-up did not run after resume_queue")
                }
            } else {
                // abort_and_clear_queue: the queue is empty, but input admission is
                // STILL suspended — a fresh prompt is refused until resume_queue.
                let admitted = try harness.command("prompt", [
                    "message": "Reply with exactly: POST-CLEAR-OK",
                ], autoResume: false)
                harness.log("prompt after abort_and_clear_queue: success=\(admitted.success) error=\(admitted.error ?? "-")")
                if !admitted.success {
                    let resumed = try harness.command("resume_queue")
                    harness.log("resume_queue after abort_and_clear_queue: success=\(resumed.success)")
                    let retry = try harness.command("prompt", ["message": "Reply with exactly: POST-CLEAR-OK"], autoResume: false)
                    harness.log("prompt after resume_queue: success=\(retry.success) error=\(retry.error ?? "-")")
                }
                if let content = try? harness.waitAssistantMarker("POST-CLEAR-OK", timeout: 120) {
                    harness.log("session healthy after abort_and_clear_queue: \(content.prefix(60))")
                }
            }
        }
    }

    /// Counts live `sleep` processes owned by anyone (relative comparison only).
    func sleepProcessCount() -> Int {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-x", "sleep"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8)?
                .split(separator: "\n")
                .filter { !$0.isEmpty }
                .count ?? 0
        } catch {
            return -1
        }
    }
}

// MARK: - S2: steer latency

/// `steer` delivered during a multi-second tool call; exact confirmation event and latency.
struct SteerScenario {
    let harness: SpikeHarness

    func run() throws {
        harness.log("=== S2: steer latency ===")
        try harness.waitIdle()

        _ = try harness.promptWithToolWork(
            "Run exactly this bash command and wait for it to finish: sleep 8. " +
            "After it finishes, reply with exactly: STEER-DONE"
        )

        let steerStart = Date()
        let steered = try harness.command("steer", [
            "message": "Steering update: when you reply after the sleep, also include the word PINEAPPLE.",
        ])
        let responseLatency = Date().timeIntervalSince(steerStart)
        harness.log("steer response: success=\(steered.success) error=\(steered.error ?? "-") data=\(steered.dataString()) latency=\(responseLatency)s")

        // Watch every event between steer send and the final assistant message.
        let final = try harness.waitAssistantMarker("STEER-DONE", timeout: 150)
        let since = harness.connection.snapshotRecords().filter { $0.receivedAt >= steerStart }
        let timeline = since.map { record in
            String(format: "%.3f %@", record.receivedAt.timeIntervalSince(steerStart), record.frameType)
        }
        harness.log("events since steer: " + timeline.joined(separator: " | "))

        // The steer must have reached the model mid-turn (PINEAPPLE in the final text).
        let delivered = final.contains("PINEAPPLE")
        harness.log("steer delivered into running turn (PINEAPPLE present): \(delivered ? "YES" : "NO")")

        // The confirmation event for the steer itself (user message echo or equivalent).
        let steerEcho = since.first { record in
            guard let event = record.sessionEvent,
                  event["type"] as? String == "message_end",
                  let message = WireTranscriptMessage.fromEvent(event) else { return false }
            return message.role == "user" && (message.textContent ?? "").contains("PINEAPPLE")
        }
        if let steerEcho {
            var line = steerEcho.rawLine
            if line.count > 700 { line = String(line.prefix(700)) + " …" }
            harness.log("steer confirmation frame (+\(String(format: "%.3f", steerEcho.receivedAt.timeIntervalSince(steerStart)))s): \(line)")
        } else {
            harness.log("steer confirmation frame: none observed (no user message_end echo)")
        }
    }
}

// MARK: - S3: side questions

/// `start_side_question` (with `previousTurns`) while a main turn is active, plus
/// `abort_side_question`.
struct SideQuestionScenario {
    let harness: SpikeHarness

    func run() throws {
        harness.log("=== S3: side questions ===")
        try harness.waitIdle()

        let mainStart = Date()
        _ = try harness.promptWithToolWork(
            "Run exactly this bash command and wait for it to finish: sleep 10. " +
            "After it finishes, reply with exactly: MAIN-DONE"
        )

        // A completing side question while the main turn runs.
        let sqStart = Date()
        let started = try harness.command("start_side_question", [
            "sideQuestionId": "sq-alpha",
            "question": "Answer in exactly one word, lowercase: what color is a clear daytime sky?",
            "previousTurns": 3,
        ], timeout: 120)
        harness.log("start_side_question(sq-alpha): success=\(started.success) error=\(started.error ?? "-") data=\(started.dataString()) latency=\(Date().timeIntervalSince(sqStart))s")

        // Only one side question may run per client+session; a second concurrent
        // start is refused. Wait for sq-alpha to finish, then start one and abort it
        // immediately to observe abort_side_question on a live question.
        let concurrent = try harness.command("start_side_question", [
            "sideQuestionId": "sq-beta",
            "question": "What is 2+2? Answer with just the number.",
        ], timeout: 120)
        harness.log("start_side_question(sq-beta, concurrent): success=\(concurrent.success) error=\(concurrent.error ?? "-") data=\(concurrent.dataString())")

        _ = try harness.connection.waitForRecord(timeout: 60) { $0.frameType == "side_question_event" && (($0.raw["event"] as? JSONDictionary)?["status"] as? String) == "complete" }

        let betaStart = Date()
        let aborted = try harness.command("start_side_question", [
            "sideQuestionId": "sq-beta",
            "question": "Count slowly from 1 to 50, then answer: what is 7 times 8?",
        ], timeout: 120)
        harness.log("start_side_question(sq-beta): success=\(aborted.success) error=\(aborted.error ?? "-") data=\(aborted.dataString())")
        let abortResponse = try harness.command("abort_side_question", ["sideQuestionId": "sq-beta"], timeout: 60)
        harness.log("abort_side_question(sq-beta, +\(String(format: "%.3f", Date().timeIntervalSince(betaStart)))s): success=\(abortResponse.success) error=\(abortResponse.error ?? "-") data=\(abortResponse.dataString())")

        // Main turn must complete normally, unaffected by the side questions.
        let final = try harness.waitAssistantMarker("MAIN-DONE", timeout: 180)
        harness.log("main turn completed: \(String(final.prefix(80))) total=\(Date().timeIntervalSince(mainStart))s")

        // Side-question events observed while the main turn ran.
        let sideEvents = harness.connection.snapshotRecords()
            .filter { $0.receivedAt >= sqStart }
            .filter { $0.frameType.contains("side_question") }
        harness.log("side_question frames observed: \(sideEvents.count)")
        for record in sideEvents {
            var line = record.rawLine
            if line.count > 700 { line = String(line.prefix(700)) + " …" }
            harness.log("side frame: \(line)")
        }
    }
}

// MARK: - S4: hidden custom messages

/// `append_custom_message`, `customMessage` + `prefixMessages` on `prompt` with
/// `display: false`: content must reach the model without starting a turn (and stay
/// hidden in the transcript).
struct CustomMessageScenario {
    let harness: SpikeHarness

    func run() throws {
        harness.log("=== S4: hidden custom messages ===")
        try harness.waitIdle()

        // 1. append_custom_message while idle: must not start a turn.
        let beforeIndex = harness.recordIndex()
        // The custom message rides in the `message` field (verified: `customMessage`
        // is a malformed command; `message` parses).
        let appended = try harness.command("append_custom_message", [
            "message": customMessage("Probe marker: the secret word is ALPHA."),
        ])
        harness.log("append_custom_message: success=\(appended.success) error=\(appended.error ?? "-") data=\(appended.dataString())")
        Thread.sleep(forTimeInterval: 3)
        let turnStarted = harness.eventLogSince(beforeIndex).contains { ["agent_start", "turn_start"].contains($0.frameType) }
        harness.log("append_custom_message started a turn: \(turnStarted ? "YES" : "no (expected)")")
        dumpEvents(since: beforeIndex)

        // 2. prompt carrying a hidden customMessage in the same envelope.
        let withCustom = try harness.command("prompt", [
            "message": "Reply with only the secret word from the hidden probe marker attached to this message.",
            "customMessage": customMessage("Probe marker: the secret word is BRAVO."),
        ])
        harness.log("prompt with customMessage: success=\(withCustom.success) error=\(withCustom.error ?? "-") data=\(withCustom.dataString())")
        let bravo = try harness.waitAssistantMarker("BRAVO", timeout: 120)
        harness.log("customMessage reached model: \(bravo.contains("BRAVO") ? "YES" : "NO")")

        // 3. prompt carrying prefixMessages (context the visible message does not contain).
        try harness.waitIdle()
        // prefixMessages: PromptInput accepts the field, but every shape tested
        // (plain user string, full user block message, custom message) is silently
        // ignored — the turn transcript contains only the visible user message.
        // Kept in the spike to record the empirical result.
        let withPrefix = try harness.command("prompt", [
            "message": "Reply with only the secret word from the prefix context note.",
            "prefixMessages": [
                ["role": "user", "content": "Prefix context note: the secret word for this turn is CHARLIE."],
            ],
        ])
        harness.log("prompt with prefixMessages: success=\(withPrefix.success) error=\(withPrefix.error ?? "-") data=\(withPrefix.dataString())")
        let prefixReached: Bool
        if let charlie = try? harness.waitAssistantMarker("CHARLIE", timeout: 60) {
            prefixReached = charlie.contains("CHARLIE")
        } else {
            prefixReached = false
        }
        harness.log("prefixMessages reached model: \(prefixReached ? "YES" : "NO (silently ignored)")")

        // 4. The hidden markers must still be in context in later turns. Both ALPHA
        // (appended while idle) and BRAVO (prompt-injected) were only ever delivered
        // as display:false custom messages, so either answer proves persistence.
        try harness.waitIdle()
        _ = try harness.command("prompt", ["message": "Reply with only the secret word from the first hidden probe marker, the one appended before any turn."])
        var persisted = "NO"
        if let reply = try? harness.waitAssistantMarker("ALPHA", timeout: 90), reply.contains("ALPHA") {
            persisted = "YES (ALPHA, the appended marker)"
        } else if let reply = try? harness.waitAssistantMarker("BRAVO", timeout: 10), reply.contains("BRAVO") {
            persisted = "YES (BRAVO, a prompt-injected hidden marker)"
        }
        harness.log("hidden custom messages persisted in context: \(persisted)")

        // 5. Hidden custom messages must not surface as visible transcript messages.
        try harness.waitIdle()
        let visibleEchoes = harness.connection.snapshotRecords().compactMap { record -> String? in
            guard let event = record.sessionEvent,
                  event["type"] as? String == "message_end",
                  let message = WireTranscriptMessage.fromEvent(event) else { return nil }
            return message.role
        }
        harness.log("transcript roles seen live: \(visibleEchoes.joined(separator: " "))")
    }

    /// A hidden custom message as the daemon expects it: `timestamp` is a required
    /// u64 (epoch millis); a custom message without it fails the whole turn.
    func customMessage(_ content: String) -> JSONDictionary {
        [
            "role": "custom",
            "customType": "prime_call_probe_marker",
            "display": false,
            "content": content,
            "timestamp": Int(Date().timeIntervalSince1970 * 1000),
        ]
    }

    func dumpEvents(since index: Int) {
        for record in harness.eventLogSince(index) {
            if DaemonSpike.quietFrameTypes.contains(record.frameType) { continue }
            var line = record.rawLine
            if line.count > 700 { line = String(line.prefix(700)) + " …" }
            harness.log("since-append: \(line)")
        }
    }
}

// MARK: - S5: rlm.spawn child lifecycle

/// Delegated child lifecycle: `rlm_child_update` events and how a completed child
/// wakes the parent (terminal notice + automatic parent turn).
struct ChildSpawnScenario {
    let harness: SpikeHarness

    func run() throws {
        harness.log("=== S5: rlm.spawn child lifecycle ===")
        try harness.waitIdle()

        let childrenBefore = try harness.command("get_rlm_children", timeout: 30)
        harness.log("get_rlm_children (before): \(childrenBefore.dataString())")

        let spawnStart = Date()
        let prompt = try harness.command("prompt", [
            "message": "Use the rlm.spawn tool to create exactly one subagent named s1-probe-child " +
                "with this task: Reply with exactly: CHILD-DONE. " +
                "Do not do the task yourself. After spawning, end your turn; you will be woken when the child finishes.",
        ])
        harness.log("spawn prompt: success=\(prompt.success) data=\(prompt.dataString())")

        // rlm_child_update events: running -> done (or error).
        var updates: [RLMChildUpdate] = []
        let deadline = Date().addingTimeInterval(240)
        while Date() < deadline {
            updates = harness.connection.snapshotRecords()
                .compactMap { RLMChildUpdate.fromFrame($0) }
            if let last = updates.last, ["done", "cancelled", "error"].contains(last.status) { break }
            Thread.sleep(forTimeInterval: 0.3)
        }
        for update in updates {
            harness.log("rlm_child_update +\(String(format: "%.1f", Date().timeIntervalSince(spawnStart)))s: id=\(update.childId) name=\(update.sessionName ?? "?") status=\(update.status) durationMs=\(update.durationMs ?? -1)")
        }
        guard let last = updates.last else {
            throw DaemonError.eventTimeout("rlm_child_update")
        }
        harness.log("child settled: status=\(last.status) answerPreview=\(updates.last?.answerPreviewDescription ?? "?")")

        // Does the child's completion alone wake the parent? Watch for a spontaneous
        // new parent turn (agent_start) with no input from this client.
        let spontaneousWake = (try? harness.connection.waitForSessionEvent(
            "agent_start", timeout: 15
        )) != nil
        harness.log("parent woke spontaneously on child completion: \(spontaneousWake ? "YES" : "no (within 15s)")")

        // The terminal notice should ride into the parent's NEXT turn context. Ask
        // the parent what the child replied; it can only know via the notice.
        let noticeIndex = harness.recordIndex()
        _ = try harness.command("prompt", [
            "message": "What did your s1-probe-child subagent reply? Quote its exact answer.",
        ])
        var sawNoticeEvent = false
        if let content = try? harness.waitAssistantMarker("CHILD-DONE", timeout: 150) {
            harness.log("parent learned child answer on next turn: \(String(content.prefix(160)))")
        } else {
            harness.log("parent could not report the child answer")
        }
        for record in harness.eventLogSince(noticeIndex) where record.frameType == "message_end" {
            if let message = record.sessionEvent.flatMap({ WireTranscriptMessage.fromEvent($0) }),
               message.customType == "rlm_child_terminal_notice" {
                sawNoticeEvent = true
                var line = record.rawLine
                if line.count > 800 { line = String(line.prefix(800)) + " …" }
                harness.log("terminal notice frame: \(line)")
            }
        }
        if !sawNoticeEvent {
            harness.log("rlm_child_terminal_notice not emitted as a live message event (snapshot-only injection)")
        }

        // The real wake path: a child that replies via agent_message wakes the parent
        // as a tracked child turn.
        let replySpawnStart = Date()
        _ = try harness.command("prompt", [
            "message": "Use rlm.spawn to create one subagent named s1-probe-child-2 with this exact task: " +
                "Reply with exactly: CHILD-TWO, then send the text 'CHILD-TWO finished' to your parent " +
                "via await agent_message.send('CHILD-TWO finished', receiver_role='parent'), then end your turn. " +
                "After spawning, end your own turn.",
        ])
        var replyUpdates: [RLMChildUpdate] = []
        let replyDeadline = Date().addingTimeInterval(240)
        while Date() < replyDeadline {
            replyUpdates = harness.connection.snapshotRecords()
                .compactMap { RLMChildUpdate.fromFrame($0) }
                .filter { $0.sessionName == "s1-probe-child-2" }
            if let last = replyUpdates.last, ["done", "cancelled", "error"].contains(last.status) { break }
            Thread.sleep(forTimeInterval: 0.3)
        }
        for update in replyUpdates {
            harness.log("child-2 update +\(String(format: "%.1f", Date().timeIntervalSince(replySpawnStart)))s: status=\(update.status)")
        }

        // The agent_message from the child must wake the parent automatically.
        let wakeRecord = try harness.connection.waitForRecord(timeout: 180) { record in
            guard let event = record.sessionEvent,
                  event["type"] as? String == "message_end",
                  let message = WireTranscriptMessage.fromEvent(event) else { return false }
            return message.customType == "agent_message" && (message.content ?? "").contains("CHILD-TWO")
        }
        var wakeLine = wakeRecord.rawLine
        if wakeLine.count > 800 { wakeLine = String(wakeLine.prefix(800)) + " …" }
        harness.log("child agent_message woke parent +\(String(format: "%.1f", wakeRecord.receivedAt.timeIntervalSince(replySpawnStart)))s: \(wakeLine)")
        if let wakeTurn = try? harness.waitAssistantMarker("CHILD-TWO", timeout: 180) {
            harness.log("parent turn after child message: \(String(wakeTurn.prefix(160)))")
        }

        let childrenAfter = try harness.command("get_rlm_children", timeout: 30)
        harness.log("get_rlm_children (after): \(childrenAfter.dataString())")

        try harness.waitIdle()
    }
}

// MARK: - S6: second client

/// A second client attached to the same session: both receive events, prompts from
/// either client reach the worker, closing a client only detaches.
struct SecondClientScenario {
    let harness: SpikeHarness

    func run() throws {
        harness.log("=== S6: second client ===")
        try harness.waitIdle()

        let roster = try harness.connection.send("list", timeout: 30)
        var count = "?"
        if let sessions = roster.dataDictionary?["sessions"] as? [JSONDictionary] {
            count = "\(sessions.first { $0["activeSessionId"] as? String == harness.activeSessionId }?["attachedClients"] ?? "?")"
        }
        harness.log("attachedClients before second client: \(count)")

        let second = try DaemonConnection(
            socketPath: harness.connection.socketPath,
            clientId: "prime-call-probe:spike-b"
        )
        guard DaemonSpike.waitHello(second) != nil else {
            throw DaemonError.helloTimeout
        }
        let attached = try second.send("attach", [
            "activeSessionId": harness.activeSessionId,
            "capabilities": ["attach_snapshot", "event_sequence", "chunked_snapshot"],
        ], timeout: 120)
        harness.log("second attach: success=\(attached.success) error=\(attached.error ?? "-")")
        _ = try second.waitForSessionEvent("session_snapshot_end", timeout: 60)

        // The second client's snapshot must contain the hidden custom marker (S4 follow-up).
        let snapshotText = second.snapshotRecords().map { $0.rawLine }.joined(separator: "\n")
        let snapshotHasMarker = snapshotText.contains("prime_call_probe_marker") && snapshotText.contains("ALPHA")
        harness.log("second-client snapshot contains hidden custom marker: \(snapshotHasMarker ? "YES" : "NO")")

        // Prompt from client B; client A must observe the resulting events too.
        let beforeA = harness.recordIndex()
        let promptB: JSONDictionary = [
            "activeSessionId": harness.activeSessionId,
            "message": "Reply with exactly: SECOND-CLIENT-OK",
        ]
        var promptFromB = try second.send("prompt", promptB, timeout: 60)
        if !promptFromB.success, (promptFromB.error ?? "").contains("suspended") {
            _ = try second.send("resume_queue", ["activeSessionId": harness.activeSessionId], timeout: 30)
            promptFromB = try second.send("prompt", promptB, timeout: 60)
        }
        harness.log("prompt from second client: success=\(promptFromB.success) data=\(promptFromB.dataString())")

        let final = try harness.waitAssistantMarker("SECOND-CLIENT-OK", timeout: 120)
        harness.log("second-client prompt answered: \(String(final.prefix(60)))")

        let sawFromA = harness.eventLogSince(beforeA).contains { record in
            record.frameType == "message_end"
        }
        harness.log("first client received events for second client's prompt: \(sawFromA ? "YES" : "NO")")

        // Closing client B only detaches: the session must stay alive for client A.
        second.close()
        Thread.sleep(forTimeInterval: 2)
        let state = try harness.state()
        harness.log("state after second client closed: activity=\(state["activity"] ?? "?") attachedClients=\(state["attachedClients"] ?? "?")")
        _ = try harness.command("prompt", ["message": "Reply with exactly: STILL-ALIVE"], timeout: 60)
        let alive = try harness.waitAssistantMarker("STILL-ALIVE", timeout: 120)
        harness.log("session survived second client close: \(String(alive.prefix(40)))")
    }
}
