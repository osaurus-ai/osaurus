#!/usr/bin/env python3
"""
Run LongMemEval against a running Osaurus server.

Every LongMemEval question carries its own haystack, so each question gets a
fresh agent (one memory namespace). Per question this script:

  1. Creates a throwaway agent (`POST /agents`)
  2. Ingests every haystack session through `POST /memory/ingest` with the
     session's date, so episodes and transcript carry the original timeline
  3. Reads the memory block the read path would inject (`POST /memory/context`)
  4. Asks the question through `POST /agents/{id}/run` (the composed agent
     surface, so the real gate, planner and injection run)
  5. Deletes the agent, which drops its memory

Results stream to a JSONL file (one row per question) so a long run can be
resumed; grade them with `judge_longmemeval.py`.

Run it against an isolated Osaurus (scripts/live-proof/launch-keychain-free-osaurus.sh)
with `episodeRetentionDays: 0` in that profile's memory.json: LongMemEval
sessions are dated 2023, and the consolidator prunes episodes older than the
retention window.

Usage:
    python scripts/benchmark/ingest_longmemeval.py --subset dev --out results/lme-dev.jsonl
"""

import argparse
import json
import sys
import time
from pathlib import Path

import httpx

from longmemeval_utils import category, iso_date, load, pair_session, stratified_subset

SYSTEM_PROMPT = (
    "You are a personal assistant with memory of the user's earlier conversations. "
    "Answer the user's question concisely. If you do not know, say so."
)


def create_agent(client: httpx.Client, base: str, entry: dict, model: str | None) -> str:
    # The question date goes in the system prompt, not the question: as in the
    # reference protocol, retrieval sees only the question itself.
    body = {
        "name": f"LongMemEval {entry['question_id']}",
        "description": "Temporary LongMemEval benchmark agent.",
        "system_prompt": f"{SYSTEM_PROMPT} Today is {entry['question_date']}.",
    }
    if model:
        body["model"] = model
    resp = client.post(f"{base}/agents", json=body, timeout=30)
    resp.raise_for_status()
    agent_id = resp.json()["id"]
    # `POST /agents` creates agents with memory off; without this the run
    # distills into nothing and measures an empty store.
    client.patch(f"{base}/agents/{agent_id}", json={"memory_enabled": True}, timeout=30).raise_for_status()
    settings = client.get(f"{base}/agents/{agent_id}", timeout=30).json().get("settings", {})
    if not settings.get("memory_enabled"):
        raise RuntimeError(f"could not enable memory on agent {agent_id}")
    return agent_id


def delete_agent(client: httpx.Client, base: str, agent_id: str) -> None:
    try:
        client.delete(f"{base}/agents/{agent_id}", timeout=30)
    except httpx.HTTPError as e:
        print(f"  warning: could not delete agent {agent_id}: {e}", file=sys.stderr)


def ingest(client: httpx.Client, base: str, agent_id: str, entry: dict, skip_extraction: bool) -> dict:
    outcomes: dict[str, int] = {}
    turns_total = 0
    sessions = zip(entry["haystack_session_ids"], entry["haystack_dates"], entry["haystack_sessions"])
    for session_id, date, turns in sessions:
        pairs = pair_session(turns)
        if not pairs:
            continue
        payload = {
            "agent_id": agent_id,
            "conversation_id": f"lme-{entry['question_id']}-{session_id}",
            "turns": pairs,
            "session_date": iso_date(date),
            "skip_extraction": skip_extraction,
        }
        for attempt in range(3):
            try:
                resp = client.post(f"{base}/memory/ingest", json=payload, timeout=600)
                resp.raise_for_status()
                result = resp.json()
                turns_total += result.get("turns_ingested", 0)
                status = result.get("distillation", "transcript_only").split(":")[0]
                outcomes[status] = outcomes.get(status, 0) + 1
                break
            except (httpx.TimeoutException, httpx.HTTPStatusError) as e:
                if attempt == 2:
                    outcomes["ingest_failed"] = outcomes.get("ingest_failed", 0) + 1
                    print(f"  session {session_id}: ingest failed: {e}", file=sys.stderr)
                else:
                    time.sleep(5 * (attempt + 1))
    return {"turns": turns_total, "distillation": outcomes}


def question_text(entry: dict) -> str:
    return entry["question"]


def memory_context(client: httpx.Client, base: str, agent_id: str, query: str) -> dict:
    try:
        resp = client.post(f"{base}/memory/context", json={"agent_id": agent_id, "query": query}, timeout=60)
        resp.raise_for_status()
        return resp.json()
    except httpx.HTTPError as e:
        return {"error": str(e)}


