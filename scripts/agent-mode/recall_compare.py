#!/usr/bin/env python3
"""Recall of one arm against another on one set of conversations (dev set).

Usage: recall_compare.py FOLDS.jsonl [READ.json] [--pair ARM,ARM]

The pair is folded,unfolded unless named.

READ.json lists replies whose exact-word result a reader changed:
[{"arm","case","run","fact","right"}]. Both counts are printed.
A question counts only if its request was answered in every arm of the file.
"""
import json
import math
import sys
from collections import defaultdict

T975 = {1: 12.706, 2: 4.303, 3: 3.182, 4: 2.776, 5: 2.571, 6: 2.447, 7: 2.365, 8: 2.306}


def pct(rows, right):
    n = sum(right(r) for r in rows)
    return f"{n}/{len(rows)} ({100 * n / len(rows):.1f}%)" if rows else "0/0"


argv = sys.argv[1:]
PAIR = ("folded", "unfolded")
if "--pair" in argv:
    at = argv.index("--pair")
    PAIR = tuple(argv[at + 1].split(","))
    del argv[at:at + 2]
A, B = PAIR
rows = [json.loads(line) for line in open(argv[0])]
talks = [r["conversation"] for r in rows if r.get("conversation") and r["arm"] == A]
rows = [r for r in rows if r["kind"] != "absent"]
read = {(x["arm"], x["case"], x["run"], x["fact"]): x["right"] for x in (json.load(open(argv[1])) if len(argv) > 1 else [])}
name = lambda r: r["caseId"].split(".")[-1]
exact = lambda r: r.get("answered") is True
judged = lambda r: read.get((r["arm"], name(r), r["run"], r["fact"]), exact(r))
lost = {(name(r), r["run"], r["query"]) for r in rows if r.get("error")}
kept = [r for r in rows if (name(r), r["run"], r["query"]) not in lost]
print(f"questions {len(rows)}, left out because a request failed: {len(lost)} per arm")
for title, right, use in (("exact words, everything", exact, rows), ("exact words", exact, kept), ("after reading", judged, kept)):
    arms = {a: [r for r in use if r["arm"] == a] for a in PAIR}
    gaps = defaultdict(list)
    for case in sorted({name(r) for r in use}):
        for run in sorted({r["run"] for r in use}):
            pair = [[r for r in arms[a] if name(r) == case and r["run"] == run] for a in arms]
            if all(pair):
                f, u = (sum(map(right, p)) / len(p) for p in pair)
                gaps[case].append(f - u)
    df = sum(len(g) - 1 for g in gaps.values())
    s = math.sqrt(sum((x - sum(g) / len(g)) ** 2 for g in gaps.values() for x in g) / df)
    count = sum(map(len, gaps.values()))
    rate = lambda a: sum(map(right, arms[a])) / len(arms[a])
    print(f"\n{title}: {A} {pct(arms[A], right)}, {B} {pct(arms[B], right)}, "
          f"gap {100 * (rate(A) - rate(B)):+.1f} points, limit {100 * max(T975[df] * s / math.sqrt(count), 1 / len(arms[A])):.1f}")
    for case, g in gaps.items():
        print("  ", case, pct([r for r in arms[A] if name(r) == case], right), "against",
              pct([r for r in arms[B] if name(r) == case], right), "per run", [round(100 * x, 1) for x in g])
folded = [r for r in kept if r["arm"] == A]
where = lambda r: "verbatim" if not (r.get("factState") or {}).get("fold") else "stub" if r["factState"].get("inStub") else "only in the fold"
called = lambda r: any((t.get("name") if isinstance(t, dict) else t) == "read_fold" for t in r["toolCalls"])
print(f"\n{A} arm, after reading")
for w in ("verbatim", "stub", "only in the fold"):
    print("  ", w, pct([r for r in folded if where(r) == w], judged))
inside = [r for r in folded if where(r) == "only in the fold"]
print("   only in the fold, searched", pct([r for r in inside if called(r)], judged))
for hosted in (True, False):
    part = [r for r in inside if bool(r.get("hostUnpacked")) == hosted]
    print(f"   only in the fold, summary attached={hosted}: searched {sum(map(called, part))}/{len(part)}; not searched right", pct([r for r in part if not called(r)], judged))
print("cap hits", {a: sum(bool(r.get("hitIterationCap")) for r in rows if r["arm"] == a) for a in PAIR},
      "raw", sum("<tool_call>" in (r.get("reply") or "") or "<function=" in (r.get("reply") or "") for r in rows))
unpacks = [u for t in talks for u in t["unpacks"]]
attached = [max(u["scores"].values()) for u in unpacks if u.get("attached") and u["scores"]]
print(f"summaries attached {len(attached)} of {len(unpacks)} turns with a hidden fold; {sum(s >= 0.55 for s in attached)} of them at the old mark of 0.55")
