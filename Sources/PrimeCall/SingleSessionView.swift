import SwiftUI

import CallCore

/// The unified single-session window (P1, P3): a quiet instrument header (quick
/// session switcher, Voice Mode toggle, Stop), the transcript, the Voice Bar while a voice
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
            QIHairline()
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
            // Keep the transcript clearly visible under a live Voice Stage.
            .frame(minHeight: 140)
            if voice.showsVoiceBar {
                VoiceBarView(
                    voice: voice,
                    childCount: model.activeChildren.count,
                    onOpenSettings: {
                        showingConfigurationBanner = voice.needsConfiguration
                        showingSettings = true
                    }
                )
                QIHairline()
            }
            ComposerView(model: model, voice: voice)
                // No session attached: nothing to send to, so the composer stays
                // read-only until a session is created or opened.
                .disabled(model.currentSessionID == nil)
        }
        .background(QI.window)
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
        HStack(spacing: 12) {
            headerLeading
            Spacer(minLength: 8)
            if !model.activeChildren.isEmpty {
                QIChip {
                    Image(systemName: "person.2")
                    Text("\(model.activeChildren.count)")
                        .fontWeight(.semibold)
                        .foregroundStyle(QI.ink)
                        .monospacedDigit()
                    Text(model.activeChildren.count == 1 ? "subagent" : "subagents")
                }
                .help("Live delegated subagents")
            }
            QIHairline(axis: .vertical)
                .frame(height: 18)
                .padding(.horizontal, 2)
            Button {
                Task { await model.createSession() }
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(QIIconButtonStyle())
            .keyboardShortcut("n", modifiers: .command)
            .disabled(voice.isVoiceActive || model.isCreatingSession)
            .accessibilityLabel("New Session")
            .help(voice.isVoiceActive
                ? "Locked while in Voice Mode (P3)"
                : model.isCreatingSession ? "Creating a new session…" : "Create a new session (⌘N)")
            Button {
                showingSwitcher = true
            } label: {
                Image(systemName: "magnifyingglass")
            }
            .buttonStyle(QIIconButtonStyle())
            .keyboardShortcut("k", modifiers: .command)
            .disabled(voice.isVoiceActive)
            .accessibilityLabel("Sessions")
            .help(voice.isVoiceActive ? "Locked while in Voice Mode (P3)" : "Quick session switcher (⌘K)")
            Button {
                toggleVoice()
            } label: {
                Image(systemName: voice.isVoiceActive ? "waveform.circle.fill" : "waveform")
            }
            .buttonStyle(QIIconButtonStyle(tint: voice.isVoiceActive ? QI.ink : QI.ink2))
            .keyboardShortcut("v", modifiers: [.command, .shift])
            .disabled(model.currentSessionID == nil)
            .accessibilityLabel(voice.isVoiceActive ? "End Voice" : "Voice")
            .help(voice.isVoiceActive
                ? "Detach voice and return to Text Mode (⌘⇧V). Never aborts the worker."
                : "Attach the Foreground Voice layer on this session (⌘⇧V)")
            Button {
                Task { await model.stopWorker() }
            } label: {
                Image(systemName: "stop.fill")
            }
            .buttonStyle(QIIconButtonStyle(tint: model.isRunning ? QI.danger : QI.ink2))
            .disabled(model.isStopping)
            .keyboardShortcut(".", modifiers: .command)
            .accessibilityLabel(model.isStopping ? "Stopping" : "Stop")
            .help(model.isStopping ? "Stopping…" : "Abort the running turn and clear the queue (⌘.)")
            Button {
                showingConfigurationBanner = false
                showingSettings = true
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(QIIconButtonStyle())
            .keyboardShortcut(",", modifiers: .command)
            .accessibilityLabel("Settings")
            .help("Settings (⌘,) — provider, endpoint, Keychain, soft gate, audio check")
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .frame(height: 52)
        .background(QI.windowBar)
    }

    /// Status dot (or the live orb in Voice Mode), session title, and a one-line status.
    private var headerLeading: some View {
        HStack(spacing: 10) {
            if voice.isVoiceActive {
                DotMatrixOrb(state: DotMatrixState(voice: voice), diameter: 28)
            } else {
                StatusDot(connection: model.connection, worker: model.worker)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(model.currentSessionTitle)
                    .font(QI.text(13, weight: .semibold))
                    .foregroundStyle(QI.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(headerSubtitle)
                    .font(QI.text(11))
                    .foregroundStyle(QI.ink3)
                    .lineLimit(1)
            }
        }
    }

    private var headerSubtitle: String {
        if voice.isVoiceActive {
            return "Voice · \(voice.floorBadge.label)"
        }
        return StatusDot.hint(connection: model.connection, worker: model.worker)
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
/// window without a session shows the emblem and two actions: create the first
/// session, or open an existing one from the ⌘K switcher.
struct NoSessionView: View {
    let model: TextModeViewModel
    /// Mirrors the header rule: New Session is locked while Voice Mode is active.
    let voiceActive: Bool
    let onOpenSwitcher: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            DotMatrixEmblem(size: 88)
                .padding(.bottom, 26)
            Text("No session attached")
                .font(QI.display(24))
                .tracking(-0.7)
                .foregroundStyle(QI.ink)
            Text("Start fresh, or pick up where an agent left off.")
                .font(QI.text(13))
                .foregroundStyle(QI.ink3)
                .padding(.top, 6)
            VStack(spacing: 8) {
                Button {
                    Task { await model.createSession() }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "plus")
                        Text("New Session")
                        Spacer(minLength: 0)
                        Text("⌘N").opacity(0.55)
                    }
                }
                .buttonStyle(QIPrimaryButtonStyle())
                .disabled(voiceActive || model.isCreatingSession)
                .help(voiceActive
                    ? "Locked while in Voice Mode (P3)"
                    : model.isCreatingSession ? "Creating a new session…" : "Create a new session (⌘N)")
                Button(action: onOpenSwitcher) {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                        Text("Open existing session…")
                        Spacer(minLength: 0)
                        Text("⌘K").foregroundStyle(QI.ink3)
                    }
                }
                .buttonStyle(QISecondaryButtonStyle())
                .help("Quick session switcher (⌘K)")
            }
            .frame(width: 280)
            .padding(.top, 30)
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                QILed(color: daemonColor)
                Text(daemonLabel)
                    .font(QI.text(11))
                    .foregroundStyle(QI.ink3)
            }
            .padding(.bottom, 20)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var daemonColor: Color {
        switch model.connection {
        case .connected: return QI.ok
        case .reconnecting: return QI.warn
        case .offline: return QI.ink3
        }
    }

    private var daemonLabel: String {
        switch model.connection {
        case .connected: return "prime-agent daemon connected"
        case .reconnecting: return "prime-agent daemon reconnecting…"
        case .offline: return "prime-agent daemon offline"
        }
    }
}

