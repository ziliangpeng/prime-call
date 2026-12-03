import Foundation

/// Typed, tolerant decoding of the `prime-agent.daemon` v7 frames verified in spike S1.
/// Every field the spike observed is optional where the daemon can omit it; unknown
/// frame types stay available through the raw JSON.

public typealias JSONDictionary = [String: Any]

/// The daemon's greeting, sent immediately on connect (before any command).
public struct DaemonHello {
    public let protocolName: String
    public let protocolVersion: Int
    public let schemaId: String?
    public let appVersion: String?
    public let raw: JSONDictionary

    public static func decode(_ json: JSONDictionary) -> DaemonHello? {
        guard json["type"] as? String == "daemon_hello",
              let proto = json["protocol"] as? JSONDictionary,
              let name = proto["name"] as? String,
              let version = proto["version"] as? Int else { return nil }
        return DaemonHello(
            protocolName: name,
            protocolVersion: version,
            schemaId: json["schemaId"] as? String,
            appVersion: json["appVersion"] as? String,
            raw: json
        )
    }
}

/// A command reply, matched to the request by envelope `id`.
/// `success: false` is a definitive refusal (data, not a transport failure).
///
/// `@unchecked Sendable`: `data` and `raw` are immutable JSONSerialization property
/// lists, safe to read from any thread (the spike's threaded client already hands
/// them across threads).
public struct DaemonResponse: @unchecked Sendable {
    public let id: String
    public let commandType: String
    public let success: Bool
    public let data: Any?
    public let error: String?
    public let raw: JSONDictionary

    public static func decode(_ json: JSONDictionary) -> DaemonResponse? {
        guard json["type"] as? String == "response",
              let id = json["id"] as? String,
              let success = json["success"] as? Bool else { return nil }
        return DaemonResponse(
            id: id,
            commandType: json["command"] as? String ?? "",
            success: success,
            data: json["data"],
            error: json["error"] as? String,
            raw: json
        )
    }

    public var dataDictionary: JSONDictionary? { data as? JSONDictionary }

    public func dataString() -> String {
        data.map { JSONText.compact($0) } ?? "null"
    }
}

/// One frame received from the daemon, in arrival order (the reconnect cursor source).
public struct FrameRecord {
    public let receivedAt: Date
    public let raw: JSONDictionary
    public let rawLine: String

    public init(receivedAt: Date, raw: JSONDictionary, rawLine: String) {
        self.receivedAt = receivedAt
        self.raw = raw
        self.rawLine = rawLine
    }

    /// Effective frame type: a `session_event`'s payload `type` when present,
    /// otherwise the frame's own `type` (`side_question_event` frames carry an
    /// `event` object without an inner `type`).
    public var frameType: String {
        if let event = raw["event"] as? JSONDictionary,
           let type = event["type"] as? String {
            return type
        }
        return raw["type"] as? String ?? "session_event"
    }

    public var sessionEvent: JSONDictionary? { raw["event"] as? JSONDictionary }
    public var activeSessionId: String? { raw["activeSessionId"] as? String }
    public var metaSequence: Int? { (raw["meta"] as? JSONDictionary)?["sequence"] as? Int }
}

/// A transcript message as it appears in snapshots, `message_start`, and `message_end`
/// events: `user` / `assistant` / `toolResult` roles, plus `custom` messages with a
/// `customType`, an optional `display` flag, `content`, and a `details` object.
public struct WireTranscriptMessage {
    public let role: String?
    public let content: String?
    public let customType: String?
    public let display: Bool?
    public let details: JSONDictionary?
    public let stopReason: String?
    public let timestamp: String?
    public let raw: JSONDictionary

    public static func decode(_ json: JSONDictionary) -> WireTranscriptMessage {
        WireTranscriptMessage(
            role: json["role"] as? String,
            content: json["content"] as? String,
            customType: json["customType"] as? String,
            display: json["display"] as? Bool,
            details: json["details"] as? JSONDictionary,
            stopReason: json["stopReason"] as? String,
            timestamp: json["timestamp"] as? String,
            raw: json
        )
    }

    public var isCustom: Bool { role == "custom" }
    /// Hidden custom messages (`display: false`) must never surface in a UI transcript.
    public var isHiddenCustom: Bool { isCustom && display == false }

    /// Message text: custom/user messages carry a plain string `content`; assistant
    /// messages carry a block array (`thinking` / `text` / tool-use blocks) where only
    /// the `text` blocks are visible output.
    public var textContent: String? {
        if let content = content { return content }
        guard let blocks = raw["content"] as? [Any] else { return nil }
        var texts: [String] = []
        for block in blocks {
            guard let block = block as? JSONDictionary, block["type"] as? String == "text",
                  let text = block["text"] as? String else { continue }
            texts.append(text)
        }
        return texts.isEmpty ? nil : texts.joined(separator: "\n")
    }

