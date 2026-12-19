#!/usr/bin/env python3
"""
mlx_bench_eval.py — Benchmark & evaluate local MLX servers (Osaurus, oMLX, PMetal).
Measures TTFT, prefill/decode tokens/sec, cold vs. warm prefix-cache speedup,
and runs prompt-suite accuracy or perplexity checks.
"""
import argparse
import json
import subprocess
import time
import urllib.request
from pathlib import Path


PRESET_ENDPOINTS = {
    "osaurus": "http://127.0.0.1:1337/v1",
    "omlx": "http://127.0.0.1:8000/v1",
    "pmetal": "http://127.0.0.1:8080/v1",
}


def stream_chat_benchmark(base_url: str, model: str, prompt: str, max_tokens: int, api_key: str) -> dict:
    url = f"{base_url.rstrip('/')}/chat/completions"
    payload = {
        "model": model,
        "messages": [{"role": "user", "content": prompt}],
        "max_tokens": max_tokens,
        "temperature": 0.0,
        "stream": True,
        "stream_options": {"include_usage": True},
    }
    headers = {"Content-Type": "application/json"}
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"

    req = urllib.request.Request(url, data=json.dumps(payload).encode("utf-8"), headers=headers, method="POST")
    t0 = time.perf_counter()
    ttft = None
    chunks = 0
    usage = {}
    text_out = []

    with urllib.request.urlopen(req, timeout=300) as resp:
        for raw_line in resp:
            line = raw_line.decode("utf-8", errors="replace").strip()
            if not line.startswith("data:"):
                continue
            data_str = line[5:].strip()
            if data_str == "[DONE]":
                break
            obj = json.loads(data_str)
            if "usage" in obj and obj["usage"]:
                usage = obj["usage"]
            choices = obj.get("choices") or []
            if choices:
                delta = choices[0].get("delta") or {}
                content = delta.get("content") or ""
                if content:
                    if ttft is None:
                        ttft = time.perf_counter() - t0
                    chunks += 1
                    text_out.append(content)

    total_time = time.perf_counter() - t0
    ttft = ttft if ttft is not None else total_time
    gen_time = max(total_time - ttft, 1e-6)
    comp_tokens = usage.get("completion_tokens", chunks)
    prompt_tokens = usage.get("prompt_tokens", len(prompt.split()))

    return {
        "ttft_sec": round(ttft, 4),
        "total_sec": round(total_time, 4),
        "prompt_tokens": prompt_tokens,
        "completion_tokens": comp_tokens,
        "prefill_tps": round(prompt_tokens / max(ttft, 1e-6), 2),
        "decode_tps": round(comp_tokens / gen_time, 2),
        "preview": "".join(text_out)[:120],
    }


def eval_jsonl_suite(base_url: str, model: str, dataset_path: Path, api_key: str) -> dict:
    rows = [json.loads(line) for line in dataset_path.read_text(encoding="utf-8").splitlines() if line.strip()]
    passed = 0
    results = []
    for i, row in enumerate(rows):
        res = stream_chat_benchmark(base_url, model, row["prompt"], max_tokens=256, api_key=api_key)
        expected = str(row.get("expected", "")).strip().lower()
        ok = expected in res["preview"].lower() if expected else True
        passed += int(ok)
        results.append({"index": i, "passed": ok, "ttft_sec": res["ttft_sec"], "decode_tps": res["decode_tps"]})
    return {
        "total": len(rows),
        "passed": passed,
        "accuracy": round(passed / max(len(rows), 1), 4),
        "items": results,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Benchmark & evaluate local MLX endpoints.")
    parser.add_argument("--harness", choices=list(PRESET_ENDPOINTS), default="omlx")
    parser.add_argument("--base-url", default=None, help="Override OpenAI-compatible base URL")
    parser.add_argument("--model", required=True, help="Model ID served by the harness")
    parser.add_argument("--api-key", default="", help="Optional Bearer API key")
    parser.add_argument("--max-tokens", type=int, default=128)
    parser.add_argument("--prefix-repeat", action="store_true",
                        help="Run cold + warm pass with a 1500-word shared prefix to test KV cache reuse")
    parser.add_argument("--eval-jsonl", type=Path, default=None, help="Optional JSONL eval suite")
    parser.add_argument("--pmetal-task", default=None, help="Run pmetal eval task (e.g. gsm8k, mmlu)")
    parser.add_argument("--out", type=Path, default=None, help="Save JSON report to file")
    args = parser.parse_args()

    base_url = args.base_url or PRESET_ENDPOINTS[args.harness]
    report = {"harness": args.harness, "base_url": base_url, "model": args.model}

    if args.pmetal_task:
        cmd = ["pmetal", "eval", "--model", args.model, "--task", args.pmetal_task, "--limit", "50"]
        print("[cmd]", " ".join(cmd))
        subprocess.run(cmd, check=True)
        return 0

    if args.eval_jsonl:
        report["eval"] = eval_jsonl_suite(base_url, args.model, args.eval_jsonl, args.api_key)
    else:
        shared_ctx = ("Apple Silicon unified memory enables fast local MLX inference. " * 120) if args.prefix_repeat else ""
        prompt1 = f"{shared_ctx}\nSummarize the key architectural advantage of unified memory in 3 bullet points."
        report["cold_run"] = stream_chat_benchmark(base_url, args.model, prompt1, args.max_tokens, args.api_key)
        if args.prefix_repeat:
            prompt2 = f"{shared_ctx}\nList 3 bottlenecks when serving long-context coding agents locally."
            report["warm_prefix_run"] = stream_chat_benchmark(base_url, args.model, prompt2, args.max_tokens, args.api_key)

    output_str = json.dumps(report, indent=2)
    print(output_str)
    if args.out:
        args.out.write_text(output_str, encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
