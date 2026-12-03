import SwiftUI

import CallCore

/// The unified single-session window (P1, P3): a clean header (quick session
/// switcher, Voice Mode placeholder, Stop), the transcript, and the composer.
/// A thin, read-only projection of `TextModeViewModel`.
struct SingleSessionView: View {
    @Bindable var model: TextModeViewModel
    @State private var showingSwitcher = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ZStack(alignment: .top) {
                TranscriptView(model: model)
                if let banner = model.statusBanner {
                    StatusBannerView(banner: banner)
                }
            }
            Divider()
            ComposerView(model: model)
        }
        .sheet(isPresented: $showingSwitcher) {
            SessionSwitcherView(model: model)
        }
        .task {
            // Launch: connect to the daemon, list sessions, and attach (idempotent,
            // so a re-created view never connects twice).
            await model.start()
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            StatusDot(connection: model.connection, worker: model.worker)
            Text(model.currentSessionTitle)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
            if !model.activeChildren.isEmpty {
                Label("\(model.activeChildren.count)", systemImage: "person.2")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Live delegated subagents")
            }
            Spacer()
            Button("Sessions") {
                showingSwitcher = true
            }
            .keyboardShortcut("k", modifiers: .command)
            Toggle("Voice", isOn: .constant(false))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(true)
                .help("Voice Mode arrives with M3")
            Button(model.isStopping ? "Stopping…" : "Stop") {
                Task { await model.stopWorker() }
            }
            .disabled(model.isStopping)
            .keyboardShortcut(".", modifiers: .command)
            .help("Abort the running turn and clear the queue")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

/// The status dot: connection first (offline / reconnecting), then worker state.
struct StatusDot: View {
    let connection: DaemonConnectionState
    let worker: WorkerBadge

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 9, height: 9)
            .help(hint)
    }

    private var color: Color {
        switch connection {
        case .offline: return .gray
        case .reconnecting: return .yellow
        case .connected:
            switch worker {
            case .idle: return .green
            case .running: return .orange
            case .needsInput: return .blue
            }
        }
    }

    private var hint: String {
        switch connection {
        case .offline: return "Offline"
        case .reconnecting: return "Reconnecting"
        case .connected:
            switch worker {
            case .idle: return "Idle"
            case .running: return "Running"
            case .needsInput: return "Needs input"
            }
        }
    }
}

/// A subtle floating banner for Needs input / Reconnecting / Offline states.
struct StatusBannerView: View {
    let banner: StatusBanner

    var body: some View {
        Label(banner.label, systemImage: icon)
            .font(.callout)
            .padding(.vertical, 5)
            .padding(.horizontal, 12)
            .background(.thinMaterial, in: Capsule())
            .padding(.top, 10)
            .transition(.move(edge: .top).combined(with: .opacity))
    }

    private var icon: String {
        switch banner {
        case .needsInput: return "questionmark.bubble"
        case .reconnecting: return "arrow.triangle.2.circlepath"
        case .offline: return "wifi.slash"
        }
    }
}
