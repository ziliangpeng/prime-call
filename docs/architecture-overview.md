# Architecture Overview

A concise developer-facing tour of how Prime Call is built. The single source of truth for
behavior and design is [`requirements/`](../requirements/README.md); this page only summarizes
what landed in code and where to look.

## The one-paragraph model

Prime Call is a pure, deterministic state machine (`CallCore`) wrapped by thin, replaceable
adapters. Every input — UI taps, audio events, foreground-voice events, worker (daemon) events,
timers — enters as one `CallEvent` stamped with a `Timestamp` from an injected clock. A pure
reducer answers with the next `CallState` plus a list of `CallEffect` commands for the runtime.
No adapter ever talks back into the core except through events, and the core never touches the
wall clock, AVFoundation, or the network. That is what makes a 60-minute call replayable in
milliseconds and every architectural invariant (I1–I15) assertible after every single step.

## Modules

| Module | Depends on | Role |
|---|---|---|
| `CallCore` | — | Domain types, events/effects, `CallReducer`, `WorkerDistiller`, `SpeechQueueScheduler`, the `InvariantChecker`, prompts, sidecar model. Pure Swift: no I/O of any kind. |
| `DaemonKit` | `CallCore` | The `prime-agent.daemon` v7 Unix-socket client: wire framing, connect/reconnect, transcript normalization. |
| `VoiceProviders` | `CallCore` | Foreground voice engines behind `ForegroundVoiceProtocol` (see below) plus the out-of-band speech digester. |
| `AudioIO` | `CallCore` | The only module that touches real-time audio: one `AVAudioEngine` with `VoiceProcessingIO`, the atomic epoch player, two-stage barge-in, PCM conversion. |
| `PrimeCall` | all | The SwiftUI app shell (Text Mode UI today; Voice Mode UI lands with M6). |
| `prime-call-probe` | all | CLI for spikes (S1–S3) and deterministic replay. |

## The event → effect loop

```
UI / Audio / ForegroundVoice / Daemon / Timers
        │  (normalized CallEvent + Timestamp)
        ▼
   CallReducer.reduce(state:event:)          pure, deterministic
        │  (next CallState + [CallEffect])
        ▼
runtime routes effects: daemon commands, provider start/stop/speak/truncate,
audio capture/duck/flush/epoch, sidecar appends, timer schedule/cancel
```

`CallCoordinator` (the runtime glue) alone owns the Floor: the server or provider never
auto-creates a response. Voice segments — initial entry, re-entry, the 55-minute rollover, and
foreground reconnect — all take the exact same unified `start` path with a fresh, deterministic
`TaskBoard` catch-up built from `SessionCore` in under 50 ms (no LLM).

## Foreground voice providers (A3)

Three engines implement the same `ForegroundVoiceProtocol` seam, so the coordinator switches
between them with zero `CallCore` changes:

- **F1 `f1-realtime`** (`OpenAIRealtimeProvider`) — OpenAI-Realtime dialect over a WebSocket,
  client-arbitrated via `turn_detection: null`; exact played-millisecond truncation.
- **T1 `t1-text-foreground`** (`TextForegroundProvider`) — Voice Mode without audio hardware:
  typed-as-speech over an OpenAI-compatible Chat Completions endpoint.
- **F2 `f2-http`** (`F2HTTPVoiceProvider`) — pure HTTP for endpoints without a Realtime
  dialect: WAV-wrapped multipart STT (`/audio/transcriptions`) → Chat Completions with the three
  user-intent tools → `/audio/speech` (`response_format: "pcm"`, 24 kHz) streamed as PCM frames.
  `speak` announcements post TTS directly with zero LLM calls (I7).

All endpoint, model, and voice values are user-supplied configuration; API keys live in the
macOS Keychain in the app. Nothing is hardcoded in the package, and every provider is tested
offline against a scripted mock transport. The three intent tools (`start_task`, `update_task`,
`cancel_task`) map onto daemon commands inside `CallCore` and always answer immediately with
`{"status": "dispatched"}` (I9); status questions are answered from the live TaskBoard carried in the
system message (issue #36).

## Invariants I1–I15

`InvariantChecker` (`Sources/CallCore/Invariants.swift`) encodes all fifteen architectural
invariants — single speaker epoch, single in-flight response, clean interrupt, heard = delivered,
no silent loss, causal ordering, user provenance, reconnect idempotency, non-blocking tools,
settle window, quiet text mode, pure typed input, clean mode switch, history stays history, and
no lost utterances. Tests and debug builds run it after **every** reducer step, not just at the
end of scenarios.

## Testing strategy

- **Fakes** (`Tests/CallCoreTests/Fakes.swift`): scriptable daemon, foreground, and audio fakes
  plus a deterministic virtual timer queue — zero sleeps, zero network.
- **JSONL scenarios** (`Tests/CallCoreTests/Fixtures/Scenarios/`): hand-written multi-step
  traces (enter mid-run, exit mid-flight, barge-in, settle-window void, reconnect/rollover, …)
  replayed through the same harness.
- **Seeded fuzz**: thousands of random-but-seeded event interleavings, all invariant-clean.
- **Provider contract tests**: each engine's wire shape verified against a mock transport
  (Realtime dialect checks for F1; mock HTTP STT/chat/TTS for T1/F2).
- **Virtual-clock soak** (`Tests/CallCoreTests/SoakTests.swift`): a 61-minute simulated call —
  rollover mid-run, daemon outages with transcript replay, foreground reconnect, barge-ins,
  settle-window voids, tracked-child wakes vs unsolicited heartbeats, typed passthroughs, five
  Text ⇄ Voice round trips — replayed in under two seconds of wall time with zero invariant
  violations and bounded reducer memory at every step.

Run everything with `scripts/test.sh` (works with Xcode Command Line Tools only).
