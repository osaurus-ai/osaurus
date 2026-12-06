# Osaurus Feature Additions & Improvement Plan (No Full Rewrite)

> **Target:** Direct modular additions & PRs to `osaurus-ai/osaurus` (keeping its existing Swift/vMLX-Swift architecture intact, rather than a bare-metal C/Swift/Rust rewrite).
>
> **Sources:** `n8n-io/nod` (n8n Labs), `n8n` Agents, `jundot/omlx`, `Epistates/pmetal`, `jjang-ai/vmlx` (JANG) + `mlx-optiq`, `NousResearch/hermes-agent`, `Extraltodeus/J-Wash` (`jlens`) + `NousResearch/llm-abliteration`, `Doriandarko/make-it-heavy`, `DavidAU/Inkling-2-Mini-26B-A1.5B`, `tinjakr/mometal`, `vakharwalad23/Anemone`, `rinste/turbo-mlx`, `tamnd/kime`, `TavernCard V2`, and Windows CUDA/Vulkan runtimes.

## 1. Features Adapted from `n8n-io/nod` & n8n Agents

From [**n8n Labs' Nod**](https://community.n8n.io/t/nod-an-open-source-personal-agent-with-its-own-computer-research-preview-from-n8n-labs/328026?tl=en) (`github.com/n8n-io/nod`) and [**n8n Agents**](https://blog.n8n.io/introducing-n8n-agents/):

* **Visible Memory Taxonomy & Provenance:** Tag stored memories by origin (`learned`, `mentioned once`, `user rule`), make them inspectable/editable, and show **which exact memory notes and context chunks** were injected into each reply.

* **Strict Trust Boundary:** Enforce Nod's core rule—*an external email, webhook, or web page can never grant tool permissions; only the user can*. Pause with an approval card before sending, paying, or deleting anything unrequested.

* **Draft-Before-Publish Workflows:** Let the agent build, test, and dry-run n8n or Osaurus workflows as **drafts** that cannot go live until explicitly published, while keeping deterministic workflows callable as fixed, token-saving agent tools.

* **Proactive Background Triggers (BYO OAuth):** Support 15-minute local/BYO-OAuth mail, calendar, and event checks without forcing third-party credential proxies.

* **Rule-Based Model Routing & Cost Tracking:** Auto-route tasks by type (e.g., fast local MLX for chat, larger reasoning model for code) with per-task token/cost readouts and replayable step-by-step execution logs.

* **n8n Bidirectional Bridge:** Pair `@osaurus/n8n-nodes-osaurus` with Osaurus's local `:1337/v1` (and oMLX `:8000/v1`) endpoints.

## 2. Inference, Kernels & Speedups (macOS + Windows)

* **oMLX Tiered KV Cache (`jundot/omlx`):** Add Hot RAM + Cold SSD `safetensors` KV block caching with Copy-on-Write prefix sharing (cutting multi-turn agent TTFT from 30–90s to 1–3s) and Affine4/8 or TurboQuant 2–4 bit KV compression.

* **ANE + Metal Zero-Copy & Energy Efficiency:**
  * [`tinjakr/mometal`](https://github.com/tinjakr/mometal): `MAP_SHARED` 4-bit ANE cache directly into Metal + native Metal DFlash2 drafter (136+ tok/s decode, 650+ tok/s prefill on Qwen3.8-27B).
  * [`vakharwalad23/Anemone`](https://github.com/vakharwalad23/Anemone): Low-energy ANE inference (~0.49 J/token on M3 Pro, 1.5x MLX speed at 2.5x less energy).
  * [`wittyunforgiving119/PrivateFoundationModels`](https://github.com/wittyunforgiving119/PrivateFoundationModels): Unified Swift bridge across Apple Intelligence, CoreML, and MLX.
  * [`tamnd/kime`](https://github.com/tamnd/kime): Millisecond typed decisions (choice, score, yes/no) for ultra-fast agent routing.

* **Custom Metal, M5 NAX & OS Tuning:** Native Metal kernels (`xcodebuild -downloadComponent MetalToolchain`), fused samplers, M5 NAX GPU accelerators, `sudo sysctl iogpu.wired_limit_mb` + High Power Mode preflight checks.

* **Windows Support:** Cross-platform worker/server target using **CUDA** (`llama.cpp`, TensorRT-LLM, Unsloth for 2x faster LoRA/GRPO), **Vulkan** (AMD/Intel GPUs), DirectML/ONNX Runtime, and `llama-swap`.

## 3. Quantization, Benchmarking & Jacobian / Ablation Tools

* **Inbuilt Quantization (`JANG` + `mlx-optiq` + `veloxquant-swift`):** Sensitivity-driven mixed-precision bit allocation (`JANG_2L`, `mlx-optiq` knapsack, `mixed_3_4`, `nvfp4`, `mxfp4`), `rajveer43/veloxquant-swift` native Swift quantization, and GGUF `imatrix` KL-calibration—including support for converting MoE builds like [`DavidAU/Inkling-2-Mini-26B-A1.5B-Warp-Speed-DECKARD-Heretic-Turbo-Brilliance-50X-V2-AGI-gguf`](https://huggingface.co/DavidAU/Inkling-2-Mini-26B-A1.5B-Warp-Speed-DECKARD-Heretic-Turbo-Brilliance-50X-V2-AGI-gguf) into MLX.

* **Inbuilt Benchmarks:** One-click TTFT, prefill/decode tok/s, cold vs. warm prefix-cache speedup, perplexity, and `MMLU` / `GSM8K` / `ARC` / `HellaSwag` / `IFEval` evaluation.

* **Jacobian Lens (`jlens`), J-Wash & Active Ablation (Replacing Archived Heretic):**
  * [**`Extraltodeus/J-Wash`**](https://github.com/Extraltodeus/J-Wash)**:** Live Jacobian Lens per-layer token heatmaps, J-space concept editing, and direct export to standalone `safetensors` checkpoints, modified layers, LoRA, or GGUF.
  * [**`NousResearch/llm-abliteration`**](https://github.com/NousResearch/llm-abliteration) **& [`Tsadoq/ErisForge`](https://github.com/Tsadoq/ErisForge):** Sharded, norm-preserving ablation and dual-mode layer steering (`AblationDecoderLayer` / `AdditionDecoderLayer`) with harmless-MSE and KL-divergence gating.

## 4. Dedicated Multimodal Sensory Pipeline (Ears, Vision, Video, Image & RAG)

* **Ears (Audio & Speech):** Dedicated always-ready audio/speech worker integrating [`PowerBeef/Vocello`](https://github.com/PowerBeef/Vocello), [`daniil7890/rvcmac`](https://github.com/daniil7890/rvcmac), Qwen3-ASR/TTS, and Kokoro for real-time voice I/O and voice conversion.
* **Eyes (Vision, Image & Video):**
  * [`rayl15/OpenVision`](https://github.com/rayl15/OpenVision): Live camera / Meta Ray-Ban smart glasses stream, face/object recognition, and on-device MLX VLM reasoning.
  * [`rinste/turbo-mlx`](https://github.com/rinste/turbo-mlx): Native Swift MLX image & video generation (`FLUX.2 Klein`, `Z-Image Turbo`, `Qwen-Image 2512`, `LTX-2.3` video with sound, zero Python).
  * **DOTS-OCR & Video:** Native routing for DOTS-OCR document parsing and Qwen3.5/3.8 native video input.
* **On-Device Memory & Vector Search:** [`ZachNagengast/similarity-search-kit`](https://github.com/ZachNagengast/similarity-search-kit) for local Swift semantic embeddings and private RAG.

## 5. Multi-Agent Swarms, Character Constructs, Self-Improvement & Gateways

* **Heavy Multi-Agent Swarms:** Combine [`Doriandarko/make-it-heavy`](https://github.com/Doriandarko/make-it-heavy) (4+ parallel specialized agents with dynamic sub-question generation and synthesis), [`jmstajim/NanoTeams`](https://github.com/jmstajim/NanoTeams) (`Autovisor` autonomous supervisor), `jamiejhouston-commits/boardroom`, `godicewang/LoopForge`, `AgentiLoop/Agent`, and `SyntheticAutonomicMind/SAM`.
* **Character Cards & Swarm Constructs:** Native **TavernCard V2/V3** (`.json`, `.png` `chara` chunks, `.charx`) with keyword-triggered Lorebooks, `{{char}}`/`{{user}}` macros, and persona-bound swarm constructs (e.g., Inkling-2-Mini / DECKARD-style agents).
* **Self-Improvement, JIT LoRA & Autoresearch:**
  * [`NousResearch/hermes-agent`](https://github.com/NousResearch/hermes-agent) closed-loop `SKILL.md` synthesis + [`akaalias/tada`](https://github.com/akaalias/tada) autonomous autoresearch loops.
  * [`Goekdeniz-Guelmez/MLX-LoRA-Studio`](https://github.com/Goekdeniz-Guelmez/MLX-LoRA-Studio) & `pmetal` JIT LoRA/QLoRA/DoRA, DPO/SimPO/ORPO, GRPO/DAPO RL, and live `/v1/adapters` hot-swapping.
  * Built-in engineering knowledge packs grounded in [`iamtrask/Grokking-Deep-Learning`](https://github.com/iamtrask/Grokking-Deep-Learning) & [`Jeevan-kumar-Raj/Grokking-System-Design`](https://github.com/Jeevan-kumar-Raj/Grokking-System-Design).
* **Proactive Gateways & Containers:** [`ganeshmshetty/openclip`](https://github.com/ganeshmshetty/openclip) (instant selection-bar AI actions), [`mattrobbo01/LocalFlow`](https://github.com/mattrobbo01/LocalFlow), `benfirad/daak-duffy`, and [`MacHatter1/ContainerDesk`](https://github.com/MacHatter1/ContainerDesk) (macOS 26+ Apple `container` CLI sandboxing).

## 6. Zero-Exposure Secret Vault & Autonomous Identity (With Guardrails)

* **Zero-Exposure Vault Architecture:** Logins, API keys, cookies, and personal details are encrypted in macOS Keychain / Windows Credential Manager (AES-256-GCM). Because a one-way hash cannot be reversed to authenticate, the LLM only ever sees an **opaque 256-bit SHA-256 fingerprint handle** (e.g., `vault://sha256:9f3a...`), while an **out-of-process auth proxy** injects the real secret *only* into approved target domains—ensuring the model never sees raw credentials in context, logs, or under prompt injection.
* **Proactive Email & Social Identity:** Dedicated agent email (IMAP/SMTP or BYO OAuth) and web/social gateways governed by domain/recipient allowlists, rate limits, sandboxed parsing, and human-in-the-loop approval gates before external publishing or account-modifying actions.