    /// The `timestamp` when it is a u64 epoch-milliseconds number, as custom
    /// messages require (verified S1); string timestamps stay unparsed.
    public var timestampMilliseconds: Int64? {
        if let number = raw["timestamp"] as? Int { return Int64(number) }
        return nil
    }

    /// The `message` payload of a `message_end`-style session event, if present.
    public static func fromEvent(_ event: JSONDictionary) -> WireTranscriptMessage? {
        guard let message = event["message"] as? JSONDictionary else { return nil }
        return decode(message)
    }
}

/// `rlm_child_update` session event payload: a spawned subagent's live status.
/// Live only — never appears in an attach snapshot.
public struct RLMChildUpdate {
    public let childId: String
    public let childActiveSessionId: String?
    public let sessionName: String?
    public let label: String?
    public let status: String
    public let durationMs: Int?
    public let model: String?
    /// Present on the settled (`done`) update: the child's final answer preview.
    public let answerPreview: String?

    public static func decode(_ event: JSONDictionary) -> RLMChildUpdate? {
        guard event["type"] as? String == "rlm_child_update",
              let child = event["child"] as? JSONDictionary,
              let id = child["id"] as? String,
              let status = child["status"] as? String else { return nil }
        return RLMChildUpdate(
            childId: id,
            childActiveSessionId: child["activeSessionId"] as? String,
            sessionName: child["sessionName"] as? String,
            label: child["label"] as? String,
            status: status,
            durationMs: child["durationMs"] as? Int,
            model: child["model"] as? String,
            answerPreview: child["answerPreview"] as? String
        )
    }

    public var answerPreviewDescription: String { answerPreview ?? "-" }

    public static func fromFrame(_ record: FrameRecord) -> RLMChildUpdate? {
        record.sessionEvent.flatMap { decode($0) }
    }
}

/// `get_queue` / `clear_queue` / `abort_and_clear_queue` response data (verified S1):
/// two lanes of pending message texts.
public struct QueueState {
    public let followUps: [String]
    public let steering: [String]

    public static func decode(_ data: Any?) -> QueueState? {
        guard let dictionary = data as? JSONDictionary else { return nil }
        return QueueState(
            followUps: (dictionary["followUp"] as? [Any])?.compactMap { $0 as? String } ?? [],
            steering: (dictionary["steering"] as? [Any])?.compactMap { $0 as? String } ?? []
        )
    }

    public var isEmpty: Bool { followUps.isEmpty && steering.isEmpty }
}

/// A `side_question_event` frame (verified S1): top-level `event` payload without an
/// inner `type`, so it classifies as a bare frame with frameType `side_question_event`.
public struct SideQuestionUpdate {
    public let id: String
    public let question: String
    public let answer: String
    public let status: String  // running | complete | cancelled

    public static func decode(_ record: FrameRecord) -> SideQuestionUpdate? {
        guard record.frameType == "side_question_event",
              let event = record.raw["event"] as? JSONDictionary,
              let id = event["id"] as? String,
              let status = event["status"] as? String else { return nil }
        return SideQuestionUpdate(
            id: id,
            question: event["question"] as? String ?? "",
            answer: event["answer"] as? String ?? "",
            status: status
        )
    }
}

/// `session_action_update` event payload (verified S1): the live queue/active-turn
/// window. `active` describes the currently admitted action (`kind: "turn"` with
/// `phase` and a human-readable `label`, e.g. a steer or a child-exited wake).
public struct SessionActionUpdate {
    public let queuedCount: Int
    public let steering: [String]
    public let followUps: [String]
    public let activeKind: String?
    public let activePhase: String?
    public let activeLabel: String?

    public static func decode(_ event: JSONDictionary) -> SessionActionUpdate? {
        guard event["type"] as? String == "session_action_update",
              let actions = event["actions"] as? JSONDictionary else { return nil }
        let active = actions["active"] as? JSONDictionary
        return SessionActionUpdate(
            queuedCount: actions["queuedCount"] as? Int ?? 0,
            steering: (actions["steering"] as? [Any])?.compactMap { $0 as? String } ?? [],
            followUps: (actions["followUps"] as? [Any])?.compactMap { $0 as? String } ?? [],
            activeKind: active?["kind"] as? String,
            activePhase: active?["phase"] as? String,
            activeLabel: active?["label"] as? String
        )
    }

    public static func fromFrame(_ record: FrameRecord) -> SessionActionUpdate? {
        record.sessionEvent.flatMap { decode($0) }
    }
}
