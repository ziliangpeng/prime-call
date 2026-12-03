import CallCore
import Foundation

/// Foreground-side speech digesting over an out-of-band HTTP Chat Completions
/// call (requirements A3, M3; issue #13).
///
/// The Background Agent never receives `SPOKEN:`/`QUESTION:` format rules — that
/// is the whole point of the digester (A3): speech text for worker output is
/// generated on the foreground side, in a request that shares nothing with the
/// worker conversation or the foreground voice conversation. Every call is a
/// fresh single-shot exchange (system + user message, no tools, `tool_choice:
/// "none"`); the digester keeps no state between calls.
///
/// Any failure — transport error, HTTP 429/500, malformed JSON, empty reply —
/// degrades to the shared local fallback digest instead of throwing, so worker
/// output is never silently dropped.

// MARK: - Shared digest support

/// Support shared by every foreground digester (the F1 realtime digester and the
/// HTTP digester here) so their board rendering and local fallback never drift.
enum ForegroundSpeechDigest {
    /// Renders the catch-up board as context text (A2).
    static func boardText(_ board: TaskBoard) -> String {
        guard !board.entries.isEmpty else { return "Task board: no tasks." }
        let lines = board.entries.map { entry in
            "- \(entry.title) [\(entry.phase.rawValue)]: \(entry.summary)"
        }
        return "Task board — current state of the attached session's tasks:\n" + lines.joined(separator: "\n")
    }

    /// The user message for one digest request: board context plus the assistant
    /// message to speak.
    static func digestInput(message: TranscriptMessage, board: TaskBoard) -> String {
        boardText(board) + "\n\nAssistant message to speak:\n" + message.text
    }

    /// Local fallback digest when no endpoint is usable: the first sentences of
    /// the message, trimmed to a spoken length.
    static func fallback(for message: TranscriptMessage) -> String {
        let sentences = message.text
            .components(separatedBy: CharacterSet(charactersIn: ".!?。！？\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var text = sentences.prefix(2).joined(separator: ". ")
        if !text.isEmpty && !".!?。！？".unicodeScalars.contains(where: { text.hasSuffix(String($0)) }) {
            text += "."
        }
        return String(text.prefix(240))
    }
}

// MARK: - Digester

public actor HTTPForegroundDigester: DigesterProtocol {
    /// Digest instructions (issue #13): 1–3 crisp spoken sentences, in the
    /// message's own language, never reading code/diffs/paths/URLs aloud. The
    /// wording deliberately contains no spoken-format markers: nothing in a
    /// digest request may look like worker output formatting.
    public static let defaultInstructions = """
        You write the spoken text for the voice interface of an assistant session. Turn the assistant message below into one to three short, natural spoken sentences in the message's own language. Never read code, diffs, stack traces, file paths, or URLs aloud; give the gist and say the details are on screen. Return only the plain words to speak — no markers, labels, or formatting of any kind.
        """

    private let endpoint: HTTPChatEndpoint
    private let instructions: String
    private let transport: HTTPTransport

    /// Creates the digester. All endpoint, model, and key values are
    /// user-supplied; tests inject a scripted `HTTPTransport` here.
    public init(
        endpoint: HTTPChatEndpoint,
        instructions: String = HTTPForegroundDigester.defaultInstructions,
        transport: HTTPTransport = URLSessionHTTPTransport()
    ) {
        self.endpoint = endpoint
        self.instructions = instructions
        self.transport = transport
    }

    /// Returns the spoken text for one worker transcript message, grounded in
    /// the current TaskBoard. Runs one out-of-band Chat Completions exchange
    /// (tools disabled, `tool_choice: "none"`, zero shared context) and falls
    /// back to the local digest on any failure.
    public func speechText(for message: TranscriptMessage, board: TaskBoard) async -> String {
        let request = ChatCompletions.request(
            endpoint: endpoint,
            messages: [
                .object(["role": .string("system"), "content": .string(instructions)]),
                .object([
                    "role": .string("user"),
                    "content": .string(ForegroundSpeechDigest.digestInput(message: message, board: board)),
                ]),
            ],
            tools: nil,
            toolChoiceNone: true
        )
        do {
            let response = try await transport.send(request)
            let reply = try ChatCompletions.parse(response)
            let content = reply.content?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !content.isEmpty else {
                return ForegroundSpeechDigest.fallback(for: message)
            }
            return Self.strippedOfSpokenMarkers(content)
        } catch {
            return ForegroundSpeechDigest.fallback(for: message)
        }
    }

    /// Strips a leading spoken-format marker in the unlikely case a model adds
    /// one anyway, so spoken text never carries digest artifacts.
    private static func strippedOfSpokenMarkers(_ text: String) -> String {
        var trimmed = text
        for marker in ["SPOKEN:", "QUESTION:"] where trimmed.hasPrefix(marker) {
            trimmed.removeFirst(marker.count)
            trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }
}
