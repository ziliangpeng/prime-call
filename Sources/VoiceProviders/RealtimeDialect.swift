import Foundation

/// Parsed OpenAI-Realtime wire event (requirements A3, Spike S2).
///
/// One normalized shape covers the event-name generations seen across
/// OpenAI-Realtime compatible endpoints:
/// - beta wire names: `response.audio.delta`, `response.audio_transcript.delta`,
///   `conversation.item.created`
/// - GA wire names: `response.output_audio.delta`, `response.output_audio_transcript.delta`
/// - newer GPT-Realtime-2.x endpoints ack `conversation.item.create` with
///   `conversation.item.added` instead of `conversation.item.created`
///
/// `wireName` always keeps the exact on-the-wire `type` string so callers can
/// record the dialect they actually spoke to.
public struct RealtimeEvent: Sendable, Equatable {
    public enum Kind: Equatable, Sendable {
        case sessionCreated
        case sessionUpdated
        case conversationItemCreated
        case conversationItemDeleted
        case conversationItemTruncated
        case inputAudioBufferCommitted
        case responseCreated
        case responseAudioDelta
        case responseAudioTranscriptDelta
        case responseOutputItemDone
        case responseDone
        case error
        case unknown
    }

    /// Which event-name generation a delta event belongs to.
    public enum Dialect: Equatable, Sendable {
        case beta
        case ga
    }

    public let kind: Kind
    public let wireName: String
    public let dialect: Dialect?
    public let sessionID: String?
    public let responseID: String?
    public let itemID: String?
    public let itemRole: String?
    public let outputIndex: Int?
    public let contentIndex: Int?
    public let audioBase64: String?
    public let transcriptDelta: String?
    /// `response.status` from `response.created` / `response.done`.
    public let responseStatus: String?
    /// Item types present in a finished response's `output` array.
    public let outputItemTypes: [String]
    /// `item.type` of item-carrying events (`conversation.item.*`,
    /// `response.output_item.done`), for example `"message"` or `"function_call"`.
    public let itemType: String?
    /// `item.name` / `item.arguments` of a finished `function_call` output item.
    public let itemName: String?
    public let itemArguments: String?
    /// `item.call_id` of a function call (also read at the event top level).
    public let itemCallID: String?
    /// Function calls carried by `response.output_item.done` items and by a
    /// finished response's `output` array, deduplicated by `callID`/`itemID`.
    public let functionCalls: [RealtimeFunctionCall]
    public let errorType: String?
    public let errorCode: String?
    public let errorMessage: String?
}

/// One finished function-call output item (the foreground intent tools, A3).
public struct RealtimeFunctionCall: Sendable, Equatable {
    public let name: String
    /// Raw JSON text of the call arguments, exactly as received.
    public let arguments: String
    public let callID: String?
    public let itemID: String?

    public init(name: String, arguments: String, callID: String? = nil, itemID: String? = nil) {
        self.name = name
        self.arguments = arguments
        self.callID = callID
        self.itemID = itemID
    }
}

/// Severity classification of `error` events under client arbitration (A3):
/// a benign soft error is one the foreground client may legitimately trigger
/// while it alone owns the Floor, and that leaves the connection usable.
public struct RealtimeErrorClassification: Sendable, Equatable {
    public enum Severity: Equatable, Sendable { case benign, fatal, unknown }
    public enum Cause: Equatable, Sendable {
        case cancelWithoutActiveResponse
        case responseAlreadyActive
        case emptyInputCommit
        case rateLimit
        case other
    }

    public let cause: Cause
    public let severity: Severity
}

public enum RealtimeDialect {
    public static let betaAudioDeltaName = "response.audio.delta"
    public static let gaAudioDeltaName = "response.output_audio.delta"
    public static let betaTranscriptDeltaName = "response.audio_transcript.delta"
    public static let gaTranscriptDeltaName = "response.output_audio_transcript.delta"

    /// Error codes a client-arbitrated foreground (A3) can trigger as part of
    /// normal arbitration; the connection stays usable afterwards. These are
    /// the exact codes Spike S2 observed live on a GPT-Realtime-2.x dialect
    /// endpoint (all `invalid_request_error`).
    public static let benignSoftErrorCodes: Set<String> = [
        "input_audio_buffer_commit_empty", // commit on an empty input audio buffer
        "response_cancel_not_active", // cancel with no response in flight
        "conversation_already_has_active_response", // create while a response is active
    ]

    // MARK: Parsing

    private static func functionCall(item: [String: Any], fallbackItemID: String?) -> RealtimeFunctionCall? {
        guard let name = item["name"] as? String else { return nil }
        return RealtimeFunctionCall(
            name: name,
            arguments: (item["arguments"] as? String) ?? "",
            callID: item["call_id"] as? String,
            itemID: (item["id"] as? String) ?? fallbackItemID
        )
    }

    public static func parseEvent(_ text: String) -> RealtimeEvent? {
        guard let data = text.data(using: .utf8) else { return nil }
        return parseEvent(data)
    }

    public static func parseEvent(_ data: Data) -> RealtimeEvent? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = object["type"] as? String
        else { return nil }

