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

- **TREX `main` commit**: `63dc7e0ee` (SDK `API_VERSION = 9`, dynamic `TrexFFI.xcframework` `@rpath/TrexFFI.framework/Versions/A/TrexFFI`, bundle ID `ai.osaurus.trex.ffi`; includes bounded leading/structural whitespace in `JsonGrammar` and monotonic `WireEvent::Progress` across continuous batching, solo, and single-slot paths)
- **Last synced `osaurus-ai/osaurus` `origin/main`**: `d0a7c7097` (2026-12-21)

## Implemented Subsystems (6/6 Local Engine Domains Wired & Forensically Hardened)

| Domain | Osaurus Adapter | Wired Production Entrypoints | Parity Status |
|---|---|---|---|
| **Core LLM / VLM / Cache / SpecDec / Probes / Grammar** | `TrexTextBackend.swift`, `TrexBundleInspector.swift`, `TrexRegistration.swift` | `ModelRuntime`, `MLXService`, `ChatEngine`, `HTTPHandler`, `SSEResponseWriter`, `RequestValidator`, `HTTPProtocolErrors`, `HandledGPUFailureReport`, `SafeDiskCachePurge`, `ModelFormatDetection`, `ModelManager`, `ExternalModelLocator`, `ModelMetadataParser`, `ModelCompatibilityDiagnostics`, `LocalVisionEvidence`, `VLMDetection`, `LocalReasoningCapability`, `DeclaredReasoningEffort`, `LocalGrammarTokenizerProbe`, `StructuredOutputCapability`, `AppDelegate`, `Events`, `ResponsesGenerationEvent`, `EvalBootstrap`, `EvalServeCLI` | **Wired, Hardened & Live Verified** (chat + raw completions, multi-turn SSD `trex_prefix`, monotonic `cacheLookup`/`cacheRestore`/`prefill`/`complete` progress, INT8 KV default, SpecDec + runtime toggle, full-vocab `probeNextToken` + `probeChoice` + open local HTTP routes `/v1/trex/probes/{next-token,choice}`, `json_object`/`json_schema` + per-tool argument constraints + choice priors, streaming & non-streaming `logprobs` + `/v1/completions` logprobs, tool calls & `toolCallProgress`, canonical alias reuse, ref-counted cold-load cancel, unified residency/idle-unload/MemorySafety/throughput ledger, GGUF/EXL3/NVFP4/JANG*/MLX discovery & live GGUF execution) |
| **Embeddings & Memory** | `TrexEmbeddingBackend.swift` | `EmbeddingService`, `EmbeddingCatalogSource`, `MetalSafeEmbedder` | **Wired & Live Verified** (`model2vec` bundled `potion-base-4M` + all transformer & GGUF families incl. `nomic_bert`/`gemma3`, `@TaskLocal EmbeddingRole`, 16-text `MetalGate` chunking, 120s idle unload, live `/v1/embeddings` & `/api/embed`) |
| **System One Decision (`POST /systemone`)** | `TrexDecisionBackend.swift` | `DecisionService` | **Wired & Contract Verified** (single-pass multi-question batching avoiding `state_tokens` double-counting & N× media re-encode, `decide` + multimodal `images`/`videos` + `decideBox` + `prefix_bidir`, `decision/decision_config.json` detection) |
| **PrivacyFilter (3x Local PII NER)** | `TrexPrivacyNERBackend.swift` | `PrivacyFilterEngine` | **Wired & Security Hardened** (fail-closed on `.rampart`/`.aiguard` when active engine is `.trex` — zero silent vMLX double-loading; `RampartPII` BERT WordPiece w/ `unkFraction < 0.5`, `AIguardPII` Qwen3-0.6B 8-bit w/ 800-char chunking, `PrivacyFilterKit` `openai_privacy_filter` bidirectional GPT-OSS MoE logits -> Swift `BIOESDecoder`, unload on bundle delete, non-empty self-test) |
| **Image & Video Gen / Edit / Upscale** | `TrexImageVideoBackend.swift`, `LocalMediaCodecs.swift` | `ImageGenerationService`, `MediaGenerationCoordinator`, `LocalVideoRequestPolicy` | **Wired & Contract Verified** (all 15 image + 5 video TREX families admitted incl. FLUX3, Ideogram 4.6, Qwen-Image 2.1 Turbo, SeedVR2, Wan 2.1/2.2, LTX-2, MiniMax-H3 Turbo, Krea 2, SD3.5, HiDream, Chroma, Sana, FIBO; audio/I2V/duration policy; LoRA/mask/strength/TeaCache/TiledVAE/ControlNet; soft cancel + progress; Swift `ImageIO` JPEG/WebP & `AVAssetWriter` H.264+AAC MP4 muxing; `loadedModelSummary`) |
| **Settings UI & Dual-Backend Seam** | `LocalRuntimeBackend.swift`, `InferenceRuntimeSection.swift` | `ServerSettingsSection`, `ServerSettingsTabContent`, `CacheSection`, `LiveActivitySection`, `ModelCacheInspectorView`, `MenuBarPanelView`, `FloatingInputCard`, `SettingsSearchIndex`, `App/osaurus.xcodeproj` & `scripts/live-proof/build-keychain-free-osaurus.sh` | **Wired & Visually Verified** (`Automatic`/`vMLX`/`TREX`, `OSAURUS_ENGINE=trex\|vmlx` override, per-model overrides, memory/specdec/PLE/accelerator `.auto`/`.metal`/`.aneCoreml`, accurate MB telemetry, `TREX` engine badges, truthful Spec badge gating, `trex_prefix` SSD cache readouts, `TrexFFI.framework` embed+sign) |

