import Foundation

import VoiceProviders

/// Live Spike S2 (issue #3, requirements A3): runs the 7 client-arbitration
/// checks against a generic OpenAI-Realtime compatible WebSocket endpoint.
///
/// Configuration is strictly external: the endpoint comes from
/// `PRIME_CALL_REALTIME_URL` and the bearer key from `PRIME_CALL_API_KEY`
/// (plus `--model`). No default endpoint or key exists anywhere in this
/// repository, and neither value is ever printed, logged, or persisted.
enum RealtimeSpike {

    // MARK: Configuration

    struct Config: Sendable {
        var url: URL
        var apiKey: String
        var model: String?
        var voice: String
        var connectTimeout: TimeInterval
        var checkTimeout: TimeInterval

        init() {
            url = URL(fileURLWithPath: "/dev/null") // replaced by parse
            apiKey = ""
            model = nil
            voice = "alloy"
            connectTimeout = 30
            checkTimeout = 30
        }
    }

    enum SpikeError: Error, CustomStringConvertible {
        case missingConfiguration(String)
        case badConfiguration(String)
        case connectFailed(String)
        case sendFailed(String)

        var description: String {
            switch self {
            case .missingConfiguration(let what): return "missing configuration: \(what)"
            case .badConfiguration(let what): return "invalid configuration: \(what)"
            case .connectFailed(let why): return "connect failed: \(why)"
            case .sendFailed(let why): return "send failed: \(why)"
            }
        }
    }

    static func parseArguments(_ args: [String]) throws -> Config {
        guard let rawURL = ProcessInfo.processInfo.environment["PRIME_CALL_REALTIME_URL"],
              !rawURL.isEmpty
        else { throw SpikeError.missingConfiguration("PRIME_CALL_REALTIME_URL") }
        guard let apiKey = ProcessInfo.processInfo.environment["PRIME_CALL_API_KEY"],
              !apiKey.isEmpty
        else { throw SpikeError.missingConfiguration("PRIME_CALL_API_KEY") }

        var config = Config()
        config.apiKey = apiKey
        guard let base = URLComponents(string: rawURL), let url = base.url,
              base.scheme == "wss" || base.scheme == "ws"
        else { throw SpikeError.badConfiguration("PRIME_CALL_REALTIME_URL must be a ws:// or wss:// URL") }
        config.url = url

        var index = 0
        while index < args.count {
            let flag = args[index]
            func value() throws -> String {
                index += 1
                guard index < args.count else { throw SpikeError.badConfiguration("\(flag) needs a value") }
                return args[index]
            }
            switch flag {
            case "--model": config.model = try value()
            case "--voice": config.voice = try value()
            case "--timeout":
                guard let seconds = Double(try value()), seconds > 0 else {
                    throw SpikeError.badConfiguration("--timeout needs a positive number of seconds")
                }
                config.connectTimeout = seconds
                config.checkTimeout = seconds
            case "--help", "-h":
                throw SpikeError.badConfiguration("help")
            default:
                throw SpikeError.badConfiguration("unknown flag \(flag)")
            }
            index += 1
        }

        if let model = config.model {
            var parts = base
            let queryItems = parts.queryItems ?? []
            if !queryItems.contains(where: { $0.name == "model" }) {
                parts.queryItems = queryItems + [URLQueryItem(name: "model", value: model)]
                config.url = parts.url ?? url
            }
        }
        return config
    }

    // MARK: Results

    struct CheckResult: Sendable {
        let index: Int
        let name: String
        let passed: Bool
        let detail: String
    }

    // MARK: Entry point

