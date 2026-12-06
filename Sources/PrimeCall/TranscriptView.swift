import SwiftUI

import CallCore

/// The scrollable session transcript: an editorial reading column. User input is a
/// quiet graphite bubble, assistant output is open text (Markdown for prose,
/// monospaced blocks for code), tool results are collapsed mono rows, and voice
/// speech marks sit above as a quiet timeline (issue #17). Auto-follows the latest
/// content.
struct TranscriptView: View {
    let model: TextModeViewModel
    /// Voice timeline marks projected from the voice sidecar; rendered as quiet
    /// marks while present (empty in Text Mode or before any voice activity).
    var speechMarks: [TimelineSpeechMark] = []

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    if !speechMarks.isEmpty {
                        SpeechMarkStrip(marks: speechMarks)
                            .padding(.bottom, 12)
                    }
                    if model.transcript.isEmpty && speechMarks.isEmpty {
                        VStack(spacing: 6) {
                            Text("No messages yet")
                                .font(QI.display(17))
                                .foregroundStyle(QI.ink2)
                            Text("Send a prompt below to start the session.")
                                .font(QI.text(13))
                                .foregroundStyle(QI.ink3)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 90)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 22) {
                            ForEach(model.rows) { row in
                                TranscriptRowView(row: row)
                                    .id(row.id)
                            }
                        }
                    }
                }
                .frame(maxWidth: QI.readingColumn)
                .padding(.horizontal, 32)
                .padding(.top, 30)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: model.rows.count) { _, _ in
                guard let last = model.rows.last else { return }
                withAnimation(.easeOut(duration: 0.15)) {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            }
        }
        .background(QI.window)
    }
}

/// One transcript row: a chat message or a collapsed tool-activity row.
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

/// User messages render verbatim in a graphite bubble; assistant messages render
/// Markdown as open text (inline styles for prose, monospaced blocks for fenced code).
struct ChatMessageView: View {
    let message: TranscriptMessage
    let isStreaming: Bool

    var body: some View {
        if message.role == .user {
            userBody
        } else {
            assistantBody
        }
    }

    private var userBody: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 80)
            Text(message.text)
                .font(QI.text(13.5))
                .foregroundStyle(QI.inkOn)
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(
                    UnevenRoundedRectangle(
                        topLeadingRadius: 16,
                        bottomLeadingRadius: 16,
                        bottomTrailingRadius: 4,
                        topTrailingRadius: 16,
                        style: .continuous
                    )
                    .fill(QI.ink)
                )
        }
        .accessibilityLabel("You: \(message.text)")
    }

    private var assistantBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Agent")
                .font(QI.text(11))
                .foregroundStyle(QI.ink3)
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(MarkdownSegments.split(message.text).enumerated()), id: \.offset) { _, segment in
                    segmentView(segment)
                }
                .textSelection(.enabled)
                if isStreaming {
                    ProgressView()
                        .controlSize(.mini)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func segmentView(_ segment: MarkdownSegments.Segment) -> some View {
        switch segment {
        case .prose(let text):
            Text(Self.markdown(text))
                .font(QI.text(13.5))
                .lineSpacing(4)
                .foregroundStyle(QI.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .code(let language, let text):
            VStack(alignment: .leading, spacing: 6) {
                if let language {
                    Text(language)
                        .font(QI.mono(10))
                        .foregroundStyle(QI.ink3)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(text)
                        .font(QI.mono(12))
                        .lineSpacing(3)
                        .foregroundStyle(QI.ink)
                        .textSelection(.enabled)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(QI.code, in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(QI.line, lineWidth: QI.hairline)
            )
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
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(QI.ease) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .foregroundStyle(QI.ink3)
                        .frame(width: 10)
                    Image(systemName: "wrench.and.screwdriver")
                        .font(.system(size: 11))
                        .foregroundStyle(QI.ink3)
                    Text(firstLine)
                        .font(QI.mono(11.5))
                        .foregroundStyle(QI.ink2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Tool activity: \(firstLine)")
            .accessibilityHint(expanded ? "Collapse" : "Expand")
            if expanded {
                Text(message.text)
                    .font(QI.mono(11))
                    .foregroundStyle(QI.ink3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 40)
                    .padding(.trailing, 12)
                    .padding(.bottom, 10)
            }
        }
        .background(QI.fill, in: RoundedRectangle(cornerRadius: 9))
    }

    private var firstLine: String {
        message.text.split(separator: "\n").first.map(String.init) ?? "Tool activity"
    }
}

/// The voice timeline (issue #17 part 2): the speech marks projected from the voice
/// sidecar, as a quiet single-line strip above the transcript.
struct SpeechMarkStrip: View {
    let marks: [TimelineSpeechMark]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                Image(systemName: "waveform")
                    .font(.system(size: 11))
                    .foregroundStyle(QI.ink3)
                    .help("Voice timeline (segments, speech, voice-only content)")
                ForEach(marks) { mark in
                    SpeechMarkBadge(mark: mark)
                }
            }
        }
    }
}

/// One timeline mark: a segment divider, a user utterance, or voice-only content.
/// Voice-only and spoken content carry a quiet graphite bar (Signal Orange is for the live mic only); segment boundaries are mono
/// eyebrows between hairlines.
struct SpeechMarkBadge: View {
    let mark: TimelineSpeechMark

    var body: some View {
        content
            .lineLimit(1)
            .truncationMode(.tail)
            .help(helpText)
    }

    @ViewBuilder
    private var content: some View {
        switch mark.kind {
        case .segmentStart, .segmentEnd:
            HStack(spacing: 8) {
                QIHairline(axis: .horizontal).frame(width: 14)
                QIEyebrow(text: labelText)
                QIHairline(axis: .horizontal).frame(width: 14)
            }
        case .userUtterance, .voiceOnlyMessage:
            HStack(spacing: 7) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(QI.ink3)
                    .frame(width: 2, height: 14)
                Text(labelText)
                    .font(QI.text(12))
                    .foregroundStyle(QI.ink2)
            }
        }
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