/// The status LED: connection first (offline / reconnecting), then worker state.
/// Signal Orange is never used here — it belongs to the live mic.
struct StatusDot: View {
    let connection: DaemonConnectionState
    let worker: WorkerBadge

    var body: some View {
        QILed(color: color, size: 8, hollow: worker == .needsInput && connection == .connected)
            .frame(width: 12, height: 12)
            .help(Self.hint(connection: connection, worker: worker))
            .accessibilityLabel(Self.hint(connection: connection, worker: worker))
    }

    private var color: Color {
        switch connection {
        case .offline: return QI.ink3
        case .reconnecting: return QI.warn
        case .connected:
            switch worker {
            case .idle: return QI.ok
            case .running: return QI.warn
            case .needsInput: return QI.warn
            }
        }
    }

    static func hint(connection: DaemonConnectionState, worker: WorkerBadge) -> String {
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
        HStack(spacing: 7) {
            Image(systemName: icon)
                .foregroundStyle(tint)
            Text(banner.label)
                .foregroundStyle(QI.ink)
                .lineLimit(2)
        }
        .font(QI.text(12))
        .padding(.vertical, 6)
        .padding(.horizontal, 12)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(QI.line2, lineWidth: QI.hairline))
        .padding(.top, 10)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private var tint: Color {
        switch banner {
        case .needsInput, .reconnecting: return QI.warn
        case .offline: return QI.ink3
        case .voiceError: return QI.danger
        }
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
