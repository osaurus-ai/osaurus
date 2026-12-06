# Osaurus Feature Additions & Improvement Plan (No Full Rewrite)

> **Target:** Direct modular additions & PRs to `osaurus-ai/osaurus` (keeping its existing Swift/vMLX-Swift architecture intact, rather than a bare-metal C/Swift/Rust rewrite).
>
> **Sources:** `n8n-io/nod` (n8n Labs), `n8n` Agents, `jundot/omlx`, `Epistates/pmetal`, `jjang-ai/vmlx` (JANG) + `mlx-optiq`, `NousResearch/hermes-agent`, `Extraltodeus/J-Wash` (`jlens`) + `NousResearch/llm-abliteration`, `TavernCard V2`, and Windows CUDA/Vulkan runtimes.

## 1. Features Adapted from `n8n-io/nod` & n8n Agents

From [**n8n Labs' Nod**](https://community.n8n.io/t/nod-an-open-source-personal-agent-with-its-own-computer-research-preview-from-n8n-labs/328026?tl=en) (`github.com/n8n-io/nod`) and [**n8n Agents**](https://blog.n8n.io/introducing-n8n-agents/):

* **Visible Memory Taxonomy & Provenance:** Tag stored memories by origin (`learned`, `mentioned once`, `user rule`), make them inspectable/editable, and show **which exact memory notes and context chunks** were injected into each reply.

* **Strict Trust Boundary:** Enforce Nod's core rule—*an external email, webhook, or web page can never grant tool permissions; only the user can*. Pause with an approval card before sending, paying, or deleting anything unrequested.

* **Draft-Before-Publish Workflows:** Let the agent build, test, and dry-run n8n or Osaurus workflows as **drafts** that cannot go live until explicitly published, while keeping deterministic workflows callable as fixed, token-saving agent tools.

* **Proactive Background Triggers (BYO OAuth):** Support 15-minute local/BYO-OAuth mail and calendar checks without forcing third-party credential proxies.

* **Rule-Based Model Routing & Cost Tracking:** Auto-route tasks by type (e.g., fast local MLX for chat, larger reasoning model for code) with per-task token/cost readouts and replayable step-by-step execution logs.

* **n8n Bidirectional Bridge:** Pair `@osaurus/n8n-nodes-osaurus` with Osaurus's local `:1337/v1` (and oMLX `:8000/v1`) endpoints.

## 2. Inference, Kernels & Speedups (macOS + Windows)

* **oMLX Tiered KV Cache (`jundot/omlx`):** Add Hot RAM + Cold SSD `safetensors` KV block caching with Copy-on-Write prefix sharing (cutting multi-turn agent TTFT from 30–90s to 1–3s) and Affine4/8 or TurboQuant 2–4 bit KV compression.

* **Custom Metal, ANE & M5 NAX Kernels:** Enable native Metal kernels (`xcodebuild -downloadComponent MetalToolchain`), fused samplers (skipping `logsumexp` in decode), Apple Neural Engine (`--ane`) execution, and M5 NAX GPU accelerators, plus `sudo sysctl iogpu.wired_limit_mb` + High Power Mode preflight checks.

* **Speculative Decoding:** Support bundled MTP heads, external draft models, and DFlash2 block-diffusion drafting.

* **Windows Support:** Add a cross-platform worker/server target using **CUDA** (`llama.cpp`, TensorRT-LLM, Unsloth for 2x faster LoRA/GRPO), **Vulkan** (AMD/Intel GPUs), DirectML/ONNX Runtime, and `llama-swap` model routing.

## 3. Quantization, Benchmarking & Jacobian / Ablation Tools

* **Inbuilt Quantization (`JANG` + `mlx-optiq` + `mlx-lm`):** Sensitivity-driven mixed-precision bit allocation (`JANG_2L`, `mlx-optiq` knapsack, `mixed_3_4`, `nvfp4`, `mxfp4`) plus GGUF `imatrix` KL-calibration, auto-registered into `~/MLXModels`.

* **Inbuilt Benchmarks:** One-click TTFT, prefill/decode tok/s, cold vs. warm prefix-cache speedup, perplexity, and `MMLU` / `GSM8K` / `ARC` / `HellaSwag` / `IFEval` evaluation.

* **Jacobian Lens (`jlens`), J-Wash & Active Ablation (Replacing Archived Heretic):**

  * [**`Extraltodeus/J-Wash`**](https://github.com/Extraltodeus/J-Wash)**:** Live Jacobian Lens per-layer token heatmaps, J-space concept editing, and direct export to standalone `safetensors` checkpoints, modified layers, LoRA, or GGUF.

  * [**`NousResearch/llm-abliteration`**](https://github.com/NousResearch/llm-abliteration) **& [`Tsadoq/ErisForge`](https://github.com/Tsadoq/ErisForge):** Sharded, norm-preserving ablation and dual-mode layer steering (`AblationDecoderLayer` / `AdditionDecoderLayer`) with harmless-MSE and KL-divergence gating.

## 4. Self-Improvement, Swarms, Character Cards & Autonomous Identity

* **Hermes Recursive Self-Improvement (`NousResearch/hermes-agent`):** Closed-loop execution where completed tasks are scored and distilled into reusable `SKILL.md` playbooks and memory updates.

* **JIT Training & RL Tuning:** On-device LoRA/QLoRA/DoRA, DPO/SimPO/ORPO, and GRPO/DAPO reasoning RL (`mlx_lm` / `pmetal`), with live `/v1/adapters` hot-swapping.

* **Agent Swarms, Grok-Style Live Search, DOTS & Muse:** Lightweight Kanban worker profiles running subtasks in parallel, real-time web/feed synthesis, and first-class routing for **DOTS-OCR** and **Muse Glimmer**.

* **Character Cards & World Building:** Native **TavernCard V2/V3** (`.json`, `.png` `chara` chunks, `.charx`) with keyword-triggered Lorebooks, insertion order, token budgets, and `{{char}}`/`{{user}}` macros.

* **Autonomous Email & Social Identity (With Guardrails):** Dedicated agent email (IMAP/SMTP or BYO OAuth) and web/social channels protected by domain/recipient allowlists, rate limits, Keychain secret isolation, sandboxed parsing, and human-in-the-loop approval gates before external publishing.
