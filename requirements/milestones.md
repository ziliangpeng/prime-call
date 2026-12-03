# Milestones

## Roadmap (M0 → M7)

| Milestone | Scope | Exit Gate |
|---|---|---|
| **M0** | Repo scaffold, Swift 6 package, hygiene/CI, **Spikes S1–S3**, freeze `requirements/` | Spike docs merged to `docs/`; CI + hygiene green |
| **M1** | `CallCore` (`SessionCore` + `VoiceCore`), Fakes, JSONL mode-switch scenarios, seeded Fuzz | Invariants **I1–I15** green; zero audio/network deps |
| **M2** | **Shippable Text Mode app**: quick session switcher, transcript, Markdown, composer, steer/follow-up, Stop (per P6, resolved by S1) | Usable daily text client; I12 verified; coexists with terminal client |
| **M3** | **Voice Mode without audio**: typed-as-speech via text-LLM foreground on real sessions + prompt verification | Enter mid-run, exit mid-flight, re-enter 3×, PR3 delegation + zero-bleed checks green |
| **M4** | `AudioIO`: single `AVAudioEngine`, VoiceProcessingIO AEC, atomic epoch player, route changes, two-stage barge-in, Audio Check | Manual-render playback tests green; real hardware Audio Check baseline recorded |
| **M5** | **F1 Realtime engine** (OpenAI-Realtime client-arbitrated; fallback to F2 if S2 fails), truncate, 60-min rollover, contract tests | Dialect contract tests green; first live-call checklist passed |
| **M6** | Voice Bar, floating Pill, timeline speech marks, Carbon hotkeys, Keychain settings | UI is pure projection of `CallCore` state; `prime-call-probe replay` works |
| **M7** | 60-min soak test, reconnect hardening, **F2 pure HTTP voice engine**, docs | Live-Call Gate passed on headphones & speakers; F1/F2 switchable |

## M0 Issue Breakdown

Dependency graph: `#1` → (`#2`, `#3`, `#4`).

| # | Title | Depends on |
|---|---|---|
| 1 | Scaffold Swift 6 package (`CallCore`, `DaemonKit`, `VoiceProviders`, `AudioIO`, `PrimeCall`, `prime-call-probe`), scripts, and synthetic fixtures | none |
| 2 | Spike S1 (Daemon v7): verify `abort`, `steer` latency, `side_question`, `prefixMessages`/`append_custom_message`, and `rlm_child` wakeup events | 1 |
| 3 | Spike S2 (Realtime endpoint): verify 7 client-arbitration checks on OpenAI-Realtime dialect | 1 |
| 4 | Spike S3 (macOS Audio): verify single-engine `VoiceProcessingIO` format, route switch, flush latency, and speaker residual echo | 1 |

Detailed Objective, Scope, Acceptance Criteria, and Tests live in each GitHub Issue.
