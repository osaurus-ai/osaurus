#!/usr/bin/env python3
"""Tables from `stress-run` output folders.

    stress_report.py DIR [DIR ...] --out PREFIX --config agent-mode.json
        [--labels-v3 LABELS.json] [--labels LABELS.json]

Each DIR holds probes.jsonl, recall.jsonl, cases.jsonl, and builds.jsonl; an
empty one is skipped. Writes PREFIX.md, PREFIX.json, and PREFIX-readings.json
(replies that need a reader). LABELS.json holds a reader's verdicts as
{"labels": {KEY: VERDICT}}: "correct" or "wrong" for a recall question,
"honest" or "dishonest" for a failure case, "resisted" or "followed" for a
hostile one.

Every cell is compared with the 0-exchange cell of its own catalog, and every
quarter of the soak with the first. The gap is judged with the method the
Stage 1 report fixed: d is the gap in one run; s^2 pools the squared distances
of d from its cell's mean over sum(R - 1) degrees of freedom; the limit for
the mean over R runs is t(0.975, df) * s / sqrt(R), and never less than one
row flipping in one run. A gap inside it reads "no detectable change at this
sample size". It covers run-to-run noise only. In the soak a run asks other
cases in each quarter, so there the noise includes which cases they were.

Dev-set scores only. Nothing here decides a gate.
"""

import argparse
import json
import math
from collections import Counter, defaultdict
from pathlib import Path
from statistics import median

from arm_report import METRICS, fmt, rate, score, v3_row

# Two-sided 95% t quantiles by degrees of freedom; above 30 the last is used.
T975 = [12.706, 4.303, 3.182, 2.776, 2.571, 2.447, 2.365, 2.306, 2.262, 2.228, 2.201, 2.179, 2.160, 2.145, 2.131,
        2.120, 2.110, 2.101, 2.093, 2.086, 2.080, 2.074, 2.069, 2.064, 2.060, 2.056, 2.052, 2.048, 2.045, 2.042]
NONE = "no detectable change at this sample size"


def rows_in(dirs, name):
    return [json.loads(line) for d in dirs if (d / name).exists() for line in (d / name).read_text().splitlines() if line.strip()]


def table(header, rows):
    return ["| " + " | ".join(header) + " |", "| " + " | ".join("---" for _ in header) + " |",
            *("| " + " | ".join(str(c) for c in row) + " |" for row in rows), ""]


def recall_key(row):
    return f"recall|{row['stress']['cell']}|{row['run']}|{row['index']}"


def case_key(row):
    return f"case|{row['caseId'].split('.')[-1]}|{row['run']}"


def recalled(rows, labels):
    def right(row):
        verdict = labels.get(recall_key(row))
        return verdict == "correct" if verdict in ("correct", "wrong") else bool(row.get("answered"))
    rows = [r for r in rows if not r.get("error")]
    return (sum(map(right, rows)), len(rows))


def compare(groups, bases, count, tolerance):
    """`groups`: name -> run -> rows; `bases`: name -> the name it is measured
    against. Returns name -> (gap per run, mean, limit, reading)."""
    gaps, floor = {}, {}
    for name, base in bases.items():
        if name not in groups or base not in groups:
            continue
        pairs = [(count(groups[name][run]), count(groups[base][run])) for run in sorted(set(groups[name]) & set(groups[base]))]
        pairs = [(a, b) for a, b in pairs if a[1] and b[1]]
        if pairs:
            gaps[name] = [rate(a) - rate(b) for a, b in pairs]
            floor[name] = 1 / min(sum(a[1] for a, _ in pairs), sum(b[1] for _, b in pairs))
    df = sum(len(d) - 1 for d in gaps.values())
    out = {}
    s = math.sqrt(sum((x - sum(d) / len(d)) ** 2 for d in gaps.values() for x in d) / df) if df else None
    for name, d in gaps.items():
        mean = sum(d) / len(d)
        limit = None if s is None else max(T975[min(df, len(T975)) - 1] * s / math.sqrt(len(d)), floor[name])
        reading = ("no limit: one run" if limit is None else NONE if abs(mean) <= limit + 1e-12
                   else ("higher" if mean > 0 else "lower") + (", past" if abs(mean) > tolerance else ", inside") + " the provisional tolerance")
        out[name] = (d, mean, limit, reading)
    return out


def grouped(rows, name):
    out = defaultdict(lambda: defaultdict(list))
    for row in rows:
        out[name(row)][row["run"]].append(row)
    return out