        let response = object["response"] as? [String: Any]
        let item = object["item"] as? [String: Any]
        let error = object["error"] as? [String: Any]
        let outputItems = (response?["output"] as? [[String: Any]]) ?? []
        let outputTypes: [String] = outputItems.compactMap { $0["type"] as? String }

        // Function calls arrive either as a finished `response.output_item.done`
        // item or inside a finished response's `output` array; collect both and
        // deduplicate by call/item id.
        var functionCalls: [RealtimeFunctionCall] = []
        if let item, item["type"] as? String == "function_call" {
            if let call = RealtimeDialect.functionCall(item: item, fallbackItemID: object["item_id"] as? String) {
                functionCalls.append(call)
            }
        }
        for outputItem in outputItems where outputItem["type"] as? String == "function_call" {
            if let call = RealtimeDialect.functionCall(item: outputItem, fallbackItemID: nil) {
                functionCalls.append(call)
            }
        }

        func callKey(_ call: RealtimeFunctionCall) -> String {
            call.callID ?? call.itemID ?? call.name + call.arguments
        }
        var seenCallKeys = Set<String>()
        functionCalls = functionCalls.filter { seenCallKeys.insert(callKey($0)).inserted }

        var dialect: RealtimeEvent.Dialect?
        let kind: RealtimeEvent.Kind
        switch type {
        case "session.created": kind = .sessionCreated
        case "session.updated": kind = .sessionUpdated
        case "conversation.item.created", "conversation.item.added": kind = .conversationItemCreated
        case "conversation.item.deleted": kind = .conversationItemDeleted
        case "conversation.item.truncated": kind = .conversationItemTruncated
        case "input_audio_buffer.committed": kind = .inputAudioBufferCommitted
        case "response.created": kind = .responseCreated
        case "response.done": kind = .responseDone
        case "response.output_item.done": kind = .responseOutputItemDone
        case "error": kind = .error
        case Self.betaAudioDeltaName:
            kind = .responseAudioDelta
            dialect = .beta
        case Self.gaAudioDeltaName:
            kind = .responseAudioDelta
            dialect = .ga
        case Self.betaTranscriptDeltaName:
            kind = .responseAudioTranscriptDelta
            dialect = .beta
        case Self.gaTranscriptDeltaName:
            kind = .responseAudioTranscriptDelta
            dialect = .ga
        default:
            kind = .unknown
        }

        return RealtimeEvent(
            kind: kind,
            wireName: type,
            dialect: dialect,
            sessionID: (object["session"] as? [String: Any])?["id"] as? String,
            responseID: (object["response_id"] as? String) ?? (response?["id"] as? String),
            itemID: (object["item_id"] as? String) ?? (item?["id"] as? String),
            itemRole: item?["role"] as? String,
            outputIndex: object["output_index"] as? Int,
            contentIndex: object["content_index"] as? Int,
            audioBase64: kind == .responseAudioDelta ? object["delta"] as? String : nil,
            transcriptDelta: kind == .responseAudioTranscriptDelta ? object["delta"] as? String : nil,
            responseStatus: response?["status"] as? String,
            outputItemTypes: outputTypes,
            itemType: item?["type"] as? String,
            itemName: item?["name"] as? String,
            itemArguments: item?["arguments"] as? String,
            itemCallID: (item?["call_id"] as? String) ?? (object["call_id"] as? String),
            functionCalls: functionCalls,
            errorType: error?["type"] as? String,
            errorCode: error?["code"] as? String,
            errorMessage: error?["message"] as? String
        )
    }

    // MARK: Soft-error classification

    public static func classifyError(_ event: RealtimeEvent) -> RealtimeErrorClassification {
        classifyError(code: event.errorCode, type: event.errorType, message: event.errorMessage)
    }

    public static func classifyError(code: String?, type: String?, message: String?) -> RealtimeErrorClassification {
        let code = code ?? ""
        let type = type ?? ""
        let message = message ?? ""

        if type == "rate_limit_error" || message.lowercased().contains("quota") {
            return RealtimeErrorClassification(cause: .rateLimit, severity: .fatal)
        }

        if benignSoftErrorCodes.contains(code) {
            let cause: RealtimeErrorClassification.Cause
            switch code {
            case "response_cancel_not_active": cause = .cancelWithoutActiveResponse
            case "conversation_already_has_active_response": cause = .responseAlreadyActive
            case "input_audio_buffer_commit_empty": cause = .emptyInputCommit
            default: cause = .other
            }
            return RealtimeErrorClassification(cause: cause, severity: .benign)
        }

        // Message-level fallback for endpoints that spell benign arbitration
        // errors differently but still describe them recognizably.
        let lower = message.lowercased()
        if lower.contains("no response") || lower.contains("not active") || lower.contains("cancel") {
            return RealtimeErrorClassification(cause: .cancelWithoutActiveResponse, severity: .benign)
        }
        if lower.contains("already in progress") || lower.contains("already active") {
            return RealtimeErrorClassification(cause: .responseAlreadyActive, severity: .benign)
        }

        return RealtimeErrorClassification(cause: .other, severity: .unknown)
    }
}
