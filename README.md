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

See [`requirements/`](requirements/README.md) for the single source of truth:

- [`requirements/product.md`](requirements/product.md) — user-facing behavior and UI
- [`requirements/architecture.md`](requirements/architecture.md) — `SessionCore` / `VoiceCore`, invariants I1–I15, audio, guardrails
- [`requirements/prompts.md`](requirements/prompts.md) — versioned Foreground Voice and Background Agent prompts
- [`requirements/milestones.md`](requirements/milestones.md) — M0–M7 milestone roadmap and Issue graph

## Build & Test

Requires macOS 15+ and Xcode Command Line Tools (Swift 6).

```bash
python3 scripts/check_hygiene.py
# Once Package.swift lands in M0 (#1):
swift build
scripts/test.sh
```
