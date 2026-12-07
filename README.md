# Prime Call

A native macOS (SwiftUI, macOS 15+, zero third-party dependencies) voice-and-text client for
[Prime Agent](https://github.com/PrimeIntellect-ai/prime-agent).

Prime Call treats a **Prime Agent session** as the primary object and lets you switch seamlessly between
**Text Mode** and **Voice Mode** on the exact same session:

- **Text Mode**: a clean Prime Agent client (transcript, Markdown rendering, composer, steer/follow-up, Stop).
- **Voice Mode**: attaches a real-time **Foreground Voice** layer on top of the same session (which acts as
  the **Background Agent** with full Prime Agent tools and RLM subagent delegation). Exiting Voice Mode
  detaches audio and returns cleanly to Text Mode on the same session.

## Requirements & Architecture

See [`requirements/`](requirements/README.md) for the single source of truth, and
[`docs/architecture-overview.md`](docs/architecture-overview.md) for a concise developer-facing tour:

- [`requirements/product.md`](requirements/product.md) — user-facing behavior and UI
- [`requirements/architecture.md`](requirements/architecture.md) — `SessionCore` / `VoiceCore`, invariants I1–I15, audio, guardrails
- [`requirements/prompts.md`](requirements/prompts.md) — versioned Foreground Voice and Background Agent prompts
- [`requirements/milestones.md`](requirements/milestones.md) — M0–M7 milestone roadmap and Issue graph

## Build & Test

Requires macOS 15+ and Xcode Command Line Tools (Swift 6). No Xcode project is needed.

```bash
swift build                 # build everything
scripts/test.sh             # run all unit/scenario/contract/soak tests
python3 scripts/check_hygiene.py   # repository hygiene gate (CI runs it too)
```

## Build & run the app

```bash
scripts/build.sh            # release build + ad-hoc codesign → .build/PrimeCall.app
scripts/build.sh --install  # same, then copies to ~/Applications/PrimeCall.app
```

Set `PRIME_CALL_SIGN_IDENTITY` to a stable local signing identity if you want the installed app
to survive rebuilds without Gatekeeper re-prompting. First launch asks for **microphone
permission** (Voice Mode); Text Mode works without it.

The app ships the **Text Mode** UI plus **Voice Mode** over the provider engines below, configured
in-app (⌘,) or via the config file. Requesting Voice Mode while unconfigured opens Settings with a
banner instead of an error.

## Foreground voice providers

Three interchangeable engines implement the same `ForegroundVoiceProtocol` seam
(`Sources/VoiceProviders/`), so switching engines needs zero `CallCore` changes:

| Provider | Transport | Use case |
|---|---|---|
| `f1-realtime` | OpenAI-Realtime WebSocket | Endpoints with a Realtime dialect (lowest latency, exact truncation) |
| `f2-http` | Pure HTTP | Any OpenAI-compatible endpoint: STT + chat + TTS with no Realtime support |
| `t1-text-foreground` | Chat Completions HTTP | Voice Mode without audio hardware (typed-as-speech) |

**Configuration (no defaults live in this repo).** Every endpoint URL, model id, and voice name is
user-supplied at runtime. The app reads its Voice configuration from, in order:

1. `~/.config/prime-call/config.json` (owner-only, `0600`; path overridable via `PRIME_CALL_CONFIG`)
   — the primary store; the Settings UI (⌘,) edits and persists there directly, including the API
   key, which never touches `UserDefaults`:

   ```json
   {
     "provider": "f1-realtime",
     "baseURL": "https://api.example.com/v1",
     "model": "example-model",
     "voice": "example-voice",
     "apiKey": "optional-secret",
     "softGateMode": "ask-before-write"
   }
   ```

2. legacy `UserDefaults` values (fields the file does not set), and
3. the `PRIME_CALL_LLM_URL` / `PRIME_CALL_LLM_MODEL` / `PRIME_CALL_API_KEY` environment variables.

The base URL may be an API base (`…/v1`) or a full `/chat/completions` URL; the chat,
`/audio/transcriptions`, and `/audio/speech` endpoints are derived from it. Placeholder provider
configuration example:

```swift
// F2, purely illustrative — use your own endpoint values.
let config = F2HTTPConfiguration(
    apiKey: keychainKey,
    stt: F2ServiceEndpoint(baseURL: URL(string: "https://api.example.com/v1")!, model: "stt-model", path: "/audio/transcriptions"),
    chat: F2ServiceEndpoint(baseURL: URL(string: "https://api.example.com/v1")!, model: "chat-model", path: "/chat/completions"),
    tts: F2ServiceEndpoint(baseURL: URL(string: "https://api.example.com/v1")!, model: "tts-model", path: "/audio/speech"),
    ttsVoice: "alloy"
)
```

For live endpoint smoke checks, the probe CLI reads connection details from environment
variables (`PRIME_CALL_REALTIME_URL`, `PRIME_CALL_API_KEY`) — see `prime-call-probe --help`.

## Headless end-to-end call (`e2e-call`)

`prime-call-probe e2e-call` runs a real multi-turn Voice Mode session without the UI, microphone or
speaker: a throwaway session on the local `prime-agent` daemon, the F2 HTTP provider against your
configured endpoint (real speech-to-text, streaming chat, streaming text-to-speech), the real
reducer, digester and flight recorder. Each turn's text is spoken with macOS `say`, converted with
`afconvert`, and sent through the push-to-talk path; the TTS stream goes to a headless playback sink.

```sh
cat > turns.json <<'EOF'
[
  {"say": "Hello, can you hear me?", "expect": "foreground"},
  {"say": "Start a task: list the files in the current directory.", "expect": "worker_announcement", "timeoutSec": 150}
]
EOF
swift run prime-call-probe e2e-call --turns-file turns.json --out-dir ./e2e-out
```

The endpoint comes from `~/.config/prime-call/config.json` (or `PRIME_CALL_CONFIG` / `--config`), with
`PRIME_CALL_LLM_URL`, `PRIME_CALL_LLM_MODEL` and `PRIME_CALL_API_KEY` filling gaps. The out dir gets
`summary.json` (per-turn transcript, tool calls, latencies, backend transcript, invariant violations),
`debug.jsonl` and `voice.jsonl`; recordings stay on your machine, so keep them out of the repository.
The exit code is 0 only when every turn passes, I1–I15 hold and Voice Mode ends with zero aborts.

## Debug logs (voice sessions)

Every voice session writes a flight recorder under
`~/Library/Application Support/PrimeCall/sessions/<sessionId>/` (override the
root with `PRIME_CALL_LOG_DIR`; folders not written for 14 days are deleted at
launch):

- `voice.jsonl` — the voice sidecar: delivery states, voice-only messages,
  segment boundaries, and latency stamps, one JSON record per line.
- `debug.jsonl` — one JSON event per line: segment boundaries, floor
  transitions, every reducer step, STT / chat / TTS requests and results,
  sentence cuts, digests, announcements, playback events, worker dispatches,
  errors, and a per-turn latency summary.
- `audio/<timestamp-ms>_<utteranceID>.wav` — each utterance sent to STT, when "Save
  utterance audio" is on in Settings (default off).

Logs contain conversation text (transcripts, replies, tool arguments) and are
owner-only (0700/0600). Never logged: API keys, Authorization headers, or audio
bytes; URL query strings and bearer tokens in error text are scrubbed. Endpoint
hosts appear exactly as configured. The "Debug log" toggle (default on) controls
`debug.jsonl`; the sidecar is always written. Settings → Debug also has a
"Reveal Logs in Finder" button.

## Troubleshooting

- **Build fails with `no such module 'Testing'`** — you are running bare `swift test` under
  Command Line Tools; use `scripts/test.sh`, which passes the required framework paths.
- **No microphone input in Voice Mode** — check System Settings → Privacy & Security →
  Microphone; the app must appear there after first launch.
- **`check_hygiene.py` fails** — it found a likely personal/company artifact (home paths,
  private IPs, credential-like tokens). Fix the flagged lines before committing; never commit
  keys, real transcripts, or recordings.
- **Daemon connection errors** — Prime Call talks to the local `prime-agent.daemon` v7 Unix
  socket; make sure the daemon is running and the socket path is reachable for your user.
