import Foundation

import CallCore

/// One rendered transcript row in the Text Mode window.
public struct TranscriptRow: Equatable, Identifiable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// A visible chat message (user or assistant).
        case chat(TranscriptMessage)
        /// A tool result, rendered as a collapsed activity row.
        case toolActivity(TranscriptMessage)
    }

    public let id: MessageID
    public let kind: Kind
    /// The row belongs to a worker turn that is still streaming live output.
    public let isStreaming: Bool

    public init(id: MessageID, kind: Kind, isStreaming: Bool) {
        self.id = id
        self.kind = kind
        self.isStreaming = isStreaming
    }

    /// The underlying message, whatever the kind.
    public var message: TranscriptMessage {
        switch kind {
        case .chat(let message), .toolActivity(let message): return message
        }
    }
}

/// Pure projection of daemon transcript messages onto display rows (issue #12).
///
/// The daemon transcript is the single source of truth for session content (A2); this
/// formatter only decides what the window shows:
///
/// - `user` / `assistant` messages with non-empty text become chat rows.
/// - `tool` messages become collapsed tool-activity rows.
/// - `system` rows are never shown. Hidden custom messages (`display: false`) are
///   filtered by `DaemonKit` before they surface (S1-verified); anything that still
///   leaked past would arrive as a `system`-role row, so dropping the role here is
///   defense in depth for the I12/S1 hidden-context contract.
/// - Empty assistant messages (tool-only turns) produce no row.
/// - While a worker turn is live (`streaming: true`), the last assistant chat row is
///   flagged `isStreaming` so the view can show a subtle in-progress hint.
public enum TranscriptFormatter {
    public static func rows(from messages: [TranscriptMessage], streaming: Bool) -> [TranscriptRow] {
        var rows: [TranscriptRow] = []
        for message in messages {
            switch message.role {
            case .user, .assistant:
                guard !message.text.isEmpty else { continue }
                rows.append(TranscriptRow(id: message.id, kind: .chat(message), isStreaming: false))
            case .tool:
                rows.append(TranscriptRow(id: message.id, kind: .toolActivity(message), isStreaming: false))
            case .system:
                continue
            }
        }
        if streaming, let index = rows.lastIndex(where: { row in
            if case .chat(let message) = row.kind { return message.role == .assistant }
            return false
        }) {
            rows[index] = TranscriptRow(id: rows[index].id, kind: rows[index].kind, isStreaming: true)
        }
        return rows
    }
}
