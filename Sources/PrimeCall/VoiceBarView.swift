import SwiftUI

/// The expandable bottom Voice Bar (P3, issue #13): shown directly above the composer
/// only while a Voice segment is starting or live. Floor status, the active segment,
/// the typed-as-speech simulator, the soft-gate toggle, live captions, and End Voice.
///
/// A thin, read-only projection of `VoiceModeController` — the reducer owns all state.
struct VoiceBarView: View {
    @Bindable var voice: VoiceModeController
    @State private var speechDraft = ""
    @FocusState private var speechFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            statusRow
            captionRow
            simulatorRow
            Text(hint)
                .font(.caption2)
                .foregroundStyle(.secondary)
            if let error = voice.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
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
            Spacer()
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
            caption(text: voice.lastUserCaption, icon: "person.wave.2", label: "Heard")
            caption(text: voice.lastAgentCaption, icon: "speaker.wave.2", label: "Spoken")
            Spacer(minLength: 0)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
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
