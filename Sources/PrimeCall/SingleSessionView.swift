import SwiftUI

import CallCore

/// The unified single-session window (P1, P3): a clean header (quick session
/// switcher, Voice Mode toggle, Stop), the transcript, the Voice Bar while a voice
/// segment is live, and the composer. A thin, read-only projection of
/// `TextModeViewModel` + `VoiceModeController`.
struct SingleSessionView: View {
    @Bindable var model: TextModeViewModel
    let voice: VoiceModeController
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
                if !voice.isVoiceActive, let error = voice.lastError {
                    StatusBannerView(banner: .voiceError(error))
                }
            }
            if voice.showsVoiceBar {
                VoiceBarView(voice: voice)
                Divider()
            }
            ComposerView(model: model, voice: voice)
        }
        .sheet(isPresented: $showingSwitcher) {
            SessionSwitcherView(model: model)
        }
        .confirmationDialog(
            "Enter Voice Mode on this session?",
            isPresented: entryConfirmation,
            titleVisibility: .visible
        ) {
            Button("Start Voice Mode") {
                Task { await voice.confirmVoiceModeEntry() }
            }
            Button("Cancel", role: .cancel) {
                voice.cancelVoiceModeEntry()
            }
        } message: {
            Text("This session was not created by Prime Call. Speaking will steer it; typed input in the composer is unaffected. In-flight work keeps running when Voice Mode ends.")
        }
        .task {
            // Launch: connect to the daemon, list sessions, and attach (idempotent,
            // so a re-created view never connects twice).
            await model.start()
            await voice.start()
        }
        .onChange(of: model.currentSessionID) { _, sessionID in
            guard let sessionID else { return }
            Task { await voice.switchSession(to: sessionID) }
        }
        .onChange(of: voice.pendingComposerDraft) { _, draft in
            // I15: unprocessed speech from the ended segment becomes a composer
            // draft, so nothing the user said is silently lost.
            guard let draft, !draft.isEmpty, let adopted = voice.adoptComposerDraft() else { return }
            if model.composerText.isEmpty {
                model.composerText = adopted
            } else {
                model.composerText += "\n" + adopted
            }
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
            .disabled(voice.isVoiceActive)
            .help(voice.isVoiceActive ? "Locked while in Voice Mode (P3)" : "Quick session switcher (⌘K)")
            Button(voice.isVoiceActive ? "End Voice" : "🎙 Voice") {
                toggleVoice()
            }
            .keyboardShortcut("v", modifiers: [.command, .shift])
            .disabled(model.currentSessionID == nil)
            .help(voice.isVoiceActive
                ? "Detach voice and return to Text Mode (⌘⇧V). Never aborts the worker."
                : "Attach the Foreground Voice layer on this session (⌘⇧V)")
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

    private func toggleVoice() {
        if voice.isVoiceActive {
            Task { await voice.endVoiceMode() }
        } else {
            Task {
                await voice.requestVoiceMode(externalSession: model.isCurrentSessionExternal)
            }
        }
    }

    private var entryConfirmation: Binding<Bool> {
        Binding(
            get: { voice.pendingEntryConfirmation },
            set: { shown in
                if !shown { voice.cancelVoiceModeEntry() }
            }
        )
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
        case .voiceError: return "waveform.slash"
        }
    }
}
