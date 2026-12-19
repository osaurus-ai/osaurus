#!/usr/bin/env python3
"""
character_world_studio.py — SillyTavern TavernCard V2 (JSON & PNG) + World Lorebook engine
for Osaurus (:1337), oMLX (:8000), or any OpenAI-compatible local MLX server.
"""
import argparse
import base64
import json
import struct
import urllib.request
import zlib
from pathlib import Path
from typing import Any


def _png_chunks(data: bytes) -> list[tuple[bytes, bytes]]:
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("Not a valid PNG file.")
    pos = 8
    chunks = []
    while pos < len(data):
        length = struct.unpack(">I", data[pos:pos + 4])[0]
        ctype = data[pos + 4:pos + 8]
        cdata = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        chunks.append((ctype, cdata))
    return chunks


def read_card(path: Path) -> dict[str, Any]:
    if path.suffix.lower() == ".json":
        return json.loads(path.read_text(encoding="utf-8"))
    if path.suffix.lower() == ".png":
        for ctype, cdata in _png_chunks(path.read_bytes()):
            if ctype == b"tEXt" and b"\x00" in cdata:
                key, val = cdata.split(b"\x00", 1)
                if key == b"chara":
                    return json.loads(base64.b64decode(val).decode("utf-8"))
        raise ValueError("No TavernCard 'chara' tEXt chunk found in PNG.")
    raise ValueError(f"Unsupported card format: {path.suffix}")


def write_card_png(card: dict[str, Any], base_png: Path, out_png: Path) -> None:
    encoded = base64.b64encode(json.dumps(card, ensure_ascii=False).encode("utf-8"))
    chara_chunk_data = b"chara\x00" + encoded
    chunks = [(c, d) for c, d in _png_chunks(base_png.read_bytes()) if not (c == b"tEXt" and d.startswith(b"chara\x00"))]
    out_bytes = bytearray(b"\x89PNG\r\n\x1a\n")
    inserted = False
    for ctype, cdata in chunks:
        if ctype == b"IEND" and not inserted:
            crc = zlib.crc32(b"tEXt" + chara_chunk_data) & 0xFFFFFFFF
            out_bytes.extend(struct.pack(">I", len(chara_chunk_data)) + b"tEXt" + chara_chunk_data + struct.pack(">I", crc))
            inserted = True
        crc = zlib.crc32(ctype + cdata) & 0xFFFFFFFF
        out_bytes.extend(struct.pack(">I", len(cdata)) + ctype + cdata + struct.pack(">I", crc))
    out_png.write_bytes(bytes(out_bytes))


def expand_macros(text: str, char_name: str, user_name: str) -> str:
    return text.replace("{{char}}", char_name).replace("{{user}}", user_name)


def match_lorebook(entries: list[dict[str, Any]], context_text: str, char_name: str, user_name: str, max_chars: int = 3000) -> str:
    haystack = context_text.lower()
    matched = []
    for entry in sorted(entries, key=lambda e: e.get("insertion_order", 100)):
        if not entry.get("enabled", True):
            continue
        is_constant = entry.get("constant", False)
        keys = [k.strip().lower() for k in entry.get("keys", []) if k.strip()]
        sec_keys = [k.strip().lower() for k in entry.get("secondary_keys", []) if k.strip()]
        hit = is_constant or any(k in haystack for k in keys)
        if hit and entry.get("selective", False) and sec_keys:
            hit = any(sk in haystack for sk in sec_keys)
        if hit:
            matched.append(expand_macros(entry.get("content", ""), char_name, user_name))
    combined = "\n\n".join(matched)
    return combined[:max_chars]


def build_messages(card: dict[str, Any], lore_entries: list[dict[str, Any]], history: list[dict[str, str]], user_name: str) -> list[dict[str, str]]:
    data = card.get("data", card)
    char_name = data.get("name", "Character")
    recent_text = "\n".join(m["content"] for m in history[-6:])
    world_info = match_lorebook(lore_entries + data.get("character_book", {}).get("entries", []), recent_text, char_name, user_name)

    sys_parts = [
        f"You are {char_name}.",
        expand_macros(data.get("system_prompt", ""), char_name, user_name),
        f"Description:\n{expand_macros(data.get('description', ''), char_name, user_name)}",
        f"Personality:\n{expand_macros(data.get('personality', ''), char_name, user_name)}",
        f"Scenario:\n{expand_macros(data.get('scenario', ''), char_name, user_name)}",
    ]
    if world_info:
        sys_parts.append(f"World Info / Lore:\n{world_info}")
    if data.get("mes_example"):
        sys_parts.append(f"Example Dialogue:\n{expand_macros(data['mes_example'], char_name, user_name)}")

    messages = [{"role": "system", "content": "\n\n".join(p for p in sys_parts if p.strip())}]
    messages.extend(history)
    if data.get("post_history_instructions"):
        messages.append({"role": "system", "content": expand_macros(data["post_history_instructions"], char_name, user_name)})
    return messages


