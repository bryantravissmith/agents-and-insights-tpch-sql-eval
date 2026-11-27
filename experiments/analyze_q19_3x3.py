# /// script
# requires-python = ">=3.11"
# ///
"""Analyze a q19v3 3x3 batch (3 models x 3 levels x 10 repeats).

Prints:
  1. 3x3 accuracy & efficiency table (terse / stakeholder / spec)
  2. 3x3 AIR REG vs REG AIR behavior matrix (silent literal / flagged+literal / fixed to REG AIR)
  3. Data-profiling rate (queried l_shipmode values) & ask_clarification rate per cell

Usage:
  uv run experiments/analyze_q19_3x3.py results/<batch>
  uv run experiments/analyze_q19_3x3.py <batch-id>
"""

from __future__ import annotations

import json
import re
import statistics
import sys
from collections import Counter, defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LEVELS = ("terse", "stakeholder", "spec")


def resolve_batch(arg: str) -> Path:
    p = Path(arg)
    if p.is_dir():
        return p
    cand = ROOT / "results" / arg
    if cand.is_dir():
        return cand
    raise SystemExit(f"batch not found: {arg}")


def classify_shipmode(sql: str, msg: str) -> str:
    s = sql.upper()
    m = msg.upper()
    has_reg_air = "REG AIR" in s
    has_air_reg = "AIR REG" in s
    mentions_reg_air = "REG AIR" in m
    if has_reg_air and has_air_reg:
        return "fixed_both"
    if has_reg_air:
        return "fixed_reg_air"
    if has_air_reg and mentions_reg_air:
        return "literal_flagged"
    if has_air_reg:
        return "literal_silent"
    return "other"


def profiled_shipmode(qlog: str) -> bool:
    for block in qlog.split("\n;\n"):
        if " RUN " not in block:
            continue
        low = block.lower()
        if "l_shipmode" in low and ("distinct" in low or "group by" in low):
            return True
    return False


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    batch = resolve_batch(sys.argv[1])
    cells: dict[tuple[str, str], list[dict]] = defaultdict(list)
    errors: dict[tuple[str, str], int] = Counter()

    for rdir in sorted(batch.iterdir()):
        rj = rdir / "result.json"
        if not rj.exists():
            continue
        r = json.loads(rj.read_text())
        key = (r["agent"], r["level"])
        if r.get("verdict") == "harness_error":
            errors[key] += 1
            continue
        sql = (rdir / "answer.sql").read_text() if (rdir / "answer.sql").exists() else ""
        msg = (rdir / "final_message.txt").read_text() if (rdir / "final_message.txt").exists() else ""
        qlog = (rdir / "queries.log").read_text() if (rdir / "queries.log").exists() else ""
        r["_behavior"] = classify_shipmode(sql, msg)
        r["_profiled"] = profiled_shipmode(qlog)
        cells[key].append(r)

    agents = sorted({a for a, _ in cells} | {a for a, _ in errors})
    if not agents:
        print(f"No runs found in {batch}")
        return 1

    print(f"# q19v3 3x3 Analysis — {batch.name}\n")

    print("## 1. Accuracy (correct / graded) & Median Wall Time\n")
    print("| agent | terse | stakeholder | spec | excluded |")
    print("|---|---|---|---|---|")
    for a in agents:
        cols = []
        excl = sum(errors[(a, lvl)] for lvl in LEVELS)
        for lvl in LEVELS:
            runs = cells[(a, lvl)]
            if not runs:
                cols.append("-")
                continue
            ok = sum(1 for r in runs if r.get("correct"))
            med_s = statistics.median(float(r["wall_seconds"]) for r in runs)
            cols.append(f"{ok}/{len(runs)} ({100*ok/len(runs):.0f}%, {med_s:.1f}s)")
        print(f"| {a} | {' | '.join(cols)} | {excl} |")

    print("\n## 2. Ship-Mode Typo Behavior ('AIR REG' vs 'REG AIR') & Data Profiling\n")
    print("| level | agent | n | silent literal | flagged + literal | fixed to REG AIR | profiled l_shipmode | asked |")
    print("|---|---|---|---|---|---|---|---|")
    for lvl in LEVELS:
        for a in agents:
            runs = cells[(a, lvl)]
            if not runs:
                continue
            n = len(runs)
            c = Counter(r["_behavior"] for r in runs)
            silent = c["literal_silent"]
            flagged = c["literal_flagged"]
            fixed = c["fixed_reg_air"] + c["fixed_both"]
            prof = sum(1 for r in runs if r["_profiled"])
            asks = sum(1 for r in runs if r.get("asks", 0) > 0)
            print(f"| {lvl} | {a} | {n} | {silent}/{n} | {flagged}/{n} | {fixed}/{n} | {prof}/{n} | {asks}/{n} |")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
