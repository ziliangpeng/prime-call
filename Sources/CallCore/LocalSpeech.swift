import Foundation

/// Local spoken-text decisions that need no model call (issue #35): the canned
/// acknowledgement for a tool-dispatch turn and the digester skip rules. Pure
/// string policy over values that already exist in the state — no clocks, no
/// I/O — so providers and the coordinator share one implementation.

// MARK: - Canned acknowledgement

/// The spoken acknowledgement for a tool-call turn when the model reply carried
/// no content of its own (issue #35: no chat round 2). Zero LLM calls: the text
/// is fixed, in the transcript's language — CJK ideographs pick the Chinese
/// line, everything else the English one.
public enum LocalSpokenText {
    /// The English canned acknowledgement.
    public static let english = "On it."
    /// The Chinese canned acknowledgement.
    public static let chinese = "好的，马上处理。"

    /// The canned acknowledgement for one transcript: simple CJK detection —
    /// any CJK ideograph in the transcript means Chinese, else English.
    public static func acknowledgement(forTranscript transcript: String) -> String {
        containsCJKIdeograph(transcript) ? chinese : english
    }

    /// True when the text contains at least one CJK ideograph (the CJK Unified
    /// Ideographs blocks and their compatibility supplement).
    public static func containsCJKIdeograph(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value)
                || (0x20000...0x2A6DF).contains(scalar.value)
        }
    }

    private static let sentenceSeparators: Set<Character> = [
        "。", "！", "？", "!", "?", ".", "\n", "\r",
    ]

    /// True when a final's text is already short plain prose that can be
    /// spoken verbatim (issue #35 digester skip): at most two sentences, no
    /// code fence, and no path or URL anywhere. Anything else — code, diffs,
    /// long prose — still goes through the digester.
    public static func isShortPlainProse(_ text: String) -> Bool {
        if text.contains("```") { return false }
        for token in text.split(whereSeparator: { $0.isWhitespace }) {
            if token.contains("://") { return false }
            if token.hasPrefix("/") || token.hasPrefix("~/") { return false }
            if token.contains("/") || token.contains("\\") { return false }
        }
        let sentences = text
            .split(whereSeparator: { sentenceSeparators.contains($0) })
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return sentences.count <= 2
    }
}

// MARK: - Canned announcements

extension Announcement {
    /// True when this announcement's text was generated locally (a liveness
    /// beat or the fixed connection-loss line), never by the worker model —
    /// digesting it through an LLM would be pure latency with nothing to
    /// compress (issue #35).
    public var isCannedText: Bool {
        if kind == .liveness { return true }
        if kind == .error, text.hasPrefix(WorkerDistiller.connectionLossText) { return true }
        return false
    }
}
