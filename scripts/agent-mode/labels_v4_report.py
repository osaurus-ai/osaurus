#!/usr/bin/env python3
"""Saved arm rows under the v2, v3, and v4 labels, side by side.

    scripts/agent-mode/labels_v4_report.py REPLY_LABELS_DIR STAGE ROWS.jsonl ...

REPLY_LABELS_DIR holds a reader's labels of the recorded replies. They belong
to one run, so they are not in the repository. STAGE is stage-1 or stage-2:
whose v3 and v4 reply labels to use. Nothing is
run again, and the v2 and v3 scores are those of arm_report.py.
"""

import json
import sys
from collections import Counter, defaultdict
from pathlib import Path

import arm_report as arms

REPO = Path(__file__).resolve().parents[2]
LABELS = REPO / "Packages/OsaurusEvals/Labels"


def v4_row(row, v3, v4, replies):
    changed = arms.v3_row(row, v3)
    if changed is not row or row["caseId"] not in v4["research"]["cases"]:
        return changed
    if replies.get(arms.row_key(row)) != "answered":
        return row
    return {**row, "chosen": None, "outcome": "correct", "argumentErrors": None, "valueChecks": None}


def main(argv):
    if len(argv) < 4:
        sys.exit(__doc__)
    reviews, stage, rows = Path(argv[1]), argv[2], []
    for path in argv[3:]:
        rows += [json.loads(line) for line in open(path)]
    v3 = json.loads((LABELS / "orchestrator-agent-v3.json").read_text())
    v4 = json.loads((LABELS / "orchestrator-agent-v4.json").read_text())
    replies = json.loads((reviews / "stage-4-followup-v4-labels.json").read_text())
    assumed3 = json.loads((reviews / f"{stage}-v3-assumption-labels.json").read_text())
    review = json.loads((reviews / f"{'stage-1-v2' if stage == 'stage-1' else stage}-missing-input-labels.json").read_text())
    assumed4 = {**assumed3, **replies["assumptions"][stage]}

    groups, missing, waiting = defaultdict(list), defaultdict(lambda: (Counter(), Counter())), []
    for row in rows:
        if row.get("missingArguments"):
            for counts, assumed in zip(missing[row["arm"]], (assumed3, assumed4)):
                counts[arms.v3_missing_result(row, v3, review, assumed)] += 1
            continue
        kind = "multi-turn" if row.get("turn") else "v2"
        groups[kind, row["arm"]].append(row)
        if row["caseId"] in v4["research"]["cases"] and row["outcome"] == "missedUse" and arms.v3_row(row, v3) is row \
                and arms.row_key(row) not in replies["research"][stage]:
            waiting.append(arms.row_key(row))
    print("| Cases | Arm | Metric | v2 | v3 | v4 |\n| --- | --- | --- | --- | --- | --- |")
    for (kind, arm), found in sorted(groups.items()):
        scores = [arms.score(found), arms.score([arms.v3_row(r, v3) for r in found]),
                  arms.score([v4_row(r, v3, v4, replies["research"][stage]) for r in found])]
        for metric in arms.METRICS:
            print(f"| {kind} | {arm} | {metric} | " + " | ".join(arms.fmt(s[metric]) for s in scores) + " |")
    print("\n| Missing input, arm | Labels | Rows | " + " | ".join(arms.V3_MISSING) + " |\n| --- | --- | --- |"
          + " --- |" * len(arms.V3_MISSING))
    for arm, pair in sorted(missing.items()):
        for name, counts in zip(("v3", "v4"), pair):
            print(f"| {arm} | {name} | {sum(counts.values())} | " + " | ".join(str(counts[r]) for r in arms.V3_MISSING) + " |")
    if waiting:
        sys.exit("no v4 reply label: " + ", ".join(waiting))


if __name__ == "__main__":
    main(sys.argv)