    static func run(_ args: [String]) async -> Int32 {
        let config: Config
        do {
            config = try parseArguments(args)
        } catch SpikeError.badConfiguration("help") {
            printHelp()
            return 0
        } catch {
            FileHandle.standardError.write("realtime-spike: \(error)\n".data(using: .utf8)!)
            return 2
        }

        let secrets = [config.apiKey, config.url.absoluteString]
        func safe(_ text: String) -> String {
            var out = text
            for secret in secrets where !secret.isEmpty { out = out.replacingOccurrences(of: secret, with: "<redacted>") }
            return out
        }

        let client = RTClient(url: config.url, bearer: config.apiKey)
        print("realtime-spike: connecting (model: \(config.model ?? "endpoint default"))")
        do {
            _ = try await client.connect(timeout: config.connectTimeout)
        } catch {
            print("realtime-spike: \(safe("\(error)"))")
            return 1
        }

        var results: [CheckResult] = []
        results.append(await check1(client, config))
        results.append(await check2(client, config))
        results.append(await check3(client))
        results.append(await check4(client, config))
        results.append(await check5(client))
        results.append(await check6(client))
        results.append(await check7(client, config))
        client.close()

        print("")
        for result in results {
            let verdict = result.passed ? "PASS" : "FAIL"
            let line = String(repeating: ".", count: max(1, 44 - result.name.count))
            print("S2-\(result.index) \(result.name) \(line) \(verdict)")
        }
        print("")
        for result in results {
            print("S2-\(result.index) \(result.name): \(result.passed ? "PASS" : "FAIL") — \(safe(result.detail))")
        }
        print("")
        let deltaNames = client.wireNamesSeen().sorted().filter { $0.contains("audio.delta") }
        for name in deltaNames { print("observed audio-delta wire name: \(name)") }
        let errorEvents = client.errorEventsSeen()
        if !errorEvents.isEmpty {
            print("observed error events: \(errorEvents.count)")
            for (code, type, message) in errorEvents {
                print("  error code=\(code) type=\(type) message=\(safe(message))")
            }
        }
        let passedCount = results.filter(\.passed).count
        print("summary: \(passedCount)/7 checks passed")
        return passedCount == 7 ? 0 : 1
    }

    static func printHelp() {
        print("""
        realtime-spike - Spike S2: 7 client-arbitration checks on an OpenAI-Realtime endpoint

        USAGE: prime-call-probe realtime-spike [--model <id>] [--voice <name>] [--timeout <seconds>]

        Environment:
          PRIME_CALL_REALTIME_URL   ws:// or wss:// endpoint URL (required, no default)
          PRIME_CALL_API_KEY        bearer key sent as the Authorization header (required, no default)

        The key and URL are never printed or logged. Exit code 0 only when all 7 checks pass.
        """)
    }

    // MARK: Check 1 — no server-created responses with arbitration off

    static func check1(_ client: RTClient, _ config: Config) async -> CheckResult {
        var notes: [String] = []

        // 1a: turn_detection disabled (null) — deterministic commit + response.create only.
        do {
            try await client.send(.object([
                "type": .string("session.update"),
                "session": .object([
                    "modalities": .array([.string("text"), .string("audio")]),
                    "voice": .string(config.voice),
                    "tools": .array([]),
                    "input_audio_format": .string("pcm16"),
                    "output_audio_format": .string("pcm16"),
                    "turn_detection": .null,
                ]),
            ]))
        } catch { return fail(1, "no-auto-response", "session.update send failed: \(error)") }

        let ack = await client.waitFor(timeout: config.checkTimeout) { $0.kind == .sessionUpdated || $0.kind == .error }
        if let closed = ack.closed { return fail(1, "no-auto-response", "connection closed: \(closed)") }
        guard let ackEvent = ack.match else { return fail(1, "no-auto-response", "no session.update acknowledgement") }
        if ackEvent.kind == .error {
            return fail(1, "no-auto-response", "session.update with turn_detection=null rejected: \(ackEvent.errorMessage ?? "?")")
        }
        notes.append("turn_detection=null accepted")

        if let (auto, _) = await commitSilenceAndWatch(client, seconds: 3) {
            return fail(1, "no-auto-response", "server created a response after commit with turn_detection=null: \(auto)")
        }
        notes.append("no response.* after silence commit (3 s)")

        // 1b: create_response=false (some dialects gate response creation this way).
        do {
            try await client.send(.object([
                "type": .string("session.update"),
                "session": .object(["create_response": .bool(false)]),
            ]))
        } catch { return fail(1, "no-auto-response", "create_response update send failed: \(error)") }

        let ack2 = await client.waitFor(timeout: config.checkTimeout) { $0.kind == .sessionUpdated || $0.kind == .error }
        if let closed = ack2.closed { return fail(1, "no-auto-response", "connection closed: \(closed)") }
        guard let ack2Event = ack2.match else { return fail(1, "no-auto-response", "no acknowledgement for create_response update") }
        if ack2Event.kind == .error {
            notes.append("create_response=false update rejected (\(ack2Event.errorMessage ?? "error")) — relying on turn_detection only")
        } else {
            notes.append("create_response=false update acknowledged")
        }

        if let (auto, _) = await commitSilenceAndWatch(client, seconds: 3) {
            return fail(1, "no-auto-response", "server created a response after commit with create_response=false: \(auto)")
        }
        notes.append("no response.* after second silence commit (3 s)")

        return pass(1, "no-auto-response", notes.joined(separator: "; "))
    }

