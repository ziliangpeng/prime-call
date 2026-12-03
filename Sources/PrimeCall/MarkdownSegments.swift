import Foundation

/// Splits one message's Markdown text into prose and fenced code-block segments
/// (issue #12).
///
/// With zero third-party dependencies, Markdown rendering is native
/// `AttributedString` inline Markdown for prose plus manual fence handling for code
/// blocks (inline-only rendering leaves fenced blocks as literal backticks).
public enum MarkdownSegments {
    public enum Segment: Equatable, Sendable {
        case prose(String)
        case code(language: String?, text: String)
    }

    public static func split(_ text: String) -> [Segment] {
        var segments: [Segment] = []
        var proseLines: [String] = []
        var codeLines: [String] = []
        var codeLanguage: String?
        var inCode = false

        func flushProse() {
            guard !proseLines.isEmpty else { return }
            let prose = proseLines.joined(separator: "\n")
            if !prose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                segments.append(.prose(prose))
            }
            proseLines = []
        }

        func flushCode() {
            segments.append(.code(language: codeLanguage, text: codeLines.joined(separator: "\n")))
            codeLines = []
            codeLanguage = nil
        }

        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if inCode {
                if isFence(line) {
                    flushCode()
                    inCode = false
                } else {
                    codeLines.append(line)
                }
            } else if isFence(line) {
                flushProse()
                inCode = true
                codeLanguage = fenceLanguage(line)
            } else {
                proseLines.append(line)
            }
        }
        if inCode {
            // Unterminated fence: render the remainder as a code block.
            flushCode()
        } else {
            flushProse()
        }
        return segments
    }

    private static func isFence(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces).hasPrefix("```")
    }

    private static func fenceLanguage(_ line: String) -> String? {
        let language = line.trimmingCharacters(in: .whitespaces)
            .dropFirst("```".count)
            .trimmingCharacters(in: .whitespaces)
        return language.isEmpty ? nil : language
    }
}
