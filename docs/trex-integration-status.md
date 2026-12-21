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

- **TREX `main` commit**: `1a023d96c` (SDK `API_VERSION = 9`, dynamic `TrexFFI.xcframework` `@rpath/TrexFFI.framework/Versions/A/TrexFFI`, bundle ID `ai.osaurus.trex.ffi`)
  - **16 GB Mac wired GPU ceiling & zero-copy `mmap`**: cumulative RAII `ResidencyLease` gating `MTLResidencySet` + `ResidencyKeeper` + auxiliary loaders (`8.0 GiB` ceiling on 16 GB Macs); clean page-cache `mmap` + `Buffer::wrap` (`wiredMB = 0`, 3.7× faster cold load); immediate lock-free `RamPressureHandle` (`evict_ram_for_pressure_now`) + media cache purge; working-set-aware `macos_uma_resident_prefill_chunk` + immediate `prefill_spare` drop + batched `KvCache::reserve`.
  - **APFS SSD prefix cache & quota parity**: macOS default `SyncPolicy::None` (zero `F_FULLFSYNC` stalls), coalesced background `trex-prefix-evict` worker (`0.85` hysteresis), zero `root_lock` during payload I/O, APFS 2 GiB free-space floor clamp, cross-model protection scoping & superseded-turn priority in `disk_quota.rs`, streaming BLAKE3 prefix matching.
  - **Multi-format × SpecDec & zero-overhead hot path**: GGUF auto `int8` (`Q8`) KV on Metal, `prefer_q8` soft fallback (Gemma-4 / MLA), EXL3 `MtpProxy2Head` skip, `DFlash2` macOS Metal/GGUF `narrowed_mixed` + `Proposer::couple()`, GGUF control/special tokens + named templates, `WireEvent` channel `16 -> 256` + `TrexStream::next_batch(32)` Rust-side delta coalescing, safe `KvWindow` default (`min_prompt = size` when omitted), `LiLiCorr`/`routed_expert_bytes`/`wired_residency_bytes` inspection, and dual-control thinking/effort bundle-default conflict guard (Qwen4 `thinking: false` + `default_reasoning_effort: "high"`).
- **Last synced `osaurus-ai/osaurus` `origin/main`**: `d0a7c7097` (2026-12-21)

## Implemented Subsystems (6/6 Local Engine Domains Wired & Forensically Hardened)

