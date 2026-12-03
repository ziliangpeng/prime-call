import SwiftUI

/// The bottom composer: multi-line draft, mode-aware send, steer while running, and
/// the queued-follow-up strip.
struct ComposerView: View {
    @Bindable var model: TextModeViewModel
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
                        Task { await model.send() }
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
        Task { await model.send() }
        return .handled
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
