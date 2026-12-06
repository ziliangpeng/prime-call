import SwiftUI

/// The floating Voice Mode pill (issue #17 part 2): a slim capsule instrument with
/// the live dot-matrix orb, the Floor label, a one-line task summary, and the key
/// voice controls — always visible across Spaces, never stealing focus from the app
/// in front.
struct FloatingPillView: View {
    @Bindable var voice: VoiceModeController
    let model: TextModeViewModel

    var body: some View {
        HStack(spacing: 4) {
            DotMatrixOrb(state: DotMatrixState(voice: voice), diameter: 40)
                .help(voice.floorBadge.label)
            VStack(alignment: .leading, spacing: 1) {
                Text(floorTitle)
                    .font(QI.text(13, weight: .semibold))
                    .tracking(-0.1)
                    .foregroundStyle(isLive ? QI.signal : QI.ink)
                    .lineLimit(1)
                taskSummary
                    .font(QI.text(11))
                    .foregroundStyle(QI.ink3)
                    .lineLimit(1)
                    .monospacedDigit()
            }
            .padding(.leading, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            if voice.inputMode == .pushToTalk {
                PushToTalkHoldButton(voice: voice, style: .pill)
                    .padding(.horizontal, 4)
            }
            pillButton(
                systemImage: voice.isMicMuted ? "mic.slash.fill" : "mic.fill",
                label: voice.isMicMuted ? "Unmute" : "Mute",
                help: voice.isMicMuted ? "Unmute the microphone" : "Mute the microphone",
                tint: voice.isMicMuted ? QI.warn : QI.ink2
            ) {
                voice.setMicMuted(!voice.isMicMuted)
            }
            pillButton(
                systemImage: "hand.raised.fill",
                label: "Interrupt",
                help: "Barge in: stop the agent's speech and take the floor"
            ) {
                Task { await voice.interruptSpeaking() }
            }
            .disabled(voice.activeAgentUtteranceID == nil)
            QIHairline(axis: .vertical)
                .frame(height: 20)
                .padding(.horizontal, 4)
            pillButton(
                systemImage: "arrow.up.left.and.arrow.down.right",
                label: "Return",
                help: "Bring the Prime Call window back to the front"
            ) {
                returnToMainWindow()
            }
            pillButton(
                systemImage: "xmark",
                label: "End Voice",
                help: "Detach voice and return to Text Mode (⌘⇧V). Never aborts the worker.",
                tint: QI.danger
            ) {
                Task { await voice.endVoiceMode() }
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 10)
        .frame(height: 56)
        .frame(maxWidth: 620)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(QI.line2, lineWidth: QI.hairline))
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.14), lineWidth: QI.hairline)
                .padding(QI.hairline)
                .mask(LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .center))
        )
    }

    // MARK: Pieces

    private var isLive: Bool { DotMatrixState(voice: voice).isLive }

    private var floorTitle: String {
        switch voice.floorBadge {
        case .inactive: return "Voice"
        case .open: return "Your turn"
        case .listening: return "Listening"
        case .thinking: return "Thinking"
        case .speaking: return "Speaking"
        }
    }

    private func pillButton(
        systemImage: String,
        label: String,
        help: String,
        tint: Color = QI.ink2,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
        }
        .buttonStyle(QIRoundButtonStyle(kind: .bare, diameter: 34, tint: tint))
        .accessibilityLabel(label)
        .help(help)
    }

    /// Segment/task summary: the running TaskBoard entries plus live children.
    private var taskSummary: Text {
        let running = voice.taskBoardEntries.filter { $0.phase == .running }
        var parts: [String] = []
        if let first = running.first {
            parts.append(running.count > 1 ? "\(running.count) running · \(first.title)" : first.title)
        } else if !voice.taskBoardEntries.isEmpty {
            parts.append("\(voice.taskBoardEntries.count) tracked")
        }
        if !model.activeChildren.isEmpty {
            let n = model.activeChildren.count
            parts.append("\(n) \(n == 1 ? "subagent" : "subagents")")
        }
        if parts.isEmpty, let segment = voice.activeSegmentID {
            parts.append("Segment \(segment.rawValue)")
        }
        if parts.isEmpty {
            parts.append(voice.inputMode == .pushToTalk ? "Hold Space to talk" : "Speak any time")
        }
        return Text(parts.joined(separator: " · "))
    }

    /// Activates Prime Call and brings its main window (not the pill panel) front.
    private func returnToMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows
            .first { !($0 is NSPanel) && $0.canBecomeMain }?
            .makeKeyAndOrderFront(nil)
    }
}
