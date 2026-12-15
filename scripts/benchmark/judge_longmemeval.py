#!/usr/bin/env python3
"""
Grade a LongMemEval run produced by `ingest_longmemeval.py` and print the
per-category report.

The judge is any OpenAI-compatible chat endpoint. The reference evaluator
uses gpt-4o; set JUDGE_BASE_URL / JUDGE_API_KEY / JUDGE_MODEL to match the
run you want to compare against. Without a judge (`--no-judge`) the report
covers runtime metrics only and the rows stay ungraded for manual review.

Usage:
    python scripts/benchmark/judge_longmemeval.py results/lme-dev.jsonl
"""

import argparse
import json
import os
import statistics
import sys
from collections import defaultdict
from pathlib import Path

import httpx

from longmemeval_utils import QUESTION_TYPES, judge_prompt, load


def judge(client: httpx.Client, base: str, key: str, model: str, prompt: str, max_tokens: int) -> bool | None:
    resp = client.post(
        f"{base.rstrip('/')}/chat/completions",
        headers={"Authorization": f"Bearer {key}"} if key else {},
        json={"model": model, "messages": [{"role": "user", "content": prompt}], "temperature": 0,
              "max_tokens": max_tokens},
        timeout=120,
    )
    resp.raise_for_status()
    text = resp.json()["choices"][0]["message"]["content"].strip().lower()
    if text.startswith("yes"):
        return True
    if text.startswith("no"):
        return False
    return None


def main():
    parser = argparse.ArgumentParser(description="Grade a LongMemEval run")
    parser.add_argument("results", help="JSONL from ingest_longmemeval.py")
    parser.add_argument("--variant", choices=["s", "oracle"], default="s")
    parser.add_argument("--judge-base-url", default=os.environ.get("JUDGE_BASE_URL", "https://api.openai.com/v1"))
    parser.add_argument("--judge-model", default=os.environ.get("JUDGE_MODEL", "gpt-4o-2024-08-06"))
    # The reference evaluator allows 10 tokens; a reasoning judge needs room
    # to close its reasoning before the yes/no.
    parser.add_argument("--judge-max-tokens", type=int, default=int(os.environ.get("JUDGE_MAX_TOKENS", "10")))
    parser.add_argument("--no-judge", action="store_true")
    parser.add_argument("--report", default=None, help="write the summary JSON here (default: <results>.report.json)")
    args = parser.parse_args()
    key = os.environ.get("JUDGE_API_KEY", os.environ.get("OPENAI_API_KEY", ""))

    entries = {e["question_id"]: e for e in load(args.variant)}
    path = Path(args.results)
    rows = [json.loads(line) for line in path.read_text().splitlines() if line.strip()]

    if not args.no_judge:
        with httpx.Client() as client:
            for row in rows:
                if row.get("correct") is not None or "error" in row:
                    continue
                entry = entries[row["question_id"]]
                try:
                    row["correct"] = judge(client, args.judge_base_url, key, args.judge_model,
                                           judge_prompt(entry, row.get("response", "")), args.judge_max_tokens)
                except httpx.HTTPError as e:
                    print(f"judge failed for {row['question_id']}: {e}", file=sys.stderr)
        path.write_text("".join(json.dumps(r) + "\n" for r in rows))

    by_cat: dict[str, list[dict]] = defaultdict(list)
    for row in rows:
        by_cat[row["category"]].append(row)

    def summarize(group: list[dict]) -> dict:
        graded = [r for r in group if r.get("correct") is not None]
        correct = sum(1 for r in graded if r["correct"])
        mem = [r["memory_tokens"] for r in group if isinstance(r.get("memory_tokens"), int)]
        tps = [r["tokens_per_second"] for r in group if isinstance(r.get("tokens_per_second"), (int, float))]
        return {
            "correct": correct,
            "graded": len(graded),
            "total": len(group),
            "errors": sum(1 for r in group if "error" in r),
            "missing_token_rate": sum(1 for r in group if r.get("tokens_per_second") is None),
            "accuracy": round(100 * correct / len(graded), 1) if graded else None,
            "avg_memory_tokens": round(statistics.mean(mem), 1) if mem else None,
            "memory_injected_rate": round(100 * sum(1 for m in mem if m > 0) / len(mem), 1) if mem else None,
            "avg_tokens_per_second": round(statistics.mean(tps), 1) if tps else None,
        }

    report = {"results": str(path), "judge_model": None if args.no_judge else args.judge_model,
              "categories": {}, "overall": summarize(rows)}
    print(f"\nLongMemEval-{args.variant}: {path}")
    print(f"{'category':<28}{'score':>14}{'acc %':>8}{'mem tok':>9}{'inj %':>7}{'tok/s':>8}{'err':>5}")
    for name in QUESTION_TYPES + ["abstention"]:
        if name not in by_cat:
            continue
        s = summarize(by_cat[name])
        report["categories"][name] = s
        print(f"{name:<28}{s['correct']:>6}/{s['graded']:<3}of {s['total']:<3}{str(s['accuracy']):>8}"
              f"{str(s['avg_memory_tokens']):>9}{str(s['memory_injected_rate']):>7}"
              f"{str(s['avg_tokens_per_second']):>8}{s['errors']:>5}")
    o = report["overall"]
    print(f"{'overall':<28}{o['correct']:>6}/{o['graded']:<3}of {o['total']:<3}{str(o['accuracy']):>8}"
          f"{str(o['avg_memory_tokens']):>9}{str(o['memory_injected_rate']):>7}"
          f"{str(o['avg_tokens_per_second']):>8}{o['errors']:>5}")
    if o["missing_token_rate"]:
        print(f"\n{o['missing_token_rate']} row(s) have no token/s and count as blocked rows.")

    report_path = Path(args.report) if args.report else path.with_suffix(".report.json")
    report_path.write_text(json.dumps(report, indent=2) + "\n")
    print(f"\nReport: {report_path}")


if __name__ == "__main__":
    main()