## Exhaustive Verification Receipts (2026-12-21, M5 Max `erics-m5-max2`)

1. **Core & Repository Swift Test Suites (TREX linked)**:
   - `OsaurusRepository`: **117/117 passed**.
   - `OsaurusCore`: **425 Swift Testing tests + 32 XCTests = 457+ passed, 0 failures** (`OsaurusEvals` built cleanly).
   - `TrexLiveEndToEndTests` (4/4 live tests in `7.05s` on `mlx-community/Qwen3-0.6B-4bit`):
     - `potion-base-4M` live embeddings: `dim=128`, unit norms `1.00000`, `cos(cat,kitten)=0.7744` vs `cos(cat,qcd)=0.2587` (`+0.5157` margin).
     - Direct `TrexTextBackend`: Cold `469` prompt tok (`ttft=53.8 ms`, `5` SSD files / `28.6 MB`) -> Warm `510` prompt tok (`465` cached tokens, `restoreMs=3.87 ms`, `ttft=20.3 ms`), `layers=28 quant=int8`, `residentWeightBytes=337.2 MB` (accurate — no 115 GB working-set inversion), greedy-exact `ProbeNextToken`, `ProbeChoice` `probSum=1.000000`, strict `json_schema`, live `logprobs`, all cache/batch/quota/unload controls.
     - Live SwiftNIO `OsaurusServer`: OpenAI SSE + JSON, Responses SSE, Anthropic SSE, Ollama NDJSON, `/health`, `/admin/cache-stats` — all **HTTP 200**.
2. **Real `osaurus-evals` Live Verification (`OSAURUS_ENGINE=trex`, `mlx-community/Qwen3-0.6B-4bit`)**:
   - **Structured output (3/3 PASS — beating `vmlx-swift` on the same checkpoint)**: `http_api.structured-output-json-object` (`1.73s`), `http_api.structured-output-nested-enum` (`1.83s`), `http_api.structured-output-streaming` (`1.66s`) all parsed & validated against `outputSchema` (baseline `vmlx-swift` failed `json-object` with empty content in `11.3s`).
   - **`http_api.cache-stats-prefix-probe`**: **PASS** (`memory prefix_hits 0 -> 1; disk_l2_hits 0 -> 1`).
   - **`CacheProof` typed progress & cross-session disk-L2 restore**: `cross-session-partial-disk-restore` (`restore=307 remaining=13 tier=disk`, `8,414 tok/s`), `identical-query-replay`, `prefix-reuse-three-turns` (`restore=87 -> 240 tier=disk`, `8,166 tok/s`), `settings-prompt-revision` (`turn 2 rejected`, `turn 3 restored 207 tier=disk`, `8,410 tok/s`), `hybrid-companion-hits`, `sustained-decode-deep-context` all **PASS** with monotonic, total-consistent `prefillProgress` events (`cross-session-longest-disk-prefix` passed 9/9 cache/progress assertions at `restore=297 -> 714 tier=disk`, `22,590 tok/s`).
