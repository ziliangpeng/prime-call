import SwiftUI

import CallCore

/// The scrollable session transcript: chat messages (Markdown for assistant output,
/// verbatim for user input) and collapsed tool-activity rows, auto-following the
/// latest content.
struct TranscriptView: View {
    let model: TextModeViewModel

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if model.transcript.isEmpty {
                    ContentUnavailableView(
                        "No messages",
                        systemImage: "text.bubble",
                        description: Text("Send a prompt below to start the session.")
                    )
                    .padding(.top, 60)
                } else {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(model.rows) { row in
                            TranscriptRowView(row: row)
                                .id(row.id)
                        }
                    }
                    .padding(12)
                }
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: model.rows.count) { _, _ in
                guard let last = model.rows.last else { return }
                withAnimation(.easeOut(duration: 0.15)) {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            }
        }
    }
}

/// One transcript row: a chat bubble or a collapsed tool-activity row.
struct TranscriptRowView: View {
    let row: TranscriptRow

    var body: some View {
        switch row.kind {
        case .chat(let message):
            ChatMessageView(message: message, isStreaming: row.isStreaming)
        case .toolActivity(let message):
            ToolActivityRow(message: message)
        }
    }
}

/// User messages render verbatim; assistant messages render Markdown (inline styles
/// for prose, monospaced blocks for fenced code).
struct ChatMessageView: View {
    let message: TranscriptMessage
    let isStreaming: Bool

    var body: some View {
        VStack(alignment: alignment, spacing: 4) {
            Text(message.role == .user ? "You" : "Agent")
                .font(.caption)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                if message.role == .user {
                    Text(message.text)
                        .textSelection(.enabled)
                } else {
                    ForEach(Array(MarkdownSegments.split(message.text).enumerated()), id: \.offset) { _, segment in
                        segmentView(segment)
                    }
                    .textSelection(.enabled)
                }
                if isStreaming {
                    ProgressView()
                        .controlSize(.mini)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                message.role == .user ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.05),
                in: RoundedRectangle(cornerRadius: 10)
            )
        }
        .frame(maxWidth: .infinity, alignment: frameAlignment)
    }

    private var alignment: HorizontalAlignment {
        message.role == .user ? .trailing : .leading
    }

    private var frameAlignment: Alignment {
        message.role == .user ? .trailing : .leading
    }

    @ViewBuilder
    private func segmentView(_ segment: MarkdownSegments.Segment) -> some View {
        switch segment {
        case .prose(let text):
            Text(Self.markdown(text))
        case .code(let language, let text):
            VStack(alignment: .leading, spacing: 2) {
                if let language {
                    Text(language)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(text)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            .padding(8)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    /// Inline Markdown (bold, links, inline code); unparseable text falls back to
    /// plain so a malformed message still shows.
    private static func markdown(_ text: String) -> AttributedString {
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .inlineOnlyPreservingWhitespace
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

/// A tool result, collapsed to its first line until expanded.
struct ToolActivityRow: View {
    let message: TranscriptMessage
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            Text(message.text)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label(firstLine, systemImage: "wrench.and.screwdriver")
                .font(.callout)
                .lineLimit(1)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private var firstLine: String {
        message.text.split(separator: "\n").first.map(String.init) ?? "Tool activity"
    }
}