def ask(client: httpx.Client, base: str, agent_id: str, text: str, model: str | None) -> dict:
    body = {
        "messages": [{"role": "user", "content": text}],
        "stream": True,
        "stream_options": {"include_usage": True},
    }
    if model:
        body["model"] = model
    content: list[str] = []
    usage: dict = {}
    tools: list[str] = []
    started = time.monotonic()
    with client.stream("POST", f"{base}/agents/{agent_id}/run", json=body, timeout=900) as resp:
        resp.raise_for_status()
        for line in resp.iter_lines():
            if not line.startswith("data:"):
                continue
            data = line[5:].strip()
            if data == "[DONE]":
                break
            try:
                chunk = json.loads(data)
            except json.JSONDecodeError:
                continue
            if chunk.get("usage"):
                usage = chunk["usage"]
            trace = chunk.get("osaurus_agent_tool")
            if trace and trace.get("phase") == "start":
                tools.append(trace.get("name", ""))
            for choice in chunk.get("choices") or []:
                piece = (choice.get("delta") or {}).get("content")
                if piece:
                    content.append(piece)
    return {
        "response": "".join(content).strip(),
        "usage": usage,
        "tokens_per_second": usage.get("tokens_per_second"),
        "wall_seconds": round(time.monotonic() - started, 2),
        "tools": tools,
    }


def done_ids(out: Path) -> set[str]:
    """Ids already answered. Rows that ended in an error (the server went
    away mid-question) are dropped from the file so a resume retries them."""
    if not out.exists():
        return set()
    ids = set()
    kept = []
    with open(out) as f:
        for line in f:
            try:
                row = json.loads(line)
                qid = row["question_id"]
            except (json.JSONDecodeError, KeyError):
                continue
            if "error" in row:
                continue
            ids.add(qid)
            kept.append(line if line.endswith("\n") else line + "\n")
    out.write_text("".join(kept))
    return ids


def main():
    parser = argparse.ArgumentParser(description="Run LongMemEval against Osaurus memory")
    parser.add_argument("--base-url", default="http://localhost:1337")
    parser.add_argument("--variant", choices=["s", "oracle"], default="s",
                        help="s: full haystacks (~50 sessions each); oracle: evidence sessions only (smoke)")
    parser.add_argument("--subset", choices=["dev", "full"], default="dev")
    parser.add_argument("--per-type", type=int, default=10, help="dev subset size per question type")
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--model", default=None, help="model for the benchmark agent (default: agent default)")
    parser.add_argument("--skip-extraction", action="store_true",
                        help="transcript-only ingest (no distillation); measures the raw-recall floor")
    parser.add_argument("--question-ids", default=None, help="comma-separated ids to run (overrides --subset)")
    parser.add_argument("--out", default="results/longmemeval.jsonl")
    args = parser.parse_args()

    entries = load(args.variant)
    if args.question_ids:
        wanted = set(args.question_ids.split(","))
        entries = [e for e in entries if e["question_id"] in wanted]
    elif args.subset == "dev":
        entries = stratified_subset(entries, args.per_type, args.seed)

    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    finished = done_ids(out)
    todo = [e for e in entries if e["question_id"] not in finished]
    print(f"LongMemEval-{args.variant} {args.subset}: {len(entries)} questions, {len(todo)} to run -> {out}")

    with httpx.Client() as client, open(out, "a") as sink:
        for i, entry in enumerate(todo, 1):
            qid = entry["question_id"]
            print(f"[{i}/{len(todo)}] {qid} ({category(entry)})")
            agent_id = create_agent(client, args.base_url, entry, args.model)
            row = {"question_id": qid, "category": category(entry), "agent_id": agent_id}
            try:
                started = time.monotonic()
                row["ingest"] = ingest(client, args.base_url, agent_id, entry, args.skip_extraction)
                row["ingest_seconds"] = round(time.monotonic() - started, 2)
                text = question_text(entry)
                ctx = memory_context(client, args.base_url, agent_id, text)
                row["memory_tokens"] = ctx.get("tokens")
                row["memory_sections"] = ctx.get("sections")
                row["memory_context"] = ctx.get("context")
                row["memory_candidates"] = ctx.get("candidates")
                row.update(ask(client, args.base_url, agent_id, text, args.model))
            except httpx.HTTPError as e:
                row["error"] = str(e)
                print(f"  error: {e}", file=sys.stderr)
            finally:
                delete_agent(client, args.base_url, agent_id)
            sink.write(json.dumps(row) + "\n")
            sink.flush()
            print(f"  memory={row.get('memory_tokens')} tok, tok/s={row.get('tokens_per_second')}, "
                  f"answer={row.get('response', '')[:80]!r}")


if __name__ == "__main__":
    main()
