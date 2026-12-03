# AGENTS.md

Rules for every agent (and human) working in this repository.

## 0. PUBLIC REPOSITORY — no personal or company information (HARD)

This repository is **public**. Everything in it is visible to the world forever: files, git history,
Issues, PRs, comments, CI logs, screenshots, audio fixtures, and transcripts. Deleting something in a
later commit does not remove it from history.

Never put any of these into the repository, commit messages, Issues, PRs, or CI output:

- Real names of bots, sessions, people, teams, projects, employers, or customers.
- Real conversation content, call transcripts, ledgers, sidecars, recordings, or state files copied from a real machine.
- Absolute paths with a user name (`/Users/<name>/...`, `/home/<name>/...`), or any path that reveals how
  the owner's home folder is organised, host names, IP addresses, internal URLs, gateway URLs, or service names.
  Generic paths that are the same on every Mac or every Prime Agent install
  (`~/.prime/agent/...`, `~/Library/Application Support/PrimeCall/...`, `~/Applications/`) are fine.
- Credentials of any kind: API keys, tokens, cookies, `.env` contents, SSH keys.
- Screenshots of a real session or fleet, or real voice recordings.

Instead:

- Derive all paths at runtime from the home directory (`FileManager.default.homeDirectoryForCurrentUser`).
- Provide **no default provider endpoint** in the repository; endpoints and keys are user-configured (keys in macOS Keychain).
- Test fixtures use synthetic data only (`session-alpha`, `Hello from a fake session.`).
- Run `python3 scripts/check_hygiene.py` before every commit and push. CI runs it too.
- Before pushing, read the full diff, not just the final file tree.

Never pass PR, Issue, or commit text inline in a shell string (backticks and `$()` get executed and can
leak local paths). Write the text to a temp file and use `--body-file` / `git commit -F`.

If you find leaked data: stop, do not push, and tell the repository owner.

## 1. Commit identity

Commits use the owner's personal identity only: `Victor Ziliang Peng <ziliangdotme@gmail.com>`.
Never commit with a work or company email address. Check with `git log --format='%an <%ae>'` before pushing.

## 2. Software Factory workflow

1. `requirements/` is the single source of truth for what Prime Call does and how it is built.
   Issues and PRs reference requirements by section ID; they do not restate or silently change them.
2. Work is planned as GitHub Milestones and Issues. Each Issue specifies: Objective, Requirement references,
   Scope, Non-goals, Dependencies (`Blocked by: #N` / `None`), Acceptance criteria, and Tests.
3. One Issue = one PR, on branch `issue-<N>-<short-scope>`, with exactly one `Refs #N` in the PR body.
   No direct pushes to `main` (except the initial bootstrap commit).
4. **Dedicated subagent PR pipeline**: for every Issue, run a structured pipeline:
   - **Plan**: produce a concrete implementation plan against the Issue's acceptance criteria and invariants.
   - **Implement**: dedicated worker implements on `issue-<N>-<short-scope>` with full unit/scenario/contract tests.
   - **Fresh-context Review**: an independent, fresh-context reviewer inspects the diff, tests, invariants, and hygiene.
   - **Iterate**: fix every blocking finding (unmet acceptance criterion, reproducible bug, violated invariant, missing tests, hygiene issue) until review passes cleanly.
   - **Merge**: merge only after review passes and CI is green, then close the Issue.
5. No drive-by changes outside the Issue scope. Record follow-ups as new Issues.
6. Optimize for high quality and deterministic verification: core logic (`CallCore`) stays pure and
   testable without hardware or network; invariants I1–I15 are asserted in tests and debug builds.

## 3. Build and test

Swift 6, macOS 15+, zero third-party dependencies. Everything must build and test with Xcode Command Line
Tools (no Xcode project required). See `README.md`.

## 4. Language

All repository artifacts (code, docs, requirements, Issues, PRs, commits) are in English.