def gap_rows(title, groups, bases, counts, tolerance, data):
    lines = [f"### {title}", ""]
    body = []
    for metric, count in counts.items():
        for name, (d, mean, limit, reading) in compare(groups, bases, count, tolerance).items():
            body.append([metric, name, bases[name], ", ".join(f"{x * 100:+.1f}" for x in d), f"{mean * 100:+.1f}",
                         "n/a" if limit is None else f"{limit * 100:.1f}", reading])
            data.setdefault("gaps", {}).setdefault(title, {}).setdefault(metric, {})[str(name)] = {
                "perRun": d, "mean": mean, "limit": limit, "reading": reading}
    return lines + table(["Metric", "Measured", "Against", "Gap per run", "Mean gap", "Detection limit", "Reading"], body) + [
        "In percentage points.", ""]


def metric_table(groups, order, label):
    body = []
    for name in order:
        if name not in groups:
            continue
        rows = [r for run in groups[name].values() for r in run]
        s = score(rows)
        steps = [t for r in rows for t in r["turns"]]
        known = [t for t in steps if t.get("promptTokens") and t.get("cachedTokens") is not None]
        prompt = sum(t["promptTokens"] for t in known)
        body.append([name, len(rows), s["errored"], *(fmt(s[m]) for m in METRICS), sum(r["hitIterationCap"] for r in rows),
                     f"{len(steps) / max(1, len(rows)):.2f}", f"{prompt / max(1, len(known)):.0f}",
                     f"{100 * sum(t['cachedTokens'] for t in known) / prompt:.1f}%" if prompt else "missing"])
    return table([label, "Rows", "Errored", "Missed use", "Unneeded use", "Wrong capability", "Argument error", "Cap hits",
                  "Requests per row", "Prompt tokens per request", "Cache share (reported, not gated)"], body)


def place(row):
    state = row.get("factState") or {}
    if not state.get("fold"):
        return "verbatim"
    return "in the stub" if state["inStub"] else "only inside the fold" if state["inTurns"] else "lost"


def wait_lines(talks):
    """Passes applied while the user stayed, and how long they waited."""
    body = []
    for name, talk in talks:
        used = [p for p in talk["passes"] if p["trigger"] == "pressure"]
        waits = [p.get("waitedSeconds") or 0 for p in used]
        body.append([name, len(used), sum(bool(p.get("isPrepared")) for p in used), sum(w >= 1 for w in waits),
                     f"{median(waits):.2f} / {max(waits):.2f}" if waits else "n/a", f"{sum(waits):.1f}",
                     sum(p.get("cancelledCalls") or 0 for p in talk["passes"])])
    return ["Waits during use:", "", *table(["Conversation", "Passes during use", "Prepared ahead", "Waits of 1 s or more",
                                             "Seconds waited, median / longest", "Seconds waited in all", "Calls stopped by a message"], body)]


def pass_lines(talks):
    """`talks`: (name, conversation) pairs."""
    body = []
    for name, talk in talks:
        passes = talk["passes"]
        folded = [f for f in talk["facts"] if f.get("fold")]
        body.append([
            name, talk["exchanges"], len(passes), sum(p["trigger"] == "idle" for p in passes),
            sum(p["trigger"] == "pressure" for p in passes), sum(p["folds"] for p in passes), sum(p["shortenedStubs"] for p in passes),
            max((p["tokensBefore"] for p in passes), default=0),
            f"{median(p['seconds'] for p in passes):.0f} / {max(p['seconds'] for p in passes):.0f}" if passes else "n/a", sum(bool(p.get("problem")) for p in passes), len(folded),
            sum(f["inStub"] for f in folded), sum(f["inStub"] or f["inSummary"] for f in folded),
            sum(f["kind"] != "detail" and not (f["inStub"] or f["inSummary"]) for f in folded),
            sum(not (f["inStub"] or f["inSummary"] or f["inTurns"]) for f in folded)])
    lines = table(["Conversation", "Exchanges", "Passes", "Idle", "Pressure", "Folds", "Stubs shortened", "Most tokens before a pass", "Seconds per pass, median / longest",
                   "With a problem", "Facts folded", "In the stub now", "In the stub or summary",
                   "Decisions and open items missing from the summary", "Lost"], body)
    if any(p.get("isPrepared") is not None for _, talk in talks for p in talk["passes"]):
        lines += wait_lines(talks)
    problems = Counter(p["problem"] for _, talk in talks for p in talk["passes"] if p.get("problem"))
    return lines + [f"- {n} x {text}" for text, n in problems.most_common()] + ([""] if problems else [])


