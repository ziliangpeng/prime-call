#!/bin/bash
# Unit tests. Works with only Xcode Command Line Tools: Swift Testing lives outside
# the default framework search path there, so we pass extra -F / -rpath flags.
# All arguments are forwarded to `swift test`. Subset selection: `--filter` takes a
# bare suite or test name; the XCTest-style `<target>.<suite>` and `<suite>.<test>`
# forms are normalized to what the Swift Testing matcher accepts.
set -euo pipefail
cd "$(dirname "$0")/.."

# Keep the on-disk flight recorder out of the developer's real Application
# Support during tests: point the log root at a throwaway directory unless a
# test already exported one.
if [[ -z "${PRIME_CALL_LOG_DIR:-}" ]]; then
    PRIME_CALL_LOG_DIR="$(mktemp -d)"
    export PRIME_CALL_LOG_DIR
    trap 'rm -rf "$PRIME_CALL_LOG_DIR"' EXIT
fi

normalize_filter() {
    local value="$1"
    if [[ "$value" == */* ]]; then
        value="${value##*/}"
    elif [[ "$value" == *Tests.* ]]; then
        # <suite>.<test> (for example CallCoreTests.versionIsScaffoldBaseline):
        # strip the target prefix, keep the meaningful tail.
        value="${value##*Tests.}"
    elif [[ "$value" == *Tests ]]; then
        # Bare target name (for example CallCoreTests): match any suite in it.
        value="${value%Tests}"
    fi
    # A bare `Suite/` (trailing slash, no test name) would normalize to the empty
    # string, which `swift test --filter` rejects; fall back to the suite name.
    if [[ -z "$value" ]]; then
        value="${1%/}"
    fi
    printf '%s' "$value"
}

args=()
filter_next=0
for arg in "$@"; do
    if [[ "$filter_next" == 1 ]]; then
        args+=("--filter" "$(normalize_filter "$arg")")
        filter_next=0
    elif [[ "$arg" == "--filter" ]]; then
        filter_next=1
    elif [[ "$arg" == --filter=* ]]; then
        args+=("--filter=$(normalize_filter "${arg#--filter=}")")
    else
        args+=("$arg")
    fi
done
if [[ "$filter_next" == 1 ]]; then
    args+=("--filter")
fi

# Full Xcode is selected when the developer directory ends in Contents/Developer;
# anything else is Command Line Tools (wherever it is installed) and needs the
# extra framework paths — an exact path match would miss a relocated CLT.
DEV_DIR="$(xcode-select -p)"
if [[ "$DEV_DIR" == */Contents/Developer ]]; then
    swift test ${args[@]+"${args[@]}"}
else
    FW="$DEV_DIR/Library/Developer/Frameworks"
    LIB="$DEV_DIR/Library/Developer/usr/lib"
    swift test \
        -Xswiftc -F"$FW" \
        -Xlinker -F"$FW" \
        -Xlinker -rpath -Xlinker "$FW" \
        -Xlinker -rpath -Xlinker "$LIB" \
        ${args[@]+"${args[@]}"}
fi
