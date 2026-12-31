# System One decision requests

Decision models are non-generative classification and scoring backbones, not text generators. Supported formats on `POST /v1/systemone`:

- **D3 / D3 Flash / D3 Turbo / D3.1-nano** (`d3-code-readout-v1`, both OsaurusAI JANG bundles and upstream Hugging Face bundles). Supports text, JSON, images, videos, and (for Turbo) `box` questions. `prefix_bidir` bundles (D3 Turbo, D3.1-nano) execute exact StateOnce prefix reuse across all questions in a request.
- **NVIDIA Nemotron 3.5 Decision 8B** (`nemotron-decision-v1` on `ministral3` with `decision.json` and `decision_template.jinja`). Supports text and JSON `choice`, `noul`, and `score` questions with bidirectional attention and candidate-only `lm_head` projection.
- **Cloudflare Clef** (`qwen3_5`) & **Clef 2** (`qwen4_moe`) (`clef-joint-schema-v1` with `joint_head_config.json` and `joint_head.safetensors`). Answers all `choice`, `noul`, and `score` questions jointly in a single causal forward pass, with text, JSON, image, and video inputs (including native `tiktoken.model` support and SSD-streamed PLE n-gram tables on Clef 2).

Install any complete bundle and use normal model settings to control API catalog visibility. Hidden models can still be requested explicitly; authentication and memory admission still apply. Installed decision bundles carry a Decision label and are excluded from chat, agent, and worker pickers.

Use normal Osaurus API authentication with `POST /v1/systemone`:

```json
{
  "model": "vllm-sr/d3.1-nano",
  "state": "Write a Python function that reverses a string.",
  "questions": {
    "kind": {
      "type": "choice",
      "instructions": "What kind of work is this?",
      "criteria": {"code": "Writing code", "math": "Mathematics", "chat": "Anything else"}
    },
    "reasoning": {"type": "noul", "instructions": "Does this require multi-step reasoning?"},
    "difficulty": {"type": "score", "criteria": ["easy", "medium", "hard"]}
  },
  "images": [],
  "videos": []
}
```

`GET /v1/systemone/models` lists exposed installed decision bundles (including `decision_format`). Each answer has the question's type and its typed result. Invalid questions produce per-question error objects while other questions continue. `usage.output_tokens` is zero; prompt throughput describes forward-pass processing, not generated tokens per second.

Images and videos accept base64 data URLs in their respective arrays, applying to every question (for multimodal decision families: D3, D3.1-nano, Clef, Clef 2; text-only Nemotron rejects media with a typed error). The endpoint never reads caller-supplied filesystem paths or fetches arbitrary URLs.

Decision requests use the existing compatibility/version checks, shard validation, memory safety plan, deletion protection, auxiliary-work residency policy, and exclusive GPU gate (`MetalGate`). An unrelated API request cannot evict an existing chat model without ownership. Between consecutive `/v1/systemone` requests, the active decision model stays warm in memory according to the configured idle residency policy (default 120 s burst window under `.automatic`, immediate unload under `.immediately` or temporary chat swaps) while releasing `MetalGate` and clearing transient scratch buffers immediately after every request. Warm decision weights are evicted cleanly before chat/LLM/VLM loads, on model switch, on deletion, under OS memory pressure, or after the idle window.
