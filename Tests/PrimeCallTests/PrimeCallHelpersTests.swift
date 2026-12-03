import Testing
import Foundation

import CallCore
import DaemonKit

@testable import PrimeCall

// MARK: - SessionSwitcherFilter (⌘K switcher helpers)

@Test func displayNamePrefersNameThenFileThenID() {
    let named = DaemonClient.SessionSummary(activeSessionId: "session-alpha", sessionName: "alpha")
    #expect(SessionSwitcherFilter.displayName(for: named) == "alpha")

    let unnamed = DaemonClient.SessionSummary(
        activeSessionId: "session-gamma",
        sessionName: nil,
        sessionFile: "~/.prime/agent/sessions/gamma-file.jsonl"
    )
    #expect(SessionSwitcherFilter.displayName(for: unnamed) == "gamma-file")

    let bare = DaemonClient.SessionSummary(activeSessionId: "session-beta", sessionName: nil, sessionFile: nil)
    #expect(SessionSwitcherFilter.displayName(for: bare) == "session-beta")
}

// MARK: - TranscriptFormatter

@Test func formatterProjectsChatAndToolRows() {
    let messages = [
        fixtureMessage(id: "m1", seq: 1, role: .user, text: "List the files."),
        fixtureMessage(id: "m2", seq: 2, role: .tool, text: "exit 0\n42 files"),
        fixtureMessage(id: "m3", seq: 3, role: .assistant, text: "Found 42 files."),
        fixtureMessage(id: "m4", seq: 4, role: .system, text: "hidden custom context"),
        fixtureMessage(id: "m5", seq: 5, role: .assistant, text: ""),
    ]
    let rows = TranscriptFormatter.rows(from: messages, streaming: false)

    #expect(rows.count == 3)
    #expect(rows[0].id == MessageID("m1"))
    if case .chat(let message) = rows[0].kind {
        #expect(message.role == .user)
    } else {
        Issue.record("expected a chat row")
    }
    if case .toolActivity(let message) = rows[1].kind {
        #expect(message.role == .tool)
    } else {
        Issue.record("expected a tool activity row")
    }
    #expect(rows.allSatisfy { !$0.isStreaming })
}

@Test func formatterFlagsLastAssistantRowWhileStreaming() {
    let messages = [
        fixtureMessage(id: "m1", seq: 1, role: .user, text: "go"),
        fixtureMessage(id: "m2", seq: 2, role: .assistant, text: "working"),
        fixtureMessage(id: "m3", seq: 3, role: .tool, text: "exit 0"),
        fixtureMessage(id: "m4", seq: 4, role: .assistant, text: "still working"),
    ]
    let rows = TranscriptFormatter.rows(from: messages, streaming: true)

    let flagged = rows.filter(\.isStreaming)
    #expect(flagged.count == 1)
    #expect(flagged.first?.id == MessageID("m4"))
}

@Test func formatterHidesSystemRowsEntirely() {
    // Hidden custom messages (`display: false`) are filtered by DaemonKit; a leak
    // would arrive as a system-role row and must still never render.
    let messages = [
        fixtureMessage(id: "m1", seq: 1, role: .system, text: "hidden context marker"),
        fixtureMessage(id: "m2", seq: 2, role: .user, text: "hello"),
    ]
    let rows = TranscriptFormatter.rows(from: messages, streaming: false)
    #expect(rows.map(\.id) == [MessageID("m2")])
}

// MARK: - MarkdownSegments

@Test func markdownSplitPlainProse() {
    #expect(MarkdownSegments.split("Just **bold** prose.") == [.prose("Just **bold** prose.")])
}

@Test func markdownSplitFencedCodeWithLanguage() {
    let text = """
    Before.
    ```swift
    let answer = 42
    ```
    After.
    """
    #expect(MarkdownSegments.split(text) == [
        .prose("Before."),
        .code(language: "swift", text: "let answer = 42"),
        .prose("After."),
    ])
}

@Test func markdownSplitMultipleBlocksAndBlankProse() {
    let text = """
    ```python
    print(1)
    ```

    ```text
    plain block
    ```
    """
    #expect(MarkdownSegments.split(text) == [
        .code(language: "python", text: "print(1)"),
        .code(language: "text", text: "plain block"),
    ])
}

@Test func markdownSplitUnterminatedFenceFlushesCode() {
    let text = """
    intro
    ```
    dangling code
    """
    #expect(MarkdownSegments.split(text) == [
        .prose("intro"),
        .code(language: nil, text: "dangling code"),
    ])
}