3. **Isolated Release `osaurus.app` Live Execution (`com.dinoki.osaurus.trexproof`, `OSAURUS_ENGINE=trex`, port `13399`)**:
   - Built cleanly via `scripts/live-proof/build-keychain-free-osaurus.sh`, embedded dynamic `@rpath/TrexFFI.framework/Versions/A/TrexFFI` (`367 MB`), passed `codesign --verify --deep --strict`.
   - Verified live over HTTP against the running app: `/health` (`trex.linked=true`, `trex.available=true`), `/admin/cache-stats` (`engine: "TREX"`, `effective_kv_mode: "affine(8,64)"`, `weights_bytes: 358.8 MB`, `block_disk_store: 198 MB / 26 entries`), `/v1/models` + `/api/tags` + `/api/show` discovering both MLX & GGUF, streaming & non-streaming `/v1/chat/completions` with real `choices[0].logprobs.content`, `/v1/completions` with real `logprobs`, `/v1/responses` streaming `response.prefill_progress`, `/v1/messages`, `/api/chat`, `/api/generate`, `/v1/embeddings` & `/api/embed`, live tool calling (`get_weather({"city":"Tokyo"})`, `446.6 tok/s`), full-vocab `probeNextToken` resolving Qwen3 token IDs (`toolCallStart=[151657]`, `reasoningStart=[151667]`, `endOfTurn=[128247,151643,151645]`) + canonical alias reuse without duplicate reload.
   - **Live GGUF Execution (`unsloth/Qwen3-0.6B-Q4_K_M-GGUF`)**: discovered, loaded on TREX (strictly evicting MLX model), generated accurate replies, hit SSD `trex_prefix` cache (`cached_tokens=453`, `196.8 MB` disk), reported accurate `414.2 MB` resident weights in `/health`.
   - **Live `osaurus-cli`**: `status`, `doctor --port 13399 --json` (`diagnosis: healthy`), `list --json`, `show qwen3-0.6b-4bit`, `show qwen3-0.6b-q4_k_m-gguf` (`quantization: Q4_K_M`), and interactive `run qwen3-0.6b-4bit` all verified live against the running app.
4. **Retina SwiftUI Visual GUI Inspection**:
   - Rendered and visually audited production views with live TREX state: `InferenceRuntimeSection` (Dark & Light), `ModelCacheInspectorView` (`qwen3-0.6b-4bit`, `Active`, `TREX`, `321.5 MB`, truthful Spec badge gating), `LiveActivitySection`, and `CacheSection` (`Active · qwen3-0.6b-4bit`, `KV 65,536 tokens; RAM off; SSD`).
5. **vMLX-Only Unlinked CI Compatibility (`scripts/update-trex.sh --remove`)**:
   - Verified 0 compile errors and 100% passing backend/codec/settings/runtime contract tests without `Packages/Vendor/TrexLM` present.

## Remaining Milestones Before Removing `vmlx-swift`

1. Run full large-model `OsaurusEvals` A/B shootouts (`EvalRunnerHTTPAPI`, `EvalRunnerCacheProof`, `EvalRunnerAgentLoop`, `EvalRunnerWorkflow`, `EvalRunnerReasoningChannel`, `EvalRunnerSubagent`) comparing `OSAURUS_ENGINE=trex` vs `vmlx` on production checkpoints (Qwen4-35B, DeepSeek-V4.1, MiniMax-M3.1, Muse-Glimmer, Ideogram 4.6, Wan 2.1, MiniMax-H3).
2. Extract wire-compatible `OsaurusRuntimeSettings` from the remaining Settings UI / declarative-config files importing `MLXLMCommon`.
3. Flip `.automatic` default to `.trex`, remove `vmlx-swift` from `Packages/OsaurusCore/Package.swift` & `Package.resolved`, delete `MLXMetallibBootstrap.swift`, `SwiftTransformersTokenizerLoader.swift`, and `OSAURUS_OMIT_FTS5_HEADERS`.
