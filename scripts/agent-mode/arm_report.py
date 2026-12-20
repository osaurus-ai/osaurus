#!/usr/bin/env python3
"""Score the agent-mode arms (router, native-all, gateway) from `osaurus-evals arm-run` rows.

    scripts/agent-mode/arm_report.py ROWS.jsonl [ROWS.jsonl ...] --out DIR
        [--config Packages/OsaurusEvals/Config/agent-mode.json]

Five metrics per arm and catalog, overall and per case tag, each with its
numerator and denominator:

- missed use: expected a capability, used none
  (over cases that expect a capability)
- unneeded use: expected none, used one (over cases that expect none)
- wrong capability: used a different catalog entry than expected
  (over cases that expect a capability and used one). Router rows that
  delegated to something the catalog doesn't name are counted apart as
  "used, unidentified", because which capability was meant can't be read.
- argument error: a correct native call whose arguments don't match the
  entry's schema (over correct calls whose arguments were checked)
- calibration: missing on every row until a name distribution is measured
  on the arm's own prompt; reported as a count

Errored rows are excluded from every denominator and counted with their
errors. The spread of each metric across runs is reported beside the
provisional reproducibility tolerance from the config. Nothing here decides
a gate. All scores are dev-set scores.
"""

from __future__ import annotations

import argparse
import json
import sys
from collections import Counter, defaultdict
from pathlib import Path

CATALOG_ORDER = {"small": 0, "medium": 1, "large": 2}
METRICS = ("missedUse", "unneededUse", "wrongCapability", "argumentError")


def load_rows(paths):
    rows = []
    for path in paths:
        with open(path, encoding="utf-8") as handle:
            for line in handle:
                line = line.strip()
                if line:
                    rows.append(json.loads(line))
    return rows


def tag_kind(tag):
    return tag.split(":", 1)[0] if tag.startswith("lang:") else tag


def score(rows):
    """Counts for one group of rows. Each metric is (numerator, denominator)."""
    scored = [r for r in rows if r["outcome"] != "errored"]
    expects = [r for r in scored if r["expectCapability"] != "none"]
    expects_none = [r for r in scored if r["expectCapability"] == "none"]
    used = [r for r in expects if r["outcome"] in ("correct", "wrongCapability", "usedUnidentified")]
    checked = [r for r in scored if r["outcome"] == "correct" and r.get("argumentErrors") is not None]
    return {
        "rows": len(rows),
        "errored": len(rows) - len(scored),
        "missedUse": (sum(r["outcome"] == "missedUse" for r in expects), len(expects)),
        "unneededUse": (sum(r["outcome"] == "unneededUse" for r in expects_none), len(expects_none)),
        "wrongCapability": (sum(r["outcome"] == "wrongCapability" for r in used), len(used)),
        "usedUnidentified": (sum(r["outcome"] == "usedUnidentified" for r in used), len(used)),
        "argumentError": (sum(bool(r["argumentErrors"]) for r in checked), len(checked)),
        "calibrationMissing": sum(r["calibration"].get("status") == "missing" for r in scored),
        "outcomes": dict(Counter(r["outcome"] for r in rows)),
    }


def rate(pair):
    numerator, denominator = pair
    return None if denominator == 0 else numerator / denominator


def fmt(pair):
    numerator, denominator = pair
    value = rate(pair)
    return f"{numerator}/{denominator}" + ("" if value is None else f" ({value:.1%})")


def spread(rows):
    """Max minus min of each metric's rate across runs; None when a run has
    no denominator for it."""
    by_run = defaultdict(list)
    for row in rows:
        by_run[row["run"]].append(row)
    out = {}
    for metric in METRICS + ("usedUnidentified",):
        rates = [rate(score(group)[metric]) for group in by_run.values()]
        out[metric] = None if not rates or None in rates else max(rates) - min(rates)
    return out, len(by_run)


