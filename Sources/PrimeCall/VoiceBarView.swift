import SwiftUI

import CallCore

/// The Voice Stage (P3, issue #13; issue #17 part 2 polish): shown directly above the
/// composer only while a Voice segment is starting or live. Floor first: the live
/// dot-matrix visualizer, a clear Floor label, streaming captions, and the tactile
/// Hold-to-Talk dock (Mute, Interrupt, End Voice). Tasks sit quietly at the edge. The
/// typed-as-speech simulator and the soft-gate toggle sit in a footer row.
///
/// A thin, read-only projection of `VoiceModeController` — the reducer owns all state.
struct VoiceBarView: View {
    @Bindable var voice: VoiceModeController
    /// Live delegated subagents on the attached session, shown at the board's edge.
    let childCount: Int
    /// Opens the Settings sheet (⌘,) from a configuration error notice.
    var onOpenSettings: (() -> Void)?
    @State private var speechDraft = ""
    @State private var showTranscriptDrawer = false
    @FocusState private var speechFocused: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            stage
            if showsBoard {
                QIHairline(axis: .vertical)
                TaskBoardColumn(entries: voice.taskBoardEntries, childCount: childCount)
                    .frame(width: 232)
            }
        }
        .background(QI.sidebar.opacity(0.55))
    }

    private var showsBoard: Bool {
        !voice.taskBoardEntries.isEmpty || childCount > 0
    }

    // MARK: Stage

    private var stage: some View {
        VStack(spacing: 0) {
            floorStrip
                .padding(.top, 10)
            HStack(spacing: 16) {
                DotMatrixVisualizer(
                    state: DotMatrixState(voice: voice),
                    columns: 25,
                    rows: 5,
                    dotScale: 0.55
                )
                .frame(width: 200, height: 40)
                VStack(alignment: .leading, spacing: 1) {
                    Text(floorTitle)
                        .font(QI.display(22))
                        .tracking(-0.6)
                        .foregroundStyle(isLive ? QI.signal : QI.ink)
                        .animation(QI.ease, value: floorTitle)
                    statusLine
                        .frame(height: 15)
                }
            }
            .padding(.top, 8)
            captions
                .padding(.top, 8)
            transcriptDrawer
            dock
                .padding(.top, 8)
            if let error = voice.lastError {
                errorRow(error)
                    .padding(.top, 8)
            }
            footer
                .padding(.top, 10)
                .padding(.bottom, 10)
        }
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity)
    }

    /// The Floor, always visible: whose turn it is.
    private var floorStrip: some View {
        HStack(spacing: 2) {
            ForEach(Self.floorOrder, id: \.badge.label) { entry in
                let on = voice.floorBadge == entry.badge
                Text(entry.badge.label.uppercased())
                    .font(QI.mono(10, weight: .medium))
                    .tracking(1.2)
                    .foregroundStyle(
                        on
                            ? (entry.badge == .listening && isLive ? Color.white : QI.ink)
                            : QI.ink4
                    )
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        Capsule().fill(
                            on ? (entry.badge == .listening && isLive ? QI.signal : QI.fill2) : Color.clear
                        )
                    )
                    .animation(QI.ease, value: on)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Floor: \(floorLabel)")
    }

    private static let floorOrder: [(badge: FloorBadge, id: Int)] = [
        (.open, 0), (.listening, 1), (.thinking, 2), (.speaking, 3),
    ]

    private var isLive: Bool { DotMatrixState(voice: voice).isLive }

    private var statusLine: some View {
        HStack(spacing: 10) {
            Text(floorSubtitle)
                .font(QI.text(12))
                .foregroundStyle(QI.ink3)
            if let segment = voice.activeSegmentID {
                Text("Segment \(segment.rawValue)")
                    .font(QI.mono(10.5))
                    .foregroundStyle(QI.ink3)
                    .help("The active voice segment (A2 unified start path)")
            }
            if voice.isHoldingDispatch {
                Text("Dispatching…")
                    .font(QI.text(12))
                    .foregroundStyle(QI.warn)
                    .help("Held for the 1.2 s settle window (A4); speaking again voids it")
            }
        }
    }

    // MARK: Captions

    private var captions: some View {
        VStack(spacing: 3) {
            Text(voice.lastUserCaption.map { "“\($0)”" } ?? " ")
                .font(QI.text(12.5))
                .foregroundStyle(QI.ink3)
                .lineLimit(1)
                .truncationMode(.tail)
                .help("Heard: \(voice.lastUserCaption ?? "nothing yet")")
            Text(voice.lastAgentCaption ?? " ")
                .font(QI.text(14))
                .tracking(-0.1)
                .foregroundStyle(QI.ink)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .truncationMode(.tail)
                .frame(minHeight: 36, alignment: .top)
                .help("Spoken: \(voice.lastAgentCaption ?? "nothing yet")")
        }
        .frame(maxWidth: 520)
    }

    /// The expandable speech-transcript drawer: the full latest captions, unwrapped.
    @ViewBuilder
    private var transcriptDrawer: some View {
        if showTranscriptDrawer {
            VStack(alignment: .leading, spacing: 8) {
                drawerLine(label: "Heard", text: voice.lastUserCaption)
                drawerLine(label: "Spoken", text: voice.lastAgentCaption)
            }
            .padding(10)
            .frame(maxWidth: 520, alignment: .leading)
            .background(QI.fill, in: RoundedRectangle(cornerRadius: 9))
            .padding(.top, 6)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private func drawerLine(label: String, text: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            QIEyebrow(text: label)
            Text(text ?? "—")
                .font(QI.text(13))
                .foregroundStyle(text == nil ? QI.ink3 : QI.ink)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
    }

    // MARK: Dock

    private var dock: some View {
        HStack(alignment: .center, spacing: 18) {
            Button {
                voice.setMicMuted(!voice.isMicMuted)
            } label: {
                Image(systemName: voice.isMicMuted ? "mic.slash.fill" : "mic.fill")
            }
            .buttonStyle(QIRoundButtonStyle(kind: voice.isMicMuted ? .active : .neutral, diameter: 36))
            .accessibilityLabel(voice.isMicMuted ? "Unmute" : "Mute")
            .help(voice.isMicMuted ? "Unmute the microphone (muted speech is refused)" : "Mute the microphone")
            if voice.inputMode == .pushToTalk {
                PushToTalkHoldButton(voice: voice, style: .stage)
            }
            Button {
                Task { await voice.interruptSpeaking() }
            } label: {
                Image(systemName: "hand.raised.fill")
            }
            .buttonStyle(QIRoundButtonStyle(diameter: 36))
            .disabled(voice.activeAgentUtteranceID == nil)
            .accessibilityLabel("Interrupt")
            .help("Barge in: stop the agent's speech and take the floor")
            Button {
                Task { await voice.endVoiceMode() }
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(QIRoundButtonStyle(kind: .danger, diameter: 36))
            .accessibilityLabel("End Voice")
            .help("Detach voice and return to Text Mode (⌘⇧V). Never aborts the worker.")
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "text.bubble")
                    .font(.system(size: 11))
                    .foregroundStyle(QI.ink3)
                TextField("Simulate speech — type what you would say out loud…", text: $speechDraft)
                    .textFieldStyle(.plain)
                    .font(QI.text(12.5))
                    .focused($speechFocused)
                    .onSubmit(submitSpeech)
                    .disabled(!voice.isVoiceActive)
                    .help("Typed speech runs through the voice loop. The composer below still sends byte-identical text (I12); exiting never aborts the worker (I13).")
                Button("Speak", action: submitSpeech)
                    .buttonStyle(QILinkButtonStyle(tint: QI.ink))
                    .disabled(speechDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !voice.isVoiceActive)
                    .help("Runs the typed text through the exact ForegroundVoice seam (M3 typed-as-speech)")
            }
            .qiField(radius: 8)
            Button {
                withAnimation(QI.ease) { showTranscriptDrawer.toggle() }
            } label: {
                Image(systemName: showTranscriptDrawer ? "text.alignleft" : "text.quote")
            }
            .buttonStyle(QIIconButtonStyle(tint: showTranscriptDrawer ? QI.ink : QI.ink2))
            .accessibilityLabel(showTranscriptDrawer ? "Hide transcript" : "Show transcript")
            .help(showTranscriptDrawer ? "Hide the speech transcript drawer" : "Expand the speech transcript drawer")
            Toggle("Ask before write", isOn: gateBinding)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(QI.text(11))
                .foregroundStyle(QI.ink2)
                .help("Soft autonomy gate (prompt-level). Applies from the next Voice segment.")
        }
        .frame(maxWidth: 560)
    }

    private func errorRow(_ error: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(error)
                .font(QI.text(12))
                .foregroundStyle(QI.danger)
                .lineLimit(2)
            Button("Open Settings") {
                onOpenSettings?()
            }
            .buttonStyle(QILinkButtonStyle(tint: QI.ink))
            .help("Open Settings (⌘,) to review the provider configuration")
        }
    }

    // MARK: Helpers

    private var floorLabel: String {
        if voice.mode == .enteringVoice { return "Connecting…" }
        return voice.floorBadge.label
    }

    private var floorTitle: String {
        if voice.mode == .enteringVoice { return "Connecting…" }
        switch voice.floorBadge {
        case .inactive: return "Voice"
        case .open: return "Your turn"
        case .listening: return "Listening"
        case .thinking: return "Thinking"
        case .speaking: return "Speaking"
        }
    }

    private var floorSubtitle: String {
        if !voice.isVoiceActive { return "Attaching the foreground voice…" }
        switch voice.floorBadge {
        case .inactive: return ""
        case .open:
            return voice.inputMode == .pushToTalk ? "Hold Space to talk" : "Speak any time"
        case .listening:
            return voice.inputMode == .pushToTalk ? "Release to send" : "Mic live"
        case .thinking: return "Working on it"
        case .speaking: return "Interrupt to take the floor"
        }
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
}

// MARK: - Task board

/// The quiet edge TaskBoard: running, queued, then completed tasks as hairline rows.
struct TaskBoardColumn: View {
    let entries: [TaskBoardEntry]
    let childCount: Int

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                group("Running", entries.filter { $0.phase == .running }) { _ in
                    AnyView(RunningSpinner())
                }
                group("Queued", entries.filter { $0.phase == .created }) { _ in
                    AnyView(
                        Circle()
                            .strokeBorder(QI.ink4, style: StrokeStyle(lineWidth: 1.5, dash: [2, 2]))
                            .frame(width: 9, height: 9)
                    )
                }
                group("Done", entries.filter { [.completed, .aborted, .failed].contains($0.phase) }) { entry in
                    AnyView(
                        Image(systemName: entry.phase == .completed ? "checkmark" : "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(entry.phase == .completed ? QI.ok : QI.danger)
                            .frame(width: 9, height: 9)
                    )
                }
                if childCount > 0 {
                    HStack(spacing: 6) {
                        Image(systemName: "person.2")
                        Text("\(childCount) live \(childCount == 1 ? "subagent" : "subagents")")
                    }
                    .font(QI.text(11))
                    .foregroundStyle(QI.ink3)
                    .help("Live delegated subagents")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 280)
    }

    @ViewBuilder
    private func group(
        _ title: String,
        _ items: [TaskBoardEntry],
        marker: @escaping (TaskBoardEntry) -> AnyView
    ) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(title)
                        .font(QI.text(11, weight: .semibold))
                        .foregroundStyle(QI.ink2)
                    Spacer()
                    Text("\(items.count)")
                        .font(QI.text(11))
                        .monospacedDigit()
                        .foregroundStyle(QI.ink3)
                }
                .padding(.bottom, 8)
                ForEach(Array(items.enumerated()), id: \.offset) { _, entry in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            marker(entry)
                            Text(entry.title)
                                .font(QI.text(12.5, weight: entry.phase == .running ? .medium : .regular))
                                .foregroundStyle(entry.phase == .running || entry.phase == .created ? QI.ink : QI.ink2)
                                .lineLimit(1)
                        }
                        if !entry.summary.isEmpty {
                            Text(entry.summary)
                                .font(QI.text(11))
                                .foregroundStyle(QI.ink3)
                                .lineLimit(2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 9)
                    .overlay(alignment: .top) { QIHairline() }
                    .help(entry.title)
                }
            }
        }
    }
}

