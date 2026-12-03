# Requirements

`requirements/` is the single source of truth for what Prime Call does and how it is engineered.
Issues and PRs reference these files by section ID (e.g., `P1`, `A4`, `I7`); they do not restate
or silently change them.

Each requirement carries a status:

- `CONFIRMED` — agreed by the repository owner; implement as written.
- `PROPOSED` — the designer's choice; implement as written unless an Issue changes it.
- `OPEN` — depends on an unresolved spike or decision; do not implement behavior that depends on it.

Files:

- `product.md` — user-facing mental model, modes, UI surfaces, safety, and controls.
- `architecture.md` — `SessionCore` / `VoiceCore`, invariants I1–I15, daemon/audio/provider contracts, and guardrails.
- `prompts.md` — versioned Foreground Voice and Background Agent prompt contracts.
- `milestones.md` — M0–M7 roadmap, M0 spikes, and M0–M1 Issue breakdown.
