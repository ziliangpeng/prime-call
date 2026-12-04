import Testing
@testable import CallCore

// MARK: - PR1: Foreground Voice system prompt

@Test func systemPromptVersionIsPinned() {
    #expect(CallPrompts.foregroundVoicePromptVersion == 3)
    #expect(!CallPrompts.foregroundVoiceSystemPrompt.isEmpty)
}

@Test func systemPromptCoversPR1Responsibilities() {
    let prompt = CallPrompts.foregroundVoiceSystemPrompt
    // Role: voice interface, not a separate brain.
    #expect(prompt.contains("not a separate brain"))
    // Stay responsive & grounded: dispatch via tools, never fabricate.
    #expect(prompt.contains("start_task"))
    #expect(prompt.contains("update_task"))
    #expect(prompt.contains("Never fabricate task outcomes"))
    // Parallelism awareness.
    #expect(prompt.contains("child subagent"))
    // Spoken style: no raw code aloud, bilingual.
    #expect(prompt.contains("matching the user's language"))
    #expect(prompt.contains("Never read raw code"))
    // Tool messages carry their own spoken sentence (issue #35: no chat
    // round 2 — the acknowledgement must come from the tool message itself).
    #expect(prompt.contains("When you call a tool, include one short spoken sentence in the same message"))
    // Ambiguous stop.
    #expect(prompt.contains("Barge-in stops speech only"))
    // Status is answered from the live board in the system message (issue
    // #36: no status tool).
    #expect(prompt.contains("refreshed with the live state"))
    #expect(!prompt.contains("get_status"))
    #expect(!prompt.contains("ask_about_result"))
}

// MARK: - PR2: Background Agent voice envelope

@Test func envelopeVersionIsPinned() {
    #expect(CallPrompts.envelopeVersion == 2)
}

@Test func typedMessagesNeverReceiveAnEnvelope() {
    // I12: composer messages are sent byte-identical in both modes — no envelope
    // for any autonomy level.
    for autonomy in CallPrompts.AutonomyLevel.allCases {
        #expect(
            CallPrompts.voiceEnvelope(
                origin: .typed,
                transcript: "Hello from a fake session.",
                autonomy: autonomy
            ) == nil
        )
    }
}

@Test func voiceEnvelopeContainsCoreAndHeardMarker() throws {
    let envelope = try #require(CallPrompts.voiceEnvelope(
        origin: .voice,
        transcript: "Start a build please",
        autonomy: .full
    ))
    #expect(envelope.contains(CallPrompts.envelopeCore))
    #expect(envelope.contains("Heard: \"Start a build please\""))
    // The envelope line comes first, the Heard marker last.
    #expect(envelope.hasPrefix(CallPrompts.envelopeCore))
    #expect(envelope.hasSuffix("Heard: \"Start a build please\""))
}

@Test func askBeforeWriteAddsSoftGateHint() throws {
    let envelope = try #require(CallPrompts.voiceEnvelope(
        origin: .voice,
        transcript: "Refactor the module",
        autonomy: .askBeforeWrite
    ))
    #expect(envelope.contains("ask before writing files or running destructive commands"))
}

@Test func readOnlyAddsSoftGateHint() throws {
    let envelope = try #require(CallPrompts.voiceEnvelope(
        origin: .voice,
        transcript: "What does this file do",
        autonomy: .readOnly
    ))
    #expect(envelope.contains("read-only: do not write files or run destructive commands"))
}

@Test func fullAutonomyHasNoSoftGateHint() throws {
    let line = CallPrompts.envelopeLine(autonomy: .full)
    #expect(line == CallPrompts.envelopeCore)
    #expect(!line.contains("ask before"))
    #expect(!line.contains("read-only"))
}

@Test func envelopeWithSeparateInstructionIncludesIt() throws {
    let envelope = try #require(CallPrompts.voiceEnvelope(
        origin: .voice,
        transcript: "fix the, uh, tests maybe",
        autonomy: .askBeforeWrite,
        instruction: "Fix the failing tests in the core module."
    ))
    #expect(envelope.contains("Fix the failing tests in the core module."))
    // The verbatim transcript is still quoted, errors and all (PR2).
    #expect(envelope.contains("Heard: \"fix the, uh, tests maybe\""))
}

@Test func emptyTranscriptOmitsTheHeardMarker() throws {
    // F1 spoken turns today: no local transcript, so no Heard line (issue #36).
    let envelope = try #require(CallPrompts.voiceEnvelope(
        origin: .voice,
        transcript: "",
        autonomy: .askBeforeWrite,
        instruction: "Compile the weekly report."
    ))
    #expect(!envelope.contains("Heard:"))
    #expect(envelope == CallPrompts.envelopeLine(autonomy: .askBeforeWrite)
        + "\n\n" + "Compile the weekly report." + "\n\n")
}

@Test func envelopeCoreIsOneLine() {
    #expect(!CallPrompts.envelopeCore.contains("\n"))
    #expect(CallPrompts.envelopeCore.hasPrefix("[voice"))
    #expect(CallPrompts.envelopeCore.hasSuffix("]"))
}

@Test func autonomyLevelRoundTripsThroughRawValue() {
    #expect(CallPrompts.AutonomyLevel(rawValue: "askBeforeWrite") == .askBeforeWrite)
    #expect(CallPrompts.AutonomyLevel(rawValue: "readOnly") == .readOnly)
    #expect(CallPrompts.AutonomyLevel(rawValue: "full") == .full)
    #expect(CallPrompts.AutonomyLevel.allCases.count == 3)
}
