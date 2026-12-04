# Product Requirements

Prime Call is a native macOS app for talking and typing with a Prime Agent session.

## P1. Unified Session Model (Text Mode ⇄ Voice Mode) — CONFIRMED

- The primary object is a **Prime Agent session** (root session, `rlmDepth == 0`), not a one-off phone call.
- A session opens in **Text Mode** by default: a clean Prime Agent client showing the session transcript
  (Markdown, code blocks, tool activity) and a text composer.
- Entering **Voice Mode** attaches a real-time **Foreground Voice** layer on top of that exact same session,
  which acts as the **Background Agent** with full Prime Agent tool-calling and RLM subagent delegation.
- Exiting **Voice Mode** detaches audio and the foreground connection and returns cleanly to **Text Mode**
  on the same session. Everything the Background Agent produced during Voice Mode remains in the session
  transcript; in-flight background work continues uninterrupted and remains live in Text Mode.
- A user may enter and exit Voice Mode any number of times in the same session.

## P2. Semi-Real-Time Phone Experience & Interactive Parallelism — CONFIRMED

- Voice Mode targets a natural phone-call feel (few-second end-to-end latency is acceptable) with natural
  barge-in, conversational waiting feedback, and progressive spoken milestone updates as the Background Agent
  makes progress.
- **Both layers stay interactive**:
  - **Foreground Voice** stays responsive at all times and never blocks waiting on the Background Agent.
  - **Background Agent** stays responsive by delegating heavy, multi-step, or long-running tasks immediately
    to RLM child subagents (`rlm.spawn`) and yielding its root turn, so quick follow-up questions or new
    tasks can be answered or dispatched in parallel without waiting for earlier heavy work to finish.
- **Progressive reporting**: intermediate milestones and tracked child completions are spoken naturally
  without spamming raw tool logs; final answers and errors are never silently dropped.

## P3. UI Surfaces: Single Session Window + Floating Pill — CONFIRMED

- **Single session window** (used in both Text and Voice modes):
  - Top bar: quick session switcher (recent root sessions + New session; locked while in Voice Mode),
    Enter/End Voice button, and a hard **Stop Worker** button (always available, independent of voice).
  - Main area: unified session transcript timeline (Markdown rendering, code blocks). During/after Voice
    Mode, timeline items display lightweight voice metadata (mic chip + `Heard:` on voice-origin messages;
    `spoken` / `interrupted` / `not spoken` badges on replies; collapsed voice-only exchange blocks per segment).
  - **Voice Bar** (expanded directly above the composer ONLY in Voice Mode): state orb, live captions of
    both sides (trust guardrail so ASR errors are visible), mute, Stop Worker, End Voice.
  - **Composer** (active in BOTH Text and Voice modes): typed messages go straight to the Background Agent
    byte-identical, never paraphrased by the foreground model.
- **Floating Pill** (non-activating panel across all Spaces, never steals focus; visible ONLY during Voice
  Mode): shows session name, floor state (listening / thinking / speaking), worker state (idle / step label /
  `needs you` highlight / done), mute, Stop Worker, and End Voice. Closing the main window during Voice Mode
  keeps the call active on the pill.

## P4. Text Mode Scope & Session Selection — CONFIRMED

- Minimal, high-quality single-session Text Mode client: quick session switcher, transcript, Markdown,
  composer, steer/follow-up, and Stop (per P6, resolved by S1). No bots sidebar, pinning, subagent tree panel, or
  slash-command popover in M1–M7.
- **Eligible sessions**: any root session (`rlmDepth == 0`) may enter Voice Mode. For any session NOT
  created by Prime Call, entering Voice Mode for the first time shows a one-time confirmation prompt so
  voice input does not accidentally steer an unrelated standing session.
- **Launch**: the app connects and lists sessions but never auto-attaches one. A connected window with no
  session shows a centered **New Session** button (⌘N, mirrored in the header next to the switcher) plus
  an "open existing session" entry into the ⌘K switcher; the composer stays disabled until a session is
  attached.
- Only one active Voice Mode segment is allowed app-wide at a time.

## P5. Voice Entry, Exit & Safety Controls — CONFIRMED

- **Entry**: starts audio and provider socket in parallel (never pre-warmed in Text Mode so the system mic
  indicator stays off). Speaks one short, interruptible **orientation line** naming the session and its
  current state (confirming audio works and the intended session is attached).
- **Exit**: tears down audio and foreground socket only; never sends `abort`, `steer`, or `prompt` to the
  worker, except flushing a dispatch held in the 1.2 s settle window. Any unprocessed user utterance in
  flight becomes a draft in the composer so nothing is silently lost.
- **Soft autonomy gate**: default `ask-before-write` (prompt-level soft gate; switchable to `read-only` or
  `full` in settings or by voice). Requirements and UI explicitly note this is a soft gate because the
  daemon protocol has no hard permission intercept.
- **Hotkeys**: global push-to-talk, interrupt, and mute via Carbon `RegisterEventHotKey` (no Accessibility
  or Input Monitoring permission required).
- **Settings**: user-configured provider endpoint, model, voice (no default endpoint shipped in repo), API
  keys stored in macOS Keychain, verbosity (`silent` / `milestones` / `chatty`), route profile override,
  half-duplex speaker fallback, and an interactive **Audio Check** self-test screen.

## P6. Daemon Abort & Side-Question Controls — CONFIRMED (resolved by Spike S1, `docs/spike-s1-daemon.md`)

- **Stop Worker** sends `abort_and_clear_queue`: running tool executions are killed (SIGTERM to their
  processes) and pending queue items are dropped.
- After ANY abort variant, the daemon suspends queued session input; Prime Call sends `resume_queue`
  (a `success: false` reply still restores admission) so the next composer message is admitted.
- `cancel_task` maps to no-op (Idle) or `abort_and_clear_queue` + `resume_queue` (Running).
- The daemon's `start_side_question` seam (one per client+session at a time; the answer streams back as
  `side_question_event` frames and never disturbs the running main turn) is available to future tooling;
  the `ask_about_result` foreground tool is not wired yet and was removed from the tool set (issue #36).
