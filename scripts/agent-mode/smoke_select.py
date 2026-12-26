#!/usr/bin/env python3
"""Pick the smoke-pass cases: one per (suite, domain).

For each pair the first case id (sorted) that the strict-isolation
exclusion list does not exclude is chosen; a pair whose cases are all
excluded contributes its first excluded case, so the runner's skip path is
exercised too. The `--filter` value the CLI receives is a `|`-separated
list of id substrings, so a chosen id that is a substring of another case
id in the run would pull that case in; such a pair moves to its next
candidate, and the script fails if none is left.

    smoke_select.py --suites-dir DIR --exclusions FILE --out selection.json
"""
import argparse
import json
import pathlib
import sys


def load_cases(suites_dir):
    cases = []
    for suite in sorted(p for p in suites_dir.iterdir() if p.is_dir()):
        for path in sorted(suite.glob("*.json")):
            try:
                data = json.loads(path.read_text())
            except json.JSONDecodeError:
                continue
            if isinstance(data, dict) and "id" in data and "query" in data:
                cases.append({"suite": suite.name, "id": data["id"], "domain": data.get("domain", "")})
    return cases


def exclusion(case, exclusions):
    if case["id"] in exclusions.get("cases", {}):
        return exclusions["cases"][case["id"]]
    return exclusions.get("suites", {}).get(case["suite"])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--suites-dir", required=True)
    parser.add_argument("--exclusions", required=True)
    parser.add_argument("--out", required=True)
    args = parser.parse_args()

    cases = load_cases(pathlib.Path(args.suites_dir))
    exclusions = json.loads(pathlib.Path(args.exclusions).read_text())
    all_ids = [c["id"] for c in cases]

    pairs = {}
    for case in cases:
        pairs.setdefault((case["suite"], case["domain"]), []).append(case)

    selection = []
    for (suite, domain), members in sorted(pairs.items()):
        members.sort(key=lambda c: c["id"])
        runnable = [c for c in members if exclusion(c, exclusions) is None]
        candidates = runnable or members
        chosen = next(
            (c for c in candidates if sum(c["id"] in other for other in all_ids) == 1),
            None,
        )
        if chosen is None:
            print(f"smoke_select: no unambiguous id for {suite}/{domain}", file=sys.stderr)
            return 1
        selection.append({
            "suite": suite,
            "domain": domain,
            "id": chosen["id"],
            "casesInPair": len(members),
            "excludedInPair": len(members) - len(runnable),
            "expectedSkip": exclusion(chosen, exclusions),
        })

    pathlib.Path(args.out).write_text(json.dumps({
        "pairs": len(selection),
        "suites": sorted({s["suite"] for s in selection}),
        "selection": selection,
    }, indent=2) + "\n")
    print(f"smoke_select: {len(selection)} pairs across {len({s['suite'] for s in selection})} suites")
    return 0


if __name__ == "__main__":
    sys.exit(main())
