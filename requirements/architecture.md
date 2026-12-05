# Architecture Requirements

## A1. Platform, Stack & Modules — CONFIRMED

- **Pure Swift 6 / SwiftUI native macOS app**, **macOS 15+**, **zero third-party dependencies**, **no sidecar**.
  macOS 15 is required for `Synchronization.Atomic` / `Mutex` on real-time audio paths; single `AVAudioEngine`
  is required for hardware acoustic echo cancellation (AEC) on speakers.
- Must build and test with Xcode Command Line Tools only (no Xcode project).
- Module layout:
  - `CallCore` — pure Swift (`SessionCore`, `VoiceCore`, `Distiller`, `SpeechQueue`, `Prompts`, sidecar
    model, protocols). No AVFoundation, no networking, time only via injected clock.
  - `DaemonKit` — `prime-agent.daemon` v7 Unix-socket client (initial daemon framing and Markdown block
    parsing copied from Prime Fleet at a pinned commit, then adapted for sidecar merge and speech marks).
  - `VoiceProviders` — pluggable `ForegroundVoice` adapters (F1 OpenAI-Realtime dialect first; F2 HTTP
    pipeline in M7).
  - `AudioIO` — the only module with real-time audio threads (`AVAudioEngine`, `VoiceProcessingIO`,
    lock-free SPSC ring buffer, atomic epoch playback, two-stage barge-in, route-change rebuild).
  - `PrimeCall` — SwiftUI app (thin read-only projection of `CallCore` state).
  - `prime-call-probe` — CLI for live spikes (S1–S3) and deterministic ledger/sidecar replay.

## A2. Core Split: `SessionCore` (Always-On) + `VoiceCore` (Per-Segment Overlay) — CONFIRMED

- Every input (audio, provider, daemon, timer, UI) enters one serialized queue with a timestamp into a pure
  reducer `(State, Event) -> (State, [Effect])`.
- **`SessionCore`** (lives whenever a session is open in Text or Voice mode):
  - Owns Worker region (`Offline / Starting / Idle / Running / SteerPending / Aborting / Stalled / Reconnecting`),
    task list derived from transcript (`origin: voice(segId) | typed | external`), tracked delegated child
    subagents (`trackedChildren`), queue/steer tracking, and `needsUser` flag (heuristic: final paragraph
    ends with `?` or `？`).
- **`VoiceCore`** (lives only inside an active voice segment `segId`):
  - Top region **Mode**: `Text → EnteringVoice → Voice → ExitingVoice → Text`.
  - Orthogonal regions: **Floor** (`Open → User → Thinking → Agent(uttId, kind) → Draining → Open`),
    **SpeechQueue**, **Links**, and compact **TaskBoard** (≤ 300 tokens per task).
  - **Unified start path**: initial entry, re-entry, 60-minute rollover, and foreground reconnect all execute
    the exact same path (deterministic `< 50 ms` catch-up board from `SessionCore` + `ForegroundVoice.start`).
- **Stores**: daemon transcript is the single source of truth for session content. A lightweight local
  **voice sidecar** at `~/Library/Application Support/PrimeCall/sessions/<sessionId>/voice.jsonl` stores
  only voice-only metadata (per-message delivery state, voice-only small talk, segment boundaries, latency
  stamps). The sidecar is persisted as it happens: every record the reducer emits is appended as one JSON
  line through `DebugLog` (CallCore), on a private serial queue with owner-only permissions (0700 folders,
  0600 files), never on the main actor.
- **Debug event log (flight recorder, `DebugLog`)**: next to the sidecar, the same session folder holds
  `debug.jsonl` — one JSON object per line (`ts` ISO-8601 milliseconds, `kind`, plus fields) covering
  segment boundaries, floor transitions, every reducer step (event + effects as compact JSON), push-to-talk
  edges, STT/chat/TTS requests and results (endpoint host as configured, model, timings, text), sentence
  cuts, digests, announcements, playback events, worker dispatches with the full hidden-context envelope,
  errors, and the per-turn latency summary. NEVER logged: API keys, Authorization headers, or audio bytes.
  `audio/<utteranceID>.wav` optionally keeps each utterance sent to STT (16-bit mono WAV, Settings toggle,
  default off). The debug toggle (default on) and the audio toggle live in the config file; the log root is
  overridable via `PRIME_CALL_LOG_DIR`; session folders older than 14 days are pruned at app start.

