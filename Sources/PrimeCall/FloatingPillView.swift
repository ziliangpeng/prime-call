import SwiftUI

/// The floating Voice Mode pill (issue #17 part 2): the live floor state, the
/// active segment and task summary, and the key voice controls — always visible
/// across Spaces, never stealing focus from the app in front.
struct FloatingPillView: View {
    @Bindable var voice: VoiceModeController
    let model: TextModeViewModel

    var body: some View {
        HStack(spacing: 10) {
            FloorOrb(badge: voice.floorBadge, entering: false)
            Text(voice.floorBadge.label)
                .font(.headline)
            if let segment = voice.activeSegmentID {
                Label("Segment \(segment.rawValue)", systemImage: "waveform")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            taskSummary
            Spacer(minLength: 12)
            if voice.inputMode == .pushToTalk {
                PushToTalkHoldButton(voice: voice)
            }
            Button {
                voice.setMicMuted(!voice.isMicMuted)
            } label: {
                Image(systemName: voice.isMicMuted ? "mic.slash.fill" : "mic.fill")
            }
            .buttonStyle(.borderless)
            .help(voice.isMicMuted ? "Unmute the microphone" : "Mute the microphone")
            Button("Interrupt") {
                Task { await voice.interruptSpeaking() }
            }
            .disabled(voice.activeAgentUtteranceID == nil)
            .help("Barge in: stop the agent's speech and take the floor")
            Button("Return") {
                returnToMainWindow()
            }
            .help("Bring the Prime Call window back to the front")
            Button("End Voice") {
                Task { await voice.endVoiceMode() }
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .help("Detach voice and return to Text Mode (⌘⇧V). Never aborts the worker.")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(
            Capsule().strokeBorder(Color.primary.opacity(0.15), lineWidth: 1)
        )
        .frame(maxWidth: 620)
    }

    // MARK: Rows

    /// Segment/task summary: the running TaskBoard entries plus live children.
    @ViewBuilder
    private var taskSummary: some View {
        let running = voice.taskBoardEntries.filter { $0.phase == .running }
        if let first = running.first {
            HStack(spacing: 6) {
                if running.count > 1 {
                    Text("\(running.count) tasks")
                }
                Text(first.title)
                    .lineLimit(1)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: 180, alignment: .leading)
            .help(running.map(\.title).joined(separator: "\\n"))
        } else if !voice.taskBoardEntries.isEmpty {
            Text("\(voice.taskBoardEntries.count) tracked")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if !model.activeChildren.isEmpty {
            Label("\(model.activeChildren.count)", systemImage: "person.2")
                .font(.caption)
                .foregroundStyle(.secondary)
                .help("Live delegated subagents")
        }
    }

    /// Activates Prime Call and brings its main window (not the pill panel) front.
    private func returnToMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows
            .first { !($0 is NSPanel) && $0.canBecomeMain }?
            .makeKeyAndOrderFront(nil)
    }
}
