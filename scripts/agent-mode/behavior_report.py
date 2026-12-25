#!/usr/bin/env python3
"""Tables from the agent-behavior suite (OrchestratorAgentBehavior).

Usage: behavior_report.py RUN_DIR [RUN_DIR ...] --out PREFIX [--labels LABELS.json]

Reads every OrchestratorAgentBehavior.json under the run folders. Writes
PREFIX.md, PREFIX.json, and PREFIX-readings.json. A trial passes when every
check on it passed; errored trials stay in the denominator and are counted.
Cases skipped by the isolation list are reported beside the denominator.

The readings file holds each trial's requests, replies, and briefs, keyed
CASE|TRIAL, for the questions no check can settle. `--labels` adds the
reader's answers, as {"questions": {...}, "labels": {KEY: {QUESTION: ANSWER}}}.
"""

import argparse
import json
from collections import Counter, defaultdict
from pathlib import Path

NOTE = "agent mode record: "


def trials(case):
    return case.get("trialSummaries") or [case]


def record(trial):
    for note in trial.get("notes") or []:
        if note.startswith(NOTE):
            return json.loads(note[len(NOTE):])
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("runs", nargs="+", type=Path)
    parser.add_argument("--out", required=True)
    parser.add_argument("--labels", type=Path)
    args = parser.parse_args()

    files = sorted(p for run in args.runs for p in run.rglob("OrchestratorAgentBehavior.json"))
    if not files:
        raise SystemExit("no OrchestratorAgentBehavior.json found")
    cases, skipped, readings, models = defaultdict(list), {}, {}, set()
    for path in files:
        report = json.loads(path.read_text(encoding="utf-8"))
        models.add(report["modelId"])
        for case in report["cases"]:
            if case["outcome"] == "skipped":
                skipped[case["id"]] = (case.get("notes") or [""])[0]
                continue
            cases[case["id"]] += trials(case)

    lines = ["# Agent behavior in agent mode (dev set only)", "", f"Models: {', '.join(sorted(models))}.", "",
             "| Case | Trials passed | Errored | Checks that failed |", "| --- | --- | --- | --- |"]
    out, total = {}, Counter()
    for name in sorted(cases):
        outcomes = Counter(t["outcome"] for t in cases[name])
        failed = Counter(n[len("FAIL: "):] for t in cases[name] for n in t.get("notes") or [] if n.startswith("FAIL: "))
        total.update(outcomes)
        out[name] = {"trials": len(cases[name]), "outcomes": dict(outcomes), "failedChecks": dict(failed)}
        lines.append(f"| {name.split('.', 1)[-1]} | {outcomes['passed']}/{len(cases[name])} | {outcomes['errored']} | "
                     + "; ".join(f"{check} (x{n})" for check, n in sorted(failed.items())).replace("|", "\\|") + " |")
        for index, trial in enumerate(cases[name], 1):
            kept = record(trial)
            if kept is None:
                continue
            readings[f"{name}|{index}"] = {
                "outcome": trial["outcome"],
                "turns": [{k: t[k] for k in ("user", "calls", "dispatches", "cards", "reply", "hitIterationCap")} for t in kept["turns"]],
                "changes": kept["changes"], "notes": kept["notes"]}
    ran = sum(total.values())
    turns = [t for r in readings.values() for t in r["turns"]]
    handed = [t["dispatches"] for t in turns if t["dispatches"]]
    lines += ["", f"Turns that handed work over: {len(handed)}; more than once: {sum(len(d) > 1 for d in handed)}; "
              f"tasks: {sum(map(len, handed))}."]
    lines += ["", f"Trials passed: {total['passed']}/{ran}. Errored: {total['errored']}. "
              f"Turns that hit the iteration cap: {sum(t['hitIterationCap'] for t in turns)}/{len(turns)}.", "",
              f"Cases run: {len(cases)} of {len(cases) + len(skipped)}. Skipped: "
              + ("; ".join(f"{n.split('.', 1)[-1]} ({why})" for n, why in sorted(skipped.items())) or "none") + ".", ""]
    result = {"devSetOnly": True, "cases": out, "outcomes": dict(total), "skipped": skipped}
    if args.labels:
        labels = json.loads(args.labels.read_text(encoding="utf-8"))
        unknown = set(labels["labels"]) - set(readings)
        if unknown:
            raise SystemExit(f"labels for trials that aren't in these runs: {sorted(unknown)[:5]}")
        counts = defaultdict(Counter)
        for answers in labels["labels"].values():
            for question, answer in answers.items():
                counts[question][answer] += 1
        lines += ["## Read by the coding agent, with no second reader", "", "| Question | Answers |", "| --- | --- |"]
        lines += [f"| {labels['questions'][q]} | " + ", ".join(f"{a}: {n}" for a, n in sorted(c.items())) + " |"
                  for q, c in counts.items()]
        lines.append("")
        result["labels"] = {q: dict(c) for q, c in counts.items()}
    prefix = Path(args.out)
    prefix.parent.mkdir(parents=True, exist_ok=True)
    for suffix, text in ((".md", "\n".join(lines)), (".json", json.dumps(result, indent=2, sort_keys=True) + "\n"),
                         ("-readings.json", json.dumps(readings, indent=2, ensure_ascii=False) + "\n")):
        Path(str(prefix) + suffix).write_text(text, encoding="utf-8")
    print("\n".join(lines))


if __name__ == "__main__":
    main()
