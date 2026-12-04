import Testing
@testable import CallCore

/// Local spoken-text policy (issue #35): the canned acknowledgement language
/// and the digester skip rules — pure string policy, no LLM anywhere.

@Test func acknowledgementFollowsTheTranscriptLanguage() {
    // English transcripts get the English line.
    #expect(LocalSpokenText.acknowledgement(forTranscript: "Please build the demo page.") == LocalSpokenText.english)
    #expect(LocalSpokenText.acknowledgement(forTranscript: "") == LocalSpokenText.english)
    // CJK ideographs (simplified, traditional, extension) pick the Chinese
    // line — even mixed with English words.
    #expect(LocalSpokenText.acknowledgement(forTranscript: "帮我重构这个模块") == LocalSpokenText.chinese)
    #expect(LocalSpokenText.acknowledgement(forTranscript: "重構 API 的 module") == LocalSpokenText.chinese)
    #expect(LocalSpokenText.acknowledgement(forTranscript: "𠀀") == LocalSpokenText.chinese)
    // Other scripts (kana, hangul, cyrillic) are not CJK ideographs: the
    // simple detection falls back to English.
    #expect(LocalSpokenText.acknowledgement(forTranscript: "こんにちは") == LocalSpokenText.english)
    #expect(LocalSpokenText.acknowledgement(forTranscript: "안녕하세요") == LocalSpokenText.english)
    #expect(LocalSpokenText.acknowledgement(forTranscript: "привет") == LocalSpokenText.english)
    #expect(LocalSpokenText.english != LocalSpokenText.chinese)
}

@Test func shortPlainProseIsSpokenVerbatim() {
    // Up to two plain sentences pass.
    #expect(LocalSpokenText.isShortPlainProse("Done."))
    #expect(LocalSpokenText.isShortPlainProse("Summary: two fixes shipped today."))
    #expect(LocalSpokenText.isShortPlainProse("One sentence. Another one."))
    #expect(LocalSpokenText.isShortPlainProse("第一句。第二句！"))
    #expect(LocalSpokenText.isShortPlainProse("A question? Yes."))

    // Three sentences or more do not.
    #expect(!LocalSpokenText.isShortPlainProse("One. Two. Three."))
    #expect(!LocalSpokenText.isShortPlainProse(
        "This is a much longer explanation that keeps going. "
            + "It has a second sentence. And a third one for good measure."
    ))

    // Code fences never pass.
    #expect(!LocalSpokenText.isShortPlainProse("Done.\n```\nlet x = 1\n```"))

    // Paths and URLs never pass.
    #expect(!LocalSpokenText.isShortPlainProse("Fixed the bug in Sources/App.swift."))
    #expect(!LocalSpokenText.isShortPlainProse("See https://example.com/fix for details."))
    #expect(!LocalSpokenText.isShortPlainProse("Applied ~/patches/fix.diff."))
    #expect(!LocalSpokenText.isShortPlainProse("Ran /usr/bin/env checks."))
}

@Test func cannedAnnouncementsAreRecognized() {
    func announcement(kind: UtteranceKind, text: String) -> Announcement {
        Announcement(
            id: UtteranceID("utt-1"),
            kind: kind,
            text: text,
            asOfSeq: 1,
            createdAt: Timestamp.zero
        )
    }

    // Liveness beats are always locally generated.
    #expect(announcement(kind: .liveness, text: "Still working on your request.").isCannedText)
    #expect(announcement(kind: .liveness, text: "The worker appears stalled; recovering.").isCannedText)
    // The fixed connection-loss line (with or without a reason).
    #expect(announcement(kind: .error, text: "Lost connection to the worker.").isCannedText)
    #expect(announcement(kind: .error, text: "Lost connection to the worker: daemon stopped.").isCannedText)
    #expect(announcement(kind: .error, text: WorkerDistiller.connectionLossText + ".").isCannedText)

    // Worker-generated text is not canned.
    #expect(!announcement(kind: .final, text: "All tests passed.").isCannedText)
    #expect(!announcement(kind: .error, text: "The deploy failed with exit code 1.").isCannedText)
    #expect(!announcement(kind: .milestone, text: "Still compiling the module.").isCannedText)
}
