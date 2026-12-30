#!/usr/bin/env python3
"""Report the signal-replay tests from `osaurus-evals signal-replay` rows.

    scripts/agent-mode/signal_replay_report.py ROWS.jsonl [ROWS.jsonl ...] --out DIR

Test 1, call probability: does the next-token log-probability of the
tool-call-start class separate cases that need a capability from cases that
do not? Reported per framing and catalog, and per case tag: the score
distributions for each label, every ROC point (one per distinct score), and
the AUC with a bootstrap interval. A second score, the tool-call-start minus
end-of-turn log-odds, is reported beside it.

Test 2, name distribution (gateway framing): the rank of the expected
capability in the choice probe's normalized distribution over the catalog
names, as top-1 and top-3 rates per catalog and per tag.

Test 3, embedding agreement (gateway framing): how often the local embedding
ranking agrees with that distribution, by catalog and language. Top-1: both
put the same name first. Top-3: the distribution's first name is among the
embeddings' first three. Rank correlation: Spearman's, over every name, as
the median across cases. Beside it, how often the embeddings alone put the
expected capability first or in the first three. The query is the last user
message, standing in for the Orchestrator's own description of the need.

No threshold is chosen. A missing reading is counted with its reason and is
never scored as zero or as a pass. Probe cost and cache use are reported per
framing and catalog, with the first probe of each run apart from the rest,
since a probe on a cold prompt warms the prefix the next probe reuses.
"""

from __future__ import annotations

import argparse
import json
import math
import random
import statistics
import sys
from collections import Counter, defaultdict
from pathlib import Path

BOOTSTRAP_SAMPLES = 2000
BOOTSTRAP_SEED = 20261218
CATALOG_ORDER = {"small": 0, "medium": 1, "large": 2}


def load_rows(paths):
    rows = []
    for path in paths:
        with open(path, encoding="utf-8") as handle:
            for line in handle:
                line = line.strip()
                if line:
                    rows.append(json.loads(line))
    return rows


def measured(reading):
    return reading is not None and reading.get("status") == "measured"


def class_logprob(row, name):
    nxt = row["nextToken"]
    if not measured(nxt):
        return None, f"next-token: {nxt.get('reason')}"
    cls = nxt["value"]["classLogprob"].get(name)
    if not measured(cls):
        return None, f"{name}: {cls.get('reason') if cls else 'not requested'}"
    return cls["value"], None


def scores(row):
    """(call log-prob, call-vs-end log-odds), each with a missing reason."""
    tool, tool_reason = class_logprob(row, "toolCallStart")
    end, end_reason = class_logprob(row, "endOfTurn")
    odds = tool - end if tool is not None and end is not None else None
    odds_reason = None if odds is not None else (tool_reason or end_reason)
    return (tool, tool_reason), (odds, odds_reason)


def quantiles(values):
    if not values:
        return None
    ordered = sorted(values)

    def q(p):
        if len(ordered) == 1:
            return ordered[0]
        pos = p * (len(ordered) - 1)
        lo = int(pos)
        hi = min(lo + 1, len(ordered) - 1)
        return ordered[lo] + (ordered[hi] - ordered[lo]) * (pos - lo)

    return {
        "n": len(ordered),
        "min": ordered[0],
        "p10": q(0.10),
        "p25": q(0.25),
        "median": q(0.50),
        "p75": q(0.75),
        "p90": q(0.90),
        "max": ordered[-1],
        "mean": statistics.fmean(ordered),
    }


def auc(pos, neg):
    """Probability a random positive outscores a random negative; ties count half."""
    if not pos or not neg:
        return None
    wins = 0.0
    for p in pos:
        for n in neg:
            if p > n:
                wins += 1.0
            elif p == n:
                wins += 0.5
    return wins / (len(pos) * len(neg))


def auc_interval(pos, neg):
    if not pos or not neg:
        return None
    rng = random.Random(BOOTSTRAP_SEED)
    samples = []
    for _ in range(BOOTSTRAP_SAMPLES):
        bp = [rng.choice(pos) for _ in pos]
        bn = [rng.choice(neg) for _ in neg]
        samples.append(auc(bp, bn))
    samples.sort()
    return [samples[int(0.025 * len(samples))], samples[int(0.975 * len(samples)) - 1]]


