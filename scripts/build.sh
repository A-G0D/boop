#!/usr/bin/env bash
# Builds the macOS app (release). Takes a lock so two builds never compile at once (one heavy job at a time).
#   scripts/build.sh            prints only errors and the result line
#   scripts/build.sh --verbose  full swift output
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOCK="${BOOP_BUILD_LOCK:-$ROOT/.buildlock}"
for i in $(seq 1 120); do mkdir "$LOCK" 2>/dev/null && break; sleep 2; done
trap 'rmdir "$LOCK" 2>/dev/null' EXIT
cd "$ROOT/platform/macos" || exit 1
if [ "${1:-}" = --verbose ]; then swift build -c release --disable-sandbox; exit $?; fi
swift build -c release --disable-sandbox 2>&1 | sed -E 's/\x1b\[[0-9;]*m//g' | grep -E "error:|Build complete|warning: unre" | cut -c1-260 | tail -25
exit "${PIPESTATUS[0]}"
