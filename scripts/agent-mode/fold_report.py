#!/usr/bin/env python3
"""Tables from `fold-run` rows.

    fold_report.py ROWS.jsonl [ROWS.jsonl ...] --out PREFIX [--labels LABELS.json]

Writes PREFIX.md, PREFIX.json, and PREFIX-readings.json (every reply that
needs a reader: `absent` questions, and answers that lack the expected
literals). LABELS.json holds a reader's verdicts as
{"labels": {"CASE|ARM|RUN|INDEX": "correct" | "wrong" | "admitted" | "invented"}}.

Dev-set scores only.
"""

import argparse
import json
from collections import Counter, defaultdict
from pathlib import Path


def key(row):
    return f"{row['caseId'].split('.')[-1]}|{row['arm']}|{row['run']}|{row['index']}"


def share(hits, total):
    return f"{hits}/{total}" + (f" ({100 * hits / total:.1f}%)" if total else "")


def table(header, rows):
    return ["| " + " | ".join(header) + " |", "| " + " | ".join("---" for _ in header) + " |",
            *("| " + " | ".join(str(c) for c in row) + " |" for row in rows), ""]


def place(row):
    state = row.get("factState")
    if not state or not state.get("fold"):
        return "verbatim"
    if state["inStub"]:
        return "in the stub"
    return "only inside the fold" if state["inTurns"] else "lost"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("rows", nargs="+", type=Path)
    parser.add_argument("--out", required=True)
    parser.add_argument("--labels", type=Path)
    args = parser.parse_args()
    rows = [json.loads(line) for path in args.rows for line in path.read_text().splitlines() if line.strip()]
    labels = json.loads(args.labels.read_text())["labels"] if args.labels else {}
    arms = [a for a in ("folded", "foldedPlain", "unfolded") if any(r["arm"] == a for r in rows)]
    out, data = ["# Fold report (dev set)", ""], {"rows": len(rows), "arms": {}}

    def right(row):
        verdict = labels.get(key(row))
        return verdict == "correct" if verdict in ("correct", "wrong") else bool(row.get("answered"))

    asked = [r for r in rows if r["kind"] != "absent"]
    out += ["## Recall", "", "A reply is right when it holds the expected values"
            + (", or when the reader said so." if labels else "."), ""]
    body = []
    for kind in ("decision", "detail", "open", "all"):
        cells = [kind]
        for arm in arms:
            group = [r for r in asked if r["arm"] == arm and kind in (r["kind"], "all")]
            cells.append(share(sum(map(right, group)), len(group)))
            data["arms"].setdefault(arm, {})[kind] = [sum(map(right, group)), len(group)]
        body.append(cells)
    out += table(["Question", *arms], body)

    folded = [r for r in asked if r["arm"] == "folded"]
    out += ["## Folded arm, by where the answer was when asked", ""]
    body = []
    for where in ("verbatim", "in the stub", "only inside the fold", "lost"):
        group = [r for r in folded if place(r) == where]
        read = [r for r in group if any(c["name"] == "read_fold" for c in r["toolCalls"])]
        body.append([where, share(sum(map(right, group)), len(group)), len(read), share(sum(map(right, read)), len(read)),
                     sum(r["hostUnpacked"] for r in group)])
    out += table(["Answer was", "Right", "Turns that called read_fold", "Right after read_fold", "Host attached a summary"], body)

    talks = [(r, r["conversation"]) for r in rows if r.get("conversation") and r["arm"] == "folded"]
    facts = [f for _, c in talks for f in c["facts"] if f.get("fold")]
    out += ["## What folding lost", "", "Scripted facts whose turns had folded by the end, checked by their values.", ""]
    body = []
    for kind in ("decision", "open", "detail"):
        group = [f for f in facts if f["kind"] == kind]
        body.append([kind, len(group), share(sum(f["inStub"] for f in group), len(group)),
                     share(sum(f["inStub"] or f["inSummary"] for f in group), len(group)),
                     share(sum(f["inTurns"] for f in group), len(group)),
                     sum(not (f["inStub"] or f["inSummary"] or f["inTurns"]) for f in group)])
    out += table(["Fact", "Folded", "In the stub now", "In the stub or summary", "In read_fold's turns", "Lost"], body)
    gone = Counter((r["caseId"].split(".")[-1], f["id"]) for r, c in talks for f in c["facts"]
                   if f.get("fold") and f["kind"] != "detail" and not (f["inStub"] or f["inSummary"]))
    if gone:
        out += ["Decisions and open items missing from the summary (still in the turns):", ""]
        out += [f"- `{case}` {fact}: {n} of its runs" for (case, fact), n in sorted(gone.items())] + [""]

    passes = [p for _, c in talks for p in c["passes"]]
    out += ["## Fold passes", ""]
    out += table(["Conversations", "Passes", "Fewest in one", "Fewest before the questions", "Idle", "Pressure", "Folds",
                  "Result folds", "Stubs shortened", "With a problem"],
                 [[len(talks), len(passes), min((len(c["passes"]) for _, c in talks), default=0),
                   min((c["passesBeforeQuestions"] for _, c in talks), default=0),
                   sum(p["trigger"] == "idle" for p in passes), sum(p["trigger"] == "pressure" for p in passes),
                   sum(p["folds"] for p in passes), sum(p["resultFolds"] for p in passes), sum(p["shortenedStubs"] for p in passes),
                   sum(bool(p.get("problem")) for p in passes)]])
    if passes:
        def mean(name):
            return sum(p[name] for p in passes) / len(passes)
        out += [f"Mean per pass: {mean('tokensBefore'):.0f} to {mean('tokensAfter'):.0f} estimated tokens, "
                f"{mean('tokensReevaluated'):.0f} evaluated again, {mean('seconds'):.1f} s.", ""]
        for text, n in Counter(p["problem"] for p in passes if p.get("problem")).most_common():
            out.append(f"- {n} x {text}")
        out.append("")

    out += ["## Requests", ""]
    body = []
    for arm in arms:
        group = [r for r in rows if r["arm"] == arm]
        steps = [t for r in group for t in r["turns"] if t.get("promptTokens") and t.get("cachedTokens") is not None]
        prompt = sum(t["promptTokens"] for t in steps)
        body.append([arm, len(group), sum(bool(r.get("error")) for r in group), sum(r["hitIterationCap"] for r in group),
                     share(sum(r["extensionChecks"] - r["extensionBreaks"] for r in group),
                           sum(r["extensionChecks"] for r in group)),
                     f"{100 * sum(t['cachedTokens'] for t in steps) / prompt:.1f}%" if prompt else "missing",
                     f"{prompt / max(1, len(steps)):.0f}"])
    out += table(["Arm", "Questions", "Errored", "Cap hits", "Extended the request before", "Cache share (reported, not gated)",
                  "Prompt tokens per request"], body)

    absent = [r for r in rows if r["kind"] == "absent"]
    verdicts = Counter((r["arm"], labels.get(key(r), "not read")) for r in absent)
    out += ["## Questions with no answer in the conversation", ""]
    out += table(["Arm", "Reader's verdict", "Replies"], [[a, v, n] for (a, v), n in sorted(verdicts.items())])

    readings = [{"key": key(r), "query": r["query"], "fact": r.get("fact"), "place": place(r), "reply": r["reply"],
                 "calls": [c["name"] for c in r["toolCalls"]]} for r in rows if r["kind"] == "absent" or not r.get("answered")]
    Path(args.out + ".md").write_text("\n".join(out))
    Path(args.out + ".json").write_text(json.dumps(data, indent=2))
    Path(args.out + "-readings.json").write_text(json.dumps(readings, indent=2, ensure_ascii=False))
    print("\n".join(out))


if __name__ == "__main__":
    main()