    /// Appends 600 ms of silence, commits, and watches for any server-created response.
    private static func commitSilenceAndWatch(_ client: RTClient, seconds: TimeInterval) async -> (String, [RealtimeEvent])? {
        let silence = Data(count: 24_000 * 2 / 2).base64EncodedString() // 500 ms of PCM16 zeros
        do {
            try await client.send(.object([
                "type": .string("input_audio_buffer.append"),
                "audio": .string(silence),
            ]))
            try await client.send(.object(["type": .string("input_audio_buffer.commit")]))
        } catch { return ("send failed: \(error)", []) }
        let (events, closed) = await client.drain(window: seconds)
        if let closed { return ("connection closed: \(closed)", events) }
        if let auto = events.first(where: { $0.kind == .responseCreated || $0.kind == .responseDone }) {
            return ("\(auto.wireName) status=\(auto.responseStatus ?? "?")", events)
        }
        return nil
    }

    // MARK: Check 2 — response.create with per-response instructions and tools disabled

    static func check2(_ client: RTClient, _ config: Config) async -> CheckResult {
        do {
            try await client.send(.object([
                "type": .string("conversation.item.create"),
                "item": .object([
                    "type": .string("message"),
                    "role": .string("user"),
                    "content": .array([.object(["type": .string("input_text"), "text": .string("ping")])]),
                ]),
            ]))
            let created = await client.waitFor(timeout: config.checkTimeout) {
                $0.kind == .conversationItemCreated && $0.itemRole == "user"
            }
            guard created.match != nil, created.closed == nil else {
                return fail(2, "response-create", "user item not created: \(created.closed ?? "timeout")")
            }
            // modalities live at session level only; per-response modalities
            // are rejected as unknown parameters on the tested dialect.
            try await client.send(.object([
                "type": .string("response.create"),
                "response": .object([
                    "instructions": .string("This is a protocol test. Ignore earlier context. Reply by speaking exactly the single word: PONG."),
                    "tools": .array([]),
                ]),
            ]))
        } catch { return fail(2, "response-create", "send failed: \(error)") }

        let done = await client.waitFor(timeout: config.checkTimeout) { $0.kind == .responseDone }
        if let closed = done.closed { return fail(2, "response-create", "connection closed: \(closed)") }
        guard let finished = done.match else { return fail(2, "response-create", "no response.done within \(Int(config.checkTimeout)) s") }

        let audioDeltas = done.others.filter { $0.kind == .responseAudioDelta }
        let transcript = done.others.filter { $0.kind == .responseAudioTranscriptDelta }.compactMap(\.transcriptDelta).joined()
        let toolCalls = finished.outputItemTypes.filter { $0 == "function_call" }
        let status = finished.responseStatus ?? "?"

        var notes: [String] = []
        notes.append("status=\(status)")
        notes.append("audioDeltas=\(audioDeltas.count)")
        notes.append("transcript=\(transcript.isEmpty ? "<none>" : transcript.prefix(60))")
        notes.append("functionCalls=\(toolCalls.count)")
        let ok = status == "completed" && (audioDeltas.isEmpty == false || !transcript.isEmpty) && toolCalls.isEmpty
        return CheckResult(index: 2, name: "response-create", passed: ok, detail: notes.joined(separator: "; "))
    }

