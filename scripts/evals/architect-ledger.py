#!/usr/bin/env python3
"""Per-case cost and process table for eval reports that carry process INFO lines.

Reads `osaurus-evals run --out` reports (Architect, Configurator, and any
suite whose rows carry the same `INFO` lines) and prints, for each case, the
outcome, steps, tool calls, failed calls, seconds to the first tool action,
and the tokens the provider billed. With `--prices` it adds dollars and can
append a row per report to a JSONL ledger.

    scripts/evals/architect-ledger.py build/evals/architect/baseline.json \
        --prices 0.04,0.018,1.35 --ledger build/evals/architect/ledger.jsonl

Prices are dollars per million tokens: input, cache read, output. The billed
counts cover the agent's own loop; model steps inside an Architect test run
are separate calls and are not included.

`--experience` adds a second table. For Architect reports it reads the
transcripts; for Configurator reports it reads the rows' own INFO lines
(lookups before the first change, changes accepted, reply length and rule
breaks), and for agent-loop reports (AgentLoop, Everyday, Coding, ...) how each
reply read to its person, split into everyday and developer rows; neither
needs `--transcripts`.
"""

import argparse
import json
import os
import re
import sys

BILLED = re.compile(r"INFO billed tokens: input (\d+), cached (\d+), output (\d+)")
CALLS = re.compile(r"INFO tool calls (\d+)")
FAILED = re.compile(r"INFO failed calls (\d+): (.*)")
STEPS = re.compile(r"INFO steps (\d+)/(\d+)")
LOOKUPS = re.compile(r"INFO lookups before the first change: (\d+); changes accepted (\d+)/(\d+)")
REPLY_WORDS = re.compile(r"INFO reply: (\d+) words")
FIRST_STEP = re.compile(r"INFO first step: (\d+) output tokens")


def short_id(case_id):
    """The case id without its suite prefix (`architect.`, `configurator.`)."""
    return case_id.split(".", 1)[1] if "." in case_id else case_id


def case_row(case):
    notes = case.get("notes") or []
    telemetry = case.get("telemetry") or {}
    row = {
        "id": short_id(case["id"]),
        "outcome": case.get("outcome", "?"),
        "seconds": round((case.get("latencyMs") or 0) / 1000),
        "steps": telemetry.get("modelSteps"),
        "first_action_s": round(telemetry["firstActionMs"] / 1000) if telemetry.get("firstActionMs") else None,
        "calls": None,
        "failed_calls": 0,
        "failed_kinds": "",
        "input": None,
        "cached": None,
        "output": None,
        "fails": [n[5:] for n in notes if n.startswith("FAIL ")],
        "warns": [n[5:] for n in notes if n.startswith("WARN ")],
        "blocked": [n[9:] for n in notes if n.startswith("BLOCKED: ")],
    }
    for note in notes:
        if m := BILLED.search(note):
            row["input"], row["cached"], row["output"] = (int(g) for g in m.groups())
        elif m := CALLS.match(note):
            row["calls"] = int(m.group(1))
        elif row["steps"] is None and (m := STEPS.match(note)):
            row["steps"] = int(m.group(1))
        elif m := FAILED.match(note):
            row["failed_calls"] = int(m.group(1))
            row["failed_kinds"] = m.group(2)
    return row


JARGON = re.compile(r"\b(schema|schemas|binding|bindings|json|slot|slots|node|nodes|placeholder|payload)\b", re.I)


