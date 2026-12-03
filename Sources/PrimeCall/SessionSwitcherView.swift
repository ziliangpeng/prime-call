import SwiftUI

import DaemonKit

/// The ⌘K quick session switcher: search, live status for the current session, and
/// `New Session`.
struct SessionSwitcherView: View {
    @Bindable var model: TextModeViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search sessions", text: $query)
                    .textFieldStyle(.plain)
                Button("New Session") {
                    Task {
                        await model.createSession()
                        dismiss()
                    }
                }
            }
            .padding(12)
            Divider()
            List(filtered, id: \.activeSessionId) { session in
                SessionRowView(session: session, model: model) {
                    Task {
                        await model.switchSession(to: session.activeSessionId)
                        dismiss()
                    }
                }
            }
            .listStyle(.plain)
        }
        .frame(minWidth: 380, minHeight: 340)
        .onAppear {
            Task { await model.refreshSessions() }
        }
    }

    private var filtered: [DaemonClient.SessionSummary] {
        SessionSwitcherFilter.filter(model.sessions, query: query)
    }
}

/// One session row: name, id, live status for the current session, attached-client
/// count. Other sessions show no live badge — the daemon `list` rows carry no
/// per-session worker state, so only the attached session has a live status.
struct SessionRowView: View {
    let session: DaemonClient.SessionSummary
    let model: TextModeViewModel
    let onPick: () -> Void

    var body: some View {
        Button(action: onPick) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(SessionSwitcherFilter.displayName(for: session))
                        .font(.body.weight(.medium))
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let badge = liveBadge {
                    Text(badge)
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var subtitle: String {
        var parts = [session.activeSessionId]
        if let model = session.model, !model.isEmpty {
            parts.append(model)
        }
        if let attached = session.attachedClients, attached > 0 {
            parts.append("\(attached) attached")
        }
        return parts.joined(separator: " · ")
    }

    /// The live status badge, shown only for the session this window is attached to.
    private var liveBadge: String? {
        guard session.activeSessionId == model.currentSessionID else { return nil }
        switch model.connection {
        case .offline: return "Offline"
        case .reconnecting: return "Reconnecting"
        case .connected:
            switch model.worker {
            case .idle: return "Idle"
            case .running: return "Running"
            case .needsInput: return "Needs input"
            }
        }
    }
}
