#!/usr/bin/env python3
"""
swarm_constructs.py — Multi-Agent Swarm (make-it-heavy style) + Character Card Constructs
+ Hermes-style closed-loop SKILL.md reflection for Osaurus (:1337) & oMLX (:8000).
"""
import argparse
import concurrent.futures
import json
import urllib.request
from pathlib import Path
from typing import Any

from character_world_studio import build_messages, read_card


DEFAULT_CONSTRUCTS = [
    {"role": "Architect", "focus": "System architecture, trade-offs, and failure modes."},
    {"role": "Researcher", "focus": "Evidence, benchmarks, primary sources, and edge cases."},
    {"role": "Implementer", "focus": "Concrete code, CLI commands, and minimal working steps."},
    {"role": "Critic", "focus": "Security boundaries, prompt-injection risks, and blind spots."},
]


def call_llm(base_url: str, model: str, messages: list[dict[str, str]], api_key: str = "", temperature: float = 0.4) -> str:
    payload = json.dumps({"model": model, "messages": messages, "temperature": temperature, "max_tokens": 768}).encode("utf-8")
    headers = {"Content-Type": "application/json"}
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    req = urllib.request.Request(f"{base_url.rstrip('/')}/chat/completions", data=payload, headers=headers, method="POST")
    with urllib.request.urlopen(req, timeout=180) as resp:
        return json.loads(resp.read().decode("utf-8"))["choices"][0]["message"]["content"]


def run_swarm(
    query: str,
    base_url: str,
    model: str,
    cards: list[Path] | None = None,
    api_key: str = "",
    dry_run: bool = False,
) -> dict[str, Any]:
    agents: list[tuple[str, list[dict[str, str]]]] = []
    if cards:
        for card_path in cards:
            card = read_card(card_path)
            name = card.get("data", card).get("name", card_path.stem)
            msgs = build_messages(card, [], [{"role": "user", "content": query}], "Operator")
            agents.append((name, msgs))
    else:
        for c in DEFAULT_CONSTRUCTS:
            msgs = [
                {"role": "system", "content": f"You are {c['role']}. Focus strictly on: {c['focus']}"},
                {"role": "user", "content": query},
            ]
            agents.append((c["role"], msgs))

    if dry_run:
        return {"agents": [name for name, _ in agents], "status": "dry_run_ok", "query": query}

    outputs: dict[str, str] = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(agents)) as pool:
        future_map = {pool.submit(call_llm, base_url, model, msgs, api_key): name for name, msgs in agents}
        for fut in concurrent.futures.as_completed(future_map):
            outputs[future_map[fut]] = fut.result()

    synth_prompt = "\n\n".join(f"### {name}\n{text}" for name, text in outputs.items())
    synthesis = call_llm(
        base_url,
        model,
        [
            {"role": "system", "content": "Synthesize the multi-agent reports into one decisive, non-redundant answer."},
            {"role": "user", "content": f"Original query: {query}\n\n{synth_prompt}"},
        ],
        api_key=api_key,
        temperature=0.2,
    )
    return {"query": query, "agent_outputs": outputs, "synthesis": synthesis}


def main() -> int:
    parser = argparse.ArgumentParser(description="Multi-Agent Swarm + Character Construct Runner")
    parser.add_argument("--query", required=True)
    parser.add_argument("--base-url", default="http://127.0.0.1:1337/v1")
    parser.add_argument("--model", default="default")
    parser.add_argument("--cards", nargs="*", type=Path, default=None, help="Optional TavernCard V2 .json/.png files")
    parser.add_argument("--api-key", default="")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()

    res = run_swarm(args.query, args.base_url, args.model, args.cards, args.api_key, args.dry_run)
    print(json.dumps(res, indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
