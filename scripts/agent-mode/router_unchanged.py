#!/usr/bin/env python3
"""Compare router-mode suite results on a branch with the main reference.

    scripts/agent-mode/router_unchanged.py BRANCH_DIR MAIN_DIR --out DIR
        [--config Packages/OsaurusEvals/Config/agent-mode.json]

Each DIR holds one folder per suite (Orchestrator, AgentLoop,
AgentLoopFrontier) with that suite's `osaurus-evals run --repeat N` report,
`<Suite>/<Suite>.json`. Per suite, the pass rate is trials passed over trials
run, across cases that ran on both sides. A suite counts as changed when
that rate drops more than `routerUnchanged.passRateToleranceAbsolute` below
the reference, when any case passes every trial on main and fails every
trial on the branch, or when the two sides skip different cases. Any
change is a stop condition. A rise beyond the tolerance is reported and is
not a stop (owner, Dec 25). All scores are dev-set scores.
"""

from __future__ import annotations

import argparse
import json
import math
import pathlib
import sys

SUITES = ["Orchestrator", "AgentLoop", "AgentLoopFrontier"]


def load_cases(root: pathlib.Path, suite: str) -> dict[str, dict]:
    path = root / suite / f"{suite}.json"
    report = json.loads(path.read_text())
    return {case["id"]: case for case in report["cases"]}


def ran(case: dict) -> bool:
    return case.get("outcome") not in ("skipped",) and (case.get("trials") or 0) > 0


def two_proportion_z(p1: int, n1: int, p2: int, n2: int) -> float | None:
    if not n1 or not n2:
        return None
    pooled = (p1 + p2) / (n1 + n2)
    se = math.sqrt(pooled * (1 - pooled) * (1 / n1 + 1 / n2))
    return None if se == 0 else (p1 / n1 - p2 / n2) / se


def compare(branch: pathlib.Path, main: pathlib.Path, tolerance: float, names: list[str] = SUITES) -> dict:
    suites = []
    for suite in names:
        b, m = load_cases(branch, suite), load_cases(main, suite)
        skipped_b = sorted(i for i, c in b.items() if c.get("outcome") == "skipped")
        skipped_m = sorted(i for i, c in m.items() if c.get("outcome") == "skipped")
        both = sorted(i for i in set(b) & set(m) if ran(b[i]) and ran(m[i]))
        only_one = sorted((set(b) ^ set(m)) | {i for i in set(b) & set(m) if ran(b[i]) != ran(m[i])})
        bp = sum(b[i]["trialsPassed"] for i in both)
        bn = sum(b[i]["trials"] for i in both)
        mp = sum(m[i]["trialsPassed"] for i in both)
        mn = sum(m[i]["trials"] for i in both)
        rate_b = bp / bn if bn else None
        rate_m = mp / mn if mn else None
        delta = None if rate_b is None or rate_m is None else rate_b - rate_m
        flips = [
            i for i in both
            if m[i]["trialsPassed"] == m[i]["trials"] and b[i]["trialsPassed"] == 0
        ]
        moved = [
            {"case": i, "main": f'{m[i]["trialsPassed"]}/{m[i]["trials"]}',
             "branch": f'{b[i]["trialsPassed"]}/{b[i]["trials"]}'}
            for i in both
            if m[i]["trialsPassed"] * b[i]["trials"] != b[i]["trialsPassed"] * m[i]["trials"]
        ]
        reasons = []
        if delta is not None and delta < -tolerance:
            reasons.append(f"pass rate dropped {delta:+.4f}, beyond the {tolerance} tolerance")
        rose = delta is not None and delta > tolerance
        if flips:
            reasons.append(f"{len(flips)} case(s) pass every trial on main and fail every trial here")
        if skipped_b != skipped_m:
            reasons.append("the two sides skip different cases")
        if only_one:
            reasons.append(f"{len(only_one)} case(s) ran on only one side")
        suites.append({
            "suite": suite,
            "casesCompared": len(both),
            "branch": {"passed": bp, "trials": bn, "rate": rate_b},
            "main": {"passed": mp, "trials": mn, "rate": rate_m},
            "delta": delta,
            "twoProportionZ": two_proportion_z(bp, bn, mp, mn),
            "skippedBranch": len(skipped_b),
            "skippedMain": len(skipped_m),
            "ranOnOneSideOnly": only_one,
            "allPassToAllFail": flips,
            "casesThatMoved": moved,
            "roseBeyondTolerance": rose,
            "changed": bool(reasons),
            "reasons": reasons,
        })
    return {"devSetOnly": True, "tolerance": tolerance, "changed": any(s["changed"] for s in suites), "suites": suites}


