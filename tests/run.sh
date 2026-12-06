#!/bin/bash
# Run everything that can be checked without an OBD adapter or a car.
#
#   ./tests/run.sh            # unit + container (container skips if no Docker)
#   ./tests/run.sh --unit     # unit only - no Docker, seconds
#   ./tests/run.sh --e2e      # everything above + real FORScan vs a simulated
#                             # Ford PCM (several minutes under emulation)
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$TESTS_DIR/.." && pwd)"
FAILED=0

run() {
  printf '\n=== %s ===\n' "$1"
  shift
  "$@" || FAILED=1
}

# Static gates first: a syntax error makes every later failure meaningless.
printf '=== syntax ===\n'
for f in "$REPO"/mac/fsmac "$REPO"/mac/*.sh "$REPO"/tests/*.sh "$REPO"/*.sh; do
  [ -f "$f" ] || continue
  bash -n "$f" || { echo "  FAIL syntax: $f"; FAILED=1; }
done
python3 -m py_compile "$REPO"/mac/obd-probe.py "$REPO"/tests/elm327_sim.py \
  || { echo "  FAIL python syntax"; FAILED=1; }
echo "  ok   all scripts parse"

if command -v shellcheck >/dev/null 2>&1; then
  printf '\n=== shellcheck ===\n'
  # shellcheck disable=SC2086  # word splitting is intended over the file list
  if shellcheck -S warning "$REPO"/mac/fsmac "$REPO"/mac/*.sh "$REPO"/tests/*.sh "$REPO"/fetch.sh; then
    echo "  ok   clean at -S warning"
  else
    FAILED=1
  fi
else
  printf '\n=== shellcheck ===\n  SKIP (brew install shellcheck)\n'
fi

run "unit" "$TESTS_DIR/test_fsmac_unit.sh"

if [ "${1:-}" != "--unit" ]; then
  run "container" "$TESTS_DIR/test_container.sh"
fi

if [ "${1:-}" = "--e2e" ]; then
  run "e2e (FORScan vs simulated PCM)" "$TESTS_DIR/test_e2e.sh"
fi

printf '\n========================================\n'
if [ "$FAILED" -eq 0 ]; then
  echo "ALL GREEN"
else
  echo "FAILURES ABOVE"
fi
exit "$FAILED"