/// A small spinner for running tasks: a hairline ring with one Signal-free arc.
private struct RunningSpinner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { timeline in
            let angle = (timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)) * 360
            ZStack {
                Circle().strokeBorder(QI.ink4, lineWidth: 1.5)
                Circle()
                    .trim(from: 0, to: 0.25)
                    .stroke(QI.ink, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    .rotationEffect(.degrees(reduceMotion ? 0 : angle))
            }
            .frame(width: 9, height: 9)
        }
    }
}

// MARK: - Hold to talk

/// Hold-to-talk control (push-to-talk input mode): mirrors the Spacebar —
/// press and hold with the mouse (or trackpad) to capture, release to send.
/// Also visible as the live state of a Spacebar / ⌥Space hold. Lights up Signal
/// Orange while held.
struct PushToTalkHoldButton: View {
    enum Style {
        /// The tactile 48 pt round button on the Voice Stage dock.
        case stage
        /// The compact capsule in the floating pill.
        case pill
    }

    let voice: VoiceModeController
    var style: Style = .pill
    @State private var mouseHeld = false

    var body: some View {
        let active = voice.isPushToTalkActive
        control(active: active)
            .scaleEffect(active ? 0.94 : 1)
            .animation(QI.press, value: active)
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

    @ViewBuilder
    private func control(active: Bool) -> some View {
        switch style {
        case .stage:
            VStack(spacing: 3) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(active ? Color.white : QI.inkOn)
                    .frame(width: 48, height: 48)
                    .background(active ? QI.signal : QI.ink, in: Circle())
                    .overlay {
                        Circle()
                            .strokeBorder(QI.signal.opacity(active ? 0.55 : 0), lineWidth: 1.5)
                            .padding(-6)
                    }
                    .shadow(color: active ? QI.signal.opacity(0.45) : .black.opacity(0.18), radius: active ? 10 : 6, y: 3)
                Text(active ? "Release to send" : "Hold · Space")
                    .font(QI.text(10))
                    .foregroundStyle(active ? QI.signal : QI.ink3)
            }
        case .pill:
            HStack(spacing: 6) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 11))
                Text(active ? "Release" : "Hold to Talk")
                    .font(QI.text(12, weight: .medium))
            }
            .foregroundStyle(active ? Color.white : QI.inkOn)
            .padding(.leading, 10)
            .padding(.trailing, 13)
            .frame(height: 34)
            .background(active ? QI.signal : QI.ink, in: Capsule())
        }
    }
}
