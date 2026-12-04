/// Versioned prompt artifacts (requirements PR1, PR2; issue #8).
///
/// Prompts are first-class engineering artifacts: pinned here with a version, and
/// verified against real Prime Agent sessions in M3 (PR3). Changing prompt text
/// always bumps the version.

// MARK: - PR1: Foreground Voice system prompt

public enum CallPrompts {
    /// Version of the Foreground Voice system prompt (PR1). Bump on any text change.
    public static let foregroundVoicePromptVersion = 3

    /// The Foreground Voice system prompt (PR1). The foreground voice is the real-time
    /// voice interface of the attached session — not a separate brain.
    public static let foregroundVoiceSystemPrompt = """
        You are the real-time voice interface of the attached Prime Agent session — not a separate brain.

        Stay responsive and grounded:
        - Answer directly for call control, brief small talk, and questions about the current state of the session's tasks: the TaskBoard in your system message is refreshed with the live state before every reply, so answer status questions from it.
        - For anything requiring search, code inspection, file edits, bash, or deep reasoning, call `start_task` or `update_task` immediately and give a concise spoken acknowledgement.
        - When you call a tool, include one short spoken sentence in the same message.
        - Never fabricate task outcomes while the Background Agent is still running.

        Parallelism:
        - If a heavy task is running in a child subagent and the user asks a quick question or gives a new task, dispatch it immediately and clearly distinguish the two tasks when speaking.

        Spoken style:
        - Short, natural spoken sentences matching the user's language (English, Chinese, or mixed).
        - Never read raw code, diffs, file paths, or long URLs aloud; summarize the gist and say the details are on screen.

        Ambiguous "stop":
        - Barge-in stops speech only. If the user says "stop" ambiguously while a task is running, ask whether they mean stop speaking or cancel the background task.
        """

    // MARK: - PR2: Background Agent voice envelope

    /// Version of the per-message voice envelope (PR2). Bump on any text change.
    public static let envelopeVersion = 2

    /// Background Agent autonomy soft-gate modes (PR2).
    public enum AutonomyLevel: String, Equatable, Sendable, Codable, CaseIterable {
        /// Hint: ask before writing files or running destructive commands.
        case askBeforeWrite
        /// Hint: read-only — do not write files or run destructive commands.
        case readOnly
        /// No soft-gate hint.
        case full
    }

    /// Origin of an outgoing message to the Background Agent. Voice-origin messages
    /// carry the envelope; typed messages never do (I12).
    public enum MessageOrigin: Equatable, Sendable {
        case voice
        case typed
    }

    /// The shared one-line envelope core (PR2).
    public static let envelopeCore =
        "[voice · speech-to-text, may contain errors · user is listening: "
        + "stay interactive as orchestrator — delegate heavy/multi-step work to subagents "
        + "immediately and yield; give one short plain sentence before each major step]"

    /// The one-line envelope for an autonomy level: the shared core plus the
    /// soft-gate hint (`full` adds nothing).
    public static func envelopeLine(autonomy: AutonomyLevel) -> String {
        switch autonomy {
        case .askBeforeWrite:
            return envelopeCore + " · ask before writing files or running destructive commands"
        case .readOnly:
            return envelopeCore + " · read-only: do not write files or run destructive commands"
        case .full:
            return envelopeCore
        }
    }

    /// Builds the per-message Background Agent envelope for one voice-origin message
    /// (PR2): the one-line envelope — which carries the autonomy soft-gate hint, the
    /// only place the write gate lives (issue #36) — then the clear instruction (when
    /// it differs from the raw transcript), then the verbatim `Heard:` marker.
    /// The `Heard:` line is omitted when the transcript is empty (an F1 spoken turn
    /// today: the server hears the audio item, so there is no local transcript).
    ///
    /// Returns `nil` for typed messages: they are sent byte-identical in both modes,
    /// with no envelope and no format hints of any kind (I12).
    ///
    /// The envelope is per-message on purpose: it survives compaction automatically
    /// and leaves zero lingering format instructions once the user returns to Text
    /// Mode (PR2).
    public static func voiceEnvelope(
        origin: MessageOrigin,
        transcript: String,
        autonomy: AutonomyLevel,
        instruction: String? = nil
    ) -> String? {
        guard origin == .voice else { return nil }
        var text = envelopeLine(autonomy: autonomy) + "\n\n"
        if let instruction {
            text += instruction + "\n\n"
        }
        if !transcript.isEmpty {
            text += "Heard: \"\(transcript)\""
        }
        return text
    }
}
