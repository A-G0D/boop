#!/usr/bin/env bash
# Runs every check that needs no network, microphone, models or API key:
#   1. layer rules for the Swift app   2. Python tests   3. shell syntax   4. Swift self-tests (needs a built app)
# Usage: scripts/test.sh [--no-swift]
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PY=${BOOP_PYTHON:-$([ -x "$ROOT/.venv/bin/python" ] && echo "$ROOT/.venv/bin/python" || echo python3)}
BIN="$ROOT/platform/macos/.build/release/Tandem"
fail=0
run() { echo "--- $*"; "$@" || { echo "FAILED: $*"; fail=1; }; }

run python3 "$ROOT/scripts/check_layers.py"
run "$PY" "$ROOT/tests/test_plan_schema.py"
run "$PY" "$ROOT/tests/test_config.py"
run "$PY" "$ROOT/tests/test_memory.py"
run "$PY" "$ROOT/tests/test_personal.py"
for f in "$ROOT"/agent/*.sh "$ROOT"/core/*.sh "$ROOT"/scripts/*.sh; do run bash -n "$f"; done
run "$PY" -m compileall -q "$ROOT/agent" "$ROOT/voice" "$ROOT/decider" "$ROOT/core" "$ROOT/scripts"

# The app exits 0 even when a suite fails, so a suite counts as failed when its output says so.
swift_suite() {  # swift_suite NAME [ARGS...]
  local out; out=$(perl -e 'alarm 180; exec @ARGV' "$BIN" --selftest "$@" 2>&1); local rc=$?
  if [ $rc -ne 0 ] || echo "$out" | grep -Eq '(^|[^A-Za-z])FAIL( |:)|[1-9][0-9]* failed|SOME FAILED'; then
    echo "FAILED: selftest $*"; echo "$out" | tail -15; fail=1
  else echo "ok   selftest $*  ($(echo "$out" | tail -1 | cut -c1-70))"; fi
}
if [ "${1:-}" != --no-swift ]; then
  if [ -x "$BIN" ]; then
    export TANDEM_SUPPORT_DIR="$(mktemp -d)" BOOP_ROOT="$ROOT"     # self-tests never touch the real support folder
    # Suites that need no models, microphone, recordings or API key. Others (wake, bargein, stt, prefire real helper) need local data.
    swift_suite turn text; swift_suite voice tags; swift_suite scrub; swift_suite mascot; swift_suite control; swift_suite chats
    swift_suite ui; swift_suite router; swift_suite personal; swift_suite privacy; swift_suite setup; swift_suite plan; swift_suite channels; swift_suite warm; swift_suite background; swift_suite interject
    rm -rf "$TANDEM_SUPPORT_DIR"
  else echo "app not built: scripts/build.sh (skipping Swift self-tests)"; fi
fi
[ "$fail" = 0 ] && echo "ALL OK" || echo "SOME FAILED"
exit "$fail"