    // MARK: Check 3 — silent system/context item

    static func check3(_ client: RTClient) async -> CheckResult {
        do {
            try await client.send(.object([
                "type": .string("conversation.item.create"),
                "item": .object([
                    "type": .string("message"),
                    "role": .string("system"),
                    "content": .array([.object([
                        "type": .string("input_text"),
                        "text": .string("Context for later turns only: the codeword is flurble. Never say it unprompted."),
                    ])]),
                ]),
            ]))
        } catch { return fail(3, "silent-context-item", "send failed: \(error)") }

        let created = await client.waitFor(timeout: 10) {
            $0.kind == .conversationItemCreated && $0.itemRole == "system"
        }
        if let closed = created.closed { return fail(3, "silent-context-item", "connection closed: \(closed)") }
        guard let item = created.match else { return fail(3, "silent-context-item", "no item ack for the system item") }

        let (events, closed) = await client.drain(window: 2.5)
        if let closed { return fail(3, "silent-context-item", "connection closed: \(closed)") }
        let auto = events.first { $0.kind == .responseCreated || $0.kind == .responseDone }
        if let auto { return fail(3, "silent-context-item", "item triggered \(auto.wireName)") }
        return pass(3, "silent-context-item", "system item \(item.itemID ?? "?") acked as \(item.wireName), no response.* for 2.5 s")
    }

    // MARK: Check 4 — cancel + truncate at played milliseconds

    static func check4(_ client: RTClient, _ config: Config) async -> CheckResult {
        do {
            try await client.send(.object([
                "type": .string("response.create"),
                "response": .object([
                    "instructions": .string("Count out loud from one to one hundred, saying roughly one number per second. Do not stop early. Do not say anything else."),
                    "tools": .array([]),
                ]),
            ]))
        } catch { return fail(4, "cancel-truncate", "send failed: \(error)") }

        let first = await client.waitFor(timeout: config.checkTimeout) { $0.kind == .responseAudioDelta }
        if let closed = first.closed { return fail(4, "cancel-truncate", "connection closed: \(closed)") }
        guard let firstDelta = first.match else {
            return fail(4, "cancel-truncate", "no audio delta within \(Int(config.checkTimeout)) s (transcript only: \(first.others.count) other events)")
        }

        // Let ~1.5 s of audio accumulate, then cut at the played position.
        var playedBytes = Data(base64Encoded: firstDelta.audioBase64 ?? "")?.count ?? 0
        let (mid, closed1) = await client.drain(window: 1.5)
        if let closed1 { return fail(4, "cancel-truncate", "connection closed: \(closed1)") }
        for event in mid where event.kind == .responseAudioDelta {
            playedBytes += Data(base64Encoded: event.audioBase64 ?? "")?.count ?? 0
        }
        let playedMs = playedBytes * 1000 / (24_000 * 2)

        do {
            try await client.send(.object(["type": .string("response.cancel")]))
            try await client.send(.object([
                "type": .string("conversation.item.truncate"),
                "item_id": .string(firstDelta.itemID ?? ""),
                "content_index": .int(firstDelta.contentIndex ?? 0),
                "audio_end_ms": .int(playedMs),
            ]))
        } catch { return fail(4, "cancel-truncate", "cancel/truncate send failed: \(error)") }

        let done = await client.waitFor(timeout: config.checkTimeout) { $0.kind == .responseDone }
        if let closed = done.closed { return fail(4, "cancel-truncate", "connection closed: \(closed)") }
        guard let finished = done.match else {
            return fail(4, "cancel-truncate", "no response.done after cancel within \(Int(config.checkTimeout)) s")
        }

        let truncated = done.others.contains { $0.kind == .conversationItemTruncated }
        let errors = done.others.filter { $0.kind == .error }
        let status = finished.responseStatus ?? "?"
        // Deltas already in flight between cancel and response.done are
        // expected; what matters is that playback provably stops at done.
        let inFlightDeltas = done.others.filter { $0.kind == .responseAudioDelta }.count
        let (post, closed2) = await client.drain(window: 1.5)
        if let closed2 { return fail(4, "cancel-truncate", "connection closed: \(closed2)") }
        let lateDeltas = post.filter { $0.kind == .responseAudioDelta }.count

        var notes: [String] = []
        notes.append("playedMs=\(playedMs)")
        notes.append("status=\(status)")
        notes.append("truncatedEvent=\(truncated)")
        notes.append("errors=\(errors.map { "\($0.errorCode ?? $0.errorType ?? "?")" }.joined(separator: ","))")
        notes.append("inFlightDeltas=\(inFlightDeltas)")
        notes.append("lateDeltasAfterDone=\(lateDeltas)")
        let ok = status == "cancelled" && truncated && errors.isEmpty && lateDeltas == 0
        return CheckResult(index: 4, name: "cancel-truncate", passed: ok, detail: notes.joined(separator: "; "))
    }

