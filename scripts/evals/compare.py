#!/usr/bin/env python3
"""Compare baseline vs current OsaurusEvals report directories, trials passed per case.

Usage:
  compare.py --baseline DIR [DIR ...] --current DIR [DIR ...] [--prefix PREFIX | --model MODEL_ID]
             [--not-perfect] [--fail-on-regression]

Multiple --baseline or --current directories overlay left-to-right: later directories
override earlier ones per case id (useful when targeted reruns sit in separate folders).
"""

import argparse
import glob
import json
import os
import re
import sys

IGNORED_REPORT_NAMES = {"matrix.json", "diff.json", "SNAPSHOT.json", "plan.json"}


def prefixes_for(prefix: str | None, model: str | None) -> list[str]:
    if prefix:
        return [prefix]
    if model:
        label = model.replace("/", "-")
        return [f"llm-{label}-", f"{label}-"]
    return []


def cases_in(path: str) -> list[dict]:
    if path.endswith(".jsonl"):
        out = []
        with open(path, encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if not line:
                    continue
                try:
                    out.append(json.loads(line))
                except json.JSONDecodeError:
                    pass
        return out
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, dict) or "cases" not in data:
        return []
    return data.get("cases", [])


def strip_suite_name(filename: str, prefixes: list[str]) -> str | None:
    if filename in IGNORED_REPORT_NAMES:
        return None
    stem = re.sub(r"\.json(\.partial\.jsonl)?$", "", filename)
    if prefixes:
        for p in prefixes:
            if filename.startswith(p):
                return stem[len(p):]
        return None
    return stem


def collect(dirs: list[str], prefixes: list[str]) -> tuple[dict, dict]:
    """Return (table, sources) where table[suite][case_id] = (passed, trials, outcome) or None (skipped)."""
    table: dict[str, dict[str, tuple[int, int, str] | None]] = {}
    sources: dict[str, dict[str, str]] = {}
    for d in dirs:
        if not os.path.isdir(d):
            print(f"compare.py: WARNING: directory not found: {d}", file=sys.stderr)
            continue
        files = sorted(glob.glob(os.path.join(d, "*.json")))
        files += sorted(glob.glob(os.path.join(d, "*.json.partial.jsonl")))
        for f in files:
            name = os.path.basename(f)
            suite = strip_suite_name(name, prefixes)
            if not suite:
                continue
            for c in cases_in(f):
                cid = c["id"]
                if c.get("outcome") == "skipped":
                    table.setdefault(suite, {}).setdefault(cid, None)
                    sources.setdefault(suite, {}).setdefault(cid, os.path.basename(d.rstrip("/")))
                    continue
                trials = c.get("trials") or 1
                passed = c.get("trialsPassed")
                if passed is None:
                    passed = trials if c.get("outcome") == "passed" else 0
                table.setdefault(suite, {})[cid] = (int(passed), int(trials), c.get("outcome", "unknown"))
                sources.setdefault(suite, {})[cid] = os.path.basename(d.rstrip("/"))
    return table, sources


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Compare baseline vs current OsaurusEvals report dirs (trials passed per case)."
    )
    parser.add_argument(
        "--baseline",
        nargs="+",
        required=True,
        help="One or more baseline report dirs (later dirs override earlier ones per case).",
    )
    parser.add_argument(
        "--current",
        nargs="+",
        required=True,
        help="One or more current/regression report dirs (later dirs override earlier ones per case).",
    )
    group = parser.add_mutually_exclusive_group()
    group.add_argument(
        "--prefix",
        help="Filename prefix before <Suite>.json (e.g. llm-OsaurusAI-Raptor-0.7-4B-JANG_6M-).",
    )
    group.add_argument(
        "--model",
        help="Model ID (matches llm-<model-with-dashes>- and <model-with-dashes>- prefixes).",
    )
    parser.add_argument(
        "--not-perfect",
        action="store_true",
        help="Also print a summary of every current case with trialsPassed < trials.",
    )
    parser.add_argument(
        "--fail-on-regression",
        action="store_true",
        help="Exit 1 if any case has a lower trial pass rate in --current than in --baseline.",
    )
    args = parser.parse_args(argv)

    prefixes = prefixes_for(args.prefix, args.model)
    base, _ = collect(args.baseline, prefixes)
    reg, reg_sources = collect(args.current, prefixes)

    if not base and not reg:
        print("compare.py: no matching report files found.", file=sys.stderr)
        return 2

    tot_b = tot_r = den_b = den_r = 0
    regressions = 0

    for suite in sorted(set(base) | set(reg)):
        b, r = base.get(suite, {}), reg.get(suite, {})
        bp = sum(v[0] for v in b.values() if v)
        bt = sum(v[1] for v in b.values() if v)
        rp = sum(v[0] for v in r.values() if v)
        rt = sum(v[1] for v in r.values() if v)
        tot_b, den_b, tot_r, den_r = tot_b + bp, den_b + bt, tot_r + rp, den_r + rt
        print(f"\n{suite}: baseline {bp}/{bt}  current {rp}/{rt}")
        for cid in sorted(set(b) | set(r)):
            bv, rv = b.get(cid), r.get(cid)
            if bv == rv:
                continue
            bs = f"{bv[0]}/{bv[1]}" if bv else ("skip" if cid in b else "-")
            rs = f"{rv[0]}/{rv[1]} {rv[2]}" if rv else ("skip" if cid in r else "-")
            fb = bv[0] / bv[1] if bv else None
            fr = rv[0] / rv[1] if rv else None
            mark = ""
            if fb is not None and fr is not None:
                if fr < fb:
                    mark = "DOWN"
                    regressions += 1
                elif fr > fb:
                    mark = "up"
            if bs == rs.split(" ")[0] and not mark:
                continue
            print(f"  {mark:4} {cid}: {bs} -> {rs}")

    print(f"\nTOTAL trials: baseline {tot_b}/{den_b}  current {tot_r}/{den_r}")

    if args.not_perfect:
        print("\n--- Current not-perfect rows ---")
        for suite in sorted(reg):
            for cid, rv in sorted(reg[suite].items()):
                if rv is None:
                    continue
                if rv[0] < rv[1] or rv[2] != "passed":
                    src = reg_sources.get(suite, {}).get(cid, "")
                    print(f"  {suite} | {cid} {rv[0]}/{rv[1]} {rv[2]} [{src}]")

    if args.fail_on_regression and regressions > 0:
        print(f"\nFAIL: {regressions} regressed case(s).", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
