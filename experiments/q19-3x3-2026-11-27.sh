#!/usr/bin/env bash
# q19v3 3x3 comparison (2026-11-27):
#   3 models (pi:gpt-6.2-astra, claude:opus-5.5, agy:gemini-4-neon)
# x 3 levels (terse, stakeholder, spec)
# x 10 repeats = 90 runs
#
# Protocol matches Grid v3: --declare-columns --allow-ask, medium effort/thinking, 600s timeout.
# Caps agy at 2 concurrent runs to stay friendly with quota limits.
#
# Usage:
#   DRY_RUN=1 bash experiments/q19-3x3-2026-11-27.sh   # verify preflight & 90-run plan, run nothing
#   bash experiments/q19-3x3-2026-11-27.sh             # run the 90-run batch in the foreground
#   uv run experiments/analyze_q19_3x3.py <batch>      # print the 3x3 accuracy + AIR REG behavior tables
set -euo pipefail
cd "$(dirname "$0")/.."

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.duckdb/cli/latest:$PATH"

uv run evals.py run questions/tpch-v3/q19.toml \
  --agents-json experiments/q19-3x3-agents.json \
  -r 10 \
  -j 6 \
  --harness-jobs agy=2 \
  --timeout 600 \
  --declare-columns \
  --allow-ask \
  --name q19-3x3 \
  ${DRY_RUN:+--dry-run} \
  "$@"
