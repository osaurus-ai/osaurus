# System One decision integration: scope and qualification

The original D3 integration landed in [Osaurus PR #3182](https://github.com/osaurus-ai/osaurus/pull/3182) and [engine PR #645](https://github.com/osaurus-ai/vmlx-swift/pull/645). Support has been expanded to cover **D3.1-nano** (including upstream HF layout and exact `prefix_bidir` StateOnce), **NVIDIA Nemotron 3.5 Decision 8B** (`ministral3` bidirectional readout), and **Cloudflare Clef & Clef 2** (`qwen3_5` / `qwen4_moe` + `JointSchemaHead` + native `tiktoken.model` + SSD PLE table), together with safe warm residency between consecutive `/v1/systemone` requests.

The implementation detects explicit decision metadata across all three bundle contracts (`d3-code-readout-v1`, `nemotron-decision-v1`, `clef-joint-schema-v1`), excludes decision bundles from chat/agent/worker selection, and routes `/v1/systemone` and `/v1/systemone/models` through `DecisionService` and `vmlx-swift`'s unified `DecisionModel`. See [API.md](API.md) for the request/response schema and residency contract.

Requests use existing compatibility/version and shard checks, model deletion protection, resolved memory settings, auxiliary-work ownership/admission, and an exclusive GPU gate (`MetalGate`). `MetalGate` and deletion leases are released at the end of every request; transient MLX scratch buffers are drained via `Stream.gpu.synchronize()` and `Memory.clearCache()`. Warm weights obey `modelIdleResidencyPolicy` and are evicted immediately on temporary chat swaps, incoming chat model loads, model switch, deletion, or OS memory pressure.

All six engine pin/contract sites move together. Preserve the pinned engine commit's reachability by merging the engine PR before this application PR.
