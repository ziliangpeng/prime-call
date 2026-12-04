#!/bin/bash
# Build a release PrimeCall.app.
# Set PRIME_CALL_SIGN_IDENTITY to a stable local signing identity (as shown by
# `security find-identity -v -p codesigning`); it defaults to ad-hoc signing (-).
# --install copies the bundle to ~/Applications.
set -euo pipefail
cd "$(dirname "$0")/.."
for arg in "$@"; do
    if [[ "$arg" != "--install" ]]; then
        echo "usage: $0 [--install]   (unknown argument: $arg)" >&2
        exit 2
    fi
done

swift build -c release

APP=".build/PrimeCall.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/PrimeCall "$APP/Contents/MacOS/PrimeCall"
cp Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
IDENTITY="${PRIME_CALL_SIGN_IDENTITY:--}"
codesign --force --sign "$IDENTITY" "$APP"

if [[ "${1:-}" == "--install" ]]; then
    INSTALL_DIR="${HOME}/Applications"
    rm -rf "$INSTALL_DIR/PrimeCall.app"
    cp -R "$APP" "$INSTALL_DIR/PrimeCall.app"
    echo "Installed: $INSTALL_DIR/PrimeCall.app"
else
    echo "Built: $APP"
fi