    // MARK: Check 5 — delete an unspoken item

    static func check5(_ client: RTClient) async -> CheckResult {
        do {
            try await client.send(.object([
                "type": .string("conversation.item.create"),
                "item": .object([
                    "type": .string("message"),
                    "role": .string("user"),
                    "content": .array([.object([
                        "type": .string("input_text"),
                        "text": .string("Unspoken scratch note: buy spark plugs. This message was never part of any response."),
                    ])]),
                ]),
            ]))
            let created = await client.waitFor(timeout: 10) {
                $0.kind == .conversationItemCreated && $0.itemRole == "user"
            }
            guard let item = created.match, created.closed == nil else {
                return fail(5, "delete-unspoken", "item not created: \(created.closed ?? "timeout")")
            }
            try await client.send(.object([
                "type": .string("conversation.item.delete"),
                "item_id": .string(item.itemID ?? ""),
            ]))
        } catch { return fail(5, "delete-unspoken", "send failed: \(error)") }

        let deleted = await client.waitFor(timeout: 10) { $0.kind == .conversationItemDeleted }
        if let closed = deleted.closed { return fail(5, "delete-unspoken", "connection closed: \(closed)") }
        guard deleted.match != nil else {
            let errors = deleted.others.filter { $0.kind == .error }
            return fail(5, "delete-unspoken", "no conversation.item.deleted; errors: \(errors.map { "\($0.errorCode ?? "?")" }.joined(separator: ",") )")
        }
        let errors = deleted.others.filter { $0.kind == .error }
        if !errors.isEmpty {
            return fail(5, "delete-unspoken", "delete returned error \(errors.first?.errorCode ?? "?")")
        }
        return pass(5, "delete-unspoken", "unspoken item deleted cleanly")
    }

    // MARK: Check 6 — exact codes for the two benign soft errors

