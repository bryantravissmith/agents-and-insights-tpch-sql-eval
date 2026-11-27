#!/usr/bin/env bash
# Run one interactive eval session in pi or agy's normal terminal UI so you can watch or screen-record it.
#
# Uses the exact same locked-down DuckDB tools, scratch working directory, and composed prompt as
# Grid v3; only the screen differs (interactive TUI instead of headless JSON).
# Quit the CLI once the agent submits (Ctrl+C twice in pi, /exit or Ctrl+C in agy). The run's query log,
# asks, and submitted SQL land in $OUT (default /tmp/orders-demo-run), and the answer is graded automatically.
#
# Examples:
#   ./watch-session.sh                                             # pi, h02, stakeholder, openai/gpt-6.1-sol
#   ./watch-session.sh terse openai/gpt-6.2-astra                  # pi, h02, terse, GPT-6.2 Astra
#   ./watch-session.sh stakeholder agy:gemini-4-neon-medium        # agy, h02, stakeholder, Gemini 4 Neon
#   ./watch-session.sh terse agy:gemini-3.8-flash-medium           # agy, h02, terse, Gemini 3.8 Flash
#   ASK_STEP=1 ./watch-session.sh terse agy:gemini-4-neon-medium   # asking reveals the next brief
#   ALLOW_ASK=1 ./watch-session.sh terse                           # asking is allowed (no reply)
#   PASTE=1 ./watch-session.sh terse agy:gemini-4-neon-medium      # copy prompt to clipboard, open CLI empty
#   QUESTION=questions/tpch-v3/q19.toml ./watch-session.sh spec agy:claude-opus-5-5-medium
set -euo pipefail

EVAL="$(cd "$(dirname "$0")" && pwd)"
LEVEL=${1:-stakeholder}
AGENT_ARG=${2:-openai/gpt-6.1-sol}
QUESTION=${QUESTION:-questions/tpch-hard-v3/h02.toml}
THINKING=${THINKING:-medium}
ALLOW_ASK=${ALLOW_ASK:-0}
ASK_STEP=${ASK_STEP:-0}
WORK=${WORK:-/tmp/orders-demo}
OUT=${OUT:-/tmp/orders-demo-run}

