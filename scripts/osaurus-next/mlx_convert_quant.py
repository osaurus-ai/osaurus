#!/usr/bin/env python3
"""
mlx_convert_quant.py — Convert HuggingFace / local models to MLX & quantize.
Supports mlx_lm.convert (4/6/8-bit affine, mxfp4, nvfp4, mxfp8, mixed-bit recipes)
and direct staging into Osaurus (~/MLXModels) or oMLX (~/.omlx/models).
"""
import argparse
import os
import subprocess
import sys
from pathlib import Path


DEFAULT_OSAURUS_DIR = Path.home() / "MLXModels"
DEFAULT_OMLX_DIR = Path.home() / ".omlx" / "models"


def build_mlx_convert_cmd(args: argparse.Namespace) -> list[str]:
    cmd = [
        sys.executable, "-m", "mlx_lm", "convert",
        "--hf-path", args.model,
        "--mlx-path", args.output,
    ]
    if args.quantize:
        cmd.append("--quantize")
        if args.q_bits:
            cmd.extend(["--q-bits", str(args.q_bits)])
        if args.q_group_size:
            cmd.extend(["--q-group-size", str(args.q_group_size)])
        if args.q_mode:
            cmd.extend(["--q-mode", args.q_mode])
        if args.quant_predicate:
            cmd.extend(["--quant-predicate", args.quant_predicate])
    if args.dtype:
        cmd.extend(["--dtype", args.dtype])
    if args.dequantize:
        cmd.append("--dequantize")
    if args.trust_remote_code:
        cmd.append("--trust-remote-code")
    if args.upload_repo:
        cmd.extend(["--upload-repo", args.upload_repo])
    return cmd


def register_for_harness(output_dir: Path, target: str) -> None:
    if target == "osaurus":
        dest_root = Path(os.environ.get("OSU_MODELS_DIR", DEFAULT_OSAURUS_DIR))
    elif target == "omlx":
        dest_root = DEFAULT_OMLX_DIR
    else:
        return
    dest_root.mkdir(parents=True, exist_ok=True)
    link_path = dest_root / output_dir.name
    if link_path.exists() or link_path.is_symlink():
        print(f"[register] {link_path} already exists; skipping symlink.")
    else:
        link_path.symlink_to(output_dir.resolve())
        print(f"[register] Symlinked {output_dir.resolve()} -> {link_path}")


def main() -> int:
    parser = argparse.ArgumentParser(description="Convert & quantize models to MLX format.")
    parser.add_argument("--model", required=True, help="HF repo ID or local model path")
    parser.add_argument("--output", required=True, help="Output directory for MLX model")
    parser.add_argument("-q", "--quantize", action="store_true", help="Quantize weights")
    parser.add_argument("--q-bits", type=int, default=4, choices=[2, 3, 4, 6, 8], help="Bits per weight")
    parser.add_argument("--q-group-size", type=int, default=64, choices=[32, 64, 128], help="Group size")
    parser.add_argument("--q-mode", default="affine", choices=["affine", "mxfp4", "nvfp4", "mxfp8"])
    parser.add_argument("--quant-predicate", choices=["mixed_2_6", "mixed_3_4", "mixed_3_6", "mixed_4_6"],
                        help="Mixed-bit quantization recipe")
    parser.add_argument("--dtype", choices=["float16", "bfloat16", "float32"], default=None)
    parser.add_argument("-d", "--dequantize", action="store_true", help="Dequantize an MLX model")
    parser.add_argument("--trust-remote-code", action="store_true")
    parser.add_argument("--upload-repo", default=None, help="Optional HF repo to upload result")
    parser.add_argument("--register", choices=["none", "osaurus", "omlx"], default="none",
                        help="Symlink output into Osaurus (~/MLXModels) or oMLX (~/.omlx/models)")
    parser.add_argument("--dry-run", action="store_true", help="Print command without executing")
    args = parser.parse_args()

    cmd = build_mlx_convert_cmd(args)
    print("[cmd]", " ".join(cmd))
    if args.dry_run:
        return 0

    subprocess.run(cmd, check=True)
    if args.register != "none":
        register_for_harness(Path(args.output), args.register)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
