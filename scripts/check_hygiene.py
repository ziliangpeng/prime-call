#!/usr/bin/env python3
"""Fail if tracked or untracked non-ignored files contain likely personal, company, or media artifacts."""
import os
import re
import subprocess
import sys

PATTERNS = [
    (r"/Users/[A-Za-z0-9._-]+", "absolute macOS home path"),
    (r"/home/[A-Za-z0-9._-]+", "absolute Linux home path"),
    (r"\b(?:10|172\.(?:1[6-9]|2\d|3[01])|192\.168)\.\d{1,3}\.\d{1,3}\b", "private IP address"),
    (r"\b(sk-[A-Za-z0-9]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16})\b", "credential-like token"),
    (r"-----BEGIN [A-Z ]*PRIVATE KEY-----", "private key"),
    (r"\b01[0-9a-f]{6}-[0-9a-f]{4}-7[0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}\b", "real session id (UUIDv7)"),
    (r"wss?://(?!localhost\b|127\.0\.0\.1\b|example\.com\b|api\.example\.com\b)[A-Za-z0-9.-]+\.[A-Za-z]{2,}", "non-example websocket URL"),
]
FORBIDDEN_EXTENSIONS = {".flac", ".wav", ".m4a", ".mp3", ".ogg", ".caf"}
FORBIDDEN_BASENAMES = {"voice.jsonl", "fleet.json"}
ALLOW = {"scripts/check_hygiene.py"}

# Optional local-only extra patterns live OUTSIDE the repo so private terms never become public.
for extra_path in (
    os.path.expanduser("~/.config/prime-call/hygiene-extra.txt"),
    os.path.expanduser("~/.config/prime-fleet/hygiene-extra.txt"),
):
    if os.path.exists(extra_path):
        with open(extra_path, encoding="utf-8") as fh:
            for line in fh:
                term = line.strip()
                if term and not term.startswith("#"):
                    PATTERNS.append((term, "private term (local list)"))


def main() -> None:
    files = subprocess.run(
        ["git", "ls-files", "-co", "--exclude-standard"],
        capture_output=True,
        text=True,
        check=True,
    ).stdout.splitlines()

    bad = []
    for path in files:
        if path in ALLOW:
            continue
        base = os.path.basename(path)
        _, ext = os.path.splitext(base.lower())
        if base in FORBIDDEN_BASENAMES:
            bad.append(f"{path}: forbidden runtime/state file")
            continue
        if ext in FORBIDDEN_EXTENSIONS:
            bad.append(f"{path}: forbidden audio/recording artifact")
            continue
        try:
            with open(path, encoding="utf-8") as fh:
                text = fh.read()
        except (UnicodeDecodeError, FileNotFoundError, IsADirectoryError):
            continue
        for n, line in enumerate(text.splitlines(), 1):
            for pat, why in PATTERNS:
                if re.search(pat, line):
                    bad.append(f"{path}:{n}: {why}")

    for item in bad:
        print(item)
    if bad:
        sys.exit(f"hygiene check failed: {len(bad)} finding(s)")
    print("hygiene check passed")


if __name__ == "__main__":
    main()