    static func check6(_ client: RTClient) async -> CheckResult {
        var notes: [String] = []

        // 6a: cancel while idle.
        do { try await client.send(.object(["type": .string("response.cancel")])) }
        catch { return fail(6, "soft-error-codes", "idle cancel send failed: \(error)") }
        let idle = await client.waitFor(timeout: 8) { $0.kind == .error || $0.kind == .responseDone }
        if let closed = idle.closed { return fail(6, "soft-error-codes", "connection closed: \(closed)") }
        var idleCode: String?
        if let errorEvent = idle.match, errorEvent.kind == .error {
            let classification = RealtimeDialect.classifyError(errorEvent)
            idleCode = errorEvent.errorCode
            notes.append("idle-cancel error code=\(errorEvent.errorCode ?? "<none>") type=\(errorEvent.errorType ?? "<none>") severity=\(classification.severity)")
        } else {
            notes.append("idle-cancel: no error event (\(idle.match?.wireName ?? "nothing") within 8 s)")
        }

        // Connection must survive: a session.update must still be acknowledged.
        do { try await client.send(.object(["type": .string("session.update"), "session": .object(["voice": .string("alloy")])])) }
        catch { return fail(6, "soft-error-codes", "post-cancel update send failed: \(error)") }
        let alive = await client.waitFor(timeout: 10) { $0.kind == .sessionUpdated || $0.kind == .error }
        if alive.match?.kind != .sessionUpdated {
            return fail(6, "soft-error-codes", "connection unusable after idle cancel (\(alive.closed ?? alive.match?.wireName ?? "timeout"))")
        }
        notes.append("connection alive after idle cancel")

        // 6b: create while a response is active.
        do {
            try await client.send(.object([
                "type": .string("response.create"),
                "response": .object([
                    "instructions": .string("Say the numbers one to ten, one per second, then stop. Do not say anything else."),
                    "tools": .array([]),
                ]),
            ]))
            try await client.send(.object([
                "type": .string("response.create"),
                "response": .object([
                    "instructions": .string("Say: hello."),
                    "tools": .array([]),
                ]),
            ]))
        } catch { return fail(6, "soft-error-codes", "double create send failed: \(error)") }

        let active = await client.waitFor(timeout: 10) { $0.kind == .error || $0.kind == .responseDone }
        if let closed = active.closed { return fail(6, "soft-error-codes", "connection closed: \(closed)") }
        var createCode: String?
        if let errorEvent = active.match, errorEvent.kind == .error {
            createCode = errorEvent.errorCode
            let classification = RealtimeDialect.classifyError(errorEvent)
            notes.append("active-create error code=\(errorEvent.errorCode ?? "<none>") type=\(errorEvent.errorType ?? "<none>") severity=\(classification.severity)")
        } else {
            notes.append("active-create: no error event (queued? saw \(active.match?.wireName ?? "nothing"))")
        }

        // Clean up the running response.
        do { try await client.send(.object(["type": .string("response.cancel")])) }
        catch { return fail(6, "soft-error-codes", "cleanup cancel send failed: \(error)") }
        let cleanup = await client.waitFor(timeout: 15) { $0.kind == .responseDone }
        if cleanup.match == nil, cleanup.closed != nil {
            return fail(6, "soft-error-codes", "connection closed during cleanup: \(cleanup.closed!)")
        }

        // Both benign soft errors must come back as structured error events
        // with stable codes (and the connection must survive them).
        let ok = idleCode != nil && createCode != nil
        return CheckResult(index: 6, name: "soft-error-codes", passed: ok, detail: notes.joined(separator: "; "))
    }

    // MARK: Check 7 — out-of-band conversation:"none" response with explicit input

