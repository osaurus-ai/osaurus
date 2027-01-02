// swift-tools-version: 6.2
import PackageDescription
import Foundation

// Runtime design library ships in every build; the editor/verification catalog is opt-in.
let designInspectorBuild = ProcessInfo.processInfo.environment["OSAURUS_DESIGN_INSPECTOR_BUILD"] == "1"

let package = Package(
    name: "OsaurusCore",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "OsaurusCore", targets: ["OsaurusCore"]),
        // Out-of-process native plugin host: loads one plugin dylib via the
        // frozen C ABI and executes it over stdio JSON-RPC so the app can
        // kill/restart wedged accessibility/automation plugin code instead
        // of hanging in-process. See `PluginHost/main.swift` and
        // `Services/Plugin/PluginProcessHost.swift`.
        .executable(name: "osaurus-plugin-host", targets: ["osaurus-plugin-host"]),
        // Workflow code-node runtime: JavaScriptCore in a fresh, Seatbelt-
        // confined process per run, killed on timeout or memory breach. See
        // `JSHost/main.swift` and `Services/Workflow/CodeNodeExecutor.swift`.
        .executable(name: "osaurus-js-host", targets: ["osaurus-js-host"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.88.0"),
        // Keep this exact pin aligned with SandboxRuntimeAssets.initfsReference.
        // 0.54 adds the LinuxPod per-container isolation the sandbox relies
        // on, opt-in seccomp, unpacker path-escape fixes, and VMResources
        // (replacing cpuOverhead/memoryOverhead).
        // Keep both app workspace lockfiles in step when bumping.
        .package(url: "https://github.com/apple/containerization.git", exact: "0.54.0"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "0.12.1"),
        // MCP pulls EventSource transitively. Enable its AsyncHTTPClient
        // trait at the root so the target's conditional AsyncHTTPClient
        // source has declared NIO/shim dependencies when vmlx/MLX is also
        // in the graph.
        .package(
            url: "https://github.com/mattt/eventsource.git",
            from: "1.4.1",
            traits: [.trait(name: "AsyncHTTPClient")]
        ),
        .package(url: "https://github.com/orlandos-nl/IkigaJSON", from: "2.3.2"),
        // YAML for the declarative `osaurus_config` document (export / plan /
        // apply). Used only by Configuration/Declarative; skills keep their
        // hand-rolled frontmatter parser.
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.1.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.7.0"),
        // Single consolidated vMLX dependency. This package vendors the MLX,
        // MLXLMCommon, MLXLLM, MLXVLM, Tokenizers, Jinja, cache, parser,
        // MTP, and media-runtime surfaces Osaurus previously pulled from
        // separate MLX, inference, tokenizer, template, and transformer pins.
        // Pinned to vmlx main with the deterministic qwen3.5 RMSNorm-shift fix,
        // the full order-dependent-load sweep (#108, no more ~7.5% degenerate
        // loads), the Mistral3 VLM fix that honors the bundle's longest_edge
        // instead of clamping images to 336px, the stop-string fix (#109), the
        // Mistral bare-JSON-array tool-call recovery (#110), chunk-level
        // prefill cancellation (#111), shutdown-drains-producers (#112), and
        // serialized disk-restore evals (#113) — together closing the
        // client-disconnect crash train (engine teardown returns only after
        // producers are off the GPU; restores can't race input tokenization).
        // Now also carries #116 (serialize GPU-stream drivers — re-locks
        // eval/asyncEval/item + synchronize/clearCache to kill the Metal
        // concurrent-encoder crash class) and #117 (NormConventionResolver:
        // an unrecognized norm_convention defers to the vote instead of
        // silently disabling the (1+weight) shift). Now also carries the
        // incremental tool-call envelope progress event (`Generation
        // .toolCallProgress`) so the app can show a live "preparing tool call"
        // card during a long buffered tool write (e.g. a large file) instead of
        // a frozen typing indicator. Additive — existing consumers unaffected.
        // Now also carries #123 (production crash-trap fixes): Qwen3VL
        // rotary embedding accepts low-rank position ids and the decode-path
        // rope delta broadcasts per sequence (stale deltas fall back to cache
        // offsets); Gemma4 maskedScatter and NemotronH mambaForward guard the
        // rank-0/empty results a failed MLX op hands back inside a withError
        // scope; the compile() overloads and innerCall degrade to empty
        // results instead of trapping on a failed closure evaluation — so a
        // recorded MLX error reaches the error-scope exit instead of dying in
        // a Swift bounds check. Contains the previous ff714f1 pin. Now also
        // carries #149: native schema-2 affine1 JANG loading and Metal kernels,
        // Qwen3-VL tool-schema preservation, and bounded media-cache cleanup.
        // Also carries #153: fail-closed support for historical schema-1 JANG
        // affine manifests. Also carries #93: Gemma4 model registrations no
        // longer inject the stale `<end_of_turn>` token into extraEOSTokens;
        // bundle generation_config.json remains the stop-token authority. The
        // PR #154 proof revision also reports the exact cache-layer topology
        // before/after each real TurboQuant transition. The ZAYA cache proof
        // revision adds real-attention-only TQ ownership, native CCA companion
        // restore, atomic typed L2 records, and a proven four-bit floor for
        // TQ-native ZAYA disk boundaries. The Nemotron Omni revision also
        // aligns the RADIO/projector contract, bounds media prefill, and
        // enables safe image/audio hybrid-prefix restore. The paged-cache
        // follow-up separates typed-disk persistence from paged compatibility,
        // restores recurrent companions at the exact matched boundary, and
        // keeps every unproven cache topology fail-closed. PR #171 persists
        // stable system/tool warm-up boundaries in SSD L2 and excludes unsafe
        // exact hybrid/GDN candidates while preserving their matched recurrent
        // companion state. The Laguna S 2.1 revision adds the released
        // full-KV + rotating-SWA runtime contract, safe fresh-session SSD
        // seeds, growing partial-leaf reuse, and complete TQ window restore.
        // vmlx-swift#179 additionally recovers Qwen XML plain bracket lists
        // only for schema-declared array<string> tool arguments and routes
        // Gemma's decoded thought-channel opener into reasoning. The static
        // prefix hint revision lets Osaurus's byte-stable system prefix seed
        // SSD cache boundaries even when mutable DB/tool state changes later
        // in the same rendered system message. The disk-recency revision
        // refreshes accepted KV + recurrent companion groups on restore so
        // combined-quota eviction preserves genuinely hot SSD prefixes. The
        // stable-checkpoint follow-up also refreshes the existing canonical
        // system/tool seed when a longer compatible disk entry serves a
        // growing turn, preventing tool-loop snapshots from evicting the next
        // chat's warm-start checkpoint. vmlx-swift#189 makes the solo
        // TokenIterator path report an accepted disk/paged restore only after
        // path-dependent rollback checks, with exact restored/total counts.
        // vmlx-swift#190 captures the exact prompt-minus-one SSD seed while the real
        // prefill crosses it for standalone rotating/SWA cache topologies.
        // This preserves the existing fail-closed post-hoc rederive guard
        // while allowing a later compatible turn to restore the longer seed.
        // vmlx-swift#191 preserves canonical scalar content for Gemma 4
        // text-only system/developer turns. Real bundle templates otherwise
        // omit prompt-affecting settings text and can accept an incompatible
        // SSD checkpoint because distinct revisions tokenize identically.
        // vmlx-swift#192 adds Nanbeige 4.2's looped-transformer runtime with
        // 44 loop-layer KV slots and fail-closed runtime-contract validation.
        // The atomic BatchEngine-capacity revision exposes one actor-consistent
        // configured/active/pending snapshot so Osaurus can report and plan
        // subagent waves against the engine that actually owns admission.
        // vmlx-swift#195 keeps Qwen 3.5 / Ornith GatedDelta recurrent state
        // in float32 across cold and restored prefix partitions, and admits
        // linked KV + recurrent disk boundaries under one quota transaction.
        // vmlx-swift#196 marks caller-proven reusable-prefix warmup prompts
        // explicitly so solo, batched, and native-MTP cache writers retain
        // exact boundaries for fully restorable topologies and recurrent-safe
        // processor seeds for hybrid state, without persisting the warmup's
        // throwaway decoded token. vmlx-swift#198 prevents fully restorable,
        // non-recurrent disk-only caches such as DSV4 from synchronously
        // replaying older stable boundaries before warmup can finish and keeps
        // DSV4 on its measured model-native compiled gate/SwiGLU path instead
        // of the incompatible generic whole-cache compiled trace.
        // vmlx-swift#199 captures DSV4's complete SWA/CSA/HSA prompt-minus-one
        // disk seed during prefill so exact replay restores the longest valid
        // prefix and re-feeds only the final prompt token. Warm restores do not
        // recapture the seed or retain an unusable exact-prompt duplicate.
        // Its follow-up persists that materialized seed before decode and drops
        // the duplicate pool state so an uncached DSV4 turn keeps native speed.
        // Reusable-prefix warmups publish that same seed so the visible request
        // restores the warmed prefix instead of prefilling it a second time.
        // vmlx-swift#186-#188 correct FalconH1 key
        // projection scaling, prefixed output-head loading, and gated RMSNorm
        // group normalization without changing the shared unload/cache APIs.
        // vmlx-swift#210 round-trips LFM2/LFM2.5 short-conv prefix-cache
        // state: the v2 disk payload persists the single occupied MambaCache
        // slot (a stateless tagged mamba layer is an atomic required miss,
        // retiring KV-only pseudo-hits), the paged companion rail recovers
        // per-layer arity so 1-slot conv layers no longer cross-wire, and
        // LFM2Configuration reads stock intermediate_size configs. It also
        // pins the LFM2.5-2.6B template ({% generation %}, Pythonic tool
        // envelope, unconditional <think> generation prompt) and the
        // qwen3-reasoning + lfm2-tool capability stamp resolution.
        // vmlx-swift#211 advances LFM2/LFM2.5 short-conv cache offsets each
        // forward so the #208 boundary-offset guard admits the family's
        // paged/disk stores instead of vetoing every one (conv layers were
        // stuck at offset 0; observed live as zero kv_v2 entries).
        // vmlx-swift#212 honors DSV4's bundle thinking default (absent
        // enable_thinking = thinking rail), publishes the N-1 disk seed for
        // reusable-prefix warmups on the solo path (a DSV4 warmup otherwise
        // published nothing and the visible send re-prefilled the identical
        // prefix), aligns the post-answer boundary key with the consumed
        // stop token the async pipeline already forwarded, and hardens SSD
        // q8 pool blocks (empty-pool round-trip, non-q8 poison-to-miss,
        // atomic .qkv record refusal).
        // The DSV4 decode-fastpath revision defaults the quantized lm_head to
        // fused 8-bit quantizedMatmul instead of dequantizing the whole head
        // to FP32 every forward (greedy-identical, turn-1 wall 37.4s -> 8.9s;
        // VMLX_DSV4_LM_HEAD_MODE=exact restores the old path), shares exact
        // RoPE cos/sin tables across equal-frequency instances, and projects
        // the Metal live-buffer ceiling (iogpu.rsrc_limit) into a generated-
        // token cap for cache topologies that retain per-token buffers —
        // DSV4's cumulative pools retained ~1 buffer/layer/token and long
        // generations died mid-stream at the 499000 allocator wall.
        // Conventional KV topologies report zero retention and are never
        // capped (VMLX_METAL_BUFFER_COUNT_GUARD=0 disables).
        // vmlx-swift#228 parses GLM/DeepSeek tool calls that take no
        // arguments. `GLM4ToolCallParser` read the function name as
        // everything before the first <arg_key> and returned nil when there
        // was none, so `<tool_call>list_mailboxes</tool_call>` — the only way
        // to invoke a tool that declares no parameters — was discarded.
        // Nothing downstream can tell that from a silent model: the envelope
        // is consumed as non-content, the turn carries no text and no tool
        // work, the empty-turn nudges re-elicit the same correct call, and
        // the run ends on `emptyToolTaskFallback`. Reproduced on Raptor 1.0
        // 16B with the Mail capability loaded. The route covers GLM-4.x/5,
        // DeepSeek V3 aliases, Laguna/Raptor, Poolside and Ling/Bailing.
        // vmlx-swift#229 halts generation when the visible output collapses
        // into a verbatim cycle. Observed on Raptor after two consecutive
        // `invalid_args` rejections: the turn repeated one sentence pair to
        // the token cap and recorded no terminal stop reason at all. Firing
        // needs a unit repeated 4x, 32+ characters, AND primitive at that
        // scale — a run of `---` or `| | |` repeats at period 32 too, so a
        // length floor alone would truncate real answers. VMLX_REPETITION_STOP=0
        // disables it.
        // vmlx-swift#230 consumes Muse Glimmer's tool-recipient channel
        // headers. The parser knew `to=self` and `to=user`; a tool call names
        // the TOOL as recipient, so `to=<tool><|message|>` matched no spelling
        // and streamed verbatim into the reasoning rail — consistently at the
        // end of the first think block, and stored in `thinking` where history
        // replayed it back to the model as prose. `to=user` still closes
        // reasoning and `to=self` still opens it.
        // vmlx-swift#234 implements the Nemotron-H native MTP head (270
        // `mtp.*` tensors that `sanitize` previously dropped) and declines
        // speculation whenever the KV window is bounded, since a
        // `RotatingKVCache` cannot un-write a rejected draft.
        //
        // The head is DEFAULT OFF behind `VMLX_NEMOTRON_MTP`. Measured on
        // Lightning 30B-A3B: D2 is 0.84x — 16 % SLOWER than plain
        // autoregressive at 72.4 % accept — and D3 is 0.48x, both
        // token-identical. A 3 B-active model is not purely bandwidth-bound,
        // so the two-token verify batch costs +46 % instead of ~0 %. D1 is the
        // shipped path; turning MTP on is an explicit per-machine decision.
        // vmlx-swift#250 makes LFM2.5-VL usable: the `<image>` id was resolved
        // with `convertTokenToId`, which returns the UNK id rather than nil for
        // a bundle that spells the token differently, so every image expanded
        // against the wrong placeholder; the expansion also ran once per turn
        // instead of once per placeholder, which trapped in
        // `mergeInputIdsWithImageFeatures` as soon as a turn carried two
        // images. Tool schemas now reach `LMInput` on both the text and image
        // paths, and the pythonic parser accepts the `function`/`parameters`
        // spelling this bundle emits, so an offered tool is no longer dropped.
        // vmlx-swift#283 re-arms the adaptive MTP depth controller upward
        // (demote-only never recovered a transient dip) and gives restored
        // sessions a 4x warmup grace window; #284 scopes the hybrid warmup
        // memo to catastrophic misses only, so a prose-grade first turn can
        // no longer lock native MTP off for the model's whole residency —
        // acceptance is content, and only a below-depth-1-floor miss is a
        // property of the model.
        // The Qwen 3.8 Flash Next revision (447a6a2b) lands the qwen4_exp
        // native runtime: SSD-only PLE n-gram reader (pread + F_NOCACHE, the
        // 20-29 GiB table never becomes resident), mixed-bit fused routed-MoE
        // decode kernels (q2/q3/q4/q6, group 32/64, unit-parity tested against
        // exact f32), six-slot PLE cache topology preserved across
        // copy/restore (the warm-restore bounds trap), a dense-QMV fallback
        // that returns the incoming activation dtype (JANG_2L's 6-bit trunk
        // silently promoted the residual to f32 and halved decode), tensor-
        // evidence MTP census with tuning-gated auto-launch, and the vision
        // bridge (quantized Qwen3-VL tower, per-modality feature scatter,
        // 3-channel M-RoPE with a per-conversation decode rope delta). All six
        // JANG tiers decode at 38-44 tok/s with resident BF16 compute and the
        // PLE table on SSD.
        // vmlx-swift#330 pins the legacy-Hermes parser regressions; #339
        // performs the source correction, recovering Qwen 3.8 bundles from
        // their actual template contract while failing closed without one;
        // #331 preserves per-sequence Qwen 3.5 positions under continuous
        // batching; #335 exposes requested and architecture-limited batch
        // capacity; #341-#342 make AgenticTaskBench sandboxing and scoring
        // reflect the production model/config path; #337 loads the real
        // per-expert Ornith-35B MTP-MoE layout without dropping tensors; #343
        // prevents prompt-scoped tuning rows from authorizing global MTP Auto;
        // and #344 keeps manual MTP available to other families while honoring
        // an explicit bundle-level manual safety block for Ornith 1.5 35B;
        // #346 restores the architecture-scoped compiled GDN/MoE decode path
        // for that model and adds its real q5/q5/q4 affine expert layout.
        // vmlx-swift#376 heals dtype-misaligned safetensors containers before
        // mmap with a byte-verified atomic replacement and advisory fallback;
        // #378 preserves exact reusable boundaries across growing tool loops.
        // vmlx-swift#379 casts DeepseekV3 MoE expert mixes back to the input
        // dtype, ending the F32 residual/KV promotion; #386 overlaps the
        // native-MTP verify graph submission with drafting below 2k context;
        // #387 abandons the prefetched verify before stats finalize so the
        // telemetry is truthful; #388 unions the safetensors index with shard
        // headers so an incomplete index can't veto MTP/vision tensor
        // evidence; #390 stops persisting the recurrent-state copies the
        // hybrid restore path never applies (−30-50% disk-cache bytes per
        // boundary, −70% store latency for MambaCache hybrids).
        // vmlx-swift#391 adds CachePromptIntent.auxiliary: internal utility
        // generations (title/follow-ups/memory/transcript cleanup) restore
        // cache prefixes but never persist prompt boundaries.
        // #392 (mlx#6) reports Metal command-buffer failures through the
        // error handler instead of throwing in completion handlers, so a GPU
        // failure fails the one job instead of aborting the process.
        // vmlx-swift#394 gates the native-MTP exact-prompt store behind the
        // canonical hybrid boundary: one reusable record per tool-call cycle
        // instead of an exact+seed pair (~2x ~400MB synchronous writes).
        // vmlx-swift#396 ends the turn at tool dispatch: consumer termination
        // after an emitted tool call is a natural .stop (stores run), so the
        // adapter stops the engine at dispatch instead of draining the
        // model's post-tool prose to EOS (~110s of dead decode measured).
        // vmlx-swift#401 fuses GDN decode input projections by quantization
        // group (+2.2% 27B decode), runs MLA decode SDPA in the cache dtype
        // instead of casting the full-context KV to fp32 every token (Raptor
        // 2.4x at 26k ctx; DSV3/V4 + Bailing families), and caches the QSA
        // indexer's processed pool blocks (append-only) so Flash Next stops
        // re-pooling its whole index history per token. vmlx-swift#404
        // reorders Qwen3VL vision rows to placeholder order so a video turn
        // followed by an image turn no longer swaps the two feature blocks
        // (same defect #298 fixed for qwen3_5; Qwen3VL also re-applies rows
        // per deepstack layer, covered by the same permutation).
        // vmlx-swift#405 completes the fp32 sweep: DSV4 dense indexer and
        // GLM5-next sparse index score in the pool's native dtype instead of
        // copying full-history pools to fp32 per decode token (selection
        // logits only; env fallbacks; load-bearing fp32 sites documented).
        // vmlx-swift#407 pins quantized-module outputs to the activation
        // dtype: f16 JANG scales no longer silently promote bf16 models to
        // an fp32 activation path (which doubled every KV/disk cache entry
        // and disqualified compiled-decode regions); 21 MoE reducers get the
        // DeepseekV3 score-cast pattern; repo-wide source guard added.
        // vmlx-swift#408 pins quantized-embedding output to bf16 under the
        // Gemma-4/DSV4 jang_affine mmap preserve branches (the last audited
        // f16 seed into bf16 streams; dequant math keeps exact f16 metadata).
        // vmlx-swift#475 corrects GLM media prefill and ordered image history,
        // and validates complete model-owned disk state before live restore.
        // vmlx-swift#479 retains Gemma image and tool history during explicit
        // tool selection, keeping rendered image slots aligned with pixels.
        // Also preserves the Bonsai2 strict Hadamard/packed ternary loading,
        // native Qwen template/schema handling and multimodal tool history.
        // vmlx-swift#481 fuses exact packed-ternary expansion on Metal;
        // #482 bounds Qwen3.5/Bonsai2 media language prefill while retaining
        // full-prompt M-RoPE positions and complete KV/GDN companion state.
        // vmlx-swift#484 uses FP16 Bonsai2 attention K/V after norms/RoPE,
        // retaining FP32 GDN recurrence and isolating old cache precision.
        // vmlx-swift#489 indexes linked SSD payloads, scopes quota retention
        // to conversation chains, and reports current-chat capacity pressure.
        // vmlx-swift#493 adds native MiMo V2.6 mixed-quant/media runtime,
        // resident expert dispatch, and correct post-answer cache boundaries.
        // vmlx-swift#508 fuses exact BF16 Spark GELU/multiply for large
        // prefill shapes; short/decode shapes retain the reference expression.
        // #512 validates persisted architecture state before granting SSD hits
        // and serializes validation with MLX disk I/O. #513 honors validated
        // max_tokens bundle aliases with max_new_tokens precedence.
        // #529 adds GLM/Naive JANGH packed execution and model-owned cache restore.
        // Naive remains single-sequence text; this pin does not claim universal speedups.
        // Gather row scheduling includes affine expert prefill and partial-K
        // bounds correction. This pin also consumes the Unicode/BPE ordering,
        // quantization_config, and SDK-gated JACCL fixes merged after #518.
        // GLM native history retains reasoning, tool metadata and argument order;
        // text-only cache checkpoints use exact active-template prefix proofs.
        // vmlx-swift#569 adds Qwen-Image-2.1-Turbo: bundle-pinned 8-step sampling
        // grid (model_index.json sample_sigmas), its registry entry and routing.
        // vmlx-swift#572 (stacked on #570 and #571): write-behind SSD prompt-cache stores so the
        // end of a turn or tool call no longer waits for the files to reach disk, and Uno
        // self-speculation for K2 Horizon bundles that ship a uno/ adapter.
        // Nemotron 3.5 Super-VL: image-only bundle loading, quantized projector,
        // physical capability checks and staged recurrent MTP state handling.
        // vmlx-swift#659: DeepSeek-V4.1 JANGHT bundles (JANGT trellis experts, MXFP8 projections,
        // JANGHT dSpark drafter), exact sampled dSpark at temperature > 0, multi-row MXFP8 QMV.
        // vmlx-swift#661: JANGHT bundles keep their F32 hyper-connection / sink / router-bias parameters.
        // Preserve native MTP verifier failures and reject failed generated-state publication.
        // vmlx-swift#662: every DeepSeek-V4.1 bundle (JANG_2K included) keeps its F32 control parameters.
        // vmlx-swift#666 + #665 (with #667, main a05a5eef): V4.1 indexer evaluates each query chunk before the
        // next (1M prefill peak -3.4 GiB), a fixed seed repeats under sampled dSpark, the resident dSpark head's
        // 1024-token prefill cap wins over a wider server step.
        // vmlx-swift#667: SSD restore retries, capacity estimates and nested vision configuration.
        // vmlx-swift#668: DeepSeek-V4.1 split-by-keys decode attention; dSpark governor cost as a ratio of EMAs.
        // vmlx-swift#670: DeepSeek-V4.1 SSD prefix restore past 16,384 prompt tokens.
        // vmlx-swift#687: MiniMax-M3.1-Flash (JANGT experts, block-sparse MSA, dspark/ drafter, aligned prefix cache,
        // thinking_mode, image input).
        // Integration pin (main 9ec1d561 + #687, #689, #699 / #700, #697, #696, #703, #709 / #710, cache-detail fix): MiniMax-M3.1 JANGT
        // prefill on expert-aligned tiles (bit-identical); prefix cache serves from SSD only by default (RAM tier opt-in
        // via VMLX_RESIDENT_CACHE_GB), DeepSeek-V4 boundaries captured in prefill (a cold prefill cuts only at stable
        // boundaries within 512 tokens of the prompt end) and named-tool turns reuse the prefix;
        // DeepSeek-V4.1 prefill runs only the last KV-source layer's cache writes and its JANGT experts on
        // expert-aligned tiles (bit-identical; routed sort without integer floorDivide, SwitchGLU too); the residency
        // budget applies to bundles reached through a symlinked directory; main's Gemma 4 tool transport and Jinja
        // namespace fixes. A read of a prefix entry whose SSD file is still being written reports diskPending
        // (memory now means only the opt-in RAM tier).
        // Gemma unified vision: match reference LayerNorm epsilon and invalidate
        // old image-conditioned KV under a versioned unified-only cache identity.
        // Gemma QAT tied heads keep their loaded activation precision, and seeded
        // DFlash chain sampling is isolated per request.
        // vmlx-swift#772 keeps a declared string argument's edge whitespace in
        // GLM4/Spark2.5 tool calls (a `file_write` append lost its blank line).
        // vmlx-swift#779 adds the Inkling-2-Mini runtime (`inkling2_loop`: fused decode, the
        // bundled dSpark drafter, channel reasoning and JSON tool parsing); main also carries
        // #774 (Qwen-VL resizes an image smaller than the patch factor). The Inkling decode
        // speedups follow: fused loop message gates, relative bias spread over key slices,
        // cached kernel constants, batch-1 NVFP4 expert kernels, and VMLX_DECODE_CPU_TRACE.
        // vmlx-swift#781 runs Inkling-2-Mini JANGH bundles (OsaurusAI/Inkling-2-Mini-JANGH2): codebook routed
        // experts with Inkling's softcapped activation, affine 8-bit projections in the fused decode and verify
        // steps, dSpark with an affine output head, and fewer graph nodes per token (slice assignment no longer
        // reshapes a same-shape update, which every model's KV append benefits from). The merge also carries
        // vmlx-swift#782 (community MLX Inkling bundles load and keep their quantized projections) and Inkling image
        // input (the in-bundle vision tower, built only for a vision request).
        // vmlx-swift#783 moves MLX to osaurus-ai/mlx#55 (rcfa's CPU kernels, IO and upstream Metal fixes: column-reduction
        // offsets, fp8 NaN handling, single-rounding biased GEMV, temp-file + rename saves) and sweeps the save temps
        // a killed cache store leaves behind.
        // vmlx-swift#784 keeps Inkling sliding-window KV bounded during decode and in stored prefixes.
        // vmlx-swift#797: a Qwen3-VL prefix restored from the L2 disk cache prefills its suffix at the cache offset
        // (it restarted at position 0 and the model recited its prompt), a text prompt after an image no longer
        // decodes with the image's M-RoPE delta, and each request's delta stays with its own cache.
        // vmlx-swift#798 loads transformers 5 qwen3_5 exports that declare `Qwen3_5Tokenizer` (Holo-3.1, Holo4)
        // with the family's Qwen2Tokenizer.
        // vmlx-swift#799 adds the ERNIE 5.5 Flash runtime with native DSpark speculation.
        // vmlx-swift#804 adds fused Metal 3/4 kernels for Inkling-2-Mini, DFlash 2, and ERNIE 5.5 decode/verify/prefill.
        // vmlx-swift#805 updates Cmlx/mlx to e34e19d31 (osaurus-ai/mlx #57-#78) and ports mapped/resident file shims (#800).
        // vmlx-swift#806 adds training-free Apple LoopCD (default hidden 0.25 on 3-loop Inkling-2-Mini with isolated cacheComputationIdentity; opt-in on 2-loop Nanbeige).
        // vmlx-swift#807 adds native Hy4-flash (`hy_v4_flash`) MXFP4/FP8/BF16 with zero-RAM SSD Engram, IndexPool MLA, and inline Adaptive DFly2.
        // vmlx-swift#808 batches DiskCache/SSMCompanionDiskStore SQLite eviction, adds protectedChains quota planning, and wires BlockDiffusion cache intent parity.
        // vmlx-swift#809 honors declared tool property order in chat templates (_vmlx_tool_property_order) and records XMLFunctionParser argumentOrder.
        // vmlx-swift#810 skips absent companion sidecar lookups on native v2 hybrid disk hits (fixing false ssmCompanionMisses on qwen3_5).
        // vmlx-swift#811 adds AIguardPII (Qwen3-0.6B Chinese PII token classifier) and exposes RampartPII token UNK fraction.
        // vmlx-swift#812 refreshes Cmlx/mlx + mlx-c with native M5 NAX block-scaled FP8 and mixed FP8+MXFP4/NVFP4 kernels.
        // vmlx-swift#813 adds Ling-3.2-Air (bailing_moe_v3_vl) MXFP4/FP8 VL, staged-verify Native MTP, and hybrid cache support.
        // vmlx-swift#814 adds the fused two-stage Metal GPU sampler and mlx#86 kernel speedups.
        // vmlx-swift#819 adds JANGHT/JANGH routed-expert loading, per-layer post-SiLU clamped SwiGLU, GLM4 tool argumentOrder, and per-tool-call SSD cache persistence across AR & Native MTP for Ling-3.2-Air (`bailing_moe_v3_vl`).
        // vmlx-swift#831 (Wave 6) fuses GDN conv+SiLU+QK-norm, fused B/A/G, fused MoE shared gate+add, and batched mHC/MoE paths.
        // vmlx-swift#832 (Wave 7) enables S=1 RouterTail fusion and fixes Keep Cache in RAM per-tool-call efficiency (phys_footprint headroom, pure RAM-only ExactBoundaryMemoryStore, zero-copy ownsCache handoff, pagedOnly tool-call blocks).
        // vmlx-swift#834 (Wave 8A) adds O(1) light MTP checkpoints, Qwen3.8 GDN/router fusion, and Metal 3 Steel Split-K.
        // vmlx-swift#835 (Wave 8B) adds 1M KV pre-reserve/geometric growth, 2048 MoE prefill step, zero-mask Qwen3.5 decode, and TurboQuant RAM halving.
        // vmlx-swift#836 (Wave 8C) adds 1M non-tree packed sparse QSA verify, BatchEngine 1-step asyncEval double-buffering, and JANGTFastDecode fleet unlock.
        // vmlx-swift#837 (Wave 8D) adds zero-copy variable-length BatchKVCache decode, pure Metal 3 Q4/Q8 Split-KV Flash-Decoding, chunked prefill interleaving, and post-fc compact DFlash2 conditioning.
        // vmlx-swift#838 (Wave 8E) fixes Qwen3.5-MoE/JANGH2 Split-K routing, eliminates per-layer Metal staging allocations, and optimizes QSA/GDN long-context decode.
        // vmlx-swift#839 (Wave 8F) unifies LaneQMM EDGE PSO (eliminating cold/turn-boundary compile stalls), unlocks Qwen4Exp B>1 continuous batching, and adds 4K-token Merkle-chained delta-only SSD block dedup.
        // vmlx-swift#840 (Wave 8G) adds pure Metal 3 multi-row JANGHDenseFastQMV (M=2..4), fused Gate+Up+SiLU MLP, shared H32 rotation, and cached Split-K meta arrays.
        // vmlx-swift#841-#847 (Waves 9A-9E) add Direct TurboQuant Split-KV Flash-Decoding, fused QSA indexer scorer, Qwen4 PLE/MTP/DFlash2 speedups, and compiled-decode batch/mask fixes.
        // vmlx-swift#850 (Wave 10A) adds pure Metal 3 fused TQEncoder (24-25x faster) and Direct TurboQuant for BatchKVCache (B>1) and DFlash2 tree verify.
        // vmlx-swift#851 (Wave 10B) adds fast batch resident model loading, Bonsai 2.5 1.75-bit v2 expansion, and 4K-block SSD eviction/quota/GC safety fixes.
        // vmlx-swift#852 (Wave 10C) adds Adaptive Native MTP .kvCacheOnly/.lastRowOnly & lazy verify submit, Bonsai 2.5 FP16 MultiRow/GDN, and unified Metal 3 DSpark kernels.
        // vmlx-swift#853 (Wave 10D) adds 1M O(budget) chunked sparse QSA prefill, M1-M4 Metal 3 vectorized staging, and persistent BatchKVCache reuse.
        // vmlx-swift#854 (Wave 10E) adds In-RAM-cache-gated FP8 (.mxfp8) & TurboQuant KV for all models with compact exact-boundary RAM storage and zero upfront preallocation (native FP16 remains strict default).
        // vmlx-swift#863 (Wave 15) caches GPU.deviceInfo()/hardwareBackend to eliminate ~200x/step WindowServer IPC across all models, upgrades Qwen4Exp mHC/QSA/Metal 3 kernels, adds grid.y row-tiled Q8 SwiGLU (M=2..16), disables narrowLinear split on M5 NAX, and aligns DFlash2Prewarm tracksClock default.
        // vmlx-swift#867 adds Nanbeige 4.3-3B runtime perfection (xmlFunction tool fallback, think_xml reasoning parser, pure Metal 3 zero-copy fused decode kernels, LoopCD cache identity).
        // vmlx-swift#869 adds native Ideogram 4.6 dev runtime (CFG-free 34-layer DiT with fused QKV/W13 projections, staged Qwen3-VL-8B text encoder, full-float32 AutoencoderKLFlux2, multi-reference M-RoPE editing, pure-Swift diff snapback).
        // vmlx-swift#872 fixes Sentry APPLE-MACOS-3FJ (AdaptivePrefillChunker + Spark25 last-row logits + Metal 3 deep Qwen35 eval cadence + DFlash2 prefill withError), APPLE-MACOS-4JB (Qwen4Exp language_model.model.* per-layer quant alias + config PLE shard specs + QSA indexer empty-tensor guard), and APPLE-MACOS-48K (Inkling2 NonQuantizableKVCacheSimple TQ/QKV disk restore & compilable promotion guards).
        // vmlx-swift#874 closes residual 3FJ/4JB/48K gaps proven end-to-end: Chungulus/mlx-vlm Qwen4Exp PLE shard prefix resolution, vision_tower->visual rename & quant alias, weight_scale exclusion, zero-centered norm detection, NonQuantizable/QSA compiled-decode promotion guards, and AdaptivePrefillChunker wiring in Inkling2Loop, HyV4FlashModel, and Qwen35/Qwen4Exp DFlash2 media prefill.
        // vmlx-swift#875 fixes Unlimited-SVG MXFP8/JANG_4K (deepseekocr): excludes deepseekocr/deepseek_vl_v2 from DeepSeek reasoning & GLM4 tool parsers, flattens transparent RGBA alpha onto white, eliminates <image> precondition crash, adds chunked AdaptivePrefillChunker prepare + last-row logits + restored-prefix vision skip + multi-image scatter.
        // vmlx-swift#877 accelerates Qwen4Exp (qwen4_moe) JANGHT native MTP (Raptor-1.0-Preview-JANGHT): linear-chain tree verify + GDN/PLE commitTree, 1-launch 6-bit multi-row GEMV/dual/GateUpSwiGLU kernels for M1-M5, BF16 MTP hidden fix, progressive active-vocab subsetting on proposalHead (-61.2%), flat-verify adaptive depth floors, and load-time NativeMTPWarmup prewarm.
        // vmlx-swift#878 + #879 accelerate DeepSeek-V4.1 JANGHT (1214 JANGHT1.4/JANGHT3.0): NAX INT8 JANGT/JANGH prefill (8-SG split gate/up, LUT 2/3/4-bit), SHD NAX attention v4 + RoPE, fused prefill/decode HC stages, SplitAttention v2 inline causal mask (-720 launches/tok), native NAX fp_qmm_t_nax verify, sorted Engram prefetch, VL cache fix, and tight-headroom scoped prefill cache cap for Osaurus.app parity.
        // vmlx-swift#880 optimizes long-context prefix cache reuse & DeepSeek-V4.1 VL decode: BoundaryCacheIdentifiableTokenizer on TokenizerBridge/MetadataTokenizer + SHA256 prefixRender cache, 5-rung >=16k historyLadder, preFinalUserBoundary capture/fetch/store (25.6k dynamic reminder 0%->99.7%, 20.99s->0.95s), long-prompt HybridPoolCache shared root + interior checkpoints (subagent 0%->99.3%, 11.43s->0.30s), DeepSeek-V4.1 pre-media + MediaItemPrefixCacheModel + VL N-1 disk seed + post-media DSpark (Text->VL 0%->94.3% & 31.3->50.1 tok/s, multi-image VL 0%->89.8% & 31.4->42.3 tok/s), and O(N) streaming DiskCache.hashTokenPrefixes.
        // vmlx-swift#881 accelerates DSpark adaptive sustained decode & multi-turn prefill across M1-M5: zero-copy packed-Q4 poolView for DSpark verify (L=2..8), commitCapturedPrefix, M5 NAX prefill, and M1-M4 16k+ prefill; 1-dispatch fused Metal 3 Q4 pool quantize/dequantize kernels; multi-row L=1..8 MPP/Metal3 verify index scores + shared denseIndexK; VEC4 + inline Philox-4x32-10 Gumbel DSpark Markov kernel + fused SDPA draft attention; empirical affine DSparkPricedWidth + DSparkCrossTurnMemory + lossless sampled prompt lookup; fail-closed IncrementalBPEPrefixCache; and removal of cold-prefill mid-history interior cut.
        // vmlx-swift#883 rolls out register-fed 16x64x32 INT8xINT8->INT32 M5 NAX across JANGT/JANGH (DeepSeek-V4.1 JANGHT1.4 +25% live prefill & 50.8-56.2 tok/s VL/20k), Bonsai uint8xuint2b (+fused FWHT), Affine MoE SwitchLayers (4.09x routed), and mflux/ZImage/Wan diffusion via QuantizedLinear.acceleratedAffineMatmul (1.61x, eliminating bf16xf16->fp32 on M1-M5), plus M1-M4 Metal 3 LaneQMM 2/3-bit, gs=32, f16, and tiled prefill.
        // vmlx-swift#897: 16 GB GPU wired-limit efficiency (headroom-aware MLXAllocatorPolicy,
        // AppendOnlyRowsCache for default INT8 QuantizedKVCache, zero-copy prompt checkpoints,
        // batched 4K block reassembly, proportional <=32 GiB residency), non-blocking O(1)
        // rename + off-lock SSD eviction with active-conversation protection and marginal 4K
        // block refcount accounting, and M1-M5 Metal3/NAX diffusion speedups + tiled VAE + turbo.
        // vmlx-swift#898/#899: 16-issue cache/spec-dec/VLM cleanup batch + ByteFallback streaming
        // (#890), Slim v2 Muse Glimmer 1.5 JANGH2/JANG_4M/JANG_6M + DFlash2 + VL runtime, and
        // 100K multiturn dense/KV/prefill/cache/batch optimizations across M1-M5.
        // vmlx-swift#900: Fused Q8-KV matrix-core verify/prefill (1.51x-1.85x verify at 16K-100K,
        // +61% to +79% 100K decode), no AR re-probe stall on long-context DFlash2 buckets,
        // lossless topK=0 GPU speculative acceptance, and single-dispatch DFlash2 lattice edges.
        // vmlx-swift#901: Cooperative two-stage INT8 NAX prefill & single-pass fused SwiGLU,
        // hardware sliding-window SDPA, pure Metal 3 Muse Glimmer fused norms/RoPE/gate-mul,
        // staged tree-verify SDPA, and M5+ DFlash-2 tree-lattice verify (-2 GB RAM on M5+).
        // vmlx-swift#906 + #907: Hy4.1-flash NVFP4 + DFly2.1 + SSD Engram runtime, MFlashKV
        // zero-concat direct-pread SSD restore + F_NOCACHE + delta-only write-behind, 16/24 GB
        // wired-RAM spike fixes + QSA Q8 KV (with load-time Q8 prewarm) + lazy vision-tower
        // offload via Module.update(modules:), M1-M4 Metal 3 q6MultiRow fix, 16/32 GB prefill
        // throughput preservation, SpecDec consolidation, and M1-M5 diffusion/video speedups.
        // vmlx-swift#911: Hy4.1 JANGH2/JANG_4M & Ling-3.3 JANGT1.5 NAX/M1-M4 kernels
        // (NAXPrefillAttention, HyV4SparseMLANAX, AffineMoEPrefillNAX, JANGHDedupVerify,
        // Q8MultirowGEMV, upgraded JANGTFastDecode, zero-copy packed-5C KDA, Ling33 CSA Q8
        // KV + DSpark zero-copy KV), and warm-turn TokenIterator stable-boundary re-derive guard.
        // vmlx-swift#959: MiniCPM-o 5.5 omnimodal (image/video/Whisper audio + DSpark + M1-M5
        // speedups), upstream MLX (dc57a4699) + MLX-C (3a68346) sync, pure-SSD RAM-spike
        // fixes (SSMStateCache hydration limit + CacheCoordinator/Evaluate headroom), and
        // Muse Glimmer reasoning/ATEM fixes (close reasoning on non-self recipient headers,
        // disable ATEM tool parsing inside reasoning, forward toolSchemas in MuseGlimmerProcessor).
        // vmlx-swift#960: Pre-1.0.26 Sentry crash fixes — Q8KVAppend stack-optional temps
        // fixing dangling keys ref (514/51C/51D/517), GPTOSS & MiMoV2Flash AttentionSinkKVCache
        // + sink-aware quantizedScaledDotProductAttention removing fatalError/precondition (50Q),
        // DeepseekV4ChatEncoder surviving-context count fixing negative index on [developer, user]
        // (5NQ), and defensive Int32(exactly:) / Inkling2 affine8 guards (50N/4YF).
        // vmlx-swift#961 adds native D3.1-nano (prefix_bidir StateOnce), NVIDIA Nemotron 3.5
        // Decision 8B (bidirectional + independent multi-question packing), and Cloudflare
        // Clef / Clef 2 (JointSchemaHead + Qwen4TikTokenTokenizer + SSD PLE) support (#3896).
        // vmlx-swift#972 adds decoding-time tool_choice grammar enforcement (#3316) and
        // busy-engine native MTP autoregressive fallback (#3326).
        // vmlx-swift X-Ray Waves 1–4 + 47 verified @rcfa PRs + #767/#749 (0fc35af6): universal M1–M5 Metal kernels,
        // #815, #841, #903-#905, #908, #914, #923-#926, #950, #951, #953, #958, #962, #963,
        // #966-#969, #971): sliding-window growing-chat cache reuse (#950), DSpark Q8 KV (#905),
        // Qwen4Exp BF16 affine OOB fix (#815), M1-M4 prefill chunks (#951), GLM-5.3 DSA cache
        // (#787/#793), DiffusionGemma tied-embed fix (#788), and DFlash2 prompt-cut parity (#925).
        .package(
            url: "https://github.com/osaurus-ai/vmlx-swift",
            revision: "0fc35af61ea9f935d6a1eff5e2a34fd86ae4bae5"
        ),
        // FluidAudio minors break source compatibility (0.14.3 added a
        // required `language:` to PocketTTS downloads; 0.18.2 moved the
        // English PocketTTS pack). Stay within one minor so a bump is always
        // paired with a `Managers/TTS` + `SpeechService` update.
        // Traits: `TTS` only. `NemoTextProcessing` links a prebuilt Rust
        // staticlib whose personality routine, on top of the Rust code
        // already in this graph, exceeds what compact unwind can encode
        // (ld: "Too many personality routines"). TTS frontends then use
        // FluidAudio's built-in normalizers. `Diarizer` is unused.
        .package(
            url: "https://github.com/FluidInference/FluidAudio.git", "0.18.3" ..< "0.19.0",
            traits: ["TTS"]),
        // VecturaKit 6.x keeps embedding providers out of the core package.
        // Osaurus supplies its embedder from vmlx-swift so the app graph does
        // not pull a second transformer/embedding stack.
        .package(
            url: "https://github.com/rryam/VecturaKit",
            revision: "3bc52538f16a95d956c575abbc7e0423737dfd64"
        ),
        .package(url: "https://github.com/21-DOT-DEV/swift-secp256k1", exact: "0.23.2"),
        .package(path: "../OsaurusNetworking"),
        // osaurus-sync's Swift package, vendored by scripts/update-osaurus-sync.sh.
        .package(path: "../Vendor/OsaurusSync"),
        // TDX quote verification for confidential models, built by scripts/build-osaurus-tee.sh.
        .package(path: "../Vendor/OsaurusTEE"),
        .package(path: "../OsaurusRepository"),
        .package(url: "https://github.com/mgriebling/SwiftMath", from: "1.7.3"),
        .package(url: "https://github.com/raspu/Highlightr", from: "2.3.0"),
        .package(url: "https://github.com/AAChartModel/AAChartKit-Swift.git", from: "9.5.0"),
        // 0.3.11 dequeues mutate a concurrent queue without a barrier. Pin the
        // upstream race fix until a release containing only this change is available.
        .package(
            url: "https://github.com/aptabase/aptabase-swift.git",
            revision: "a55267506ca9e9413e242cff00309f91bda16679"
        ),
        // Crash + app-hang reporting (Sentry). Consent-gated through the same
        // `TelemetryService` opt-in as Aptabase — see `CrashReportingService`.
        .package(url: "https://github.com/getsentry/sentry-cocoa.git", from: "9.15.0"),
        // The onboarding dino character (`Resources/Animations/dino.riv`).
        // 6.29 is the first release whose concurrency API (`Worker`, `File`,
        // `ViewModelInstance`) is the supported data-binding path.
        .package(url: "https://github.com/rive-app/rive-ios", from: "6.29.0"),
    ],
    targets: [
        // Vendored SQLCipher 4.6.1 amalgamation (CommonCrypto
        // provider, FTS5 enabled). See `SQLCipher/README.md` for
        // re-build instructions and the FTS5 header-guard maintenance
        // contract. OsaurusCore links this *instead of* Apple's
        // system `import SQLite3` so every SQLite call goes through
        // the SQLCipher-extended build (giving us `sqlite3_key_v2`
        // for at-rest encryption).
        //
        // ⚠️  FTS5 typedef collision. `sqlite3.h` declares
        //     `Fts5ExtensionApi`, `fts5_api`, `Fts5Context`,
        //     `Fts5PhraseIter` and `fts5_extension_function`
        //     UNCONDITIONALLY (they are NOT gated by
        //     `SQLITE_ENABLE_FTS5`). When another module in the
        //     same Swift compilation unit imports Apple's system
        //     `SQLite3` (notably vmlx-swift's `DiskCache`),
        //     Swift's Clang importer sees two different definitions
        //     of those typedefs and rejects the build with
        //         'Fts5ExtensionApi' has different definitions in different modules
        //     The fix is three-part:
        //       1. `include/sqlite3.h` wraps the `_FTS5_H` block in
        //          `#ifndef OSAURUS_OMIT_FTS5_HEADERS` (search for
        //          OSAURUS LOCAL MODIFICATION inside that file).
        //       2. `include/OsaurusSQLCipher.h` defines
        //          `OSAURUS_OMIT_FTS5_HEADERS` before including
        //          sqlite3.h so Swift's Clang module import sees the
        //          hidden extension API.
        //       3. The `cSettings` `.define("OSAURUS_OMIT_FTS5_HEADERS")`
        //          below keeps the C compilation path aligned.
        //     `sqlite3.c` itself inlines its own copy of the header
        //     text, so FTS5's SQL-level functionality keeps working;
        //     we only hide the C-extension API, which Osaurus
        //     doesn't use.
        //     `Tests/Storage/SQLCipherVendorGuardTests.swift` asserts
        //     the header guard, umbrella define, and cSettings flag
        //     are in place — CI fails if a SQLCipher bump strips them.
        //
        // ⚠️  sqlite3ext.h collision. Newer macOS SDKs append fields
        //     to `sqlite3_api_routines` before our pinned SQLCipher
        //     adopts that SQLite version. Osaurus does not compile
        //     SQLite loadable extensions, so the umbrella header hides
        //     sqlite3ext.h's loadable-extension API from the Swift
        //     Clang importer while still including the header to keep
        //     module import warnings quiet.
        .target(
            name: "OsaurusSQLCipher",
            path: "SQLCipher",
            sources: ["sqlite3.c"],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("include"),
                .define("SQLITE_HAS_CODEC"),
                .define("SQLCIPHER_CRYPTO_CC"),
                .define("SQLITE_TEMP_STORE", to: "2"),
                .define("SQLITE_THREADSAFE", to: "2"),
                .define("SQLITE_ENABLE_FTS5"),
                .define("SQLITE_ENABLE_RTREE"),
                .define("SQLITE_ENABLE_JSON1"),
                .define("SQLITE_ENABLE_COLUMN_METADATA"),
                .define("SQLITE_ENABLE_LOAD_EXTENSION"),
                .define("SQLITE_ENABLE_DBSTAT_VTAB"),
                .define("HAVE_USLEEP", to: "1"),
                // Strip assert()s. Several SQLite asserts reference
                // identifiers only declared inside debug-only build
                // configs (e.g. `bCorrupt`, `startedWithOom`); the
                // shipped library normally compiles with NDEBUG, so
                // do the same here. NDEBUG must be a compile flag,
                // not a late `#define` in source — Apple's
                // `<assert.h>` is a precompiled Clang module whose
                // expansion is fixed at module-compilation time.
                .define("NDEBUG"),
                .define("SQLITE_OMIT_DEPRECATED"),
                .define("SQLITE_DEFAULT_MEMSTATUS", to: "0"),
                // Hide the FTS5 C-extension typedefs from
                // `include/sqlite3.h` so the Swift Clang importer
                // doesn't conflict with the system SQLite3 module —
                // see the long comment above. `sqlite3.c`'s inlined
                // copy of sqlite3.h text is unaffected, so the C
                // compilation of FTS5 keeps working.
                .define("OSAURUS_OMIT_FTS5_HEADERS"),
                // The SQLite amalgamation calls a few self-references
                // before their forward declarations show up; modern
                // Apple clang upgrades this from a warning to an
                // error. Allow the implicit decls only inside this
                // vendored target so we keep strict diagnostics on
                // the rest of the codebase.
                .unsafeFlags([
                    "-Wno-shorten-64-to-32",
                    "-Wno-ambiguous-macro",
                    "-Wno-implicit-function-declaration",
                    "-Wno-unused-but-set-variable",
                    "-Wno-deprecated-non-prototype",
                ]),
            ],
            linkerSettings: [
                .linkedFramework("Security")
            ]
        ),
        // Objective-C shim for framework calls that raise an NSException Swift
        // cannot `catch` (see `osr_catch_exception`). Kept in its own target
        // because a SwiftPM target cannot mix Swift and Objective-C sources.
        .target(
            name: "OsaurusObjCSupport",
            path: "ObjCSupport",
            publicHeadersPath: "include"
        ),
        .target(
            name: "OsaurusCore",
            dependencies: [
                "OsaurusSQLCipher",
                "OsaurusObjCSupport",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "IkigaJSON", package: "IkigaJSON"),
                .product(name: "Yams", package: "Yams"),
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "MLX", package: "vmlx-swift"),
                .product(name: "MLXLLM", package: "vmlx-swift"),
                .product(name: "MLXVLM", package: "vmlx-swift"),
                .product(name: "MLXLMCommon", package: "vmlx-swift"),
                .product(name: "MLXEmbedders", package: "vmlx-swift"),
                .product(name: "RampartPII", package: "vmlx-swift"),
                .product(name: "AIguardPII", package: "vmlx-swift"),
                .product(name: "VMLXTokenizers", package: "vmlx-swift"),
                // Native on-device image generation (mFLUX). Umbrella import
                // `import vMLXFlux`; shares the one MLX runtime above and is
                // routed through MetalGate's exclusive image lane (see
                // ImageGenerationService).
                .product(name: "vMLXFlux", package: "vmlx-swift"),
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "VecturaKit", package: "VecturaKit"),
                .product(name: "OsaurusNetworking", package: "OsaurusNetworking"),
                .product(name: "OsaurusRepository", package: "OsaurusRepository"),
                .product(name: "OsaurusSync", package: "OsaurusSync"),
                .product(name: "OsaurusTEE", package: "OsaurusTEE"),
                .product(name: "P256K", package: "swift-secp256k1"),
                .product(name: "libsecp256k1", package: "swift-secp256k1"),
                .product(name: "SwiftMath", package: "SwiftMath"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationArchive", package: "containerization"),
                .product(name: "Highlightr", package: "Highlightr"),
                .product(name: "AAInfographics", package: "AAChartKit-Swift"),
                .product(name: "Aptabase", package: "aptabase-swift"),
                .product(name: "Sentry", package: "sentry-cocoa"),
                .product(name: "RiveRuntime", package: "rive-ios"),
            ],
            path: ".",
            exclude: ["Tests", "DesignLibraryTests", "SQLCipher", "ObjCSupport", "PluginHost", "JSHost"]
                + (designInspectorBuild ? [] : ["DevelopmentDesign"]),
            // `.copy` keeps the embedding model's folder intact; `.process`
            // would flatten its config.json/tokenizer.json into the bundle root.
            resources: [
                .process("Resources"),
                .copy("Models/Theme/DesignLibrary/LibraryResources"),
                .copy("EmbeddingModels/potion-base-4M"),
                // One folder per skill, each with its own SKILL.md.
                .copy("BuiltInSkills"),
            ]
                + (designInspectorBuild ? [.copy("DevelopmentDesign/DesignInspectorResources")] : []),
            // This local UI tool uses the Release dependency graph while avoiding
            // expensive whole-app optimization on every structural inspector edit.
            // Normal builds retain their existing optimization settings.
            swiftSettings: (designInspectorBuild ? [
                .define("OSAURUS_DESIGN_INSPECTOR"), .unsafeFlags(["-Onone"])
            ] : []) + [
                // `SystemLanguageModel.contextSize` only exists in the macOS 26.4+
                // SDK. Enable this flag when building against that SDK (or newer) to
                // read the real on-device context window; leave it off on older SDKs
                // (≤ 26.2), where FoundationModelService falls back to `nil`.
                // .define("HAS_FM_CONTEXT_SIZE"),
            ]
        ),
        // Dependency-free (Foundation-only) helper executable: it must never
        // link the app graph, so a wedged app subsystem can't wedge the
        // helper and the binary stays small enough to respawn instantly.
        .executableTarget(
            name: "osaurus-plugin-host",
            path: "PluginHost"
        ),
        // Foundation + JavaScriptCore only, for the same reason.
        .executableTarget(
            name: "osaurus-js-host",
            path: "JSHost"
        ),
        .testTarget(
            name: "DesignLibraryTests",
            dependencies: ["OsaurusCore"],
            path: "DesignLibraryTests"
        ),
        .testTarget(
            name: "OsaurusCoreTests",
            dependencies: [
                "OsaurusCore",
                "OsaurusSQLCipher",
                // Ensures the helper binary is built into the products
                // directory for every test lane (swift test AND xcodebuild),
                // so PluginProcessHostTests can spawn the real executable.
                "osaurus-plugin-host",
                "osaurus-js-host",
                .product(name: "VMLXJinja", package: "vmlx-swift"),
                .product(name: "NIOEmbedded", package: "swift-nio"),
                .product(name: "VecturaKit", package: "VecturaKit"),
            ],
            path: "Tests",
            resources: [
                .process("ComputerUse/Fixtures"), .copy("Identity/Fixtures"), .copy("Workflow/RegistryFixtures"),
                .copy("Sync/SyncFixtures"), .copy("TEE/TEEFixtures"), .copy("Home/Widgets/WidgetFixtures"),
                .copy("Onboarding/StarterV1Fixtures"), .copy("Upgrade/ClassicRootFixture"),
            ]
        ),
    ]
)
