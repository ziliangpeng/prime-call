import Foundation

import DaemonKit

/// Pure helpers for the ⌘K quick session switcher (issue #12).
public enum SessionSwitcherFilter {
    /// Human-readable session label: the daemon session name, else the saved file's
    /// basename, else the raw id.
    public static func displayName(for session: DaemonClient.SessionSummary) -> String {
        if let name = session.sessionName, !name.isEmpty {
            return name
        }
        if let file = session.sessionFile {
            let expanded = (file as NSString).expandingTildeInPath
            var base = (expanded as NSString).lastPathComponent
            if base.hasSuffix(".jsonl") {
                base = String(base.dropLast(".jsonl".count))
            }
            if !base.isEmpty {
                return base
            }
        }
        return session.activeSessionId
    }

    /// Fields a switcher search matches: display name, session id, and the saved-file
    /// path. (The daemon `list` rows expose no working directory; the file path is the
    /// closest stable anchor.)
    public static func searchFields(for session: DaemonClient.SessionSummary) -> [String] {
        [displayName(for: session), session.activeSessionId, session.sessionFile ?? ""]
    }

    /// Case-insensitive substring filter over the search fields. An empty or
    /// whitespace-only query returns every session in the given order.
    public static func filter(
        _ sessions: [DaemonClient.SessionSummary],
        query: String
    ) -> [DaemonClient.SessionSummary] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return sessions }
        let needle = trimmed.lowercased()
        return sessions.filter { session in
            searchFields(for: session).contains { field in
                field.lowercased().contains(needle)
            }
        }
    }
}