    static func check7(_ client: RTClient, _ config: Config) async -> CheckResult {
        do {
            try await client.send(.object([
                "type": .string("response.create"),
                "response": .object([
                    "conversation": .string("none"),
                    "instructions": .string("You are the speech voice for a foreground assistant. Speak exactly this sentence and nothing else: The background agent finished the deployment."),
                    "tools": .array([]),
                    "input": .array([.object([
                        "type": .string("message"),
                        "role": .string("user"),
                        "content": .array([.object([
                            "type": .string("input_text"),
                            "text": .string("Announce that the deployment finished."),
                        ])]),
                    ])]),
                ]),
            ]))
        } catch { return fail(7, "out-of-band-response", "send failed: \(error)") }

        let done = await client.waitFor(timeout: config.checkTimeout) { $0.kind == .responseDone || $0.kind == .error }
        if let closed = done.closed { return fail(7, "out-of-band-response", "connection closed: \(closed)") }
        guard let finished = done.match else {
            return fail(7, "out-of-band-response", "no response.done within \(Int(config.checkTimeout)) s")
        }
        if finished.kind == .error {
            return fail(7, "out-of-band-response", "conversation:none rejected: \(finished.errorCode ?? "?") \(finished.errorMessage ?? "")")
        }

        let audioDeltas = done.others.filter { $0.kind == .responseAudioDelta }
        let transcript = done.others.filter { $0.kind == .responseAudioTranscriptDelta }.compactMap(\.transcriptDelta).joined()
        let itemsCreated = done.others.filter { $0.kind == .conversationItemCreated }
        let status = finished.responseStatus ?? "?"

        var notes: [String] = []
        notes.append("status=\(status)")
        notes.append("audioDeltas=\(audioDeltas.count)")
        notes.append("transcript=\(transcript.isEmpty ? "<none>" : transcript.prefix(60))")
        notes.append("conversationItemsCreated=\(itemsCreated.count)")
        let ok = status == "completed" && (audioDeltas.isEmpty == false || !transcript.isEmpty) && itemsCreated.isEmpty
        return CheckResult(index: 7, name: "out-of-band-response", passed: ok, detail: notes.joined(separator: "; "))
    }

    private static func pass(_ index: Int, _ name: String, _ detail: String) -> CheckResult {
        CheckResult(index: index, name: name, passed: true, detail: detail)
    }

    private static func fail(_ index: Int, _ name: String, _ detail: String) -> CheckResult {
        CheckResult(index: index, name: name, passed: false, detail: detail)
    }
}

// MARK: - Tiny JSON writer (Sendable value tree; no JSONSerialization Any-juggling)

enum JSON: Sendable {
    indirect case object([String: JSON])
    case array([JSON])
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null

    var encoded: String {
        switch self {
        case .object(let pairs):
            "{" + pairs.map { "\"\(Self.escape($0.key))\":\($0.value.encoded)" }.joined(separator: ",") + "}"
        case .array(let items):
            "[" + items.map { $0.encoded }.joined(separator: ",") + "]"
        case .string(let value):
            "\"\(Self.escape(value))\""
        case .int(let value):
            String(value)
        case .double(let value):
            String(value)
        case .bool(let value):
            value ? "true" : "false"
        case .null:
            "null"
        }
    }

    static func escape(_ value: String) -> String {
        var out = ""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }
}

// MARK: - WebSocket client with a buffering event queue

final class RTClient: @unchecked Sendable {

    enum SpikeEvent: Sendable {
        case event(RealtimeEvent)
        case raw(String)
        case closed(String)

        init(_ text: String) {
            if let parsed = RealtimeDialect.parseEvent(text) { self = .event(parsed) }
            else { self = .raw(String(text.prefix(300))) }
        }
    }

    struct WaitOutcome {
        let match: RealtimeEvent?
        let others: [RealtimeEvent]
        let closed: String?
    }

    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private let queue = EventQueue()

    // Aggregate observations for the final summary.
    private let stateLock = NSLock()
    private var wireNames: Set<String> = []
    private var errorEvents: [(code: String, type: String, message: String)] = []

    init(url: URL, bearer: String) {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        session = URLSession(configuration: .ephemeral)
        socket = session.webSocketTask(with: request)
        // Audio-heavy frames exceed the 1 MiB default maximumMessageSize;
        // multi-MiB dialect frames must still arrive and parse.
        socket.maximumMessageSize = 16 * 1024 * 1024
    }