def chat_completion(base_url: str, model: str, messages: list[dict[str, str]], api_key: str) -> str:
    payload = json.dumps({"model": model, "messages": messages, "temperature": 0.8, "max_tokens": 512}).encode("utf-8")
    headers = {"Content-Type": "application/json"}
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    req = urllib.request.Request(f"{base_url.rstrip('/')}/chat/completions", data=payload, headers=headers, method="POST")
    with urllib.request.urlopen(req, timeout=180) as resp:
        return json.loads(resp.read().decode("utf-8"))["choices"][0]["message"]["content"]


def init_template(out_dir: Path) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    card = {
        "spec": "chara_card_v2",
        "spec_version": "2.0",
        "data": {
            "name": "Kaelen Vance",
            "description": "{{char}} is a veteran orbital salvage engineer on Station Tartarus.",
            "personality": "Pragmatic, dry humor, fiercely protective of crew.",
            "scenario": "{{user}} and {{char}} are inspecting a derelict relay core.",
            "first_mes": "*Kaelen taps the cracked visor of his helmet and points at the flickering airlock.* \"Power's still live in sector four. Ready to breach?\"",
            "mes_example": "<START>\n{{user}}: How bad is the hull?\n{{char}}: \"Two micrometers of slag between us and vacuum. Standard Tuesday.\"",
            "post_history_instructions": "Stay strictly in character as {{char}}. Describe sensory details concisely.",
            "character_book": {
                "entries": [
                    {
                        "keys": ["tartarus", "station", "sector four"],
                        "content": "Station Tartarus is an abandoned mining hub orbiting a brown dwarf.",
                        "enabled": True,
                        "insertion_order": 10,
                    }
                ]
            },
        },
    }
    (out_dir / "kaelen_v2.json").write_text(json.dumps(card, indent=2), encoding="utf-8")
    print(f"Created starter TavernCard V2 template at {out_dir / 'kaelen_v2.json'}")


def main() -> int:
    parser = argparse.ArgumentParser(description="TavernCard V2 Character & World-Building Studio")
    parser.add_argument("--init-template", type=Path, default=None, help="Create starter V2 card JSON")
    parser.add_argument("--card", type=Path, default=None, help="Path to .json or .png TavernCard V2")
    parser.add_argument("--lorebook", type=Path, default=None, help="Optional standalone World Info JSON")
    parser.add_argument("--base-url", default="http://127.0.0.1:1337/v1", help="Osaurus (:1337/v1) or oMLX (:8000/v1)")
    parser.add_argument("--model", default="default")
    parser.add_argument("--user-name", default="Traveler")
    parser.add_argument("--api-key", default="")
    args = parser.parse_args()

    if args.init_template:
        init_template(args.init_template)
        return 0
    if not args.card:
        parser.error("Provide --card or --init-template")

    card = read_card(args.card)
    data = card.get("data", card)
    lore_entries = []
    if args.lorebook:
        lb = json.loads(args.lorebook.read_text(encoding="utf-8"))
        lore_entries = list(lb.get("entries", {}).values()) if isinstance(lb.get("entries"), dict) else lb.get("entries", [])

    history: list[dict[str, str]] = []
    if data.get("first_mes"):
        first = expand_macros(data["first_mes"], data.get("name", "Character"), args.user_name)
        print(f"\n[{data.get('name', 'Character')}]: {first}\n")
        history.append({"role": "assistant", "content": first})

    while True:
        try:
            user_in = input(f"[{args.user_name}]: ").strip()
        except (EOFError, KeyboardInterrupt):
            break
        if not user_in or user_in.lower() in ("/quit", "/exit"):
            break
        history.append({"role": "user", "content": user_in})
        msgs = build_messages(card, lore_entries, history, args.user_name)
        reply = chat_completion(args.base_url, args.model, msgs, args.api_key)
        print(f"\n[{data.get('name', 'Character')}]: {reply}\n")
        history.append({"role": "assistant", "content": reply})
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
