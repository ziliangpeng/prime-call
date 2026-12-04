#!/bin/bash
# Regenerate Resources/AppIcon.icns from Resources/AppIcon.svg.
# Uses only tools that ship with macOS / Command Line Tools:
# swift (AppKit rasterizer), iconutil. No new dependencies.
set -euo pipefail
cd "$(dirname "$0")/.."

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

swift scripts/render_icon.swift Resources/AppIcon.svg "$WORK/AppIcon.iconset"
iconutil -c icns "$WORK/AppIcon.iconset" -o Resources/AppIcon.icns
echo "Wrote Resources/AppIcon.icns"