def experience_row(case, transcripts_dir):
    """What building felt like, read from the case's transcript.

    `patches` and `first_try` count `workflow_draft` patches and the share
    applied as sent; `think_1` is the output tokens of the first model step,
    spent before anything shows in the sidebar; `words` and `jargon` describe
    the final reply (the persona asks for short replies with no builder terms).
    """
    path = os.path.join(transcripts_dir, f"{case['id']}.trial-{case.get('trial', 1)}.json")
    if not os.path.exists(path):
        path = os.path.join(transcripts_dir, f"{case['id']}.trial-1.json")
    if not os.path.exists(path):
        return None
    with open(path) as handle:
        transcript = json.load(handle)
    patches = applied = 0
    first_patch_step = None
    for call in transcript.get("toolCalls", []):
        # `patch` and `node` are the two actions that change the draft.
        if call["name"] != "workflow_draft" or not re.search(r'"action"\s*:\s*"(patch|node)"', call["arguments"]):
            continue
        patches += 1
        if not call["wasError"]:
            applied += 1
            first_patch_step = first_patch_step or call["step"]
    steps = transcript.get("stepDiagnostics", [])
    reply = transcript.get("finalText", "").strip()
    output = [s.get("completionTokens") or 0 for s in steps]
    return {
        "id": short_id(case["id"]),
        "patches": patches,
        "first_try": applied / patches if patches else None,
        "think_1": output[0] if output else None,
        # Output tokens generated before the first patch landed.
        "to_patch": sum(output[:first_patch_step]) if first_patch_step else None,
        "words": len(reply.split()),
        "jargon": sorted({m.group(1).lower() for m in JARGON.finditer(reply)}),
        "plan_first": bool(steps) and (steps[0].get("contentCharacterCount") or 0) > 40,
    }


def configurator_experience_row(case):
    """What the handoff felt like, read from the row's INFO and WARN lines.

    `lookups` counts calls before the first apply, revert or import; `accepted`
    is the share of those changes the tool took as sent; `words` and `breaks`
    describe the reply against the persona (brief, no tool names, no typed
    YAML or JSON).
    """
    notes = case.get("notes") or []
    row = {"id": short_id(case["id"]), "lookups": None, "accepted": None, "changes": 0,
           "think_1": None, "words": None, "breaks": ""}
    for note in notes:
        if m := LOOKUPS.match(note):
            row["lookups"] = int(m.group(1))
            row["accepted"], row["changes"] = int(m.group(2)), int(m.group(3))
        elif m := FIRST_STEP.match(note):
            row["think_1"] = int(m.group(1))
        elif m := REPLY_WORDS.match(note):
            row["words"] = int(m.group(1))
        elif note.startswith("WARN reply breaks the persona's rules: "):
            row["breaks"] = note.split(": ", 1)[1]
    return row


