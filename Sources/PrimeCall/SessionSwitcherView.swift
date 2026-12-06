import SwiftUI

import DaemonKit

/// The ⌘K quick session switcher: a calm palette with search, live status for the
/// current session, and `New Session`.
struct SessionSwitcherView: View {
    @Bindable var model: TextModeViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14))
                    .foregroundStyle(QI.ink3)
                TextField("Search sessions", text: $query)
                    .textFieldStyle(.plain)
                    .font(QI.text(16))
                    .focused($searchFocused)
                Button {
                    Task {
                        await model.createSession()
                        dismiss()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus")
                        Text("New Session")
                    }
                }
                .buttonStyle(QISecondaryButtonStyle(height: 28))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            QIHairline()
            if filtered.isEmpty {
                Text(query.isEmpty ? "No sessions" : "No matching sessions")
                    .font(QI.text(13))
                    .foregroundStyle(QI.ink3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filtered, id: \.activeSessionId) { session in
                            SessionRowView(session: session, model: model) {
                                Task {
                                    await model.switchSession(to: session.activeSessionId)
                                    dismiss()
                                }
                            }
                        }
                    }
                    .padding(6)
                }
            }
        }
        .frame(minWidth: 460, minHeight: 340)
        .background(QI.window)
        .onAppear {
            searchFocused = true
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
    @State private var hovering = false

    var body: some View {
        Button(action: onPick) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(SessionSwitcherFilter.displayName(for: session))
                        .font(QI.text(13, weight: .medium))
                        .foregroundStyle(QI.ink)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(QI.mono(10.5))
                        .foregroundStyle(QI.ink3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                if let badge = liveBadge {
                    HStack(spacing: 6) {
                        QILed(color: badgeColor, size: 6)
                        Text(badge)
                            .font(QI.text(11))
                            .foregroundStyle(QI.ink2)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(hovering ? QI.fill2 : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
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

    private var badgeColor: Color {
        switch model.connection {
        case .offline: return QI.ink3
        case .reconnecting: return QI.warn
        case .connected:
            switch model.worker {
            case .idle: return QI.ok
            case .running, .needsInput: return QI.warn
            }
        }
    }

    /// The live status badge, shown only for the session this window is attached to.
    private var liveBadge: String? {
        guard session.activeSessionId == model.currentSessionID else { return nil }
        return StatusDot.hint(connection: model.connection, worker: model.worker)
    }
}