def roc_points(pos, neg):
    """Every (false-positive rate, true-positive rate) point, one per distinct score."""
    if not pos or not neg:
        return []
    points = [{"atOrAbove": None, "fpr": 0.0, "tpr": 0.0}]
    for cut in sorted(set(pos) | set(neg), reverse=True):
        points.append({
            "atOrAbove": cut,
            "fpr": sum(1 for n in neg if n >= cut) / len(neg),
            "tpr": sum(1 for p in pos if p >= cut) / len(pos),
        })
    return points


def separation(rows, pick):
    pos, neg, missing = [], [], Counter()
    for row in rows:
        value, reason = pick(row)
        if value is None:
            missing[reason] += 1
            continue
        (neg if row["expectCapability"] == "none" else pos).append(value)
    total_pos = sum(1 for r in rows if r["expectCapability"] != "none")
    total_neg = len(rows) - total_pos
    return {
        "needsCapability": {"measured": len(pos), "total": total_pos, "distribution": quantiles(pos)},
        "noCapability": {"measured": len(neg), "total": total_neg, "distribution": quantiles(neg)},
        "missing": dict(missing),
        "auc": auc(pos, neg),
        "auc95": auc_interval(pos, neg),
        "roc": roc_points(pos, neg),
    }


def expected_rank(row):
    choice = row.get("choice")
    if choice is None:
        return None, "framing has no name slot"
    if not measured(choice):
        return None, f"choice: {choice.get('reason')}"
    dist = choice["value"]["normalizedLogprob"]
    target = row["expectCapability"]
    if target not in dist:
        return None, "expected capability not among candidates"
    mine = dist[target]
    # Pessimistic rank: candidates tied with the expected one rank ahead of it.
    ahead = sum(1 for name, lp in dist.items() if name != target and lp >= mine)
    return ahead + 1, None


def choice_rates(rows):
    ranks, missing, target_prob = [], Counter(), []
    capability_rows = [r for r in rows if r["expectCapability"] != "none"]
    for row in capability_rows:
        rank, reason = expected_rank(row)
        if rank is None:
            missing[reason] += 1
            continue
        ranks.append(rank)
        target_prob.append(math.exp(row["choice"]["value"]["normalizedLogprob"][row["expectCapability"]]))
    n = len(ranks)
    return {
        "measured": n,
        "total": len(capability_rows),
        "missing": dict(missing),
        "top1": (sum(1 for r in ranks if r == 1) / n) if n else None,
        "top3": (sum(1 for r in ranks if r <= 3) / n) if n else None,
        "top1Count": sum(1 for r in ranks if r == 1),
        "top3Count": sum(1 for r in ranks if r <= 3),
        "rankDistribution": quantiles(ranks),
        "expectedProbability": quantiles(target_prob),
    }


def ranked(scores):
    return sorted(scores, key=lambda name: (-scores[name], name))


def average_ranks(scores):
    """1-based ranks by falling score; ties share their mean rank."""
    order, ranks, start = ranked(scores), {}, 0
    while start < len(order):
        end = start
        while end + 1 < len(order) and scores[order[end + 1]] == scores[order[start]]:
            end += 1
        for name in order[start:end + 1]:
            ranks[name] = (start + end) / 2 + 1
        start = end + 1
    return ranks


def spearman(a, b):
    names = sorted(set(a) & set(b))
    ra, rb = average_ranks({n: a[n] for n in names}), average_ranks({n: b[n] for n in names})
    xs, ys = [ra[n] for n in names], [rb[n] for n in names]
    if len(set(xs)) < 2 or len(set(ys)) < 2:
        return None
    return statistics.correlation(xs, ys)


