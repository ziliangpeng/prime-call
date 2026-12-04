import SwiftUI

import CallCore

/// The unified single-session window (P1, P3): a clean header (quick session
/// switcher, Voice Mode toggle, Stop), the transcript, the Voice Bar while a voice
/// segment is live, and the composer. A thin, read-only projection of
/// `TextModeViewModel` + `VoiceModeController`.
struct SingleSessionView: View {
    @Bindable var model: TextModeViewModel
    let voice: VoiceModeController
    let settings: SettingsStore
    @State private var showingSwitcher = false
    @State private var showingSettings = false
    /// Set when the Settings sheet opens because Voice Mode was requested while
    /// unconfigured, so the sheet shows the configuration banner.
    @State private var showingConfigurationBanner = false
    @State private var pill: FloatingPillController
    @State private var hotkeys = GlobalHotkeys()
    /// Local Spacebar hold-to-talk (push-to-talk input mode): armed only while
    /// Voice Mode is active in push-to-talk mode.
    @State private var spacebarMonitor: SpacebarPushToTalkMonitor?

    init(model: TextModeViewModel, voice: VoiceModeController, settings: SettingsStore) {
        self.model = model
        self.voice = voice
        self.settings = settings
        _pill = State(
            initialValue: FloatingPillController(
                rootView: FloatingPillView(voice: voice, model: model)
            )
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ZStack(alignment: .top) {
                if model.currentSessionID == nil, model.connection == .connected {
                    NoSessionView(
                        model: model,
                        voiceActive: voice.isVoiceActive,
                        onOpenSwitcher: { showingSwitcher = true }
                    )
                } else {
                    TranscriptView(model: model, speechMarks: voice.speechMarks)
                }
                if let banner = model.statusBanner {
                    StatusBannerView(banner: banner)
                }
                if !voice.isVoiceActive, let error = voice.lastError {
                    StatusBannerView(banner: .voiceError(error))
                }
            }
            if voice.showsVoiceBar {
                VoiceBarView(
                    voice: voice,
                    childCount: model.activeChildren.count,
                    onOpenSettings: {
                        showingConfigurationBanner = voice.needsConfiguration
                        showingSettings = true
                    }
                )
                Divider()
            }
            ComposerView(model: model, voice: voice)
                // No session attached: nothing to send to, so the composer stays
                // read-only until a session is created or opened.
                .disabled(model.currentSessionID == nil)
        }
        .sheet(isPresented: $showingSwitcher) {
            SessionSwitcherView(model: model)
        }
        .sheet(isPresented: $showingSettings) {
            SettingsView(store: settings, showsConfigurationBanner: showingConfigurationBanner)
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
            pill.setVisible(voice.isVoiceActive)
            spacebarMonitor = SpacebarPushToTalkMonitor(
                onPress: { Task { await voice.beginPushToTalk(source: .spacebar) } },
                onRelease: { Task { await voice.endPushToTalk(source: .spacebar) } }
            )
            updateSpacebarMonitor()
            enableHotkeys()
        }
        .onDisappear {
            pill.setVisible(false)
            spacebarMonitor?.stop()
            hotkeys.disableAll()
        }
        .onChange(of: voice.isVoiceActive) { _, active in
            // The floating pill lives exactly as long as Voice Mode (issue #17).
            pill.setVisible(active)
            updateSpacebarMonitor()
        }
        .onChange(of: voice.inputMode) { _, _ in
            updateSpacebarMonitor()
        }
        .onChange(of: model.currentSessionID) { _, sessionID in
            guard let sessionID else { return }
            Task { await voice.switchSession(to: sessionID) }
        }
        .onChange(of: voice.pendingConfigurationNotice) { _, pending in
            // Voice Mode was requested (button, ⌘⇧V, or the global hotkey) while
            // unconfigured: open Settings with a clear banner instead of a raw
            // configuration error.
            guard pending else { return }
            voice.clearConfigurationNotice()
            showingConfigurationBanner = true
            showingSettings = true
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
            Button {
                Task { await model.createSession() }
            } label: {
                Label("New Session", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut("n", modifiers: .command)
            .disabled(voice.isVoiceActive || model.isCreatingSession)
            .help(voice.isVoiceActive
                ? "Locked while in Voice Mode (P3)"
                : model.isCreatingSession ? "Creating a new session…" : "Create a new session (⌘N)")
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
            Button {
                showingConfigurationBanner = false
                showingSettings = true
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(",", modifiers: .command)
            .help("Settings (⌘,) — provider, endpoint, Keychain, soft gate, audio check")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func toggleVoice() {
        if voice.isVoiceActive {
            Task { await voice.endVoiceMode() }
        } else if model.currentSessionID != nil {
            // Unconfigured stores never enter Voice Mode: the controller raises
            // `pendingConfigurationNotice` and the onChange above opens Settings
            // with the configuration banner. Voice Mode needs an attached session;
            // with none it is a no-op (the button is disabled, this covers the rest).
            Task {
                await voice.requestVoiceMode(externalSession: model.isCurrentSessionExternal)
            }
        }
    }

    /// Opts the three global hotkeys in (issue #17 part 2): opt-in registration,
    /// handlers bound to this window's voice controller. Push-to-Talk (⌥Space)
    /// begins and ends a hold exactly like the in-app Spacebar; mute and
    /// voice-mode toggles apply only while Voice Mode is active (so global keys
    /// never steer a text session unexpectedly).
    private func enableHotkeys() {
        let voice = self.voice
        let model = self.model
        do {
            try hotkeys.enable(
                .pushToTalk,
                onPress: {
                    Task { await voice.beginPushToTalk(source: .globalHotkey) }
                },
                onRelease: {
                    Task { await voice.endPushToTalk(source: .globalHotkey) }
                }
            )
            try hotkeys.enable(
                .toggleMute,
                onPress: {
                    if voice.isVoiceActive {
                        voice.setMicMuted(!voice.isMicMuted)
                    }
                }
            )
            try hotkeys.enable(
                .toggleVoiceMode,
                onPress: {
                    if voice.isVoiceActive {
                        Task { await voice.endVoiceMode() }
                    } else if model.currentSessionID != nil {
                        // Global hotkey needs an attached session; with none it is a
                        // no-op instead of entering Voice Mode on the placeholder id.
                        Task {
                            await voice.requestVoiceMode(
                                externalSession: model.isCurrentSessionExternal
                            )
                        }
                    }
                }
            )
        } catch {
            // A conflicting system-wide combo is not fatal: the in-window controls
            // (⌘⇧V, the Voice Bar, the pill) keep working.
        }
    }

    /// Arms the local Spacebar hold-to-talk monitor exactly while Voice Mode
    /// is active in push-to-talk mode; a mode or segment change releases any
    /// in-flight hold.
    private func updateSpacebarMonitor() {
        guard let spacebarMonitor else { return }
        if voice.isVoiceActive, voice.inputMode == .pushToTalk {
            spacebarMonitor.start()
        } else {
            spacebarMonitor.stop()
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

/// The no-session state: launch attaches nothing (no auto-attach), so a connected
/// window without a session shows a centered prompt to create the first session or
/// open an existing one from the ⌘K switcher.
struct NoSessionView: View {
    let model: TextModeViewModel
    /// Mirrors the header rule: New Session is locked while Voice Mode is active.
    let voiceActive: Bool
    let onOpenSwitcher: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "plus.circle")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("No session")
                .font(.title2.weight(.semibold))
            Text("Create a new session, or open an existing one.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button {
                    Task { await model.createSession() }
                } label: {
                    Label("New Session", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(voiceActive || model.isCreatingSession)
                .help(voiceActive
                    ? "Locked while in Voice Mode (P3)"
                    : model.isCreatingSession ? "Creating a new session…" : "Create a new session (⌘N)")
                Button("Open existing session…", action: onOpenSwitcher)
                    .controlSize(.large)
                    .help("Quick session switcher (⌘K)")
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