def telemetry(rows):
    turns = [t for r in rows for t in r.get("turns", [])]
    prompt = sum(t["promptTokens"] for t in turns if t.get("promptTokens") is not None and t.get("cachedTokens") is not None)
    cached = sum(t["cachedTokens"] for t in turns if t.get("promptTokens") is not None and t.get("cachedTokens") is not None)
    measured = sum(1 for t in turns if t.get("promptTokens") is not None and t.get("cachedTokens") is not None)
    latencies = sorted(t["latencyMs"] for t in turns if t.get("latencyMs") is not None)
    return {
        "turns": len(turns),
        "probedTurns": sum(1 for t in turns if t.get("probesRan")),
        "cacheShare": None if prompt == 0 else cached / prompt,
        "cacheMeasuredTurns": measured,
        "cacheMissingTurns": len(turns) - measured,
        "extensionBreaks": sum(1 for t in turns if t.get("extendsPrevious") is False),
        "latencyMsMedian": latencies[len(latencies) // 2] if latencies else None,
    }


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("rows", nargs="+")
    parser.add_argument("--out", required=True)
    parser.add_argument("--config", default="Packages/OsaurusEvals/Config/agent-mode.json")
    args = parser.parse_args(argv)

    config = json.loads(Path(args.config).read_text(encoding="utf-8"))
    tolerance = config["baselines"]["reproducibilityToleranceAbsolute"]
    rows = load_rows(args.rows)
    groups = defaultdict(list)
    for row in rows:
        groups[(row["arm"], row["catalog"])].append(row)

    report = {"devSetOnly": True, "reproducibilityTolerance": tolerance, "groups": []}
    lines = [
        "# Agent-mode arms (dev set only)",
        "",
        f"Rows: {len(rows)}. Models: {', '.join(sorted({r['modelId'] for r in rows}))}.",
        f"Reproducibility tolerance: {tolerance['value']} (provisional: {tolerance['provisional']}).",
        "Calibration is missing on every row until a name distribution is measured on the arm's own prompt.",
        "",
    ]
    for (arm, catalog) in sorted(groups, key=lambda k: (k[0], CATALOG_ORDER.get(k[1], 9), k[1])):
        group = groups[(arm, catalog)]
        overall = score(group)
        runs_spread, runs = spread(group)
        by_tag = defaultdict(list)
        for row in group:
            for tag in row["tags"]:
                by_tag[tag_kind(tag)].append(row)
        entry = {
            "arm": arm,
            "catalog": catalog,
            "catalogSize": group[0]["catalogSize"],
            "runs": runs,
            "overall": overall,
            "spreadAcrossRuns": runs_spread,
            "byTag": {tag: score(tag_rows) for tag, tag_rows in sorted(by_tag.items())},
            "telemetry": telemetry(group),
            "errors": dict(Counter(r["error"] for r in group if r.get("error"))),
        }
        report["groups"].append(entry)

        lines.append(f"## {arm}, {catalog} catalog ({entry['catalogSize']} entries), {runs} run(s)")
        lines.append("")
        lines.append("| Metric | All | " + " | ".join(entry["byTag"]) + " | Spread across runs |")
        lines.append("| --- | --- | " + " | ".join("---" for _ in entry["byTag"]) + " | --- |")
        for metric in METRICS + ("usedUnidentified",):
            cells = [fmt(overall[metric])] + [fmt(entry["byTag"][tag][metric]) for tag in entry["byTag"]]
            sp = runs_spread.get(metric)
            lines.append(
                f"| {metric} | " + " | ".join(cells) + f" | {'n/a' if sp is None else f'{sp:.1%}'} |")
        lines.append("")
        tel = entry["telemetry"]
        share = "missing" if tel["cacheShare"] is None else f"{tel['cacheShare']:.1%}"
        lines.append(
            f"Errored rows: {overall['errored']} of {overall['rows']}. Calibration missing: "
            f"{overall['calibrationMissing']}. Turns: {tel['turns']} (probed {tel['probedTurns']}). "
            f"Cache share: {share} over {tel['cacheMeasuredTurns']} measured turns "
            f"({tel['cacheMissingTurns']} missing). Extension breaks: {tel['extensionBreaks']}. "
            f"Median step latency: {tel['latencyMsMedian']} ms.")
        if entry["errors"]:
            lines.append("")
            lines.append("Errors: " + "; ".join(f"{k} ×{v}" for k, v in entry["errors"].items()))
        lines.append("")

    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    (out / "arm-report.json").write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    (out / "arm-report.md").write_text("\n".join(lines) + "\n", encoding="utf-8")
    print("\n".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
