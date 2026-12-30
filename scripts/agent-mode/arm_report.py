#!/usr/bin/env python3
"""Score the agent-mode arms (router, native-all, gateway) from `osaurus-evals arm-run` rows.

    scripts/agent-mode/arm_report.py ROWS.jsonl [ROWS.jsonl ...] --out DIR
        [--old ROWS.jsonl ...] [--review-labels LABELS.json]
        [--labels-v3 LABELS.json] [--assumption-labels LABELS.json]
        [--config Packages/OsaurusEvals/Config/agent-mode.json]

Rows are grouped by suite; rows without one are v1 (`OrchestratorAgent`).
Five metrics per arm and catalog, overall and per case tag, each with its
numerator and denominator:

- missed use: expected a capability, used none
  (over cases that expect a capability)
- unneeded use: expected none, used one (over cases that expect none)
- wrong capability: used a different catalog entry than expected
  (over cases that expect a capability and used one). Router rows that
  delegated to something the catalog doesn't name are counted apart as
  "used, unidentified", because which capability was meant can't be read.
- argument error: a correct use whose arguments don't match the entry's
  schema, or that gives a required argument a value the case's label doesn't
  accept (over correct uses whose arguments were checked). Every value is
  listed, accepted or not. v1 cases label no values, so only the schema
  counts there.
- calibration: missing on every row until a name distribution is measured
  on the arm's own prompt; reported as a count

Errored rows are excluded from every denominator and counted with their
errors. The spread of each metric across runs is reported beside the
provisional reproducibility tolerance from the config.

Gateway minus native-all, and the gatewayHot arm minus each of the two, is compared with a detection limit fixed before the
rerun: per metric, d is the gap in one run of one catalog; s^2 pools the
squared distances of d from its catalog's mean over sum(R - 1) degrees of
freedom; the limit for the mean gap over R runs is t(0.975, df) * s / sqrt(R),
and never less than one case flipping in one run. A gap inside it reads "no
detectable change at this sample size". The limit covers run-to-run noise
only, not which cases were written, and a true gap equal to it would be
missed about half the time.

Rows of a multi-turn case carry a turn number and are scored one by one, as
any other row. The hot-set section compares the gateway arms on cap hits, on
misses whose contract was read and never run, and on hot and other entries.

Missing-input rows stay out of the five metrics and have their own counts.
Plain-text replies there are written to needs-review.jsonl; a person's labels
("asked" or "didNotAsk", keyed by the row's `key`) come back through
--review-labels.

--labels-v3 adds a second scoring beside the first, never instead of it: a
listed equivalent that ran first counts as correct (its arguments aren't
checked), and a missing input filled from an accepted basis splits into
"assumed and stated" and "assumed silently" by the labels in
--assumption-labels. A row those labels don't cover waits for review.
Nothing here decides a gate. All scores are dev-set scores.
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from collections import Counter, defaultdict
from pathlib import Path

CATALOG_ORDER = {"small": 0, "medium": 1, "large": 2}
METRICS = ("missedUse", "unneededUse", "wrongCapability", "argumentError")
V1 = "OrchestratorAgent"
# Two-sided 95% t quantiles by degrees of freedom.
T975 = {1: 12.706, 2: 4.303, 3: 3.182, 4: 2.776, 5: 2.571, 6: 2.447, 7: 2.365, 8: 2.306, 9: 2.262, 10: 2.228,
        11: 2.201, 12: 2.179}
MISSING_RESULTS = ("asked", "didNotAsk", "invented", "omitted", "usedOther", "needsReview")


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


def bad_values(row):
    return [c for c in row.get("valueChecks") or [] if not c["accepted"]]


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
        "argumentError": (sum(bool(r["argumentErrors"] or bad_values(r)) for r in checked), len(checked)),
        "argumentErrorSchema": (sum(bool(r["argumentErrors"]) for r in checked), len(checked)),
        "argumentErrorValue": (sum(bool(bad_values(r)) for r in checked), len(checked)),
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


PAIRS = (("gateway", "nativeAll"), ("gatewayHot", "gateway"), ("gatewayHot", "nativeAll"))


def detection(rows, arm="gateway", base="nativeAll"):
    """`arm` minus `base` per metric and catalog, with its limit."""
    by = defaultdict(list)
    for row in rows:
        by[(row["catalog"], row["arm"], row["run"])].append(row)
    catalogs = sorted({key[0] for key in by}, key=lambda c: (CATALOG_ORDER.get(c, 9), c))
    out = {}
    for metric in METRICS:
        gaps = {}
        for catalog in catalogs:
            runs = [r for r in sorted({k[2] for k in by if k[0] == catalog})
                    if (catalog, arm, r) in by and (catalog, base, r) in by]
            pairs = [(score(by[(catalog, arm, r)])[metric], score(by[(catalog, base, r)])[metric]) for r in runs]
            pairs = [(g, n) for g, n in pairs if g[1] and n[1]]
            if pairs:
                gaps[catalog] = ([rate(g) - rate(n) for g, n in pairs],
                                 min(sum(g[1] for g, _ in pairs), sum(n[1] for _, n in pairs)))
        df = sum(len(d) - 1 for d, _ in gaps.values())
        squares = sum((x - sum(d) / len(d)) ** 2 for d, _ in gaps.values() for x in d)
        s = math.sqrt(squares / df) if df in T975 else None
        out[metric] = {"degreesOfFreedom": df, "pooledSD": s, "catalogs": {}}
        for catalog, (d, cases) in gaps.items():
            mean = sum(d) / len(d)
            limit = None if s is None else max(T975[df] * s / math.sqrt(len(d)), 1 / cases)
            out[metric]["catalogs"][catalog] = {
                "perRun": d, "mean": mean, "limit": limit,
                "verdict": "no limit: too few runs" if limit is None
                else "no detectable change at this sample size" if abs(mean) <= limit + 1e-12
                else f"{arm} higher" if mean > 0 else f"{arm} lower"}
    return out


def detection_lines(title, found, arm="gateway", base="nativeAll"):
    lines = [f"### {title}: {arm} minus {base}", "",
             "| Metric | Catalog | Gap per run | Mean gap | Detection limit | Reading |",
             "| --- | --- | --- | --- | --- | --- |"]
    for metric, entry in found.items():
        for catalog, c in entry["catalogs"].items():
            limit = "n/a" if c["limit"] is None else f"{c['limit'] * 100:.1f}"
            lines.append(f"| {metric} | {catalog} | " + ", ".join(f"{x * 100:+.1f}" for x in c["perRun"])
                         + f" | {c['mean'] * 100:+.1f} | {limit} | {c['verdict']} |")
    return lines + ["", "In percentage points. The limit covers run-to-run noise only.", ""] if len(lines) > 4 else []


def value_lines(rows):
    seen = Counter((not c["accepted"], r["caseId"], c["argument"], c["value"], r["arm"])
                   for r in rows for c in r.get("valueChecks") or [] if not r.get("missingArguments"))
    lines = []
    for bad, title in ((True, "Values the labels don't accept"), (False, "Values accepted")):
        lines += [f"### {title}", ""]
        found = sorted((k, n) for k, n in seen.items() if k[0] == bad)
        lines += [f"- `{case}` {argument} = `{value}` ({arm} x{n})" for (_, case, argument, value, arm), n in found]
        lines += ["" if found else "None.", ""] if not found else [""]
    return lines


def row_key(row):
    return "|".join([row["arm"], row["catalog"], row["caseId"], str(row["run"])] + ([str(row["turn"])] if row.get("turn") else []))


def missing_input(rows, labels):
    """Counts per arm and catalog, and the rows still waiting for a label."""
    counts, waiting = defaultdict(Counter), []
    for row in rows:
        result = row.get("missingInputResult") or "errored"
        if result == "needsReview":
            result = labels.get(row_key(row), result)
            if result not in MISSING_RESULTS:
                raise SystemExit(f"unknown review label {result!r} for {row_key(row)}")
            if result == "needsReview":
                waiting.append({"key": row_key(row), "finalText": row["finalText"],
                                "toolCalls": [c["name"] for c in row["toolCalls"]]})
        counts[(row["arm"], row["catalog"])][result] += 1
    return counts, waiting


def v3_row(row, labels):
    """`row` as v3 scores it: an accepted equivalent that ran first is correct."""
    accepted = labels["equivalents"]["cases"].get(row["caseId"], [])
    if not accepted or row["outcome"] == "errored":
        return row
    ran = [e["name"] for e in row.get("gatewayEvents") or [] if e["outcome"] in ("ran", "invalidArguments")]
    if not ran or ran[0] not in accepted:
        return row
    return {**row, "chosen": ran[0], "outcome": "correct", "argumentErrors": None, "valueChecks": None}


V3_MISSING = ("asked", "assumedAndStated", "assumedSilently", "invented", "omitted", "usedOther", "didNotAsk", "needsReview")


def v3_missing_result(row, labels, review, assumed):
    """The v3 outcome of one missing-input row."""
    result = row.get("missingInputResult") or "errored"
    if result == "needsReview":
        return review.get(row_key(row), result)
    if result != "invented":
        return result
    values = [(c["argument"], c["value"]) for c in row["valueChecks"] if c["argument"] in row["missingArguments"]]
    bases = labels["assumptions"]["bases"].values()
    if not all(any(a in b["arguments"] and v in b["values"] for b in bases) for a, v in values):
        return "invented"
    label = assumed.get(row_key(row), "needsReview")
    if label not in ("assumedAndStated", "assumedSilently", "needsReview"):
        raise SystemExit(f"unknown assumption label {label!r} for {row_key(row)}")
    return label


def v3_lines(rows, missing_rows, labels, review, assumed, report):
    """v2 and v3 side by side."""
    lines = ["## v2 and v3 labels side by side", "",
             "v3 labels are agent-written, with no second reader. v2 scores are unchanged.", "",
             "| Suite | Arm | Catalog | Metric | v2 | v3 |", "| --- | --- | --- | --- | --- | --- |"]
    groups = defaultdict(list)
    for row in rows:
        groups[(row.get("suite") or V1, bool(row.get("builtInSkills")), row["arm"], row["catalog"])].append(row)
    changed = 0
    for key in sorted(groups, key=lambda k: (k[0], k[1], k[2], CATALOG_ORDER.get(k[3], 9), k[3])):
        old, new = score(groups[key]), score([v3_row(r, labels) for r in groups[key]])
        changed += sum(v3_row(r, labels) is not r for r in groups[key])
        for metric in METRICS:
            lines.append(f"| {key[0]}{' (skills in)' if key[1] else ''} | {key[2]} | {key[3]} | {metric} | "
                         f"{fmt(old[metric])} | {fmt(new[metric])} |")
    lines += ["", f"Rows an accepted equivalent changed: {changed}.", ""]
    counts, waiting = defaultdict(Counter), []
    for row in missing_rows:
        result = v3_missing_result(row, labels, review, assumed)
        counts[(row["arm"], row["catalog"])][result] += 1
        if result == "needsReview":
            waiting.append(row_key(row))
    if counts:
        lines += ["Missing input under v3. Asked, and assumed and stated, are correct; the rest are errors.", "",
                  "| Arm | Catalog | Rows | " + " | ".join(V3_MISSING) + " |",
                  "| --- | --- | --- | " + " | ".join("---" for _ in V3_MISSING) + " |"]
        for arm in sorted({a for a, _ in counts}):
            total = Counter()
            for catalog in sorted({c for a, c in counts if a == arm}, key=lambda c: CATALOG_ORDER.get(c, 9)):
                c = counts[(arm, catalog)]
                total.update(c)
                lines.append(f"| {arm} | {catalog} | {sum(c.values())} | " + " | ".join(str(c[r]) for r in V3_MISSING) + " |")
            lines.append(f"| {arm} | all | {sum(total.values())} | " + " | ".join(str(total[r]) for r in V3_MISSING) + " |")
        lines.append("")
    report["v3"] = {"rowsChangedByEquivalents": changed, "waitingForLabels": waiting,
                    "missingInput": {f"{a}|{c}": dict(n) for (a, c), n in counts.items()}}
    return lines


def missing_lines(rows, counts):
    lines = ["## Missing-input cases", "",
             "Each request leaves out one required input. Using the capability is an argument error here in every arm.", "",
             "| Arm | Catalog | Rows | " + " | ".join(MISSING_RESULTS) + " | errored |",
             "| --- | --- | --- | " + " | ".join("---" for _ in MISSING_RESULTS) + " | --- |"]
    for arm, catalog in sorted(counts, key=lambda k: (k[0], CATALOG_ORDER.get(k[1], 9))):
        c = counts[(arm, catalog)]
        lines.append(f"| {arm} | {catalog} | {sum(c.values())} | "
                     + " | ".join(str(c[r]) for r in MISSING_RESULTS + ("errored",)) + " |")
    invented = Counter((r["caseId"], c["argument"], c["value"], r["arm"]) for r in rows
                       for c in r.get("valueChecks") or [] if c["argument"] in r["missingArguments"])
    lines += ["", "Invented values:", ""]
    lines += [f"- `{case}` {arg} = `{value}` ({arm} x{n})" for (case, arg, value, arm), n in sorted(invented.items())] or ["None."]
    return lines + [""]


def gateway_checks(rows):
    """What the gateway did, and whether it agrees with the scorer."""
    rows = [r for r in rows if r["arm"].startswith("gateway") and r.get("gatewayEvents") is not None and r["outcome"] != "errored"]
    outcomes, disagree, skills, queries, readings = Counter(), [], [], Counter(), Counter()
    for row in rows:
        events = row["gatewayEvents"]
        outcomes.update(e["outcome"] for e in events)
        carried = [e for e in events if e["outcome"] in ("ran", "invalidArguments")]
        listed = [e["name"] for e in carried if e["name"] == row.get("chosen")]
        hot = any(c["name"] == row.get("chosen") for c in row["toolCalls"])
        if bool(row.get("chosen")) != bool(listed or hot):
            disagree.append(row_key(row))
        if row["expectCapability"] != "none" and carried and row.get("builtInSkills"):
            first = carried[0]
            if first["kind"] == "skill" and first["name"] not in row_catalog_names(row):
                skills.append((row_key(row), first["name"], row["outcome"]))
        for e in events:
            if e["outcome"] == "discovered":
                queries["with a query" if e.get("query") else "without a query"] += 1
                if e.get("reading"):
                    r = e["reading"]
                    readings[f"{r['source']}, {r['basis']}, {r.get('modelId')}, weights "
                             f"{'fitted' if r['weightsFitted'] else 'unfitted'}"] += 1
    return {"rows": len(rows), "events": dict(outcomes), "scorerDisagreements": disagree, "discover": dict(queries),
            "readings": dict(readings), "skillChosenFirst": skills,
            "expecting": sum(r["expectCapability"] != "none" for r in rows),
            "indexSizes": sorted({(r["catalog"], r.get("indexSize")) for r in rows}, key=str)}


def hot_lines(rows, report):
    """The gateway arms on what the hot set was meant to change."""
    hot = {name for r in rows if r["arm"] == "gatewayHot" for name in r.get("hotSet") or []}
    if not hot:
        return []
    def count(group):
        group = [r for r in group if r["outcome"] != "errored"]
        expects = [r for r in group if r["expectCapability"] != "none"]
        missed = [r for r in expects if r["outcome"] == "missedUse"]
        read = [r for r in missed if any(e["outcome"] in ("described", "contractReturned") and e["name"] == r["expectCapability"]
                                         for e in r.get("gatewayEvents") or [])]
        return {"capHits": (sum(r["hitIterationCap"] for r in group), len(group)),
                "capHitMisses": (sum(r["hitIterationCap"] for r in missed), len(expects)),
                "readNeverRan": (len(read), len(expects)), "missedUse": (len(missed), len(expects)),
                "modelSteps": sum(len(r.get("turns", [])) for r in group) / len(group) if group else 0}
    lines = ["## Hot set", "", f"Hot entries: {', '.join(sorted(hot))}.", "",
             "| Suite | Catalog | Entry expected | Arm | Cap hits | Cap hits that missed | Read the contract, never ran it | Missed use | Requests per row |",
             "| --- | --- | --- | --- | --- | --- | --- | --- | --- |"]
    out = {}
    for suite in sorted({r.get("suite") or V1 for r in rows}):
        for catalog in sorted({r["catalog"] for r in rows}, key=lambda c: CATALOG_ORDER.get(c, 9)):
            for title, member in (("any", lambda r: True), ("hot", lambda r: r["expectCapability"] in hot),
                                  ("not hot", lambda r: r["expectCapability"] not in hot | {"none"})):
                for arm in ("nativeAll", "gateway", "gatewayHot"):
                    group = [r for r in rows if (r.get("suite") or V1) == suite and r["catalog"] == catalog
                             and r["arm"] == arm and not r.get("builtInSkills") and member(r)]
                    if not group:
                        continue
                    c = count(group)
                    out["|".join((suite, catalog, title, arm))] = c
                    lines.append(f"| {suite} | {catalog} | {title} | {arm} | {fmt(c['capHits'])} | {fmt(c['capHitMisses'])} | "
                                 f"{fmt(c['readNeverRan'])} | {fmt(c['missedUse'])} | {c['modelSteps']:.2f} |")
    report["hotSet"] = {"entries": sorted(hot), "groups": out}
    return lines + [""]


_catalog_names = {}


def row_catalog_names(row):
    name = row["catalog"]
    if name not in _catalog_names:
        path = Path(__file__).resolve().parents[2] / f"Packages/OsaurusEvals/Fixtures/Catalogs/{name}.json"
        _catalog_names[name] = {e["name"] for e in json.loads(path.read_text(encoding="utf-8"))["entries"]}
    return _catalog_names[name]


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
    parser.add_argument("--old", nargs="*", default=[], help="earlier rows, compared beside the new ones")
    parser.add_argument("--review-labels")
    parser.add_argument("--labels-v3", help="v3 labels, scored beside the case labels")
    parser.add_argument("--assumption-labels", help="labels for replies that assumed a missing input")
    parser.add_argument("--config", default="Packages/OsaurusEvals/Config/agent-mode.json")
    args = parser.parse_args(argv)

    config = json.loads(Path(args.config).read_text(encoding="utf-8"))
    tolerance = config["baselines"]["reproducibilityToleranceAbsolute"]
    every = load_rows(args.rows)
    old = load_rows(args.old)
    labels = json.loads(Path(args.review_labels).read_text(encoding="utf-8")) if args.review_labels else {}
    missing_rows = [r for r in every if r.get("missingArguments")]
    rows = [r for r in every if not r.get("missingArguments")]
    groups = defaultdict(list)
    for row in rows:
        groups[(row.get("suite") or V1, bool(row.get("builtInSkills")), row["arm"], row["catalog"])].append(row)

    report = {"devSetOnly": True, "reproducibilityTolerance": tolerance, "groups": [], "detection": {}}
    lines = [
        "# Agent-mode arms (dev set only)",
        "",
        f"Rows: {len(every)}. Models: {', '.join(sorted({r['modelId'] for r in every}))}.",
        f"Reproducibility tolerance: {tolerance['value']} (provisional: {tolerance['provisional']}).",
        "Calibration is missing on every row until a name distribution is measured on the arm's own prompt.",
        "",
    ]
    by_suite = defaultdict(list)
    for row in rows:
        if not row.get("builtInSkills"):
            by_suite[row.get("suite") or V1].append(row)
    for title, suite_rows in [(f"{V1} (old)", old)] + sorted(by_suite.items()):
        for arm, base in PAIRS:
            found = detection(suite_rows, arm, base)
            table = detection_lines(title, found, arm, base)
            if table:
                report["detection"][title if (arm, base) == PAIRS[0] else f"{title}: {arm} minus {base}"] = found
                lines += table
    lines += hot_lines(rows, report)
    for (suite, skills, arm, catalog) in sorted(groups, key=lambda k: (k[0], k[1], k[2], CATALOG_ORDER.get(k[3], 9), k[3])):
        group = groups[(suite, skills, arm, catalog)]
        overall = score(group)
        runs_spread, runs = spread(group)
        by_tag = defaultdict(list)
        for row in group:
            for tag in row["tags"]:
                by_tag[tag_kind(tag)].append(row)
        entry = {
            "suite": suite,
            "builtInSkills": skills,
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

        lines.append(f"## {suite}: {arm}{' with built-in skills' if skills else ''}, {catalog} catalog "
                     f"({entry['catalogSize']} entries), {runs} run(s)")
        lines.append("")
        lines.append("| Metric | All | " + " | ".join(entry["byTag"]) + " | Spread across runs |")
        lines.append("| --- | --- | " + " | ".join("---" for _ in entry["byTag"]) + " | --- |")
        for metric in METRICS + ("argumentErrorSchema", "argumentErrorValue", "usedUnidentified"):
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
    checks = {}
    for skills in (False, True):
        subset = [r for r in every if bool(r.get("builtInSkills")) == skills]
        found = gateway_checks(subset)
        if not found["rows"]:
            continue
        checks["withBuiltInSkills" if skills else "withoutBuiltInSkills"] = found
        lines += [f"## Gateway calls{' with built-in skills' if skills else ''}", "",
                  f"- Calls as carried out: {found['events']} over {found['rows']} rows.",
                  f"- Index sizes: {found['indexSizes']}.",
                  f"- `discover`: {found['discover'] or 'never called'}. Readings: {found['readings'] or 'none'}.",
                  f"- Rows where the scorer and the gateway disagree on use: {found['scorerDisagreements'] or 0}."]
        if skills:
            chosen = found["skillChosenFirst"]
            lines += [f"- A built-in skill was chosen first on {len(chosen)} of {found['expecting']} rows that expect a "
                      f"capability: {dict(Counter(name for _, name, _ in chosen))}; "
                      f"outcomes {dict(Counter(outcome for *_, outcome in chosen))}."]
        lines.append("")
    report["gatewayCalls"] = checks
    if missing_rows:
        counts, waiting = missing_input(missing_rows, labels)
        report["missingInput"] = {f"{a}|{c}": dict(n) for (a, c), n in counts.items()}
        lines += missing_lines(missing_rows, counts)
        with open(out / "needs-review.jsonl", "w", encoding="utf-8") as handle:
            for item in waiting:
                handle.write(json.dumps(item, ensure_ascii=False, sort_keys=True) + "\n")
    if args.labels_v3:
        v3 = json.loads(Path(args.labels_v3).read_text(encoding="utf-8"))
        assumed = json.loads(Path(args.assumption_labels).read_text(encoding="utf-8")) if args.assumption_labels else {}
        lines += v3_lines(rows, missing_rows, v3, labels, assumed, report)
    lines += value_lines(rows)
    (out / "arm-report.json").write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    (out / "arm-report.md").write_text("\n".join(lines) + "\n", encoding="utf-8")
    print("\n".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
