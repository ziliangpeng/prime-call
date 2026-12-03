import SwiftUI

import CallCore

/// The scrollable session transcript: chat messages (Markdown for assistant output,
/// verbatim for user input), collapsed tool-activity rows, voice timeline badges
/// (issue #17) when speech marks are present, auto-following the latest content.
struct TranscriptView: View {
    let model: TextModeViewModel
    /// Voice timeline marks projected from the voice sidecar; rendered as badges
    /// while present (empty in Text Mode or before any voice activity).
    var speechMarks: [TimelineSpeechMark] = []

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if !speechMarks.isEmpty {
                    SpeechMarkStrip(marks: speechMarks)
                        .padding(.bottom, 4)
                }
                if model.transcript.isEmpty && speechMarks.isEmpty {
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

/// The voice timeline strip (issue #17 part 2): the speech marks projected from the
/// voice sidecar, as compact badges above the transcript.
struct SpeechMarkStrip: View {
    let marks: [TimelineSpeechMark]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Image(systemName: "waveform.badge.mic")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Voice timeline (segments, speech, voice-only content)")
                ForEach(marks) { mark in
                    SpeechMarkBadge(mark: mark)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
    }
}

/// One timeline badge: a segment boundary, a user utterance, or voice-only content.
struct SpeechMarkBadge: View {
    let mark: TimelineSpeechMark

    var body: some View {
        Label(labelText, systemImage: iconName)
            .font(.caption2)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.14), in: Capsule())
            .foregroundStyle(tint)
            .help(helpText)
    }

    private var labelText: String {
        switch mark.kind {
        case .segmentStart(let reason):
            return "Segment start · \(reason.rawValue)"
        case .segmentEnd(let reason):
            return "Segment end · \(reason.rawValue)"
        case .userUtterance(let transcript, let disposition):
            return "\"\(transcript)\" · \(Self.dispositionLabel(disposition))"
        case .voiceOnlyMessage(let kind, let text):
            return "\(kind.rawValue) · \(text)"
        }
    }

    private var iconName: String {
        switch mark.kind {
        case .segmentStart: return "arrow.right.circle"
        case .segmentEnd: return "stop.circle"
        case .userUtterance: return "person.wave.2"
        case .voiceOnlyMessage: return "speaker.wave.2"
        }
    }

    private var tint: Color {
        switch mark.kind {
        case .segmentStart: return .green
        case .segmentEnd: return .gray
        case .userUtterance: return .accentColor
        case .voiceOnlyMessage: return .purple
        }
    }

    private var helpText: String {
        switch mark.kind {
        case .segmentStart(let reason):
            return "Voice segment started (\(reason.rawValue))"
        case .segmentEnd(let reason):
            return "Voice segment ended (\(reason.rawValue))"
        case .userUtterance(let transcript, let disposition):
            return "You said: \(transcript) — \(Self.dispositionLabel(disposition))"
        case .voiceOnlyMessage(let kind, let text):
            return "Voice-only \(kind.rawValue): \(text)"
        }
    }

    private static func dispositionLabel(_ disposition: UtteranceDisposition) -> String {
        switch disposition {
        case .dispatched: return "dispatched"
        case .foregroundAnswered: return "answered"
        case .composerDraft: return "to composer"
        }
    }
}
