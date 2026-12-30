#!/usr/bin/env python3
"""Cloud spend ledger for agent-mode eval runs.

    spend_ledger.py check  --ledger L --config C
    spend_ledger.py charge --ledger L --config C REPORT.json|ROWS.jsonl [...]

`check` exits 4 when the ledger total has reached the configured cap.
`charge` adds the cost of every case in the given reports at full input
price (cache discounts are ignored, so the ledger only over-counts). A case
without token telemetry is charged the configured unmetered amount.
A `.jsonl` file holds `arm-run`, `fold-run`, or `stress-run` rows: each row is charged its turns'
runtime token counts, or the unmetered amount when it has no turns or any
turn lacks a prompt count.
"""

import json
import os
import sys
import time


def load(path, default):
    if not os.path.exists(path):
        return default
    with open(path) as fh:
        return json.load(fh)


def option(argv, name):
    return argv[argv.index(name) + 1] if name in argv else None


def main(argv):
    if len(argv) < 2 or argv[1] not in ("check", "charge"):
        sys.stderr.write(__doc__)
        return 2
    ledger_path = option(argv, "--ledger")
    config = load(option(argv, "--config"), {})["cloud"]
    cap = float(config["spendCapUSD"]["value"])
    price = config["priceUSDPerMillionTokens"]
    unmetered = config["unmeteredCaseChargeTokens"]
    ledger = load(ledger_path, {"capUSD": cap, "totalUSD": 0.0, "entries": []})

    if argv[1] == "check":
        print(json.dumps({"totalUSD": round(ledger["totalUSD"], 6), "capUSD": cap}))
        return 4 if ledger["totalUSD"] >= cap else 0

    reports = [
        a for a in argv[2:]
        if a.endswith((".json", ".jsonl")) and a not in (ledger_path, option(argv, "--config"))
    ]
    for path in reports:
        if path.endswith(".jsonl"):
            with open(path) as fh:
                cases = [json.loads(line) for line in fh if line.strip()]
        else:
            cases = load(path, {}).get("cases", [])
        input_tokens = output_tokens = unmetered_cases = 0
        for case in cases:
            if path.endswith(".jsonl"):
                turns = case.get("turns") or []
                metered = bool(turns or case.get("build")) and all(t.get("promptTokens") is not None for t in turns)
                prompt = sum(t["promptTokens"] for t in turns) if metered else None
                completion = sum(t.get("completionTokens") or 0 for t in turns)
                folds = case.get("conversation") or {}
                if metered:
                    prompt += folds.get("foldInputTokens", 0)
                    completion += folds.get("foldOutputTokens", 0)
            else:
                telemetry = case.get("telemetry") or {}
                prompt = telemetry.get("promptTokensTotal")
                completion = telemetry.get("completionTokens")
            if prompt is None:
                unmetered_cases += 1
                input_tokens += unmetered["input"]
                output_tokens += unmetered["output"]
            else:
                input_tokens += prompt
                output_tokens += completion or 0
        cost = (input_tokens * price["input"] + output_tokens * price["output"]) / 1_000_000
        ledger["totalUSD"] += cost
        ledger["entries"].append({
            "report": os.path.basename(path),
            "cases": len(cases),
            "unmeteredCases": unmetered_cases,
            "inputTokens": input_tokens,
            "outputTokens": output_tokens,
            "costUSD": round(cost, 6),
            "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        })
    ledger["capUSD"] = cap
    os.makedirs(os.path.dirname(os.path.abspath(ledger_path)), exist_ok=True)
    notice = float(config["spendNoticeUSD"]["value"])
    if ledger["totalUSD"] >= notice and not ledger.get("noticeAt"):
        ledger["noticeAt"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        notice_path = os.path.join(os.path.dirname(os.path.abspath(ledger_path)), "SPEND-NOTICE.txt")
        with open(notice_path, "w") as fh:
            fh.write(f"Cloud spend passed ${notice:.2f}: ${ledger['totalUSD']:.4f} of the ${cap:.2f} cap at {ledger['noticeAt']}.\n")
        sys.stderr.write(f"SPEND NOTICE: cloud spend passed ${notice:.2f} (now ${ledger['totalUSD']:.4f} of ${cap:.2f})\n")
    with open(ledger_path, "w") as fh:
        json.dump(ledger, fh, indent=2)
    print(json.dumps({"totalUSD": round(ledger["totalUSD"], 6), "capUSD": cap, "noticeUSD": notice}))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
