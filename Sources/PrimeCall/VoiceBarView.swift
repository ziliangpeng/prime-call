import SwiftUI

/// The expandable bottom Voice Bar (P3, issue #13; issue #17 part 2 polish): shown
/// directly above the composer only while a Voice segment is starting or live. Floor
/// status, the active segment, the mic mute and Interrupt controls, a subtle mic
/// level bar, the TaskBoard/children pill, the typed-as-speech simulator, the
/// soft-gate toggle, an expandable speech-transcript drawer, and End Voice.
///
/// A thin, read-only projection of `VoiceModeController` — the reducer owns all state.
struct VoiceBarView: View {
    @Bindable var voice: VoiceModeController
    /// Live delegated subagents on the attached session, shown as a pill.
    let childCount: Int
    /// Opens the Settings sheet (⌘,) from a configuration error notice.
    var onOpenSettings: (() -> Void)?
    @State private var speechDraft = ""
    @State private var showTranscriptDrawer = false
    @FocusState private var speechFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            statusRow
            captionRow
            transcriptDrawer
            simulatorRow
            Text(hint)
                .font(.caption2)
                .foregroundStyle(.secondary)
            if let error = voice.lastError {
                HStack(alignment: .firstTextBaseline) {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                    Button("Open Settings") {
                        onOpenSettings?()
                    }
                    .controlSize(.mini)
                    .buttonStyle(.bordered)
                    .help("Open Settings (⌘,) to review the provider configuration")
                }
            }
        }
        .padding(10)
        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 10)
        .padding(.top, 8)
    }

    // MARK: Rows

    private var statusRow: some View {
        HStack(spacing: 10) {
            FloorOrb(badge: voice.floorBadge, entering: voice.mode != .text && !voice.isVoiceActive)
            Text(floorLabel)
                .font(.headline)
            if let segment = voice.activeSegmentID {
                Label("Segment \(segment.rawValue)", systemImage: "waveform")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("The active voice segment (A2 unified start path)")
            }
            if voice.isHoldingDispatch {
                Label("Dispatching…", systemImage: "clock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Held for the 1.2 s settle window (A4); speaking again voids it")
            }
            taskPill
            Spacer()
            if voice.inputMode == .pushToTalk {
                PushToTalkHoldButton(voice: voice)
            }
            MicLevelBar(active: voice.floorBadge == .listening, muted: voice.isMicMuted)
            Button {
                voice.setMicMuted(!voice.isMicMuted)
            } label: {
                Image(systemName: voice.isMicMuted ? "mic.slash.fill" : "mic.fill")
            }
            .buttonStyle(.borderless)
            .help(voice.isMicMuted ? "Unmute the microphone (muted speech is refused)" : "Mute the microphone")
            Button("Interrupt") {
                Task { await voice.interruptSpeaking() }
            }
            .disabled(voice.activeAgentUtteranceID == nil)
            .help("Barge in: stop the agent's speech and take the floor")
            Toggle("Ask before write", isOn: gateBinding)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .help("Soft autonomy gate (prompt-level). Applies from the next Voice segment.")
            Button("End Voice") {
                Task { await voice.endVoiceMode() }
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .help("Detach voice and return to Text Mode (⌘⇧V). Never aborts the worker.")
        }
    }

    private var captionRow: some View {
        HStack(alignment: .top, spacing: 12) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) {
                    showTranscriptDrawer.toggle()
                }
            } label: {
                Label(
                    showTranscriptDrawer ? "Hide transcript" : "Show transcript",
                    systemImage: showTranscriptDrawer ? "chevron.down.square" : "chevron.right.square"
                )
                .font(.caption)
            }
            .buttonStyle(.borderless)
            .help("Expand the speech transcript drawer")
            caption(text: voice.lastUserCaption, icon: "person.wave.2", label: "Heard")
            caption(text: voice.lastAgentCaption, icon: "speaker.wave.2", label: "Spoken")
            Spacer(minLength: 0)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    /// The expandable speech-transcript drawer: the full latest captions, unwrapped.
    @ViewBuilder
    private var transcriptDrawer: some View {
        if showTranscriptDrawer {
            VStack(alignment: .leading, spacing: 6) {
                drawerLine(label: "Heard", icon: "person.wave.2", text: voice.lastUserCaption)
                drawerLine(label: "Spoken", icon: "speaker.wave.2", text: voice.lastAgentCaption)
            }
            .font(.callout)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private func drawerLine(label: String, icon: String, text: String?) -> some View {
        Label {
            Text(text ?? "—")
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        } icon: {
            Image(systemName: icon)
        }
        .foregroundStyle(text == nil ? .secondary : .primary)
    }

    /// The active TaskBoard + live-children pill.
    @ViewBuilder
    private var taskPill: some View {
        let running = voice.taskBoardEntries.filter { $0.phase == .running }
        if !running.isEmpty || childCount > 0 {
            HStack(spacing: 8) {
                if !running.isEmpty {
                    Label(running.count == 1 ? (running.first?.title ?? "1 task") : "\(running.count) tasks", systemImage: "list.clipboard")
                        .lineLimit(1)
                        .help(running.map(\.title).joined(separator: "\n"))
                }
                if childCount > 0 {
                    Label("\(childCount)", systemImage: "person.2")
                        .help("Live delegated subagents")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.06), in: Capsule())
        }
    }

    private var simulatorRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "text.bubble")
                .foregroundStyle(.secondary)
            TextField("Simulate speech — type what you would say out loud…", text: $speechDraft)
                .textFieldStyle(.roundedBorder)
                .focused($speechFocused)
                .onSubmit(submitSpeech)
                .disabled(!voice.isVoiceActive)
            Button("Speak", action: submitSpeech)
                .buttonStyle(.borderedProminent)
                .disabled(speechDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !voice.isVoiceActive)
                .help("Runs the typed text through the exact ForegroundVoice seam (M3 typed-as-speech)")
        }
    }

    // MARK: Helpers

    private var floorLabel: String {
        if voice.mode == .enteringVoice { return "Connecting…" }
        return voice.floorBadge.label
    }

    private var gateBinding: Binding<Bool> {
        Binding(
            get: { voice.askBeforeWrite },
            set: { voice.setAskBeforeWrite($0) }
        )
    }

    private func submitSpeech() {
        let text = speechDraft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        speechDraft = ""
        Task { await voice.submitSimulatedSpeech(text) }
    }

    private func caption(text: String?, icon: String, label: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Label {
                Text(text ?? "—")
                    .lineLimit(2)
                    .truncationMode(.tail)
            } icon: {
                Image(systemName: icon)
            }
            .help("\(label): \(text ?? "nothing yet")")
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var hint: String {
        if !voice.isVoiceActive { return "Attaching the foreground voice…" }
        return "Typed speech runs through the voice loop · the composer below still sends byte-identical text (I12) · exit never aborts the worker (I13)"
    }
}

