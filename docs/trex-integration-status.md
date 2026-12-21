# TREX Integration Branch (`trex/engine-swap`) — Status & Verification Receipts

This long-running branch integrates **TREX** (`osaurus-ai/trex`, private) behind Osaurus's engine-neutral `LocalRuntimeBackend` seam while remaining continuously syncable with `osaurus-ai/osaurus` `origin/main` and 100% buildable without TREX vendored (vMLX-only CI builds).

## Keeping This Branch Updated

```bash
# 1. Sync latest origin/main and run the TREX integration verification gate
scripts/sync-osaurus-main.sh --trex ~/trex

# 2. Vendor or refresh local dynamic TrexFFI.xcframework (API v9)
#    (Build in ~/trex first: DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer LINKAGE=dynamic scripts/build-xcframework.sh)
scripts/update-trex.sh --local ~/trex

# 3. Return to a vMLX-only build (mirrors public CI)
scripts/update-trex.sh --remove
```

`Packages/Vendor/TrexLM/` is strictly `.gitignore`d so private TREX sources and binaries never enter `osaurus-ai/osaurus`.

## Pinned TREX Baseline

- **TREX `main` commit**: `193ecea5b` (SDK `API_VERSION = 9`, dynamic `TrexFFI.xcframework` `@rpath/TrexFFI.framework/Versions/A/TrexFFI`, bundle ID `ai.osaurus.trex.ffi`)
- **Last synced `osaurus-ai/osaurus` `origin/main`**: `110afe42a` (2026-12-21)

## Implemented Subsystems (6/6 Local Engine Domains Wired)

| Domain | Osaurus Adapter | Wired Production Entrypoints | Parity Status |
|---|---|---|---|
| **Core LLM / VLM / Cache / SpecDec / Probes / Grammar** | `TrexTextBackend.swift`, `TrexBundleInspector.swift`, `TrexRegistration.swift` | `ModelRuntime`, `MLXService`, `HTTPHandler`, `RequestValidator`, `HTTPProtocolErrors`, `HandledGPUFailureReport`, `SafeDiskCachePurge`, `ModelFormatDetection`, `ModelManager`, `AppDelegate`, `Events`, `ResponsesGenerationEvent` | **Wired & Live Verified** (chat + raw completions, multi-turn SSD `trex_prefix`, INT8 KV default, SpecDec + runtime toggle, `probeNextToken`, `probeChoice`, `json_schema`, live `logprobs`, tool calls & `toolCallProgress`, GGUF/EXL3/NVFP4/JANG*/MLX detection) |
| **Embeddings & Memory** | `TrexEmbeddingBackend.swift` | `EmbeddingService`, `MetalSafeEmbedder` | **Wired & Live Verified** (`model2vec` bundled `potion-base-4M` + all transformer families incl. `nomic_bert`/`gemma3`, `@TaskLocal EmbeddingRole`, 16-text `MetalGate` chunking, 120s idle unload) |
| **System One Decision (`POST /systemone`)** | `TrexDecisionBackend.swift` | `DecisionService` | **Wired & Contract Verified** (`decide` + multimodal `images`/`videos` + `decideBox` + `prefix_bidir` shared `state_tokens` deduction, fresh-per-request load/unload under `MetalGate`) |
| **PrivacyFilter (3x Local PII NER)** | `TrexPrivacyNERBackend.swift` | `PrivacyFilterEngine` | **Wired & Contract Verified** (`RampartPII` BERT WordPiece w/ `unkFraction < 0.5`, `AIguardPII` Qwen3-0.6B 8-bit w/ 800-char chunking, `PrivacyFilterKit` `openai_privacy_filter` bidirectional GPT-OSS MoE logits -> Swift `BIOESDecoder`) |
| **Image & Video Gen / Edit / Upscale** | `TrexImageVideoBackend.swift`, `LocalMediaCodecs.swift` | `ImageGenerationService` | **Wired & Contract Verified** (zero-weight inspection across 15 image + 5 video families incl. FLUX3, Ideogram 4.6, Qwen-Image 2.1 Turbo, SeedVR2, Wan 2.1, MiniMax-H3 Turbo; LoRA/mask/strength/TeaCache/TiledVAE/ControlNet; soft cancel + progress; Swift `ImageIO` JPEG/WebP & `AVAssetWriter` H.264+AAC MP4 muxing) |
| **Settings UI & Dual-Backend Seam** | `LocalRuntimeBackend.swift`, `InferenceRuntimeSection.swift` | `ServerSettingsSection`, `ServerSettingsTabContent`, `SettingsSearchIndex`, `App/osaurus.xcodeproj` build scripts | **Wired & Verified** (`Automatic`/`vMLX`/`TREX`, `OSAURUS_ENGINE=trex\|vmlx` override, per-model overrides, memory/specdec/PLE/accelerator settings, `TrexFFI.framework` embed+sign) |