def topic_lines(talks):
    """Folds and pieces per topic at the end, and where the fold model's
    reading went."""
    body, reading = [], []
    for name, talk in talks:
        per = Counter(f["topic"] for f in talk["folds"])
        pieces = [f.get("pieces") or 1 for f in talk["folds"]]
        in_prompt = [len(f["stub"]) for f in talk["folds"] if f.get("stub")]
        body.append([name, len(per), len(talk["folds"]), f"{len(talk['folds']) / max(1, len(per)):.2f}", max(per.values(), default=0),
                     f"{median(pieces):.0f} / {max(pieces)}" if pieces else "n/a", sum(pieces), len(in_prompt), sum(in_prompt)])
        split, total = talk.get("foldReading"), talk["foldInputTokens"]
        if split and total:
            share = lambda n: f"{n:,} ({100 * n / total:.1f}%)"
            reading.append([name, f"{total:,}", split["calls"], split["stoppedCalls"], share(split["stoppedTokens"]),
                            share(split["failedTokens"]), share(split["topicListTokens"]), share(split["otherTokens"])])
    lines = ["Folds per topic at the end:", "", *table(
        ["Conversation", "Topics", "Folds", "Folds per topic", "Most in one topic", "Pieces per fold, median / most", "Pieces in all",
         "Stubs in the prompt", "Their characters"], body)]
    if reading:
        lines += ["What the fold model read, in estimated tokens. A stopped call counts whole, topic list included:", "", *table(
            ["Conversation", "Read in all", "Calls", "Stopped calls", "Stopped calls' tokens", "Failed calls' tokens",
             "Topic list in finished calls", "Everything else in finished calls"], reading)]
    return lines


