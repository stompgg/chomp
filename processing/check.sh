#!/usr/bin/env bash
# Local validation gate: move contracts vs drool/moves.csv, and effect step bitmaps.
# Never prompts; exits nonzero if either validator fails. Run from anywhere.
#
#   processing/check.sh

set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

status=0
echo "==> validateMoves --check"
python3 processing/validateMoves.py --check </dev/null || status=1
echo
echo "==> validateEffectBitmaps"
python3 processing/validateEffectBitmaps.py || status=1

echo
if [ "$status" -eq 0 ]; then echo "check: all validators passed"; else echo "check: FAILED" >&2; fi
exit "$status"
