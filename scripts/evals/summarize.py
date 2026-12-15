#!/usr/bin/env python3
"""Summarize OsaurusEvals JSON reports: pass counts, telemetry, and failure notes.

Usage:
  summarize.py REPORT.json [REPORT2.json ...]
  summarize.py DIR [--prefix PREFIX | --model MODEL_ID] [--not-perfect]
"""

import argparse
import glob
import json
import os
import statistics
import sys
from collections import Counter

IGNORED_REPORT_NAMES = ("matrix.json", "diff.json", "SNAPSHOT.json", "plan.json")


def model_prefixes(model_id: str) -> list[str]:
    label = model_id.replace("/", "-")
    return [f"llm-{label}-", f"{label}-"]


def load_cases(path: str) -> tuple[dict, list[dict]]:
    if path.endswith(".jsonl"):
        cases = []
        with open(path, encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if not line:
                    continue
                try:
                    cases.append(json.loads(line))
                except json.JSONDecodeError:
                    pass
        return {}, cases
    with open(path, encoding="utf-8") as fh:
        report = json.load(fh)
    return report, report.get("cases", [])


def resolve_paths(paths: list[str], prefix: str | None, model: str | None) -> list[str]:
    prefixes = [prefix] if prefix else (model_prefixes(model) if model else [])
    resolved: list[str] = []
    for raw in paths:
        if os.path.isdir(raw):
            candidates = sorted(glob.glob(os.path.join(raw, "*.json")))
            for path in candidates:
                name = os.path.basename(path)
                if name in IGNORED_REPORT_NAMES or name.endswith(".partial.jsonl"):
                    continue
                if prefixes and not any(name.startswith(p) for p in prefixes):
                    continue
                resolved.append(path)
        else:
            resolved.append(raw)
    return resolved


def extract_telemetry_summary(cases: list[dict]) -> str:
    tps_vals: list[float] = []
    ttft_vals: list[float] = []
    rss_vals: list[float] = []
    for c in cases:
        if c.get("outcome") == "skipped":
            continue
        tel = c.get("telemetry") or {}
        tps = tel.get("decodeTokensPerSecond") or tel.get("decodeTokPerSec")
        if isinstance(tps, (int, float)) and tps > 0:
            tps_vals.append(float(tps))
        ttft = tel.get("timeToFirstTokenMs") or tel.get("ttftMs")
        if isinstance(ttft, (int, float)) and ttft > 0:
            ttft_vals.append(float(ttft))
        rss = tel.get("peakPhysFootprintMb") or tel.get("peakPhysicalFootprintMB")
        if isinstance(rss, (int, float)) and rss > 0:
            rss_vals.append(float(rss))
    parts: list[str] = []
    if tps_vals:
        parts.append(f"med {statistics.median(tps_vals):.1f} tok/s")
    if ttft_vals:
        parts.append(f"med TTFT {statistics.median(ttft_vals):.0f} ms")
    if rss_vals:
        parts.append(f"peak {max(rss_vals) / 1024:.2f} GiB")
    return f" [{', '.join(parts)}]" if parts else ""


def case_trials(c: dict) -> tuple[int, int]:
    trials = c.get("trials") or 1
    passed = c.get("trialsPassed")
    if passed is None:
        passed = trials if c.get("outcome") == "passed" else 0
    return int(passed), int(trials)


def summarize_report(path: str, *, show_all: bool, not_perfect: bool) -> tuple[int, int, int, int]:
    report, cases = load_cases(path)
    counts = Counter(c.get("outcome", "unknown") for c in cases)
    scored = sum(v for k, v in counts.items() if k != "skipped")
    passed_cases = counts.get("passed", 0)

    trials_passed = 0
    trials_total = 0
    for c in cases:
        if c.get("outcome") == "skipped":
            continue
        p, t = case_trials(c)
        trials_passed += p
        trials_total += t

    tel_str = extract_telemetry_summary(cases)
    trial_str = f", trials {trials_passed}/{trials_total}" if trials_total != scored else ""
    print(f"\n=== {os.path.basename(path)}: {passed_cases}/{scored} passed{trial_str}, {dict(counts)}{tel_str}")

    for c in cases:
        outcome = c.get("outcome", "unknown")
        p, t = case_trials(c)
        is_perfect = outcome == "passed" and p == t
        if outcome == "passed":
            if not show_all and not (not_perfect and not is_perfect):
                continue
        if outcome == "skipped":
            reason = (c.get("blocker") or {}).get("message") or ""
            print(f"  SKIP {c['id']}: {reason[:140]}")
            continue
        notes = c.get("notes") or []
        fails = [n for n in notes if n.startswith("FAIL") or n.startswith("ERROR")] or [
            n for n in notes if "fail" in n.lower() or "error" in n.lower()
        ]
        rate = f" ({p}/{t})" if t > 1 else ""
        print(f"  {outcome.upper()} {c['id']}{rate}")
        for n in fails[:3]:
            print(f"      {n[:300]}")

    return passed_cases, scored, trials_passed, trials_total


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Summarize OsaurusEvals JSON reports (counts, telemetry, non-passing notes)."
    )
    parser.add_argument("paths", nargs="+", help="Report JSON/.partial.jsonl files or run directories.")
    parser.add_argument("--prefix", help="Filename prefix filter when scanning directories.")
    parser.add_argument("--model", help="Model ID filter (matches llm-<label>- and <label>- prefixes).")
    parser.add_argument("--all", action="store_true", help="Also list passing cases.")
    parser.add_argument(
        "--not-perfect",
        action="store_true",
        help="Also list passing cases with <100%% trial pass rate (flaky rows).",
    )
    args = parser.parse_args(argv)

    paths = resolve_paths(args.paths, args.prefix, args.model)
    if not paths:
        print("summarize.py: no matching reports found.", file=sys.stderr)
        return 2

    tot_cp = tot_cs = tot_tp = tot_tt = 0
    for path in paths:
        cp, cs, tp, tt = summarize_report(path, show_all=args.all, not_perfect=args.not_perfect)
        tot_cp += cp
        tot_cs += cs
        tot_tp += tp
        tot_tt += tt

    if len(paths) > 1:
        trial_str = f" | trials {tot_tp}/{tot_tt}" if tot_tt != tot_cs else ""
        print(f"\nTOTAL ({len(paths)} reports): {tot_cp}/{tot_cs} cases passed{trial_str}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