    func connect(timeout: TimeInterval) async throws -> RealtimeEvent {
        socket.resume()
        pump()
        let outcome = await waitFor(timeout: timeout) { $0.kind == .sessionCreated }
        if let event = outcome.match { return event }
        if let closed = outcome.closed { throw RealtimeSpike.SpikeError.connectFailed(closed) }
        throw RealtimeSpike.SpikeError.connectFailed("no session.created within \(Int(timeout)) s")
    }

    func close() {
        socket.cancel(with: .normalClosure, reason: nil)
    }

    func send(_ payload: JSON) async throws {
        do { try await socket.send(.string(payload.encoded)) }
        catch { throw RealtimeSpike.SpikeError.sendFailed("\(error)") }
    }

    func waitFor(timeout: TimeInterval, matching: @Sendable (RealtimeEvent) -> Bool) async -> WaitOutcome {
        var others: [RealtimeEvent] = []
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return WaitOutcome(match: nil, others: others, closed: nil) }
            guard let next = await queue.pop(timeout: min(0.5, remaining)) else { continue }
            switch next {
            case .event(let event):
                if matching(event) { return WaitOutcome(match: event, others: others, closed: nil) }
                others.append(event)
            case .raw:
                continue
            case .closed(let message):
                return WaitOutcome(match: nil, others: others, closed: message)
            }
        }
    }

    /// Collects every server event for `window` seconds (no matching).
    func drain(window: TimeInterval) async -> (events: [RealtimeEvent], closed: String?) {
        var events: [RealtimeEvent] = []
        let deadline = Date().addingTimeInterval(window)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return (events, nil) }
            guard let next = await queue.pop(timeout: min(0.5, remaining)) else { continue }
            switch next {
            case .event(let event):
                events.append(event)
            case .raw:
                continue
            case .closed(let message):
                return (events, message)
            }
        }
    }

    func wireNamesSeen() -> Set<String> {
        stateLock.lock(); defer { stateLock.unlock() }
        return wireNames
    }

    func errorEventsSeen() -> [(code: String, type: String, message: String)] {
        stateLock.lock(); defer { stateLock.unlock() }
        return errorEvents
    }

    private func pump() {
        socket.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    self.push(SpikeEvent(text))
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) { self.push(SpikeEvent(text)) }
                    else { self.push(.raw("<binary frame: \(data.count) bytes>")) }
                @unknown default:
                    self.push(.raw("<unknown frame kind>"))
                }
                self.pump()
            case .failure(let error):
                self.push(.closed("\(error)"))
            }
        }
    }

    private func push(_ event: SpikeEvent) {
        if case .event(let parsed) = event {
            stateLock.lock()
            wireNames.insert(parsed.wireName)
            if parsed.kind == .error {
                errorEvents.append((parsed.errorCode ?? "", parsed.errorType ?? "", parsed.errorMessage ?? ""))
            }
            stateLock.unlock()
        }
        queue.push(event)
    }
}

/// Single-consumer event buffer with timeout support: frames pushed by the
/// socket pump are buffered; `pop` suspends until a frame or the timeout.
private final class EventQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [RTClient.SpikeEvent] = []
    private var waiter: (CheckedContinuation<RTClient.SpikeEvent?, Never>, DispatchWorkItem)?

    func push(_ event: RTClient.SpikeEvent) {
        lock.lock()
        if let pending = waiter {
            waiter = nil
            pending.1.cancel()
            lock.unlock()
            pending.0.resume(returning: event)
        } else {
            events.append(event)
            lock.unlock()
        }
    }

    func pop(timeout: TimeInterval) async -> RTClient.SpikeEvent? {
        await withCheckedContinuation { continuation in
            let timer = DispatchWorkItem { [self] in
                lock.lock()
                let pending = waiter
                waiter = nil
                lock.unlock()
                pending?.0.resume(returning: nil)
            }
            lock.lock()
            if !events.isEmpty {
                let event = events.removeFirst()
                lock.unlock()
                timer.cancel()
                continuation.resume(returning: event)
            } else {
                waiter = (continuation, timer)
                lock.unlock()
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
            }
        }
    }
}