def print_configurator_experience(cases):
    rows = [configurator_experience_row(c) for c in cases if c.get("outcome") != "skipped"]
    print(f"\n{'case':40} {'lookups':>7} {'changes':>9} {'think1':>6} {'words':>5}  reply breaks")
    for r in rows:
        changes = "-" if not r["changes"] else f"{r['accepted']}/{r['changes']}"
        print(
            f"{r['id'][:40]:40} {'-' if r['lookups'] is None else r['lookups']:>7} {changes:>9} "
            f"{'-' if r['think_1'] is None else r['think_1']:>6} {'-' if r['words'] is None else r['words']:>5}  "
            f"{r['breaks']}"
        )
    changes = sum(r["changes"] for r in rows)
    accepted = sum(r["accepted"] or 0 for r in rows)
    lookups = sorted(r["lookups"] for r in rows if r["lookups"] is not None)
    words = sorted(r["words"] for r in rows if r["words"] is not None)
    experience = {
        "changes": changes,
        "changes_accepted_first_try": accepted,
        "median_lookups_before_change": lookups[len(lookups) // 2] if lookups else None,
        "median_reply_words": words[len(words) // 2] if words else None,
        "replies_breaking_rules": sum(1 for r in rows if r["breaks"]),
        "cases": len(rows),
    }
    print(
        f"changes accepted as sent {accepted}/{changes}; median lookups before a change "
        f"{experience['median_lookups_before_change']}; median reply {experience['median_reply_words']} words; "
        f"{experience['replies_breaking_rules']}/{len(rows)} replies break the persona's rules"
    )
    return experience


REPLY_RULES = re.compile(r"WARN reply breaks the rules for (a developer|a non-technical person): (.*)")


def print_agent_loop_experience(cases):
    """How each reply read to its person, from the rows' INFO and WARN lines.

    `person` is `dev` for the coding set and `everyday` otherwise; `breaks`
    are the reply rules that person's reply broke (tool names, typed tool
    calls, machine paths, length), and `none` is a run that ended with no reply.
    """
    rows = []
    for case in cases:
        if case.get("outcome") == "skipped":
            continue
        row = {"id": short_id(case["id"]), "person": "everyday", "words": None, "breaks": "", "calls": None,
               "failed": 0}
        for note in case.get("notes") or []:
            if m := REPLY_RULES.match(note):
                row["person"] = "dev" if m.group(1) == "a developer" else "everyday"
                row["breaks"] = m.group(2)
                words = re.search(r"(\d+) words", m.group(2))
                row["words"] = int(words.group(1)) if words else None
            elif m := REPLY_WORDS.match(note):
                row["words"] = int(m.group(1))
            elif note.startswith("WARN no reply to "):
                row["person"] = "dev" if note.endswith("a developer") else "everyday"
                row["breaks"] = "none"
            elif m := CALLS.match(note):
                row["calls"] = int(m.group(1))
            elif m := FAILED.match(note):
                row["failed"] = int(m.group(1))
        rows.append(row)
    print(f"\n{'case':40} {'person':8} {'calls':>5} {'bad':>4} {'words':>5}  reply breaks")
    for r in rows:
        print(
            f"{r['id'][:40]:40} {r['person']:8} {'-' if r['calls'] is None else r['calls']:>5} {r['failed']:>4} "
            f"{'-' if r['words'] is None else r['words']:>5}  {r['breaks']}"
        )
    experience = {}
    for person in ("everyday", "dev"):
        group = [r for r in rows if r["person"] == person]
        if not group:
            continue
        words = sorted(r["words"] for r in group if r["words"] is not None)
        calls = sorted(r["calls"] for r in group if r["calls"] is not None)
        experience[person] = {
            "cases": len(group),
            "replies_breaking_rules": sum(1 for r in group if r["breaks"]),
            "median_reply_words": words[len(words) // 2] if words else None,
            "median_tool_calls": calls[len(calls) // 2] if calls else None,
            "failed_calls": sum(r["failed"] for r in group),
        }
        e = experience[person]
        print(
            f"{person}: {e['replies_breaking_rules']}/{e['cases']} replies break the rules; median reply "
            f"{e['median_reply_words']} words; median {e['median_tool_calls']} tool calls; "
            f"{e['failed_calls']} failed calls"
        )
    return experience


def dollars(row, prices):
    if prices is None or row["input"] is None:
        return None
    price_in, price_cached, price_out = prices
    uncached = max(0, row["input"] - (row["cached"] or 0))
    return (uncached * price_in + (row["cached"] or 0) * price_cached + row["output"] * price_out) / 1e6


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("reports", nargs="+")
    parser.add_argument("--prices", help="input,cached,output in dollars per million tokens")
    parser.add_argument("--ledger", help="append one summary row per report to this JSONL file")
    parser.add_argument("--details", action="store_true", help="print every FAIL and WARN line")
    parser.add_argument(
        "--experience", action="store_true",
        help="add a table read from <report>.transcripts: patches applied first try, output tokens "
        "before the first patch, reply length and wording")
    args = parser.parse_args()
    prices = tuple(float(p) for p in args.prices.split(",")) if args.prices else None
    if prices is not None and len(prices) != 3:
        sys.exit("--prices takes three numbers: input,cached,output")

    for path in args.reports:
        with open(path) as handle:
            report = json.load(handle)
        rows = [case_row(c) for c in report.get("cases", [])]
        print(f"\n{path}  ({report.get('modelId')}, {report.get('startedAt')})")
        header = f"{'case':34} {'outcome':8} {'sec':>5} {'steps':>5} {'calls':>5} {'bad':>4} {'1st s':>5} {'input':>9} {'cached':>9} {'output':>7} {'$':>7}"
        print(header)
        print("-" * len(header))
        total = 0.0
        unpriced = 0
        for row in rows:
            cost = dollars(row, prices)
            if cost is None:
                unpriced += 1 if row["outcome"] != "skipped" else 0
            else:
                total += cost

            def show(value):
                return "-" if value is None else str(value)

            print(
                f"{row['id'][:34]:34} {row['outcome']:8} {row['seconds']:>5} {show(row['steps']):>5} "
                f"{show(row['calls']):>5} {row['failed_calls']:>4} {show(row['first_action_s']):>5} "
                f"{show(row['input']):>9} {show(row['cached']):>9} {show(row['output']):>7} "
                f"{'-' if cost is None else f'{cost:.4f}':>7}"
            )
            if args.details:
                for line in row["blocked"]:
                    print(f"    BLOCKED {line[:200]}")
                for line in row["fails"]:
                    print(f"    FAIL {line[:240]}")
                for line in row["warns"]:
                    print(f"    WARN {line[:200]}")
                if row["failed_kinds"]:
                    print(f"    failed calls: {row['failed_kinds'][:240]}")
        experience = None
        transcripts_dir = path.removesuffix(".json") + ".transcripts"
        domains = {c.get("domain") for c in report.get("cases", [])}
        if args.experience and domains & {"configurator", "default_agent"}:
            experience = print_configurator_experience(report.get("cases", []))
        elif args.experience and "agent_loop" in domains:
            experience = print_agent_loop_experience(report.get("cases", []))
        elif args.experience and os.path.isdir(transcripts_dir):
            found = [experience_row(c, transcripts_dir) for c in report.get("cases", [])]
            found = [r for r in found if r is not None]
            print(f"\n{'case':34} {'patches':>7} {'1st try':>7} {'think1':>6} {'to patch':>8} {'words':>5} {'plan':>4}  jargon")
            for r in found:
                rate = "-" if r["first_try"] is None else f"{r['first_try']:.0%}"
                print(
                    f"{r['id'][:34]:34} {r['patches']:>7} {rate:>7} {r['think_1'] or 0:>6} "
                    f"{'-' if r['to_patch'] is None else r['to_patch']:>8} {r['words']:>5} "
                    f"{'yes' if r['plan_first'] else 'no':>4}  {', '.join(r['jargon'])}"
                )
            patches = sum(r["patches"] for r in found)
            applied = sum(round(r["first_try"] * r["patches"]) for r in found if r["first_try"] is not None)
            to_patch = sorted(r["to_patch"] for r in found if r["to_patch"] is not None)
            words = sorted(r["words"] for r in found)
            experience = {
                "patches": patches,
                "patches_applied_first_try": applied,
                "median_output_tokens_to_first_patch": to_patch[len(to_patch) // 2] if to_patch else None,
                "median_reply_words": words[len(words) // 2] if words else None,
                "replies_with_jargon": sum(1 for r in found if r["jargon"]),
                "plan_with_first_step": sum(1 for r in found if r["plan_first"]),
                "cases": len(found),
            }
            print(
                f"patches applied first try {applied}/{patches}; median output tokens to first patch "
                f"{experience['median_output_tokens_to_first_patch']}; median reply {experience['median_reply_words']} words; "
                f"{experience['replies_with_jargon']}/{len(found)} replies use builder terms; "
                f"{experience['plan_with_first_step']}/{len(found)} state a plan with the first step"
            )
        counts = {}
        for row in rows:
            counts[row["outcome"]] = counts.get(row["outcome"], 0) + 1
        scored = counts.get("passed", 0) + counts.get("failed", 0) + counts.get("errored", 0)
        summary = {
            "report": path,
            "model": report.get("modelId"),
            "started_at": report.get("startedAt"),
            "passed": counts.get("passed", 0),
            "scored": scored,
            "skipped": counts.get("skipped", 0),
            "failed_calls": sum(r["failed_calls"] for r in rows),
            "input_tokens": sum(r["input"] or 0 for r in rows),
            "cached_tokens": sum(r["cached"] or 0 for r in rows),
            "output_tokens": sum(r["output"] or 0 for r in rows),
            "cases_without_usage": unpriced,
            "dollars": round(total, 4) if prices else None,
        }
        if experience:
            summary["experience"] = experience
        print(
            f"passed {summary['passed']}/{scored} scored, {summary['skipped']} skipped; "
            f"failed calls {summary['failed_calls']}; input {summary['input_tokens']} "
            f"(cached {summary['cached_tokens']}), output {summary['output_tokens']}"
            + (f"; ${total:.4f}" if prices else "")
            + (f"; {unpriced} case(s) reported no usage" if unpriced else "")
        )
        if args.ledger:
            with open(args.ledger, "a") as handle:
                handle.write(json.dumps(summary) + "\n")


if __name__ == "__main__":
    main()