/// Hold-to-talk control (push-to-talk input mode): mirrors the Spacebar —
/// press and hold with the mouse (or trackpad) to capture, release to send.
/// Also visible as the live state of a Spacebar / ⌥Space hold.
struct PushToTalkHoldButton: View {
    let voice: VoiceModeController
    @State private var mouseHeld = false

    var body: some View {
        let active = voice.isPushToTalkActive
        Label(
            active ? "Listening… release to send" : "Hold Space to Talk",
            systemImage: active ? "mic.fill" : "keyboard"
        )
        .font(active ? .callout.weight(.semibold) : .callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
            active ? AnyShapeStyle(.red.opacity(0.85)) : AnyShapeStyle(Color.primary.opacity(0.08)),
            in: Capsule()
        )
        .foregroundStyle(active ? .white : .primary)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !mouseHeld else { return }
                    mouseHeld = true
                    Task { await voice.beginPushToTalk(source: .onScreenButton) }
                }
                .onEnded { _ in
                    guard mouseHeld else { return }
                    mouseHeld = false
                    Task { await voice.endPushToTalk(source: .onScreenButton) }
                }
        )
        .help(active ? "Release to send your speech" : "Hold Space (or press and hold here) to talk")
        .accessibilityElement()
        .accessibilityLabel(active ? "Listening, release to send" : "Hold to talk")
        .accessibilityHint("Press and hold to capture speech; release to send it")
        .accessibilityAddTraits(.isButton)
    }
}

/// A subtle mic-level bar (issue #17 part 2). The typed run has no live mic level
/// yet: the bar pulses while the floor is the user's and the mic is unmuted, sits
/// flat when muted or idle, and reads real RMS levels once the AudioIO capture
/// wiring lands.
struct MicLevelBar: View {
    let active: Bool
    let muted: Bool

    var body: some View {
        Capsule()
            .fill(Color.primary.opacity(0.1))
            .frame(width: 44, height: 5)
            .overlay(alignment: .leading) {
                if muted {
                    Capsule()
                        .fill(.red.opacity(0.8))
                        .frame(width: 8)
                        .padding(.horizontal, 2)
                } else if active {
                    PhaseAnimator([0.15, 0.9]) { phase in
                        Capsule()
                            .fill(Color.accentColor)
                            .frame(width: 40 * phase)
                            .padding(.horizontal, 2)
                    } animation: { _ in
                        .easeInOut(duration: 0.45)
                    }
                } else {
                    Capsule()
                        .fill(Color.secondary.opacity(0.5))
                        .frame(width: 8)
                        .padding(.horizontal, 2)
                }
            }
            .help(muted ? "Muted" : active ? "Mic live (simulated level; real input lands with AudioIO)" : "Mic idle")
    }
}

/// The state orb: floor state at a glance (P3).
struct FloorOrb: View {
    let badge: FloorBadge
    let entering: Bool

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 10, height: 10)
            .overlay {
                if entering {
                    Circle().stroke(.orange, lineWidth: 1.5).padding(-3)
                }
            }
            .help(entering ? "Connecting" : badge.label)
    }

    private var color: Color {
        if entering { return .orange }
        switch badge {
        case .inactive: return .gray
        case .open: return .green
        case .listening: return .blue
        case .thinking: return .yellow
        case .speaking: return .purple
        }
    }
}
