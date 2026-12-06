#!/usr/bin/env python3
"""
sensory_gateway.py — Unified Multimodal Sensory Router (Ears, Eyes, Video, Local RAG)
for Osaurus (:1337) & oMLX (:8000).
"""
import argparse
import base64
import json
import math
import urllib.request
from pathlib import Path


def transcribe_audio(base_url: str, audio_path: Path, model: str, api_key: str = "") -> dict:
    boundary = "----OsaurusSensoryBoundary7MA4YWxkTrZu0gW"
    audio_bytes = audio_path.read_bytes()
    parts = [
        f"--{boundary}\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n{model}\r\n".encode("utf-8"),
        (
            f"--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{audio_path.name}\"\r\n"
            "Content-Type: application/octet-stream\r\n\r\n"
        ).encode("utf-8") + audio_bytes + b"\r\n",
        f"--{boundary}--\r\n".encode("utf-8"),
    ]
    body = b"".join(parts)
    headers = {"Content-Type": f"multipart/form-data; boundary={boundary}"}
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    req = urllib.request.Request(f"{base_url.rstrip('/')}/audio/transcriptions", data=body, headers=headers, method="POST")
    with urllib.request.urlopen(req, timeout=180) as resp:
        return json.loads(resp.read().decode("utf-8"))


def analyze_vision(base_url: str, image_path: Path, prompt: str, model: str, api_key: str = "") -> str:
    b64 = base64.b64encode(image_path.read_bytes()).decode("ascii")
    mime = "image/png" if image_path.suffix.lower() == ".png" else "image/jpeg"
    payload = json.dumps({
        "model": model,
        "messages": [{
            "role": "user",
            "content": [
                {"type": "text", "text": prompt},
                {"type": "image_url", "image_url": {"url": f"data:{mime};base64,{b64}"}},
            ],
        }],
        "max_tokens": 512,
    }).encode("utf-8")
    headers = {"Content-Type": "application/json"}
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    req = urllib.request.Request(f"{base_url.rstrip('/')}/chat/completions", data=payload, headers=headers, method="POST")
    with urllib.request.urlopen(req, timeout=180) as resp:
        return json.loads(resp.read().decode("utf-8"))["choices"][0]["message"]["content"]


def cosine_sim(a: list[float], b: list[float]) -> float:
    dot = sum(x * y for x, y in zip(a, b))
    na = math.sqrt(sum(x * x for x in a)) or 1e-9
    nb = math.sqrt(sum(y * y for y in b)) or 1e-9
    return dot / (na * nb)


def main() -> int:
    parser = argparse.ArgumentParser(description="Multimodal Sensory Gateway (Ears + Eyes)")
    parser.add_argument("--base-url", default="http://127.0.0.1:8000/v1")
    parser.add_argument("--model", default="default")
    parser.add_argument("--api-key", default="")
    sub = parser.add_subparsers(dest="mode", required=True)

    ears = sub.add_parser("ears")
    ears.add_argument("--audio", type=Path, required=True)

    eyes = sub.add_parser("eyes")
    eyes.add_argument("--image", type=Path, required=True)
    eyes.add_argument("--prompt", default="Describe what you see concisely.")

    args = parser.parse_args()
    if args.mode == "ears":
        print(json.dumps(transcribe_audio(args.base_url, args.audio, args.model, args.api_key), indent=2))
    elif args.mode == "eyes":
        print(analyze_vision(args.base_url, args.image, args.prompt, args.model, args.api_key))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
