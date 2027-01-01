#!/usr/bin/env python3
"""
mlx_jit_train.py — Just-in-time LoRA, QLoRA, DPO, and GRPO/RL tuning for Apple Silicon.
Supports native mlx_lm.lora (SFT + fuse) and PMetal (SFT, DPO/SimPO/ORPO, GRPO/DAPO),
plus on-the-fly chat-log JSONL preparation and hot-swap adapter loading.
"""
import argparse
import json
import subprocess
import sys
import urllib.request
from pathlib import Path


def prepare_sft_jsonl(raw_jsonl: Path, out_dir: Path, valid_ratio: float = 0.1) -> Path:
    out_dir.mkdir(parents=True, exist_ok=True)
    lines = [ln.strip() for ln in raw_jsonl.read_text(encoding="utf-8").splitlines() if ln.strip()]
    normalized = []
    for ln in lines:
        obj = json.loads(ln)
        if "messages" in obj:
            normalized.append(json.dumps({"messages": obj["messages"]}, ensure_ascii=False))
        elif "prompt" in obj and "completion" in obj:
            normalized.append(json.dumps({
                "messages": [
                    {"role": "user", "content": obj["prompt"]},
                    {"role": "assistant", "content": obj["completion"]},
                ]
            }, ensure_ascii=False))
        elif "text" in obj:
            normalized.append(json.dumps({"text": obj["text"]}, ensure_ascii=False))

    split_idx = max(1, int(len(normalized) * (1.0 - valid_ratio))) if len(normalized) > 1 else len(normalized)
    (out_dir / "train.jsonl").write_text("\n".join(normalized[:split_idx]) + "\n", encoding="utf-8")
    (out_dir / "valid.jsonl").write_text("\n".join(normalized[split_idx:] or normalized[:1]) + "\n", encoding="utf-8")
    return out_dir


def build_train_cmd(args: argparse.Namespace, data_dir: Path) -> list[str]:
    if args.backend == "mlx_lm":
        cmd = [
            sys.executable, "-m", "mlx_lm", "lora",
            "--model", args.model,
            "--train",
            "--data", str(data_dir),
            "--iters", str(args.iters),
            "--batch-size", str(args.batch_size),
            "--learning-rate", str(args.lr),
            "--adapter-path", str(args.adapter_out),
        ]
        if args.grad_checkpoint:
            cmd.append("--grad-checkpoint")
        return cmd

    if args.method == "grpo":
        return [
            "pmetal", "grpo",
            "--model", args.model,
            "--dataset", str(data_dir / "train.jsonl"),
            "--output", str(args.adapter_out),
            "--reasoning-rewards",
        ]
    if args.method in ("dpo", "simpo", "orpo"):
        return [
            "pmetal", "preference",
            "--model", args.model,
            "--dataset", str(data_dir / "train.jsonl"),
            "--loss", args.method,
            "--output", str(args.adapter_out),
        ]
    cmd = [
        "pmetal", "train",
        "--model", args.model,
        "--dataset", str(data_dir / "train.jsonl"),
        "--output", str(args.adapter_out),
        "--lora-r", str(args.lora_r),
        "--batch-size", str(args.batch_size),
        "--learning-rate", str(args.lr),
    ]
    if args.qlora:
        cmd.extend(["--quantization", "nf4"])
    return cmd


def hot_swap_adapter(server_url: str, adapter_path: Path, adapter_name: str) -> None:
    url = f"{server_url.rstrip('/')}/adapters"
    payload = json.dumps({"name": adapter_name, "path": str(adapter_path.resolve())}).encode("utf-8")
    req = urllib.request.Request(url, data=payload, headers={"Content-Type": "application/json"}, method="POST")
    with urllib.request.urlopen(req, timeout=30) as resp:
        print(f"[hot-swap] {resp.status}: {resp.read().decode('utf-8')}")


def main() -> int:
    parser = argparse.ArgumentParser(description="JIT LoRA / QLoRA / DPO / GRPO trainer for Apple Silicon.")
    parser.add_argument("--backend", choices=["mlx_lm", "pmetal"], default="mlx_lm")
    parser.add_argument("--method", choices=["sft", "dpo", "simpo", "orpo", "grpo"], default="sft")
    parser.add_argument("--model", required=True, help="Base model ID or local MLX path")
    parser.add_argument("--dataset", type=Path, required=True, help="Input JSONL file or prepared data dir")
    parser.add_argument("--adapter-out", type=Path, default=Path("./jit_adapters"))
    parser.add_argument("--iters", type=int, default=100, help="Training iterations (mlx_lm)")
    parser.add_argument("--lora-r", type=int, default=16, help="LoRA rank (pmetal)")
    parser.add_argument("--batch-size", type=int, default=2)
    parser.add_argument("--lr", type=float, default=1e-4)
    parser.add_argument("--qlora", action="store_true", help="Enable NF4 QLoRA (pmetal)")
    parser.add_argument("--grad-checkpoint", action="store_true", help="Save RAM during mlx_lm training")
    parser.add_argument("--fuse-to", type=Path, default=None, help="Optional output path to fuse LoRA into base model")
    parser.add_argument("--hot-swap-url", default=None, help="Optional PMetal /v1 URL to hot-load adapter")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()

    data_dir = prepare_sft_jsonl(args.dataset, args.adapter_out / "_prepared_data") if args.dataset.is_file() else args.dataset
    cmd = build_train_cmd(args, data_dir)
    print("[train]", " ".join(cmd))
    if not args.dry_run:
        subprocess.run(cmd, check=True)

    if args.fuse_to:
        if args.backend == "mlx_lm":
            fuse_cmd = [sys.executable, "-m", "mlx_lm", "fuse", "--model", args.model,
                        "--adapter-path", str(args.adapter_out), "--save-path", str(args.fuse_to)]
        else:
            fuse_cmd = ["pmetal", "fuse", "--model", args.model,
                        "--lora", str(args.adapter_out / "adapter_model.safetensors"), "--output", str(args.fuse_to)]
        print("[fuse]", " ".join(fuse_cmd))
        if not args.dry_run:
            subprocess.run(fuse_cmd, check=True)

    if args.hot_swap_url and not args.dry_run:
        hot_swap_adapter(args.hot_swap_url, args.adapter_out, args.adapter_out.name)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
