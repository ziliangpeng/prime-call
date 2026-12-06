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
        VStack(spacing: 8) {
            if !model.pendingFollowUps.isEmpty {
                queuedStrip
            }
            if let error = model.lastError {
                Text(error)
                    .font(QI.text(12))
                    .foregroundStyle(QI.danger)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            VStack(spacing: 6) {
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $model.composerText)
                        .font(QI.text(13.5))
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 40, maxHeight: 140)
                        .focused($composerFocused)
                        .onKeyPress(.return, phases: .down) { press in
                            handleReturn(press)
                        }
                        .onKeyPress(.escape, phases: .down) { _ in
                            guard model.isRunning else { return .ignored }
                            Task { await model.stopWorker() }
                            return .handled
                        }
                    if model.composerText.isEmpty {
                        Text("Message the agent…")
                            .font(QI.text(13.5))
                            .foregroundStyle(QI.ink3)
                            .padding(.leading, 5)
                            .padding(.top, 0)
                            .allowsHitTesting(false)
                    }
                }
                HStack(spacing: 10) {
                    Text(hint)
                        .font(QI.text(11))
                        .foregroundStyle(QI.ink3)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if model.isRunning {
                        Button("Steer") {
                            Task { await model.steer() }
                        }
                        .buttonStyle(QILinkButtonStyle(tint: QI.ink2))
                        .disabled(model.composerText.isEmpty)
                        .help("Redirect the worker now (⌘⏎)")
                    }
                    Button {
                        send()
                    } label: {
                        Image(systemName: model.isRunning ? "text.append" : "arrow.up")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(QI.inkOn)
                            .frame(width: 28, height: 28)
                            .background(QI.ink, in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .disabled(model.composerText.isEmpty)
                    .opacity(model.composerText.isEmpty ? 0.3 : 1)
                    .accessibilityLabel(model.isRunning ? "Queue" : "Send")
                    .help(model.isRunning ? "Queue as a follow-up (Return)" : "Send (Return)")
                }
            }
            .padding(.leading, 16)
            .padding(.trailing, 12)
            .padding(.vertical, 10)
            .background(QI.window, in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(composerFocused ? QI.line2.opacity(1.6) : QI.line2, lineWidth: QI.hairline)
            )
            .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
        }
        .frame(maxWidth: QI.readingColumn)
        .padding(.horizontal, 32)
        .padding(.top, 12)
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity)
        .background(QI.window)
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
        VStack(alignment: .leading, spacing: 3) {
            ForEach(model.pendingFollowUps, id: \.self) { text in
                Label(text, systemImage: "clock.arrow.circlepath")
                    .font(QI.text(12))
                    .foregroundStyle(QI.ink2)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(QI.fill, in: RoundedRectangle(cornerRadius: 9))
    }

    private var hint: String {
        if model.isRunning {
            return "⏎ queue · ⌘⏎ steer · ⌘. stop"
        }
        return "⏎ send · ⇧⏎ newline"
    }
}