def markdown(result: dict, branch: pathlib.Path, main: pathlib.Path) -> str:
    lines = [
        "# Router-unchanged check (dev-set scores)",
        "",
        f"Branch: `{branch}`. Main reference: `{main}`. Tolerance: {result['tolerance']} absolute (provisional).",
        "",
        "| Suite | Cases compared | Branch passed/trials | Main passed/trials | Delta | z | Skipped (branch/main) | Verdict |",
        "| --- | --- | --- | --- | --- | --- | --- | --- |",
    ]
    def verdict(s: dict) -> str:
        if s["changed"]:
            return "CHANGED: " + "; ".join(s["reasons"])
        return "ROSE beyond the tolerance (reported, not a stop)" if s["roseBeyondTolerance"] else "unchanged"

    for s in result["suites"]:
        def rate(side):
            r = s[side]
            return f'{r["passed"]}/{r["trials"]} ({r["rate"]:.3f})' if r["rate"] is not None else "n/a"
        z = s["twoProportionZ"]
        lines.append(
            f'| {s["suite"]} | {s["casesCompared"]} | {rate("branch")} | {rate("main")} | '
            f'{s["delta"]:+.4f} | {"n/a" if z is None else f"{z:+.2f}"} | {s["skippedBranch"]}/{s["skippedMain"]} | '
            f'{verdict(s)} |'
            if s["delta"] is not None else
            f'| {s["suite"]} | {s["casesCompared"]} | n/a | n/a | n/a | n/a | {s["skippedBranch"]}/{s["skippedMain"]} | '
            f'{verdict(s)} |')
    for s in result["suites"]:
        if s["casesThatMoved"]:
            lines += ["", f'## {s["suite"]}: cases whose pass fraction moved', "",
                      "| Case | Main | Branch |", "| --- | --- | --- |"]
            lines += [f'| `{c["case"]}` | {c["main"]} | {c["branch"]} |' for c in s["casesThatMoved"]]
    rose = [s["suite"] for s in result["suites"] if s["roseBeyondTolerance"]]
    overall = "CHANGED (stop condition)" if result["changed"] else "no drop beyond the tolerance"
    lines += ["", f'Overall: {overall}{"; rose beyond it: " + ", ".join(rose) if rose else ""}.']
    return "\n".join(lines) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("branch", type=pathlib.Path)
    parser.add_argument("main", type=pathlib.Path)
    parser.add_argument("--out", type=pathlib.Path, required=True)
    parser.add_argument("--config", type=pathlib.Path, default=pathlib.Path("Packages/OsaurusEvals/Config/agent-mode.json"))
    parser.add_argument("--suites", default=",".join(SUITES), help="comma-separated subset, for a partial check")
    args = parser.parse_args()
    tolerance = json.loads(args.config.read_text())["routerUnchanged"]["passRateToleranceAbsolute"]["value"]
    result = compare(args.branch, args.main, tolerance, args.suites.split(","))
    args.out.mkdir(parents=True, exist_ok=True)
    (args.out / "router-unchanged.json").write_text(json.dumps(result, indent=2) + "\n")
    (args.out / "router-unchanged.md").write_text(markdown(result, args.branch, args.main))
    print(markdown(result, args.branch, args.main))
    return 1 if result["changed"] else 0


if __name__ == "__main__":
    sys.exit(main())