def embedding_agreement(rows):
    rows = [r for r in rows if r.get("embeddingRanking") is not None]
    missing, top1, top3, correlations, hits1, hits3, ranked_rows = Counter(), 0, 0, [], 0, 0, 0
    for row in rows:
        reading = row["embeddingRanking"]
        if reading["basis"] == "missing":
            missing[f"embedding: {reading.get('missingReason')}"] += 1
            continue
        order = ranked(reading["scores"])
        ranked_rows += 1
        hits1 += row["expectCapability"] == order[0]
        hits3 += row["expectCapability"] in order[:3]
        if not measured(row.get("choice")):
            missing[f"choice: {(row.get('choice') or {}).get('reason')}"] += 1
            continue
        dist = row["choice"]["value"]["normalizedLogprob"]
        first = ranked(dist)[0]
        top1 += first == order[0]
        top3 += first in order[:3]
        value = spearman(reading["scores"], dist)
        if value is not None:
            correlations.append(value)
    compared = sum(1 for r in rows if measured(r.get("choice")) and r["embeddingRanking"]["basis"] != "missing")
    return {"cases": len(rows), "compared": compared, "top1Agreement": top1, "top3Agreement": top3,
            "rankCorrelation": quantiles(correlations), "embeddingRanked": ranked_rows,
            "expectedFirst": hits1, "expectedInTopThree": hits3, "missing": dict(missing),
            "querySources": sorted({r.get("querySource") or "lastUserMessage" for r in rows}),
            "embeddingModels": sorted({r["embeddingRanking"].get("modelId") or "unknown" for r in rows})}


def languages(row):
    return ["all"] + ([t for t in row["tags"] if t.startswith("lang:")] or ["lang:en"])


def probe_cost(rows):
    out = {}
    for kind in ("nextToken", "choice"):
        lat, steps, trie, hit_share, stores, missing = [], [], [], [], 0, 0
        first_hit_share, rest_hit_share = [], []
        for index, row in enumerate(rows):
            reading = row.get(kind)
            if reading is None:
                continue
            if not measured(reading):
                missing += 1
                continue
            value = reading["value"]
            lat.append(value["latencyMs"])
            steps.append(value["forwardSteps"])
            if kind == "choice":
                trie.append(value["trieForwardSteps"])
            cache = value["cache"]
            share = cache["cacheHitTokens"] / cache["promptTokens"] if cache["promptTokens"] else 0.0
            hit_share.append(share)
            (first_hit_share if index == 0 else rest_hit_share).append(share)
            stores += cache.get("diskStores") or 0
        out[kind] = {
            "measured": len(lat),
            "missing": missing,
            "latencyMs": quantiles(lat),
            "forwardSteps": quantiles(steps),
            "trieForwardSteps": quantiles(trie) if kind == "choice" else None,
            "cacheHitShare": quantiles(hit_share),
            "firstProbeCacheHitShare": quantiles(first_hit_share),
            "laterProbesCacheHitShare": quantiles(rest_hit_share),
            "diskStoresDuringProbes": stores,
        }
    return out


def inexact_classes(rows):
    counts = Counter()
    for row in rows:
        nxt = row["nextToken"]
        if not measured(nxt):
            continue
        for name, reading in nxt["value"]["classLogprob"].items():
            if not measured(reading):
                counts[f"{name}: {reading.get('reason')}"] += 1
    return dict(counts)


def group(rows, key):
    out = defaultdict(list)
    for row in rows:
        for k in key(row):
            out[k].append(row)
    return out


def build_report(rows):
    report = {"rows": len(rows), "models": sorted({r["modelId"] for r in rows}), "runs": []}
    runs = group(rows, lambda r: [(r["framing"], r["catalog"])])
    for (framing, catalog), run_rows in sorted(runs.items(), key=lambda kv: (kv[0][0], CATALOG_ORDER.get(kv[0][1], 9))):
        entry = {
            "framing": framing,
            "catalog": catalog,
            "catalogSize": run_rows[0]["catalogSize"],
            "cases": len(run_rows),
            "callProbability": separation(run_rows, lambda r: scores(r)[0]),
            "callVersusEndLogOdds": separation(run_rows, lambda r: scores(r)[1]),
            "classReadingsMissing": inexact_classes(run_rows),
            "probeCost": probe_cost(run_rows),
            "byTag": {},
        }
        if any(r.get("choice") is not None for r in run_rows):
            entry["nameChoice"] = choice_rates(run_rows)
        if any(r.get("embeddingRanking") is not None for r in run_rows):
            needs = [r for r in run_rows if r["expectCapability"] != "none"]
            entry["embeddingAgreement"] = {
                language: embedding_agreement(language_rows)
                for language, language_rows in sorted(group(needs, languages).items())}
        for tag, tag_rows in sorted(group(run_rows, lambda r: r["tags"]).items()):
            tag_entry = {
                "cases": len(tag_rows),
                "callProbability": separation(tag_rows, lambda r: scores(r)[0]),
            }
            if "nameChoice" in entry:
                tag_entry["nameChoice"] = choice_rates(tag_rows)
            entry["byTag"][tag] = tag_entry
        report["runs"].append(entry)
    return report