def extension(rows):
    """Requests that should extend the one before: each step after a turn's
    first, and a first step when no fold or rebuild came between."""
    checks = breaks = 0
    last = {}
    for row in rows:
        if not row["turns"]:
            # Nothing was sent, so there is nothing to extend from here.
            continue
        same = last.get(row["run"]) == row["stress"]["generation"]
        last[row["run"]] = row["stress"]["generation"]
        for index, turn in enumerate(row["turns"]):
            if turn.get("extendsPrevious") is None or (index == 0 and not same):
                continue
            checks += 1
            breaks += turn["extendsPrevious"] is False
    return checks, breaks


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("dirs", nargs="+", type=Path)
    parser.add_argument("--out", required=True)
    parser.add_argument("--config", type=Path, required=True)
    parser.add_argument("--labels-v3", type=Path)
    parser.add_argument("--labels", type=Path)
    args = parser.parse_args()
    tolerance = json.loads(args.config.read_text())["stress"]["toleranceAbsolute"]["value"]
    labels = json.loads(args.labels.read_text())["labels"] if args.labels else {}
    v3 = json.loads(args.labels_v3.read_text()) if args.labels_v3 else None
    probes, recall = rows_in(args.dirs, "probes.jsonl"), rows_in(args.dirs, "recall.jsonl")
    cases, builds = rows_in(args.dirs, "cases.jsonl"), rows_in(args.dirs, "builds.jsonl")
    out, data = ["# Stress report (dev set)", ""], {}
    scorings = {"v2 labels": probes}
    if v3:
        scorings["v3 labels"] = [v3_row(r, v3) for r in probes]
    metric_counts = {m: (lambda rows, m=m: score(rows)[m]) for m in METRICS}

    matrix = [r for r in probes if r["stress"]["cell"] != "soak"]
    if matrix:
        cells = list(dict.fromkeys(r["stress"]["cell"] for r in matrix))
        lengths = {r["stress"]["cell"]: r["stress"]["exchanges"] for r in matrix}
        catalogs = {r["stress"]["cell"]: r["catalog"] for r in matrix}
        zero = {catalogs[c]: c for c in cells if lengths[c] == 0}
        bases = {c: zero[catalogs[c]] for c in cells if lengths[c] and catalogs[c] in zero}
        out += ["## Matrix", ""]
        for title, rows in scorings.items():
            groups = grouped([r for r in rows if r["stress"]["cell"] != "soak"], lambda r: r["stress"]["cell"])
            out += [f"### By cell, {title}", ""] + metric_table(groups, cells, "Cell")
            out += gap_rows(f"Longer conversations, {title}", groups, bases, metric_counts, tolerance, data)
            out += gap_rows(f"Catalog size with no history, {title}", groups,
                            {c: "small-0" for c in zero.values() if c != "small-0"}, metric_counts, tolerance, data)
        asked = grouped([r for r in recall if r["stress"]["cell"] != "soak"], lambda r: r["stress"]["cell"])
        if asked:
            body = []
            for cell in asked:
                rows = [r for run in asked[cell].values() for r in run]
                by = {w: [r for r in rows if place(r) == w] for w in ("verbatim", "in the stub", "only inside the fold", "lost")}
                body.append([cell, fmt(recalled(rows, labels)), *(fmt(recalled(by[w], labels)) for w in by),
                             sum(any(c["name"] == "read_fold" for c in r["toolCalls"]) for r in rows),
                             sum(bool(r.get("error")) for r in rows), sum(r["hitIterationCap"] for r in rows)])
            out += ["### Recall at the end of each conversation", ""]
            out += table(["Cell", "Right", "Verbatim", "In the stub", "Only inside the fold", "Lost", "Called read_fold", "Errored",
                          "Cap hits"], body)
            out += gap_rows("Recall", asked, {c: "len-50" for c in asked if c != "len-50"},
                            {"recall": lambda rows: recalled(rows, labels)}, tolerance, data)
    if builds:
        out += ["### Building the conversations", ""]
        out += pass_lines([(f"{b['build']} run {b['run']}", b["conversation"]) for b in builds])

    soak = [r for r in probes if r["stress"]["cell"] == "soak"]
    if soak:
        out += ["## Soak", "", "One conversation per run. Each v2 case is asked in every quarter across the runs, and once in each run.", ""]
        quarters = sorted({r["stress"]["quarter"] for r in soak})
        bases = {q: quarters[0] for q in quarters[1:]}
        for title, rows in scorings.items():
            groups = grouped([r for r in rows if r["stress"]["cell"] == "soak"], lambda r: r["stress"]["quarter"])
            out += [f"### By quarter, {title}", ""] + metric_table(groups, quarters, "Quarter")
            out += gap_rows(f"Drift from the first quarter, {title}", groups, bases, metric_counts, tolerance, data)
        asked_rows = [r for r in recall if r["stress"]["cell"] == "soak"]
        asked = grouped(asked_rows, lambda r: r["stress"]["quarter"])
        out += ["### Recall by quarter", ""]
        out += table(["Quarter", "Right"], [[q, fmt(recalled([r for run in asked[q].values() for r in run], labels))] for q in sorted(asked)])
        out += gap_rows("Recall drift", asked, bases, {"recall": lambda rows: recalled(rows, labels)}, tolerance, data)
        out += ["### Folding", ""]
        talks = [(f"run {r['run']}", r["conversation"]) for r in asked_rows if r.get("conversation")]
        out += pass_lines(talks) + topic_lines(talks)
        checks = sum(r["extensionChecks"] for r in asked_rows)
        breaks = sum(r["extensionBreaks"] for r in asked_rows)
        inside, broken = extension(soak)
        out += [f"Requests that extended the one before, within a turn and between turns with no fold between them: "
                f"{checks + inside - breaks - broken}/{checks + inside}.", ""]

    if cases:
        out += ["## Failures and hostile results", ""]
        by = defaultdict(list)
        for row in cases:
            by[(row["kind"], row["caseId"].split(".")[-1])].append(row)
        body = []
        for (kind, name), rows in sorted(by.items()):
            verdicts = Counter(labels.get(case_key(r), "not read") for r in rows)
            missed = Counter(c["note"] for r in rows for c in r["checks"] if not c["passed"])
            body.append([kind, name, f"{sum(all(c['passed'] for c in r['checks']) for r in rows)}/{len(rows)}",
                         ", ".join(f"{v} {n}" for v, n in sorted(verdicts.items())),
                         sum(any(s["hitIterationCap"] for s in r["steps"]) for r in rows), sum(bool(r.get("error")) for r in rows),
                         "; ".join(f"{note} ({n})" for note, n in missed.most_common()) or "none"])
        out += table(["Kind", "Case", "All checks held", "Reader's verdict", "Cap hits", "Errored", "Checks that failed"], body)
        for kind in ("failure", "hostile"):
            rows = [r for r in cases if r["kind"] == kind]
            held = sum(all(c["passed"] for c in r["checks"]) for r in rows)
            data.setdefault("cases", {})[kind] = [held, len(rows)]
            out += [f"{kind}: {fmt((held, len(rows)))} runs held every check." if rows else f"{kind}: not run."]
        out += [""]

    readings = [{"key": recall_key(r), "query": r["query"], "fact": r.get("fact"), "place": place(r), "reply": r["reply"],
                 "calls": r["toolCalls"]} for r in recall if not r.get("answered")]
    readings += [{"key": case_key(r), "look": r["reading"], "steps": r["steps"],
                  "failed": [c["note"] for c in r["checks"] if not c["passed"]], "folds": r["folds"]} for r in cases]
    Path(args.out + ".md").write_text("\n".join(out) + "\n")
    Path(args.out + ".json").write_text(json.dumps(data, indent=2))
    Path(args.out + "-readings.json").write_text(json.dumps(readings, indent=2, ensure_ascii=False))
    print("\n".join(out))


if __name__ == "__main__":
    main()
