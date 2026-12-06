# Osaurus-Next Modular Toolkit

Working scripts implementing the core modules from `docs/OSAURUS_NEXT_ROADMAP.md`:

- `tune_apple_silicon.sh` — Inspects unified RAM, Metal toolchain, and applies safe `iogpu.wired_limit_mb` ceilings.
- `mlx_convert_quant.py` — Converts HuggingFace / GGUF models to MLX (`4/6/8-bit affine`, `mxfp4`, `nvfp4`, `mxfp8`, mixed-bit recipes) and registers into `~/MLXModels` or `~/.omlx/models`.
- `mlx_bench_eval.py` — Benchmarks TTFT, prefill/decode tok/s, cold vs. warm prefix-cache speedup, and `pmetal eval` / JSONL suites.
- `mlx_jit_train.py` — Runs JIT LoRA/QLoRA SFT, DPO/SimPO/ORPO, GRPO/DAPO RL, adapter fusing, and `/v1/adapters` hot-swapping.
- `character_world_studio.py` — TavernCard V2 (`.json`/`.png`) + keyword Lorebook engine for Osaurus (`:1337`) and oMLX (`:8000`).
- `swarm_constructs.py` — Multi-agent parallel swarm (`make-it-heavy` style) with TavernCard V2 persona constructs.
- `zero_exposure_vault.py` — Encrypted local credential vault exposing only opaque `vault://sha256:...` handles to the LLM, with a domain-allowlisted auth proxy.
- `sensory_gateway.py` — Unified audio (`ears`) and vision (`eyes`) router for `/v1/audio/transcriptions` and `/v1/chat/completions`.
- `n8n_osaurus_omlx_workflow.json` — Importable n8n workflow template.
