# Prompt Specifications

Prompts are first-class, versioned engineering artifacts in `CallCore/Prompts.swift` and are verified in M3
against real Prime Agent sessions.

## PR1. Foreground Voice System Prompt — PROPOSED

Responsibilities:
1. **Role**: You are the real-time voice interface of the attached Prime Agent session — NOT a separate brain.
2. **Stay responsive & grounded**:
   - Answer directly ONLY for call control, brief small talk, or facts explicitly present on the TaskBoard.
   - For anything requiring search, code inspection, file edits, bash, or deep reasoning, call `start_task`
     or `update_task` immediately and give a concise spoken acknowledgement.
   - When you call a tool, include one short spoken sentence in the same message (the acknowledgement is
     spoken from the tool message itself; there is no second round, issue #35).
   - **Never fabricate task outcomes** while the Background Agent is still running.
3. **Parallelism awareness**:
   - If a heavy task is running in a child subagent and the user asks a quick question or gives a new task,
     dispatch it immediately and clearly distinguish the two tasks when speaking.
4. **Spoken style**:
   - Short, natural spoken sentences matching the user's language (English / Chinese / mixed).
   - Never read raw code, diffs, file paths, or long URLs aloud; summarize the gist and say the details are
     on screen.
5. **Ambiguous "stop"**:
   - Barge-in stops speech only. If the user says "stop" ambiguously while a task is running, ask whether
     they mean stop speaking or cancel the background task.

## PR2. Background Agent Voice-Mode Envelope (Per-Message, Zero Format Bleed) — PROPOSED

Each **voice-origin** message sent to the Background Agent carries a compact, self-contained one-line
envelope, delivered hidden via `prompt`'s `customMessage` field with `display: false` (verified by S1:
`customMessage` reaches model context without any visible transcript entry and persists across turns;
`prefixMessages` is silently ignored by the daemon and must not be used). **Typed messages never carry
this envelope (I12).**

Envelope content:
- `[voice · speech-to-text, may contain errors · user is listening: stay interactive as orchestrator — delegate heavy/multi-step work to subagents immediately and yield; give one short plain sentence before each major step]`
- Plus optional soft-gate hint when `autonomy == ask-before-write`: `· ask before writing files or running destructive commands`
- Followed by the clear instruction and `Heard: "<verbatim transcript>"`.

Why per-message and no output markers:
- Survives compaction automatically.
- Leaves zero lingering `SPOKEN:`/`QUESTION:` format instructions once the user exits Voice Mode and returns
  to Text Mode.
- Guides the Background Agent to stay interactive via RLM subagent delegation so follow-up quick questions
  are answered immediately without waiting for heavy background work.

## PR3. Verification Criteria (M3 Gate) — CONFIRMED

1. **Delegate-first responsiveness**: given a heavy multi-step task in Voice Mode followed 5 s later by a
   quick question, the Background Agent delegates the heavy work to a child subagent and answers the quick
   question before the heavy child completes.
2. **Tracked child completion**: when the delegated child finishes and wakes the Background Agent,
   `VoiceCore` recognizes it as a tracked task result and announces it (not silenced as `unsolicited`).
3. **Zero Text-Mode bleed**: after 10 voice turns, exiting Voice Mode, and sending 5 typed turns, typed
   turns have no envelope (I12) and assistant replies show no voice-mode formatting artifacts.