## Exhaustive Verification Receipts (2026-12-21, M5 Max `erics-m5-max2`)

1. **Core & Regression Swift Suite (TREX linked)**: **354 Swift Testing tests (34 suites) + 32 XCTests = 386 passed, 0 failures** (`OsaurusEvals` built cleanly).
2. **Live `TrexEmbeddingBackend` on bundled `potion-base-4M` (15 MB)**: 128-dim unit-L2 vectors (`1.00000`), `cos("cat", "kitten") = 0.7744` vs `cos("cat", "quantum chromodynamics") = 0.2587` (`+0.5157` margin).
3. **Live Full-Stack Real-Model Proof (`mlx-community/Qwen3-0.6B-4bit`, `OSAURUS_ENGINE=trex`)**:
   - **Cold -> Warm SSD `trex_prefix` cache**: Turn 1 cold `469` prompt tok (`ttft = 761.6 ms`, `5` SSD files / `28.6 MB`) -> Turn 2 warm `510` prompt tok with **`465` cached tokens (99.1% hit)**, `restoreMs = 4.11 ms`, **`ttft = 21.1 ms` (36.1x speedup)**.
   - **Topology & Telemetry**: `layers=28 kv=28 swa=0 recurrent=0 quant=int8`, `activeGPUBytes = 372.7 MiB`.
   - **Probes**: `probeNextToken` top `"Paris"` (`tokenId = 59604`, `lp = -0.0486`) matches greedy first token; `probeChoice(["alpha", "beta", "gamma"])` normalized `probSum = 1.000000`.
   - **Grammar & Logprobs**: `json_schema` strictly decoded `{"answer": 4, "ok": true}`; streaming `logprobs` (`top_logprobs = 3`) emitted 16 finite token logprob events.
   - **Live Controls**: `setProtectedChains`, `updateMaxBatchSize(2)`, `updateDiskQuota(512 MiB)`, `evictRamForPressure`, `clearPrefixCache`, `unload()` -> `residentModelNames() == []`.
   - **Live SwiftNIO `OsaurusServer` All 4 Protocols**: `POST /v1/chat/completions` (SSE + JSON), `POST /v1/responses` (SSE), `POST /v1/messages` (Anthropic SSE), `POST /api/chat` (Ollama NDJSON), `GET /health`, `GET /admin/cache-stats` — all **HTTP 200**.
4. **vMLX-Only Unlinked CI Compatibility (`scripts/update-trex.sh --remove`)**: **14/14 tests passed**, 0 compile errors, 0 warnings in `Trex*` files.
5. **Real `xcodebuild` `osaurus.app` Link Proof**: `** BUILD SUCCEEDED **` linking `-losaurus_sync_ffi`, `-framework OsaurusTEEFFI`, and `-framework TrexFFI` (`@rpath/TrexFFI.framework/Versions/A/TrexFFI`) with **zero `ld: "Too many personality routines"` error**.

## Remaining Milestones Before Removing `vmlx-swift`

1. Polish `TrexMemoryTelemetry` UI reporting (`residentWeightBytes` should prefer `gpuAllocated` / model load delta rather than macOS `recommendedMaxWorkingSetSize`).
2. Run full large-model `OsaurusEvals` A/B shootouts (`EvalRunnerHTTPAPI`, `EvalRunnerCacheProof`, `EvalRunnerAgentLoop`, `EvalRunnerWorkflow`, `EvalRunnerReasoningChannel`, `EvalRunnerSubagent`) comparing `OSAURUS_ENGINE=trex` vs `vmlx` on production checkpoints (Qwen4-35B, DeepSeek-V4.1, MiniMax-M3.1, Muse-Glimmer, Ideogram 4.6, Wan 2.1, MiniMax-H3).
3. Extract wire-compatible `OsaurusRuntimeSettings` from the remaining 27 Settings UI / declarative-config files importing `MLXLMCommon`.
4. Flip `.automatic` default to `.trex`, remove `vmlx-swift` from `Packages/OsaurusCore/Package.swift` & `Package.resolved`, delete `MLXMetallibBootstrap.swift`, `SwiftTransformersTokenizerLoader.swift`, and `OSAURUS_OMIT_FTS5_HEADERS`.