## A3. Client-Arbitrated Foreground Voice & Pluggable Providers — CONFIRMED

- **Client arbitration**: `CallCoordinator` alone owns the Floor. The server never auto-creates a response.
  Announcement responses (`speak`) run with tools disabled (`tools: none`).
- **Foreground tools = user intents** (3 tools, issue #36; never raw daemon verbs):
  - `start_task(instruction, title)` → `prompt` (Idle) or `follow_up` (Running)
  - `update_task(instruction)` → `prompt` (Idle, creating a task at dispatch time) or `steer` (Running)
  - `cancel_task()` → no-op (Idle) or `abort_and_clear_queue` + `resume_queue` (Running, resolved by S1)
  - No status tool: the system message carries the live TaskBoard, rebuilt before every chat request
    (issue #36), so status questions are answered directly from it. `ask_about_result` returns when the
    side-question seam is actually wired.
  - Every tool returns immediately (`{"status": "dispatched"}`); tools never block on the Background Agent.
- **Worker contract wiring** (issue #36):
  - Voice-origin `prompt` / `follow_up` carry the PR2 envelope as hidden context (`customMessage`,
    `display: false`); a voice-origin `steer` appends it as a hidden custom message first
    (`append_custom_message`, S1-verified). Typed messages never carry it (I12).
  - The foreground system message is rebuilt from the live TaskBoard on every board update, pushed by the
    coordinator right before every user-speech submission.
  - Each delivered announcement is appended to the conversation as an assistant message with the text
    actually spoken (digested, a re-offer's reminder included) — the sidecar voice-only record carries the
    same text.
  - Task attribution: dispatched turns enter a FIFO (`turnID → taskID`) popped by `turnStarted(wokenBy:
    .userTurn)`; unsolicited (heartbeat) and child-wake turns never change task phases; the abort that
    cleared the daemon queue aborts every still-queued task and voids their announcements.
  - An explicit push-to-talk interrupt after >1 s of a durable announcement's audio marks it `partial`
    with no re-offer — the user heard enough.
- **Provider priority (`pc-001`)**:
  - M5 first voice engine = **F1 (OpenAI-Realtime dialect only, client-arbitrated)**, gated by **Spike S2**
    (7 pass checks). If S2 fails any check, **F2 (HTTP STT + Fast LLM + Streaming TTS)** becomes the M5
    engine with zero `CallCore` rework.
  - M7 completes F2 so both F1 and F2 are selectable in settings. Gemini Live dialect is deferred.
- **No worker output markers**: the Background Agent receives no `SPOKEN:` or `QUESTION:` format rules
  (which would bleed into Text Mode). Speech text is generated on the foreground side by `Digester`
  (out-of-band `conversation: "none"` response if S2 check 7 passes, else small text LLM).

## A4. Progressive Reporting, Tracked Subagents & Grant Protocol — CONFIRMED

- **Task completion**: `turn_ended` AND daemon queue empty AND no tracked running subagents AND no running
  background shell.
- **Tracked child wakeups vs unsolicited turns**:
  - When the Background Agent delegates a heavy task via `rlm.spawn` and yields, `SessionCore` tracks the
    spawned child IDs. A subsequent parent turn woken by a tracked child's progress or completion is treated
    as a **tracked task milestone / final** and spoken normally.
  - Verified wake signals (S1, `docs/spike-s1-daemon.md`): `rlm_child_update` events (with `answerPreview`
    on settle) identify the child; the wake turn's `session_action_update.active.label` starts with
    `[child-exited: ...]` (no-reply child) or arrives as a child `agent_message` custom message.
  - Unrelated self-woken turns (e.g., standing heartbeats) are classified as `unsolicited` and go to the
    timeline + pill badge only (spoken only at `chatty` verbosity).
- **SpeechQueue pacing (PROPOSED starting values, tuned in M3)**:
  - Open floor ≥ 700 ms before starting an announcement; 4 s quiet window after dispatch ack.
  - Milestones: ≥ 12 s spacing per task (coalesce latest), ≤ 2 sentences / ≤ 6 s, 20 s speech TTL (kept in UI).
  - Liveness: 25 s → 60 s → 120 s backoff while running, max 2 consecutive without new content.
  - Durable (`final` / `error`): never expire; interrupted finals mark `partial` and re-offer in ≤ 1
    sentence — except after an explicit push-to-talk interrupt with >1 s of the announcement actually
    played (issue #36): the user heard enough, so it stays `partial` with no re-offer.
- **Grant protocol**: `delivered` is set ONLY on `playback_drained` (never on `utt_generated`).
- **Dispatch settle window**: hold `start_task` / `update_task` for 1.2 s after tool call in hands-free
  input; if user resumes speaking within 1.2 s, void the dispatch (`superseded`). In push-to-talk the window
  is 0 — releasing the key is the explicit end of the turn, so the dispatch leaves at once (issue #35).
  `cancel_task` is never held.

## A5. System Invariants (I1–I15) — CONFIRMED

Checked after every reducer step in tests and debug builds:

- **I1** Single speaker: player accepts audio frames only when `frame.uttId == Floor.uttId`.
- **I2** Single in-flight response: `reply`/`speak` emitted only when no response is in flight and Floor is `Thinking`/`Open`.
- **I3** Clean interrupt: after `speech_confirmed`, no frame of an older utterance plays (flush ≤ 100 ms).
- **I4** Heard = delivered: `delivered` requires `playback_drained` for that `uttId`.
- **I5** No silent loss of finals: every `final`/`error` ends as `delivered`, `partial` + re-offer, or `not spoken` and visible in transcript.
- **I6** Causal ordering: per task, announcements follow `asOfSeq`; nothing is spoken for a task after `abort`.
- **I7** User provenance: every `VoiceCore → Worker` command traces to a user `turnId` or UI action; `speak` runs with `tools: none`.
- **I8** Reconnect idempotency: replaying any prefix of daemon events never creates duplicate announcements.
- **I9** Non-blocking tools: no foreground tool result waits on the Background Agent.
- **I10** Settle window: held dispatches are voided by user speech inside the 1.2 s window.
- **I11** Quiet Text Mode: in `Text`, zero mic capture, zero foreground socket, zero speech.
- **I12** Pure typed input: composer messages are sent byte-identical in both modes with no voice envelope.
- **I13** Clean mode switch: entering/exiting Voice Mode emits no worker command (except flushing a held dispatch).
- **I14** History stays history: nothing that finished before the current voice segment is spoken (except the orientation line).
- **I15** No lost utterances: every user voice utterance ends as dispatched, foreground-answered (recorded in sidecar), or a composer draft.

## A6. Audio Pipeline (`AudioIO`) — CONFIRMED

- Single `AVAudioEngine`: `inputNode.setVoiceProcessingEnabled(true)` before start; playback via
  `AVAudioSourceNode` reading a lock-free SPSC ring buffer with an atomic epoch (`uttId`) and exact
  played-sample counter (for accurate `cancel(playedMs)` truncation). Zero locks, allocations, actors, or
  logging on real-time audio callbacks.
- Handle `AVAudioEngineConfigurationChange` by tearing down, rebuilding the graph, re-enabling voice
  processing, restarting, and emitting `route_changed`.
- Two-stage barge-in (never raw RMS): tentative speech ducks playback −12 dB; confirmed speech flushes and
  cancels (Headphones: 80 ms / 150 ms; Speakers: 120 ms / 300 ms above residual echo floor; half-duplex
  fallback available).
- Baseline endpointing: local energy VAD after voice processing (600 ms hangover, 300 ms pre-roll); audio
  streamed only between onset and end.

## A7. Software Factory Guardrails — CONFIRMED

- Deterministic JSONL scenario replay + `FakeVoice` / `FakeDaemon` (real Unix socket) / `FakeAudio` / virtual clock.
- Seeded interleaving fuzz tests (thousands of random event orders per CI run; failing seed prints and becomes a fixture).
- `AVAudioEngine` manual-rendering playback tests without hardware.
- Flight recorder + `prime-call-probe replay <sidecar>` deterministic diffing.
- Public-repo hygiene (`scripts/check_hygiene.py`), personal commit identity CI check, and Live-Call Gate
  (scenarios + fuzz + 60-min soak + Audio Check must pass before live-call acceptance).