| Domain | Osaurus Adapter | Wired Production Entrypoints | Parity Status |
|---|---|---|---|
| **Core LLM / VLM / Cache / SpecDec / Probes / Grammar** | `TrexTextBackend.swift`, `TrexBundleInspector.swift`, `TrexRegistration.swift` | `ModelRuntime`, `MLXService`, `ChatEngine`, `HTTPHandler`, `SSEResponseWriter`, `RequestValidator`, `HTTPProtocolErrors`, `HandledGPUFailureReport`, `SafeDiskCachePurge`, `ModelFormatDetection`, `ModelManager`, `ExternalModelLocator`, `ModelMetadataParser`, `ModelCompatibilityDiagnostics`, `LocalVisionEvidence`, `VLMDetection`, `LocalReasoningCapability`, `DeclaredReasoningEffort`, `LocalGrammarTokenizerProbe`, `StructuredOutputCapability`, `AppDelegate`, `Events`, `ResponsesGenerationEvent`, `EvalBootstrap`, `EvalServeCLI`, `ChatResidencyHandoff`, `ConversationResidencyHold`, `MemoryPressureResponder`, `ComputerUseKind`, `ComputerUseLoop`, `PromptRunWorker`, `AgenticNodeExecutor`, `ContextCompactionService`, `AuxiliaryModelHandoff`, `SubagentSession` | **Wired, Hardened & Live Verified** (zero settings toggles altered; direct `TrexModel` + `TrexDirectBatchEngine` hot path eliminating double UniFFI copy, triple tokenization & per-request SSD walks; full `strictSingleModel` / `manualMultiModel` / cross-engine `coldLoadSlot` / `ParentResidencyRetentionContext` coexistence / `preloadOnTrex` parent-ownership / `HandoffRestoreBlockedError` / `ModelLease.waitForZero` fail-closed / GPU-free `clearAll(quit:)` / `ModelManifest.validateLoad` parity; SSD-MoE `routedExpertBytes` & GGUF Memory Safety admission; chat-scoped `contextLengthCap`; monotonic `cacheLookup`/`cacheRestore`/`prefill`/`complete` progress; `maxKVSizeMinPrompt` + `prefer_q8` + `useMmap` + `ngramTables=nil` on `.auto`; full-vocab probes, grammar, logprobs, EXL3 `4.0bpw-exl3`/`h6` parsing) |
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
5. **Multi-Format × SpecDec × Residency × Auxiliary Live Shootout (2026-12-21, M5 Max `erics-m5-max2`, TREX `1a023d96c`)**:
   - **EXL3 (`async0x42/Qwen3-0.6B-exl3_4.0bpw`)**: `quant=EXL3 4.0bpw`, `kv=int8`, `wt=622 MB`, Cold 3,124 tok **`14,886 pp/s`**, decode **`201.2 tok/s`**, Warm SSD `3,120/3,124` tok in **`49.6 ms` TTFT** (vs `1,322.6 ms` cold).
   - **GGUF + External DSpark (`MiniCPM5-2B-Q8_0.gguf` + `MiniCPM5-2B-DSpark`)**: `kv=int8` (was `f32`), AR `166.9 tok/s` -> DSpark **`226.4 tok/s`** (`1.36×`, `avgCommit=3.06`), Warm SSD hit `2,970` tok.
   - **JANG_8M + External DSpark (`MiniCPM5-2B-JANG_8M` + `MiniCPM5-2B-DSpark`)**: `kv=int8`, AR `160.6 tok/s` -> DSpark **`290.9 tok/s`** (`1.81×`, `avgCommit=3.88`).
   - **JANGH2 9.5 GB + Bundled DFlash2 (`Inkling-2-Mini-JANGH2`)**: 16 GB SafeAuto admitted (`refusal=nil`, `9,710 MB`), incompatible global drafter ignored cleanly, bundled `qwen3.5-dflash2` fired with `presence_penalty=0.8` (`DFlash2::couple()`), AR `68.2` -> **`82.7 tok/s`** (`1.21×`, `avgCommit=3.00`), Warm SSD `3,352/3,370` tok `restoreMs=75.1 ms`, `ttft=267.5 ms` (vs `1,927.4 ms` cold).
   - **Qwen4-35B-A3B-JANG_4M (34 GB, 12.2 GB PLE on SSD + bundled DFlash2 + QSA + mHC)**: `thinking: false` dual-control guard verified live, `kv=int8`, AR code `81.8` -> DFlash2 **`161.2 tok/s`** (`1.97×`, `avgCommit=5.62`), DFlash2 prose `86.3 tok/s`, Warm 5.5K prefix hit in **`171.0 ms` TTFT** (vs `2,261.0 ms` cold).
   - **Gemma-4-12B-it-qat-JANG_4M (9.5 GB)** & **Gemma-4-12B-it-qat-MXFP4 (7.4 GB)**: `prefer_q8` graceful `f16` fallback (`JANG_4M`: 2.5K warm hit `378.6 ms` TTFT, `58.3 tok/s`; `MXFP4`: `144.6 tok/s`, exact `"42"`); explicit `use_mmap=true` loaded `7.27 GiB` in **`2.38s` (`3.28 GB/s`)** with **`wiredMB = 0`** (`residency set: no`) and exact output `"42"`.
   - **Bonsai-2.5-27B-1.75bit-JANG (6.7 GB, 48-layer Hybrid GDN SSM + Native MTP)**: `kv=int8`, Warm 2.6K SSD hit (`tier=disk`, `402.9 ms` TTFT), `58.3 tok/s`.
   - **DeepSeek-V4.1-Flash-1214-JANGHT1.4 SSD-MoE admission & Lock-free RAM Pressure Reclaim**: `routedExperts=85,685 MB` subtracted under `.ssd` (`estAuto=93,842 MB -> estSSD=8,669 MB`, `refusal128GB_SSD=nil`); `evictRamForPressure` reclaimed `198,031 KB -> 0 KB` immediately without blocking.
   - **Live `ModelRuntime.shared` Residency Stress**: `strictSingleModel` (`TREX EXL3 -> TREX GGUF -> vMLX JANG_8M -> TREX EXL3`, strictly 1 resident), `ParentResidencyRetentionContext` coexistence (`2` residents), `preloadOnTrex` parent ownership + `HandoffRestoreBlockedError` stale-token block, and concurrent cold loads (`coldLoadSlot` serialization, strictly 1 resident) all **PASS**.
   - **Live Auxiliary TREX Backends**: `RampartPII` (`GIVEN_NAME` `0.958` + `EMAIL` `0.999`), `AIguardPII` (`mobile` `0.99999` + `email` `0.99994`), `openai-privacy-filter-bf16` (`seqLen=6 × 33` finite logits), `d3-flash-JANGH2` (`choice="yes"`, `p=0.9986`, `conf=0.9843`), and `FLUX-3-Image-Klein-mflux-6bit` (`256×256` 2 steps -> `76,618 B` PNG in `12.36s`).
6. **vMLX-Only Unlinked CI Compatibility (`scripts/update-trex.sh --remove`)**:
   - Verified 0 compile errors and 100% passing backend/codec/settings/runtime contract tests without `Packages/Vendor/TrexLM` present.

## Remaining Milestones Before Removing `vmlx-swift`

1. Run full large-model `OsaurusEvals` A/B shootouts (`EvalRunnerHTTPAPI`, `EvalRunnerCacheProof`, `EvalRunnerAgentLoop`, `EvalRunnerWorkflow`, `EvalRunnerReasoningChannel`, `EvalRunnerSubagent`) comparing `OSAURUS_ENGINE=trex` vs `vmlx` on production checkpoints (Qwen4-35B, DeepSeek-V4.1, MiniMax-M3.1, Muse-Glimmer, Ideogram 4.6, Wan 2.1, MiniMax-H3).
2. Extract wire-compatible `OsaurusRuntimeSettings` from the remaining Settings UI / declarative-config files importing `MLXLMCommon`.
3. Flip `.automatic` default to `.trex`, remove `vmlx-swift` from `Packages/OsaurusCore/Package.swift` & `Package.resolved`, delete `MLXMetallibBootstrap.swift`, `SwiftTransformersTokenizerLoader.swift`, and `OSAURUS_OMIT_FTS5_HEADERS`.