# Accept either HARNESS=agy MODEL or harness:model (e.g. agy:gemini-4-neon-medium, pi:openai/gpt-6.2-astra).
if [[ "$AGENT_ARG" == agy:* ]]; then
  HARNESS=agy
  MODEL=${AGENT_ARG#agy:}
elif [[ "$AGENT_ARG" == pi:* ]]; then
  HARNESS=pi
  MODEL=${AGENT_ARG#pi:}
else
  HARNESS=${HARNESS:-pi}
  MODEL=$AGENT_ARG
fi

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.duckdb/cli/latest:$PATH"

if [[ "$HARNESS" == "pi" ]]; then
  if ! command -v pi >/dev/null 2>&1; then
    echo "Error: 'pi' CLI is not on PATH." >&2
    exit 1
  fi
  if ! command -v duckdb >/dev/null 2>&1; then
    echo "Error: 'duckdb' CLI is not on PATH (required by extensions/duckdb-tools.ts)." >&2
    echo "Install it with:  brew install duckdb" >&2
    exit 1
  fi
elif [[ "$HARNESS" == "agy" ]]; then
  if ! command -v agy >/dev/null 2>&1; then
    echo "Error: 'agy' CLI is not on PATH." >&2
    exit 1
  fi
else
  echo "Error: unsupported HARNESS '$HARNESS' (use pi or agy)." >&2
  exit 1
fi

rm -rf "$WORK" "$OUT"
mkdir -p "$WORK" "$OUT"

# Compose the exact Grid v3 prompt, write ask_steps.json to $OUT (never $WORK), and prepare agy plugin/grants.
PROMPT=$(cd "$EVAL" && uv run --quiet --with duckdb python -c "
import json, subprocess, sys
from pathlib import Path
from evalkit import harnesses, load_question, runner

q_path = Path(sys.argv[1])
level = sys.argv[2]
harness_name = sys.argv[3]
model = sys.argv[4]
allow_ask = sys.argv[5] == '1'
ask_step = sys.argv[6] == '1'
work_dir = Path(sys.argv[7])
out_dir = Path(sys.argv[8])

(t,) = load_question(q_path, [level])
(t,) = runner.instructed([t], declare_columns=True, allow_ask=allow_ask, ask_step=ask_step)
db_path = runner.resolve_db(t)
steps_path = None
if ask_step:
    steps_path = out_dir / 'ask_steps.json'
    steps_path.write_text(json.dumps(list(t.next_briefs), indent=2))
(out_dir / 'db_path.txt').write_text(str(db_path))
(out_dir / 'prompt.md').write_text(t.prompt + '\n')

# Fresh git root prevents ancestor context discovery (matches runner.py).
subprocess.run(['git', 'init', '-q'], cwd=work_dir, check=True)

if harness_name == 'agy':
    ctx = harnesses.RunContext(
        prompt=t.prompt,
        model=model,
        work_dir=work_dir,
        run_dir=out_dir,
        db=db_path,
        notes=None,
        max_turns=40,
        timeout_s=600,
        declare=True,
        allow_ask=allow_ask or ask_step,
        ask_steps=steps_path,
    )
    harnesses.Antigravity().prepare(ctx)
    # Point mcp_config.json directly at the cached Python interpreter (skips uv wrapper cold-start
    # so agy connects audit_audit in ~0.3s instead of ~9s).
    mcp_path = work_dir / '.agents' / 'plugins' / 'audit' / 'mcp_config.json'
    mcp_cfg = json.loads(mcp_path.read_text())
    env_dirs = sorted(
        (Path.home() / '.cache' / 'uv' / 'environments-v2').glob('mcp-server-*'),
        key=lambda p: p.stat().st_mtime,
        reverse=True,
    )
    fast_py = next((d / 'bin' / 'python' for d in env_dirs if (d / 'bin' / 'python').exists()), None)
    if fast_py:
        mcp_cfg['mcpServers']['audit']['command'] = str(fast_py)
        mcp_cfg['mcpServers']['audit']['args'] = [str(Path(sys.argv[9]) / 'mcp_server.py')]
    else:
        mcp_cfg['mcpServers']['audit']['args'] = ['run', '--offline', '--quiet', str(Path(sys.argv[9]) / 'mcp_server.py')]
    mcp_path.write_text(json.dumps(mcp_cfg, indent=2))

print(t.prompt)
" "$QUESTION" "$LEVEL" "$HARNESS" "$MODEL" "$ALLOW_ASK" "$ASK_STEP" "$WORK" "$OUT" "$EVAL")

DB_PATH="$(cat "$OUT/db_path.txt")"

# In interactive `agy -i`, the initial prompt can dispatch before the workspace plugin's MCP server
# (`uv run mcp_server.py`) finishes its stdio handshake. Defaulting agy to clipboard-paste lets the
# TUI connect `audit_audit` first (and looks great on screen recordings). Set SEND=1 to force -i.
if [[ "$HARNESS" == "agy" && -z "${SEND:-}" && -z "${PASTE:-}" ]]; then
  PASTE=1
fi

if [[ "$HARNESS" == "agy" ]]; then
  # Pre-warm uv's PEP 723 environment for mcp_server.py so agy's MCP handshake is near-instant.
  (cd "$EVAL" && uv run --quiet --with duckdb --with 'mcp<2' python -c "import duckdb, mcp" >/dev/null 2>&1) || true
fi

if [[ -n "${PASTE:-}" ]]; then
  printf '%s' "$PROMPT" | pbcopy
  printf '\n%s\n\n(copied to the clipboard: wait ~2s for agy/MCP to connect, then paste with Cmd+V and press Enter)\n\n' "$PROMPT"
fi

read -r -p "Press Enter to open $HARNESS ($MODEL | $QUESTION | $LEVEL)... "

if [[ "$HARNESS" == "pi" ]]; then
  PI_ENV=(
    "AUDIT_DB=$DB_PATH"
    "AUDIT_OUT=$OUT"
    "AUDIT_DECLARE=1"
  )
  if [[ "$ALLOW_ASK" == "1" || "$ASK_STEP" == "1" ]]; then
    PI_ENV+=("AUDIT_ASK=1")
  fi
  if [[ "$ASK_STEP" == "1" ]]; then
    PI_ENV+=("AUDIT_ASK_STEPS=$OUT/ask_steps.json")
  fi

  FIRST=(-- "$PROMPT")
  if [[ -n "${PASTE:-}" ]]; then
    FIRST=()
  fi

  (
    cd "$WORK"
    env "${PI_ENV[@]}" \
      pi --no-session --no-builtin-tools --no-extensions --no-skills --no-prompt-templates --no-context-files \
      --no-mcp --no-approve -e "$EVAL/extensions/duckdb-tools.ts" --model "$MODEL" --thinking "$THINKING" \
      ${FIRST[@]+"${FIRST[@]}"}
  ) || true
else
  AGY_ARGS=(
    --model "$MODEL"
    --project aai-evals
    --sandbox
  )
  if [[ -z "${PASTE:-}" ]]; then
    AGY_ARGS+=(-i "$PROMPT")
  fi
  (
    cd "$WORK"
    agy "${AGY_ARGS[@]}"
  ) || true
fi

echo
if [[ -f "$OUT/answer.sql" ]]; then
  echo "Submitted: $OUT/answer.sql"
  (cd "$EVAL" && uv run --quiet --with duckdb python -c "
import sys
from pathlib import Path
from evalkit import load_question, runner

(t,) = load_question(Path(sys.argv[1]), [sys.argv[2]])
out_dir = Path(sys.argv[3])
sql = (out_dir / 'answer.sql').read_text()
declared = runner.read_declaration(out_dir)
g, ref, decl = runner.grade_task(sql, declared, t, runner.resolve_db(t))
status = 'PASS' if g.correct else 'MISS'
detail = f' — {g.detail}' if g.detail else ''
print(f'Grade:     {status} ({g.verdict}, {g.rows_got}/{g.rows_expected} rows){detail}')
" "$QUESTION" "$LEVEL" "$OUT")
else
  echo "Nothing was submitted."
fi
echo "Queries:   $OUT/queries.log"
if [[ -f "$OUT/asks.jsonl" ]]; then
  echo "Asks:      $OUT/asks.jsonl"
fi
