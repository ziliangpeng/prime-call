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

The app currently ships the **Text Mode** UI. Voice Mode runs on the provider engines below at
the library level; the in-app Voice Mode UI, provider picker, and Keychain settings land with
M6 (#17).

## Foreground voice providers

Three interchangeable engines implement the same `ForegroundVoiceProtocol` seam
(`Sources/VoiceProviders/`), so switching engines needs zero `CallCore` changes:

| Provider | Transport | Use case |
|---|---|---|
| `f1-realtime` | OpenAI-Realtime WebSocket | Endpoints with a Realtime dialect (lowest latency, exact truncation) |
| `f2-http` | Pure HTTP | Any OpenAI-compatible endpoint: STT + chat + TTS with no Realtime support |
| `t1-text-foreground` | Chat Completions HTTP | Voice Mode without audio hardware (typed-as-speech) |

**Configuration (no defaults live in this repo).** Every endpoint URL, model id, and voice name is
user-supplied at runtime; API keys are stored in the macOS Keychain by the app — never in files,
environment variables, or the repository. Placeholder example:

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
