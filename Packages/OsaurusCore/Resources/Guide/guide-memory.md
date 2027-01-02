---
title: Memory and Knowledge
summary: What Osaurus remembers across chats, and curated document libraries agents can search.
order: 100
---

# Memory and Knowledge

Memory is what Osaurus learns from your conversations. Knowledge is what you teach it from your own documents. Both stay on your Mac.

## Memory

- On by default; view and manage in Settings… (⌘,) → Memory.
- Osaurus distills sessions into compact memory (identity, pinned facts, episode digests) and injects only a small relevant slice into each turn (~800 tokens or nothing) — never a full transcript dump.
- Memory is kept per agent and per project (Memory → Agents & Projects), alongside your Profile. Distillation runs after ~60 seconds of idle or when you leave a session, using the core model (default: Apple's on-device `foundation` on macOS 26+; change it in Settings → Models → Model Defaults → Core Model).
- Your Overrides (Memory → Profile → Your Overrides → Add): facts that are always included in context.
- Memory → **Memories**: inspect, search, and forget individual items. Consolidation (**Run Now**) and **Clear All Memory** (irreversible) are in Memory → **Settings**.
- Distillation Timeout (Memory → **Settings**, 30–600 seconds, default 60): how long the core model may take per try. Raise it if Memory → Diagnostics shows `timed_out` on a slower Mac.
- Per-agent Memory Recall is a separate opt-in: agent → Abilities → Memory Recall. It gives the agent `search_memory` (look things up mid-conversation) and `remember` (save one fact when you ask it to remember something; a fact with the same key, such as `user.gym`, replaces the older one). `remember` needs Memory on for that agent and is never available to subagents or the HTTP/MCP bridge.
- Deleting a chat also removes its word-for-word text from memory, so `search_memory` can no longer quote it. Facts and summaries already learned from it stay until you remove them in Memory.
- When a newer fact replaces an older one (a new gym, a new manager), the older fact is kept as history but no longer recalled. Recalled facts carry the date they were stated.
- External Memory Provider (the **External Memory Provider** section of the Memory page's Settings tab): turn on **Use External Memory Provider** to add recall from one local MCP memory server (Basic Memory, the Knowledge Graph Memory Server, Cognee, or a custom server's tools) next to built-in memory. Add the server under Tools & MCP first; only stdio servers and servers on localhost are offered, so memory stays on this Mac. Its results appear under their own "From <server>" heading inside the same Memory Budget. If it is slower than **Recall Timeout** or fails, the turn continues with built-in memory only. **Save Conversations to Provider** sends your own exchanges (not delegated or automated ones) to the server's store tool. One store is shared by every agent with memory on; agents with memory off never query it.
- Settings you can change (also via the assistant): enabled, memory budget tokens, retention days. Config: `~/.osaurus/config/memory.json`; data: `~/.osaurus/memory/memory.sqlite`.
- Note: the raw `POST /v1/chat/completions` API does not inject memory; in-app chat and `POST /agents/{id}/run` do.
- Memory is NOT the server prompt/KV cache. The on-disk prompt cache (persists prompt prefixes across restarts) is a Server toggle in Settings → Server → Performance → Cache; it is not part of the declarative configuration document.

## Knowledge

- A human-curated library of your docs (SOPs, guides, standards) that agents search and read on demand — different from memory, which is learned from conversation.
- Setup: Settings… (⌘,) → Knowledge → Add Collection → pick any folder of documents. Markdown works best, but plain text, code, PDF, Word, Excel, PowerPoint, and CSV files are indexed too. Files are indexed in place, never moved; edits are picked up within seconds.
- Grant per agent: agent → Abilities → Knowledge → enable and check collections. The default agent cannot use knowledge.
- Granted agents get `search_knowledge`, `read_knowledge`, `list_knowledge` to read, and `write_knowledge`, `edit_knowledge`, `delete_knowledge` to change documents. Every write shows an approval card with the paths and a diff first; nothing is written until you allow it.
- Limits: 2 MB per Markdown file, 10 MB per file in other formats, 5,000 files per collection. Deleting a collection removes only Osaurus's index — your folder is untouched.