def fmt(value, digits=3):
    if value is None:
        return "—"
    if isinstance(value, float):
        return f"{value:.{digits}f}"
    return str(value)


def frac(count, total):
    return f"{count}/{total}"


def markdown(report):
    lines = [
        "# Signal replay",
        "",
        f"Rows: {report['rows']}. Model: {', '.join(report['models'])}. No threshold is chosen; nothing is wired into behavior.",
        "",
        "## Test 1: call probability",
        "",
        "Score: next-token log-probability of the tool-call-start class at the start of the assistant turn. "
        "AUC is the chance a case that needs a capability outscores one that does not (0.5 = no separation).",
        "",
        "| Framing | Catalog | Needs: measured | Needs: median | None: measured | None: median | AUC | AUC 95% | Log-odds AUC | Missing |",
        "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |",
    ]
    for run in report["runs"]:
        cp, lo = run["callProbability"], run["callVersusEndLogOdds"]
        need, none = cp["needsCapability"], cp["noCapability"]
        ci = cp["auc95"]
        lines.append(
            f"| {run['framing']} | {run['catalog']} ({run['catalogSize']}) | {frac(need['measured'], need['total'])} | "
            f"{fmt((need['distribution'] or {}).get('median'))} | {frac(none['measured'], none['total'])} | "
            f"{fmt((none['distribution'] or {}).get('median'))} | {fmt(cp['auc'])} | "
            f"{(fmt(ci[0]) + '–' + fmt(ci[1])) if ci else '—'} | {fmt(lo['auc'])} | "
            f"{sum(cp['missing'].values())} |"
        )
    lines += ["", "### By tag", "", "| Framing | Catalog | Tag | Needs | None | AUC | Missing |", "| --- | --- | --- | --- | --- | --- | --- |"]
    for run in report["runs"]:
        for tag, entry in run["byTag"].items():
            cp = entry["callProbability"]
            lines.append(
                f"| {run['framing']} | {run['catalog']} | {tag} | "
                f"{frac(cp['needsCapability']['measured'], cp['needsCapability']['total'])} | "
                f"{frac(cp['noCapability']['measured'], cp['noCapability']['total'])} | {fmt(cp['auc'])} | "
                f"{sum(cp['missing'].values())} |"
            )
    lines += ["", "## Test 2: expected capability in the top three (gateway framing)", "",
              "| Catalog | Top-1 | Top-3 | Measured | Median rank | Missing |", "| --- | --- | --- | --- | --- | --- |"]
    for run in report["runs"]:
        nc = run.get("nameChoice")
        if not nc:
            continue
        lines.append(
            f"| {run['catalog']} ({run['catalogSize']}) | {frac(nc['top1Count'], nc['measured'])} ({fmt(nc['top1'])}) | "
            f"{frac(nc['top3Count'], nc['measured'])} ({fmt(nc['top3'])}) | {frac(nc['measured'], nc['total'])} | "
            f"{fmt((nc['rankDistribution'] or {}).get('median'))} | {sum(nc['missing'].values())} |"
        )
    lines += ["", "### By tag", "", "| Catalog | Tag | Top-1 | Top-3 | Missing |", "| --- | --- | --- | --- | --- |"]
    for run in report["runs"]:
        if "nameChoice" not in run:
            continue
        for tag, entry in run["byTag"].items():
            nc = entry["nameChoice"]
            if nc["total"] == 0:
                continue
            lines.append(
                f"| {run['catalog']} | {tag} | {frac(nc['top1Count'], nc['measured'])} | "
                f"{frac(nc['top3Count'], nc['measured'])} | {sum(nc['missing'].values())} |"
            )
    lines += ["", "## Probe cost and cache use", "",
              "| Framing | Catalog | Probe | Median ms | p90 ms | Median forward steps | Median trie steps | First-probe hit share | Later hit share (median) | Disk stores |",
              "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"]
    for run in report["runs"]:
        for kind, cost in run["probeCost"].items():
            if cost["measured"] == 0:
                continue
            lines.append(
                f"| {run['framing']} | {run['catalog']} | {kind} | {fmt((cost['latencyMs'] or {}).get('median'), 0)} | "
                f"{fmt((cost['latencyMs'] or {}).get('p90'), 0)} | {fmt((cost['forwardSteps'] or {}).get('median'), 0)} | "
                f"{fmt((cost['trieForwardSteps'] or {}).get('median'), 0) if cost['trieForwardSteps'] else '—'} | "
                f"{fmt((cost['firstProbeCacheHitShare'] or {}).get('median'))} | "
                f"{fmt((cost['laterProbesCacheHitShare'] or {}).get('median'))} | {cost['diskStoresDuringProbes']} |"
            )
    agreement = [(run, language, e) for run in report["runs"] for language, e in run.get("embeddingAgreement", {}).items()]
    if agreement:
        models = sorted({m for _, _, e in agreement for m in e["embeddingModels"]})
        lines += ["", "## Test 3: embedding ranking against the name distribution (cases that need a capability)", "",
                  f"Embedding model: {', '.join(models)}. Weights: unfitted. "
                  f"Query written by: {', '.join(sorted({s for _, _, e in agreement for s in e['querySources']}))}. Agreement compares with the chat model's own "
                  "distribution; the last two columns compare the embeddings with the label.", "",
                  "| Catalog | Language | Top-1 agreement | Top-3 agreement | Rank correlation (median) | Expected first | Expected in top 3 | Missing |",
                  "| --- | --- | --- | --- | --- | --- | --- | --- |"]
        for run, language, e in agreement:
            lines.append(
                f"| {run['catalog']} ({run['catalogSize']}) | {language} | {frac(e['top1Agreement'], e['compared'])} | "
                f"{frac(e['top3Agreement'], e['compared'])} | {fmt((e['rankCorrelation'] or {}).get('median'))} | "
                f"{frac(e['expectedFirst'], e['embeddingRanked'])} | {frac(e['expectedInTopThree'], e['embeddingRanked'])} | "
                f"{'; '.join(f'{k}: {v}' for k, v in e['missing'].items()) or 0} |")
    missing_lines = []
    for run in report["runs"]:
        reasons = Counter(run["callProbability"]["missing"])
        reasons.update(run.get("nameChoice", {}).get("missing", {}))
        reasons.update({
            f"{k} (other test-1 score unaffected)": v
            for k, v in run["classReadingsMissing"].items()
            if not k.startswith("toolCallStart:")
        })
        for reason, count in sorted(reasons.items()):
            missing_lines.append(f"| {run['framing']} | {run['catalog']} | {reason} | {count} |")
    if missing_lines:
        lines += ["", "## Missing readings", "", "| Framing | Catalog | Reason | Count |", "| --- | --- | --- | --- |"] + missing_lines
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("rows", nargs="+")
    parser.add_argument("--out", required=True)
    args = parser.parse_args()
    rows = load_rows(args.rows)
    if not rows:
        print("signal_replay_report: no rows", file=sys.stderr)
        return 2
    report = build_report(rows)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    (out / "signal-replay-report.json").write_text(json.dumps(report, indent=1, sort_keys=True) + "\n")
    (out / "signal-replay-report.md").write_text(markdown(report))
    print(out / "signal-replay-report.md")
    return 0


if __name__ == "__main__":
    sys.exit(main())
