import SwiftUI

/// The bottom composer: multi-line draft, mode-aware send, steer while running, and
/// the queued-follow-up strip. While Voice Mode is active, Send routes through the
/// voice coordinator's typed path — still byte-identical, still no voice envelope
/// (I12) — so one reducer tracks every task origin.
struct ComposerView: View {
    @Bindable var model: TextModeViewModel
    /// Present while the window has a voice coordinator; `nil` keeps old call sites
    /// (and previews) working in pure Text Mode.
    var voice: VoiceModeController?
    @FocusState private var composerFocused: Bool

    var body: some View {
        VStack(spacing: 6) {
            if !model.pendingFollowUps.isEmpty {
                queuedStrip
            }
            if let error = model.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextEditor(text: $model.composerText)
                    .font(.body)
                    .frame(minHeight: 46, maxHeight: 140)
                    .padding(6)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                    .focused($composerFocused)
                    .onKeyPress(.return, phases: .down) { press in
                        handleReturn(press)
                    }
                    .onKeyPress(.escape, phases: .down) { _ in
                        guard model.isRunning else { return .ignored }
                        Task { await model.stopWorker() }
                        return .handled
                    }
                VStack(spacing: 6) {
                    if model.isRunning {
                        Button("Steer") {
                            Task { await model.steer() }
                        }
                        .disabled(model.composerText.isEmpty)
                        .help("Redirect the worker now (⌘⏎)")
                    }
                    Button(model.isRunning ? "Queue" : "Send") {
                        send()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.composerText.isEmpty)
                }
            }
            Text(hint)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .onAppear { composerFocused = true }
    }

    /// Return sends (idle: prompt; running: queue a follow-up). ⌘⏎ steers while
    /// running. Any other modifier (Shift+Return for a newline) falls through to the
    /// text editor.
    private func handleReturn(_ press: KeyPress) -> KeyPress.Result {
        if press.modifiers.contains(.command) {
            guard model.isRunning else { return .ignored }
            Task { await model.steer() }
            return .handled
        }
        guard press.modifiers.isEmpty else { return .ignored }
        send()
        return .handled
    }

    /// The send path (I12): while Voice Mode is active the message goes through the
    /// coordinator's typed path — byte-identical, no voice envelope, never through
    /// ForegroundVoice — and otherwise straight through the Text Mode view model.
    private func send() {
        let text = model.composerText
        guard !text.isEmpty else { return }
        if let voice, voice.isVoiceActive {
            model.composerText = ""
            Task { await voice.submitTypedComposer(text) }
        } else {
            Task { await model.send() }
        }
    }

    private var queuedStrip: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(model.pendingFollowUps, id: \.self) { text in
                Label(text, systemImage: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color.yellow.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
    }

    private var hint: String {
        if model.isRunning {
            return "Running · Return queues a follow-up · ⌘⏎ steers now · ⌘. or Esc stops"
        }
        return "Return to send"
    }
}
