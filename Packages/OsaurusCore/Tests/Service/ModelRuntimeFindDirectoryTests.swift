import Foundation
import Testing

@testable import OsaurusCore

@Suite("ModelRuntime.resolveLocalModelDirectory — symlink resolution")
struct ModelRuntimeFindDirectoryTests {

    @Test("Plain org/repo directory with valid weights resolves")
    func plainLayoutResolves() throws {
        let (root, realModel) = try makeRoot()
        try populateValidModel(at: realModel)

        let resolved = ModelRuntime.resolveLocalModelDirectory(
            forModelId: "OsaurusAI/TestModel",
            in: root
        )
        #expect(resolved != nil)
        // Path resolution normalizes `/private/var/...` ↔ `/var/...` etc, so
        // compare realpath form to avoid false negatives on macOS where
        // `NSTemporaryDirectory` lives under a symlinked mount point.
        #expect(resolved?.resolvingSymlinksInPath().path == realModel.resolvingSymlinksInPath().path)
    }

    @Test("Symlinked model directory resolves (regression for ENOTDIR bug)")
    func symlinkLayoutResolves() throws {
        let (root, realModel) = try makeRoot(layout: .symlinked)
        try populateValidModel(at: realModel)

        // `root/OsaurusAI/TestModel` is a symlink → realModel.
        let resolved = ModelRuntime.resolveLocalModelDirectory(
            forModelId: "OsaurusAI/TestModel",
            in: root
        )
        #expect(resolved != nil)
        // Post-resolution we should be pointing at the real target, not the link path.
        #expect(resolved?.resolvingSymlinksInPath().path == realModel.resolvingSymlinksInPath().path)
    }

    @Test("Sharded symlinked model resolves from bounded sentinel")
    func shardedSymlinkLayoutResolvesFromBoundedSentinel() throws {
        let (root, realModel) = try makeRoot(layout: .symlinked)
        try FileManager.default.createDirectory(at: realModel, withIntermediateDirectories: true)
        try Data(#"{"model_type":"step3"}"#.utf8).write(
            to: realModel.appendingPathComponent("config.json")
        )
        try Data("dummy".utf8).write(
            to: realModel.appendingPathComponent("model-00001-of-00045.safetensors")
        )

        let resolved = ModelRuntime.resolveLocalModelDirectory(
            forModelId: "OsaurusAI/TestModel",
            in: root
        )
        #expect(resolved?.resolvingSymlinksInPath().path == realModel.resolvingSymlinksInPath().path)
    }

    @Test("Indexed sharded bundle resolves from model.safetensors.index.json")
    func indexedShardedBundleResolvesFromManifestSentinel() throws {
        let (root, realModel) = try makeRoot()
        try FileManager.default.createDirectory(at: realModel, withIntermediateDirectories: true)
        try Data(#"{"model_type":"mimo_v2"}"#.utf8).write(
            to: realModel.appendingPathComponent("config.json")
        )
        try Data("{}".utf8).write(
            to: realModel.appendingPathComponent("tokenizer.json")
        )
        try Data(#"{"weight_map":{"model.embed_tokens.weight":"model_pp0_ep0_shard0.safetensors"}}"#.utf8).write(
            to: realModel.appendingPathComponent("model.safetensors.index.json")
        )

        let resolved = ModelRuntime.resolveLocalModelDirectory(
            forModelId: "OsaurusAI/TestModel",
            in: root
        )
        #expect(resolved?.resolvingSymlinksInPath().path == realModel.resolvingSymlinksInPath().path)
    }

    @Test("Friendly non-CRACK id resolves to local CRACK bundle")
    func friendlyNonCrackIdResolvesToLocalCrackBundle() throws {
        let root = try makeIsolatedDir()
        let repo = root.appendingPathComponent("dealign.ai", isDirectory: true)
            .appendingPathComponent("Gemma-4-12B-it-MXFP8-CRACK", isDirectory: true)
        try populateValidModel(at: repo)

        let resolved = ModelRuntime.resolveLocalModelDirectory(
            forModelId: "gemma-4-12b-it-mxfp8",
            in: root
        )
        #expect(resolved?.resolvingSymlinksInPath().path == repo.resolvingSymlinksInPath().path)
    }

    @Test("Friendly CRACK id resolves by basename under arbitrary publisher org")
    func friendlyCrackIdResolvesByBasenameUnderPublisherOrg() throws {
        let root = try makeIsolatedDir()
        let repo = root.appendingPathComponent("dealign.ai", isDirectory: true)
            .appendingPathComponent("Gemma-4-12B-it-MXFP4-CRACK", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try Data(#"{"model_type":"gemma4_unified"}"#.utf8).write(
            to: repo.appendingPathComponent("config.json")
        )
        try Data("dummy".utf8).write(
            to: repo.appendingPathComponent("model-00001-of-00010.safetensors")
        )

        let resolved = ModelRuntime.resolveLocalModelDirectory(
            forModelId: "gemma-4-12b-it-mxfp4-crack",
            in: root
        )
        #expect(resolved?.resolvingSymlinksInPath().path == repo.resolvingSymlinksInPath().path)
    }

    @Test("Missing config.json returns nil even when safetensors exist")
    func missingConfigRejects() throws {
        let (root, realModel) = try makeRoot()
        // Populate only safetensors, no config.json.
        try FileManager.default.createDirectory(at: realModel, withIntermediateDirectories: true)
        try Data("dummy".utf8).write(to: realModel.appendingPathComponent("model.safetensors"))

        let resolved = ModelRuntime.resolveLocalModelDirectory(
            forModelId: "OsaurusAI/TestModel",
            in: root
        )
        #expect(resolved == nil)
    }

    @Test("Missing safetensors returns nil even with config.json")
    func missingSafetensorsRejects() throws {
        let (root, realModel) = try makeRoot()
        try FileManager.default.createDirectory(at: realModel, withIntermediateDirectories: true)
        try Data(#"{"model_type":"test"}"#.utf8).write(to: realModel.appendingPathComponent("config.json"))

        let resolved = ModelRuntime.resolveLocalModelDirectory(
            forModelId: "OsaurusAI/TestModel",
            in: root
        )
        #expect(resolved == nil)
    }

    @Test("Hybrid JANGTQ RAM headroom is derived from attention topology, not disk bytes")
    func hybridJANGTQHeadroomUsesConfigTopology() throws {
        let dir = try makeIsolatedDir()
        let config = """
            {
              "model_type": "nemotron_h",
              "num_hidden_layers": 8,
              "layers_block_type": ["mamba", "moe", "mamba", "attention", "moe", "mamba", "moe", "attention"],
              "num_attention_heads": 64,
              "num_key_value_heads": 2,
              "head_dim": 128,
              "max_position_embeddings": 262144,
              "mamba_num_heads": 128,
              "mamba_head_dim": 128,
              "ssm_state_size": 128,
              "conv_kernel": 4,
              "mamba_ssm_cache_dtype": "float32",
              "weight_format": "mxtq"
            }
            """
        try Data(config.utf8).write(to: dir.appendingPathComponent("config.json"))

        let weights: Int64 = 100 * 1024 * 1024 * 1024
        let fallback = ModelRuntime.estimatedKVHeadroomBytes(forWeights: weights)
        let topology = ModelRuntime.estimatedKVHeadroomBytes(
            forWeights: weights,
            modelDirectory: dir
        )

        #expect(fallback == 20 * 1024 * 1024 * 1024)
        #expect(topology < 2 * 1024 * 1024 * 1024)
        #expect(topology >= 512 * 1024 * 1024)
    }

    @Test("Gemma E2B prices its fifteen KV owners and global head dimensions")
    func gemmaE2BActualCacheOwners() throws {
        let dir = try makeIsolatedDir()
        let types = (0..<35).map { $0 % 5 == 4 ? "full_attention" : "sliding_attention" }
        let config: [String: Any] = [
            "model_type": "gemma4", "num_hidden_layers": 35,
            "num_kv_shared_layers": 20, "num_attention_heads": 8,
            "num_key_value_heads": 1, "head_dim": 256, "global_head_dim": 512,
            "sliding_window": 512, "max_position_embeddings": 131_072,
            "layer_types": types, "torch_dtype": "bfloat16"
        ]
        try JSONSerialization.data(withJSONObject: config).write(to: dir.appendingPathComponent("config.json"))
        let mix = ModelRuntime.attentionLayerMix(in: config)
        #expect(mix.fullAttention == 3)
        #expect(mix.slidingAttention == 12)
        let measured = ModelRuntime.estimatedKVHeadroomBytes(
            forWeights: 6 << 30, modelDirectory: dir, kvRetentionCap: nil,
            requestPositionLimit: 131_072
        )
        let bytes: Int64 = (3 * 131_072 * 2 * 512 + 12 * 512 * 2 * 256) * 2
        #expect(measured == bytes + bytes / 4)
        let beyondDeclaredWindow = ModelRuntime.estimatedKVHeadroomBytes(
            forWeights: 6 << 30, modelDirectory: dir, kvRetentionCap: 8_192,
            requestPositionLimit: 262_144
        )
        #expect(beyondDeclaredWindow > measured)
    }

    @Test("Architecture KV RAM preflight uses the resolved retention policy")
    func architectureKVHeadroomUsesResolvedRetentionCap() throws {
        let dir = try makeIsolatedDir()
        let config = """
            {
              "model_type": "qwen3_5",
              "num_hidden_layers": 48,
              "num_attention_heads": 32,
              "num_key_value_heads": 8,
              "head_dim": 128,
              "max_position_embeddings": 262144,
              "torch_dtype": "bfloat16"
            }
            """
        try Data(config.utf8).write(to: dir.appendingPathComponent("config.json"))

        let weights: Int64 = 20 * 1024 * 1024 * 1024
        let strictCap = ModelRuntime.estimatedKVHeadroomBytes(
            forWeights: weights,
            modelDirectory: dir,
            kvRetentionCap: 16_384
        )
        let safeAutoCap = ModelRuntime.estimatedKVHeadroomBytes(
            forWeights: weights,
            modelDirectory: dir,
            kvRetentionCap: 65_536
        )
        let uncapped = ModelRuntime.estimatedKVHeadroomBytes(
            forWeights: weights,
            modelDirectory: dir,
            kvRetentionCap: nil
        )

        // Twelve KV owners scale with retained tokens. The other 36 layers
        // retain fixed FP32 recurrence and BF16 convolution tails, including
        // when the bundle omits dimensions supplied by Qwen35Configuration.
        let recurrentPerLayer: Int64 = 64 * 192 * 128 * 4
        let convolutionPerLayer: Int64 = 3 * (2 * 16 * 192 + 64 * 128) * 2
        let fixedState = 36 * (recurrentPerLayer + convolutionPerLayer)
        let fixedPriced = fixedState + fixedState / 4
        let kvPerPosition: Int64 = 12 * 2 * 8 * 128 * 2
        let strictKV = kvPerPosition * 16_384
        #expect(strictCap == fixedPriced + strictKV + strictKV / 4)
        #expect(safeAutoCap - fixedPriced == (strictCap - fixedPriced) * 4)
        #expect(uncapped - fixedPriced == (strictCap - fixedPriced) * 16)
    }

    /// The delegated-contract price is genuinely below cap pricing on real
    /// architecture facts: the same estimator, once at the model-wide 64K
    /// retention cap and once at the enforced delegated ceiling (tool-enabled
    /// default contract → 16,684 positions), must charge less for KV while
    /// preserving the fixed recurrent-state allocation
    /// — this is the byte-level statement of the 16 GiB refusal→admission
    /// flip for a tool-enabled delegated agent.
    @Test("delegated contract ceiling prices below the retention cap")
    func delegatedContractCeilingPricesBelowCap() throws {
        let dir = try makeIsolatedDir()
        let config = """
            {
              "model_type": "qwen3_5",
              "num_hidden_layers": 48,
              "num_attention_heads": 32,
              "num_key_value_heads": 8,
              "head_dim": 128,
              "max_position_embeddings": 262144,
              "torch_dtype": "bfloat16"
            }
            """
        try Data(config.utf8).write(to: dir.appendingPathComponent("config.json"))

        let contract = try #require(
            DelegatedRunContract.derive(
                seedCharacters: 800,
                systemPromptCharacters: 2_000,
                toolSchemaTokens: 375,
                // The 13,713-position shape: 2,048 tokens × 2 turns (the
                // pre-rework defaults). The shipped defaults (8,192 × 24)
                // price honestly at the window; this pins the pricing curve.
                budgets: SubagentBudgets(maxDelegateTokens: 2048, maxDelegateTurns: 2),
                toolEnabled: true,
                resolvedContextWindow: 65_536
            ))
        let weights: Int64 = 3 * 1024 * 1024 * 1024
        let capPriced = ModelRuntime.estimatedKVHeadroomBytes(
            forWeights: weights,
            modelDirectory: dir,
            kvRetentionCap: 65_536
        )
        let contractPriced = ModelRuntime.estimatedKVHeadroomBytes(
            forWeights: weights,
            modelDirectory: dir,
            kvRetentionCap: contract.contextPositions
        )
        #expect(contractPriced < capPriced)
        #expect(contract.contextPositions == 13_713)
        // Only attention KV scales with positions; GDN recurrence and the
        // convolution tail are fixed, so scaling the entire price undercounts.
        let recurrentPerLayer: Int64 = 64 * 192 * 128 * 4
        let convolutionPerLayer: Int64 = 3 * (2 * 16 * 192 + 64 * 128) * 2
        let fixedState = 36 * (recurrentPerLayer + convolutionPerLayer)
        let fixedPriced = fixedState + fixedState / 4
        let kvPerPosition: Int64 = 12 * 2 * 8 * 128 * 2
        let contractKV = kvPerPosition * 13_713
        let capKV = kvPerPosition * 65_536
        #expect(contractPriced == fixedPriced + contractKV + contractKV / 4)
        #expect(capPriced == fixedPriced + capKV + capKV / 4)
    }

    /// The REPORTED 16 GiB shape on Gemma-class topology: an E2B-scale
    /// config (GQA, 2 KV heads, 32K declared window). The same estimator
    /// prices the child at the model-wide retention policy versus the
    /// enforced delegated contract; the contract charge must be materially
    /// below the cap charge AND small enough to fit the report's ~3 GiB
    /// post-reserve residual — the byte-level admission flip for the
    /// tool-enabled Gemma delegation.
    @Test("Gemma E2B-class topology: contract pricing fits the 16GiB residual")
    func gemmaE2BContractPricingFitsSixteenGBResidual() throws {
        let dir = try makeIsolatedDir()
        let config = """
            {
              "model_type": "gemma4",
              "num_hidden_layers": 30,
              "num_attention_heads": 8,
              "num_key_value_heads": 2,
              "head_dim": 256,
              "hidden_size": 2048,
              "max_position_embeddings": 32768,
              "torch_dtype": "bfloat16"
            }
            """
        try Data(config.utf8).write(to: dir.appendingPathComponent("config.json"))

        let contract = try #require(
            DelegatedRunContract.derive(
                seedCharacters: 800,
                systemPromptCharacters: 2_000,
                toolSchemaTokens: 375,
                budgets: SubagentBudgets(maxDelegateTokens: 2048, maxDelegateTurns: 2),
                toolEnabled: true,
                resolvedContextWindow: 32_768
            ))
        #expect(contract.contextPositions == 13_713)

        let weights: Int64 = 3 * 1024 * 1024 * 1024
        let capPriced = ModelRuntime.estimatedKVHeadroomBytes(
            forWeights: weights,
            modelDirectory: dir,
            kvRetentionCap: 65_536  // Safe Auto — clamps to the 32K window
        )
        let contractPriced = ModelRuntime.estimatedKVHeadroomBytes(
            forWeights: weights,
            modelDirectory: dir,
            kvRetentionCap: contract.contextPositions
        )
        #expect(contractPriced < capPriced)
        // 30 layers × 2 (K+V) × 2 heads × 256 dim × 13,713 positions × 2 B
        // ≈ 0.96 GiB (+ overheads) — under the ~3 GiB residual of the
        // report, so ONE bounded child is admittable where cap pricing
        // was not guaranteed to be.
        #expect(contractPriced < 3 * 1024 * 1024 * 1024)
        #expect(contractPriced > 0)
    }

    @Test("Nanbeige KV RAM preflight counts every loop-layer cache slot")
    func nanbeigeKVHeadroomUsesLoopedCacheTopology() throws {
        let oneLoop = try makeIsolatedDir()
        let twoLoops = try makeIsolatedDir()
        let base = """
            {
              "model_type": "nanbeige",
              "num_hidden_layers": 22,
              "num_attention_heads": 48,
              "num_key_value_heads": 8,
              "head_dim": 128,
              "max_position_embeddings": 262144,
              "torch_dtype": "bfloat16",
              "num_loops": %d
            }
            """
        try Data(String(format: base, 1).utf8)
            .write(to: oneLoop.appendingPathComponent("config.json"))
        try Data(String(format: base, 2).utf8)
            .write(to: twoLoops.appendingPathComponent("config.json"))

        let weights: Int64 = 8 * 1024 * 1024 * 1024
        let single = ModelRuntime.estimatedKVHeadroomBytes(
            forWeights: weights,
            modelDirectory: oneLoop,
            kvRetentionCap: 65_536
        )
        let looped = ModelRuntime.estimatedKVHeadroomBytes(
            forWeights: weights,
            modelDirectory: twoLoops,
            kvRetentionCap: 65_536
        )

        #expect(single == 7_381_975_040)
        #expect(looped == 14_763_950_080)
        #expect(looped == single * 2)
    }

    @Test("Routed JANGTQ production admission counts all compute weights")
    func routedJANGTQLoadFootprintCountsComputeWeights() throws {
        let dir = try makeIsolatedDir()
        let config = """
            {
              "model_type": "nemotron_h",
              "weight_format": "mxtq",
              "n_routed_experts": 512,
              "num_experts_per_tok": 22
            }
            """
        let jang = """
            {
              "weight_format": "mxtq",
              "quantization": {
                "profile": "JANGTQ_1L",
                "actions": { "routed_tq": 49152 }
              },
              "mxtq_bits": {
                "routed_expert": { "up_proj": 1, "down_proj": 1 }
              }
            }
            """
        try Data(config.utf8).write(to: dir.appendingPathComponent("config.json"))
        try Data(jang.utf8).write(to: dir.appendingPathComponent("jang_config.json"))
        try Data([0]).write(to: dir.appendingPathComponent("jangtq_runtime.safetensors"))

        let raw: Int64 = 100 * 1024 * 1024 * 1024
        let effective = ModelRuntime.effectiveLoadFootprintBytes(
            rawWeightsBytes: raw,
            modelDirectory: dir,
            modelName: "NVIDIA-Nemotron-3-Ultra-550B-A55B-JANGTQ_1L"
        )

        #expect(effective == raw)
    }

    @Test("MiMo JANGTQ metadata does not enable a compression discount")
    func mimoJANGTQConfigDoesNotDiscountComputeWeights() throws {
        let dir = try makeIsolatedDir()
        let config = """
            {
              "model_type": "mimo_v2",
              "jang_profile": "JANGTQ_2",
              "mxtq_bits": {
                "routed_expert": {
                  "gate_proj": 2,
                  "up_proj": 2,
                  "down_proj": 2
                }
              },
              "quantization": {
                "routed_experts": "tq_prestacked_switch_mlp"
              }
            }
            """
        let jang = """
            {
              "weight_format": "mxtq"
            }
            """
        try Data(config.utf8).write(to: dir.appendingPathComponent("config.json"))
        try Data(jang.utf8).write(to: dir.appendingPathComponent("jang_config.json"))
        try Data([0]).write(to: dir.appendingPathComponent("jangtq_runtime.safetensors"))

        let raw: Int64 = 80 * 1024 * 1024 * 1024
        let effective = ModelRuntime.effectiveLoadFootprintBytes(
            rawWeightsBytes: raw,
            modelDirectory: dir,
            modelName: "mimo-v2.5-jangtq_2"
        )

        #expect(effective == raw)
    }

    @Test("Plain MiMo JANG production admission counts all compute weights")
    func plainMiMoJANGConfigCountsComputeWeights() throws {
        let dir = try makeIsolatedDir()
        let config = """
            {
              "model_type": "mimo_v2",
              "n_routed_experts": 256,
              "num_experts_per_tok": 8,
              "jang_profile": "JANG_2L_322_D3E16",
              "routed_expert_bits": {
                "gate_proj": 3,
                "up_proj": 2,
                "down_proj": 2
              },
              "quantization": {
                "routed_experts": "tq_prestacked_switch_mlp"
              }
            }
            """
        let jang = """
            {
              "format": "jang",
              "profile": "JANG_2L_322_D3E16",
              "num_experts": 256,
              "expert_layout": "stacked_affine_switch_mlp",
              "routed_expert_bits": {
                "gate_proj": 3,
                "up_proj": 2,
                "down_proj": 2
              }
            }
            """
        try Data(config.utf8).write(to: dir.appendingPathComponent("config.json"))
        try Data(jang.utf8).write(to: dir.appendingPathComponent("jang_config.json"))

        let raw: Int64 = 105 * 1024 * 1024 * 1024
        let effective = ModelRuntime.effectiveLoadFootprintBytes(
            rawWeightsBytes: raw,
            modelDirectory: dir,
            modelName: "mimo-v2.5-jang_2l"
        )

        #expect(effective == raw)
    }

    @Test("Nested routed metadata does not discount production compute weights")
    func plainN2JANGNestedTextConfigCountsComputeWeights() throws {
        let dir = try makeIsolatedDir()
        let config = """
            {
              "model_type": "qwen3_5_moe",
              "text_config": {
                "model_type": "qwen3_5_moe_text",
                "num_experts": 512,
                "num_experts_per_tok": 10,
                "full_attention_interval": 4
              }
            }
            """
        let jang = """
            {
              "format": "jang",
              "quantization": {
                "profile": "JANG_1L",
                "actual_bits": 2.13
              },
              "architecture": {
                "has_moe": true,
                "has_ssm": true
              }
            }
            """
        try Data(config.utf8).write(to: dir.appendingPathComponent("config.json"))
        try Data(jang.utf8).write(to: dir.appendingPathComponent("jang_config.json"))

        let raw: Int64 = 111 * 1024 * 1024 * 1024
        let effective = ModelRuntime.effectiveLoadFootprintBytes(
            rawWeightsBytes: raw,
            modelDirectory: dir,
            modelName: "nex-n2-pro-jang_1l"
        )

        #expect(effective == raw)
    }

    @Test("Known JANG names cannot discount unreadable bundle weights")
    func knownPlainMiMoAndN2JANGNamesCannotDiscountWeights() throws {
        for name in ["MiMo-V2.5-JANG_2L", "Nex-N2-Pro-JANG_1L"] {
            let dir = try makeIsolatedDir()
            try Data("{".utf8).write(to: dir.appendingPathComponent("config.json"))
            try Data("{".utf8).write(to: dir.appendingPathComponent("jang_config.json"))

            let raw: Int64 = 100 * 1024 * 1024 * 1024
            let effective = ModelRuntime.effectiveLoadFootprintBytes(
                rawWeightsBytes: raw,
                modelDirectory: dir,
                modelName: name
            )

            #expect(effective == raw)
        }
    }

    @Test("Known JANGTQ names cannot discount unreadable bundle weights")
    func mimoAndN2JANGTQKnownNamesCannotDiscountWeights() throws {
        for name in ["MiMo-V2.5-JANGTQ_2", "Nex-N2-Pro-JANGTQ2"] {
            let dir = try makeIsolatedDir()
            try Data("{".utf8).write(to: dir.appendingPathComponent("config.json"))
            try Data("{".utf8).write(to: dir.appendingPathComponent("jang_config.json"))
            try Data([0]).write(to: dir.appendingPathComponent("jangtq_runtime.safetensors"))

            let raw: Int64 = 100 * 1024 * 1024 * 1024
            let effective = ModelRuntime.effectiveLoadFootprintBytes(
                rawWeightsBytes: raw,
                modelDirectory: dir,
                modelName: name
            )

            #expect(effective == raw)
        }
    }

    @Test("MiMo and N2 JANGTQ known names estimate KV headroom without config JSON")
    func mimoAndN2JANGTQKnownNameKVHeadroomAvoidsBundleJSONRead() throws {
        let dir = try makeIsolatedDir()
        try Data("{".utf8).write(to: dir.appendingPathComponent("config.json"))

        let weights: Int64 = 30 * 1024 * 1024 * 1024
        #expect(
            ModelRuntime.estimatedKVHeadroomBytes(
                forWeights: weights,
                modelDirectory: dir,
                modelName: "MiMo-V2.5-JANGTQ_2"
            ) == 512 * 1024 * 1024
        )
        #expect(
            ModelRuntime.estimatedKVHeadroomBytes(
                forWeights: weights,
                modelDirectory: dir,
                modelName: "Nex-N2-Pro-JANGTQ2"
            ) == 4 * 1024 * 1024 * 1024
        )
    }

    @Test("MiMo sliding-window KV headroom does not charge full theoretical context")
    func mimoSlidingWindowKVHeadroomUsesActiveWindow() throws {
        let dir = try makeIsolatedDir()
        let config = """
            {
              "model_type": "mimo_v2",
              "num_hidden_layers": 48,
              "num_attention_heads": 64,
              "num_key_value_heads": 4,
              "hidden_size": 4096,
              "max_position_embeddings": 1048576,
              "sliding_window_size": 128,
              "attention_chunk_size": 128,
              "torch_dtype": "bfloat16"
            }
            """
        try Data(config.utf8).write(to: dir.appendingPathComponent("config.json"))

        let weights: Int64 = 80 * 1024 * 1024 * 1024
        let fallback = ModelRuntime.estimatedKVHeadroomBytes(forWeights: weights)
        let topology = ModelRuntime.estimatedKVHeadroomBytes(
            forWeights: weights,
            modelDirectory: dir
        )

        #expect(fallback == 16 * 1024 * 1024 * 1024)
        #expect(topology == 512 * 1024 * 1024)
    }

    @Test("Non-JANGTQ and missing-sidecar models keep raw pre-load RAM budget")
    func nonJANGTQLoadFootprintKeepsRawBudget() throws {
        let plain = try makeIsolatedDir()
        try Data(#"{"model_type":"gemma4","num_hidden_layers":48}"#.utf8)
            .write(to: plain.appendingPathComponent("config.json"))

        let missingSidecar = try makeIsolatedDir()
        try Data(#"{"model_type":"nemotron_h","weight_format":"mxtq","n_routed_experts":512}"#.utf8)
            .write(to: missingSidecar.appendingPathComponent("config.json"))
        try Data(#"{"weight_format":"mxtq","quantization":{"profile":"JANGTQ_1L"}}"#.utf8)
            .write(to: missingSidecar.appendingPathComponent("jang_config.json"))

        let raw: Int64 = 100 * 1024 * 1024 * 1024

        #expect(
            ModelRuntime.effectiveLoadFootprintBytes(
                rawWeightsBytes: raw,
                modelDirectory: plain,
                modelName: "gemma-4-12b-it-mxfp8"
            ) == raw
        )
        #expect(
            ModelRuntime.effectiveLoadFootprintBytes(
                rawWeightsBytes: raw,
                modelDirectory: missingSidecar,
                modelName: "NVIDIA-Nemotron-3-Ultra-550B-A55B-JANGTQ_1L"
            ) == raw
        )
    }

    // MARK: - JANGTQ sidecar preflight
    //
    // vmlx's LLMModelFactory dispatches to the JANGTQ class purely on
    // `jang_config.json.weight_format == "mxtq"`, and then
    // `TurboQuantSwitchLinear.callAsFunction` `fatalError`s on the first
    // forward pass when the `jangtq_runtime.safetensors` sidecar isn't in
    // the runtime cache. `validateJANGTQSidecarIfRequired` closes that gap
    // with a clear Swift error *before* vmlx aborts the whole process.

    @Test("Missing sidecar on mxtq model throws a clear error")
    func jangtq_missingSidecar_throws() throws {
        let dir = try makeIsolatedDir()
        try writeJangConfig(weightFormat: "mxtq", at: dir)
        // Deliberately DO NOT create jangtq_runtime.safetensors.
        #expect(throws: Error.self) {
            try ModelRuntime.validateJANGTQSidecarIfRequired(at: dir, name: "MiniMax-JANGTQ")
        }
    }

    @Test("Sidecar present on mxtq model passes")
    func jangtq_sidecarPresent_passes() throws {
        let dir = try makeIsolatedDir()
        try writeJangConfig(weightFormat: "mxtq", at: dir)
        try Data("dummy".utf8).write(to: dir.appendingPathComponent("jangtq_runtime.safetensors"))
        // Should not throw.
        try ModelRuntime.validateJANGTQSidecarIfRequired(at: dir, name: "MiniMax-JANGTQ-OK")
    }

    @Test("MiMo and N2 JANGTQ app load preflight requires sidecar without reading bundle JSON")
    func mimoAndN2JANGTQSidecarFastPathAvoidsBundleJSONRead() async throws {
        for name in ["MiMo-V2.5-JANGTQ_2", "Nex-N2-Pro-JANGTQ2"] {
            let dir = try makeIsolatedDir()
            // Deliberately malformed: this proves the app-side async preflight
            // is not synchronously opening/parsing jang_config.json for these
            // vMLX-owned runtime rows when the sidecar is present.
            try Data("{".utf8).write(to: dir.appendingPathComponent("jang_config.json"))
            try Data("dummy".utf8).write(to: dir.appendingPathComponent("jangtq_runtime.safetensors"))

            try await ModelRuntime.ensureJANGTQSidecar(at: dir, modelId: name, name: name)
        }
    }

    @Test("MiMo and N2 JANGTQ app load preflight refuses missing sidecar")
    func mimoAndN2JANGTQSidecarFastPathStillRejectsMissingSidecar() async throws {
        for name in ["MiMo-V2.5-JANGTQ_2", "Nex-N2-Pro-JANGTQ2"] {
            let dir = try makeIsolatedDir()
            try Data("{".utf8).write(to: dir.appendingPathComponent("jang_config.json"))

            await #expect(throws: Error.self) {
                try await ModelRuntime.ensureJANGTQSidecar(at: dir, modelId: name, name: name)
            }
        }
    }

    @Test("Non-JANGTQ jang_config is passed through (no sidecar required)")
    func jangtq_nonMxtqFormat_passes() throws {
        let dir = try makeIsolatedDir()
        try writeJangConfig(weightFormat: "jang_v2", at: dir)
        // No sidecar; should not throw because this isn't a JANGTQ/mxtq variant.
        try ModelRuntime.validateJANGTQSidecarIfRequired(at: dir, name: "MiniMax-JANG")
    }

    @Test("Model with no jang_config.json is passed through")
    func jangtq_noJangConfig_passes() throws {
        let dir = try makeIsolatedDir()
        // Plain HF model directory — no jang_config.json at all.
        try ModelRuntime.validateJANGTQSidecarIfRequired(at: dir, name: "Gemma-vanilla")
    }

    /// Inverse mismatch (the live-repro from 2026-04-25): bundle ships the
    /// JANGTQ sidecar but jang_config.json was stamped as `bf16`. vmlx's
    /// factory then dispatches to the BASE DeepSeekV4 / MiniMax / etc. class,
    /// hits `tq_norms` / `tq_packed` tensors in the safetensors, and the
    /// parameter loader throws `Unhandled keys [...]`. The preflight catches
    /// it before any shards load and tells the user how to fix it.
    @Test("Mislabeled bundle (bf16 stamp + sidecar present) throws inverse-mismatch error")
    func jangtq_mislabeledBundle_bf16WithSidecar_throws() throws {
        let dir = try makeIsolatedDir()
        try writeJangConfig(weightFormat: "bf16", at: dir)
        try Data("dummy".utf8).write(to: dir.appendingPathComponent("jangtq_runtime.safetensors"))
        #expect(throws: Error.self) {
            try ModelRuntime.validateJANGTQSidecarIfRequired(at: dir, name: "DSV4-mislabeled")
        }
    }

    /// Inverse mismatch with no `weight_format` field at all. Same failure
    /// shape — bundle ships the sidecar so the safetensors carry TurboQuant
    /// tensors, but no stamp tells vmlx's factory to dispatch JANGTQ.
    @Test("Mislabeled bundle (absent weight_format + sidecar present) throws inverse-mismatch error")
    func jangtq_mislabeledBundle_absentStampWithSidecar_throws() throws {
        let dir = try makeIsolatedDir()
        // jang_config exists but omits weight_format entirely.
        let json = #"{"profile":"unknown"}"#
        try Data(json.utf8).write(to: dir.appendingPathComponent("jang_config.json"))
        try Data("dummy".utf8).write(to: dir.appendingPathComponent("jangtq_runtime.safetensors"))
        #expect(throws: Error.self) {
            try ModelRuntime.validateJANGTQSidecarIfRequired(at: dir, name: "Generic-mislabeled")
        }
    }

    @Test("JANGTQ format stamp with sidecar passes even when weight_format is absent")
    func jangtq_formatStampWithSidecar_passes() throws {
        let dir = try makeIsolatedDir()
        // Step 3.7 JANGTQ_K bundles can declare the runtime via
        // `format: "jangtq"` while omitting the older top-level
        // `weight_format` key. vmlx infers the JANGTQ route from the
        // sidecar/codebook; Osaurus preflight must not block that valid
        // bundle shape.
        let json = #"{"format":"jangtq"}"#
        try Data(json.utf8).write(to: dir.appendingPathComponent("jang_config.json"))
        try Data("dummy".utf8).write(to: dir.appendingPathComponent("jangtq_runtime.safetensors"))
        try ModelRuntime.validateJANGTQSidecarIfRequired(at: dir, name: "Step-3.7-JANGTQ_K")
    }

    /// Genuine bf16 dense bundle: stamp says bf16 AND no sidecar. This is
    /// the common case for non-quantized JANG bundles (DSV4-Flash-JANG_2L,
    /// Mistral-Small-4-JANG_2L, etc.) — must pass through cleanly.
    @Test("Genuine bf16 bundle (no sidecar) passes through")
    func jangtq_bf16NoSidecar_passes() throws {
        let dir = try makeIsolatedDir()
        try writeJangConfig(weightFormat: "bf16", at: dir)
        // No sidecar — this is a real dense bf16 bundle, must not throw.
        try ModelRuntime.validateJANGTQSidecarIfRequired(at: dir, name: "DSV4-bf16-dense")
    }

    @Test("Plain affine DeepSeek V4 JANG passes normal JANG preflight")
    func dsv4_plainAffineJANG_passesNormalPreflight() throws {
        let dir = try makeIsolatedDir()
        try writeConfig(modelType: "deepseek_v4", routedExperts: 256, at: dir)
        try writeJangConfig(weightFormat: "affine", at: dir)

        try ModelRuntime.validateJANGTQSidecarIfRequired(
            at: dir,
            name: "DeepSeek-V4-Flash-JANG"
        )
    }

    // MARK: - Existing resolveLocalModelDirectory tests (below)

    @Test("Nonexistent path returns nil")
    func nonexistentReturnsNil() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("osaurus-test-\(UUID().uuidString)", isDirectory: true)
        let resolved = ModelRuntime.resolveLocalModelDirectory(
            forModelId: "Nobody/Nothing",
            in: tmp
        )
        #expect(resolved == nil)
    }

    // MARK: - Fixtures

    private enum Layout {
        /// `<root>/OsaurusAI/TestModel/` is a real directory.
        case plain
        /// `<root>/OsaurusAI/TestModel` is a symlink → an out-of-tree real directory.
        /// This exercises the actual ENOTDIR bug fix path.
        case symlinked
    }

    /// Builds a fresh root dir under `NSTemporaryDirectory()`. Returns the
    /// root plus the real directory where model files should be written
    /// (either the repo dir directly, or the symlink target).
    private func makeRoot(layout: Layout = .plain) throws -> (root: URL, realModel: URL) {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("osaurus-modelruntime-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let orgDir = root.appendingPathComponent("OsaurusAI", isDirectory: true)
        try fm.createDirectory(at: orgDir, withIntermediateDirectories: true)

        switch layout {
        case .plain:
            let repoDir = orgDir.appendingPathComponent("TestModel", isDirectory: true)
            try fm.createDirectory(at: repoDir, withIntermediateDirectories: true)
            return (root, repoDir)

        case .symlinked:
            // Put the real weights outside the "picker root" so we're
            // actually resolving across a symlink boundary.
            let externalBase = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("osaurus-modelruntime-external-\(UUID().uuidString)", isDirectory: true)
            let realRepo = externalBase.appendingPathComponent("TestModel-real", isDirectory: true)
            try fm.createDirectory(at: realRepo, withIntermediateDirectories: true)
            let linkAt = orgDir.appendingPathComponent("TestModel")
            try fm.createSymbolicLink(at: linkAt, withDestinationURL: realRepo)
            return (root, realRepo)
        }
    }

    /// Writes minimum files so `resolveLocalModelDirectory` considers the
    /// directory a valid model (config.json + any `*.safetensors`).
    private func populateValidModel(at dir: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data(#"{"model_type":"test"}"#.utf8).write(to: dir.appendingPathComponent("config.json"))
        try Data("dummy".utf8).write(to: dir.appendingPathComponent("model.safetensors"))
    }

    /// Ad-hoc isolated tmp directory for JANGTQ preflight tests — kept
    /// separate from `makeRoot` because those tests also create an inner
    /// `ORG/REPO` layout we don't need here.
    private func makeIsolatedDir() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("osaurus-jangtq-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Writes a minimal `jang_config.json` with a chosen `weight_format`.
    private func writeJangConfig(weightFormat: String, at dir: URL) throws {
        let json = #"{"weight_format":"\#(weightFormat)"}"#
        try Data(json.utf8).write(to: dir.appendingPathComponent("jang_config.json"))
    }

    private func writeConfig(modelType: String, routedExperts: Int, at dir: URL) throws {
        let json = #"{"model_type":"\#(modelType)","n_routed_experts":\#(routedExperts)}"#
        try Data(json.utf8).write(to: dir.appendingPathComponent("config.json"))
    }

    // MARK: - Family-aware KV headroom edge cases
    //
    // The RAM-Safety preflight prices "one target-model weight footprint plus
    // architecture-aware KV, SSM, and activation headroom". These cases pin
    // that pricing for the exact family shapes that broke in the field:
    // Gemma4's decoder nested under `text_config` (the pricer used to see no
    // layers at all and fall back to 20%-of-weights, ~3x UNDER Gemma-12B's
    // real KV), sliding/full `layer_types` mixes, qwen3_5 linear/full mixes,
    // and Bailing's in-code layer-group rule with MLA cache dims (which used
    // to be priced as 24 MHA layers, ~3x OVER what 6 MLA layers can hold).

    @Test("Gemma4: nested text_config + sliding/full mix prices real KV, not the fallback")
    func gemma4NestedSlidingFullHeadroom() throws {
        let dir = try makeIsolatedDir()
        // Real gemma-4-12B geometry: 48 layers = 8 full + 40 sliding(1024),
        // kv 8 heads x 256 dims, decoder entirely under text_config.
        let layerTypes = Array(
            repeating: #""sliding_attention","sliding_attention","sliding_attention","sliding_attention","sliding_attention","full_attention""#,
            count: 8
        ).joined(separator: ",")
        let config = """
            {
              "model_type": "gemma4_unified",
              "text_config": {
                "model_type": "gemma4",
                "num_hidden_layers": 48,
                "num_attention_heads": 16,
                "num_key_value_heads": 8,
                "head_dim": 256,
                "sliding_window": 1024,
                "max_position_embeddings": 262144,
                "layer_types": [\(layerTypes)]
              }
            }
            """
        try Data(config.utf8).write(to: dir.appendingPathComponent("config.json"))

        let weights: Int64 = 8 * 1024 * 1024 * 1024
        let headroom = ModelRuntime.estimatedKVHeadroomBytes(
            forWeights: weights,
            modelDirectory: dir,
            kvRetentionCap: 65_536
        )
        // 8 full x 65536 + 40 sliding x 1024 positions, 2*8*256 dims, bf16,
        // +25% slack = 5.39 GiB. The old nested-config bug returned the 20%
        // fallback (1.6 GiB) — under-priced ~3x.
        let expected = Int64(
            Double((8 * 65_536 + 40 * 1_024) * 2 * 8 * 256 * 2) * 1.25)
        #expect(headroom == expected)
        #expect(headroom > 4 * 1024 * 1024 * 1024)
        #expect(headroom < 7 * 1024 * 1024 * 1024)
    }

    @Test("layer_types full layers are not clamped by the whole-model sliding window")
    func slidingWindowDoesNotClampDeclaredFullLayers() throws {
        let dir = try makeIsolatedDir()
        // Two identical configs except one declares layer_types. With the
        // per-layer mix, the full layer must be priced at the retention cap
        // (65536), not at the 1K window — that difference is the whole bug.
        let config = """
            {
              "model_type": "test_mix",
              "num_hidden_layers": 2,
              "num_attention_heads": 8,
              "num_key_value_heads": 8,
              "head_dim": 128,
              "sliding_window": 1024,
              "max_position_embeddings": 262144,
              "layer_types": ["full_attention", "sliding_attention"]
            }
            """
        try Data(config.utf8).write(to: dir.appendingPathComponent("config.json"))
        let headroom = ModelRuntime.estimatedKVHeadroomBytes(
            forWeights: 1024,
            modelDirectory: dir,
            kvRetentionCap: 65_536
        )
        let expected = max(
            Int64(512 * 1024 * 1024),
            Int64(Double((65_536 + 1_024) * 2 * 8 * 128 * 2) * 1.25))
        #expect(headroom == expected)
    }

    @Test("qwen3_5 hybrid: only full_attention layers hold KV; GDN state is priced separately")
    func qwen35LinearFullMixHeadroom() throws {
        let dir = try makeIsolatedDir()
        // Real 27B geometry: 64 layers = 16 full + 48 linear (GDN), kv 4
        // heads x 256 dims. The old count priced all 64 as full attention.
        let types = (0..<64).map { i in
            (i + 1) % 4 == 0 ? #""full_attention""# : #""linear_attention""#
        }.joined(separator: ",")
        let config = """
            {
              "model_type": "qwen3_5",
              "num_hidden_layers": 64,
              "num_attention_heads": 24,
              "num_key_value_heads": 4,
              "head_dim": 256,
              "max_position_embeddings": 262144,
              "linear_num_value_heads": 32,
              "linear_key_head_dim": 128,
              "linear_value_head_dim": 128,
              "layer_types": [\(types)]
            }
            """
        try Data(config.utf8).write(to: dir.appendingPathComponent("config.json"))
        let headroom = ModelRuntime.estimatedKVHeadroomBytes(
            forWeights: 16 * 1024 * 1024 * 1024,
            modelDirectory: dir,
            kvRetentionCap: 65_536
        )
        let kv = Int64(16) * 65_536 * (2 * 4 * 256) * 2
        // Recurrence is FP32 regardless of KV dtype. The default 16 key
        // heads also contribute to the separate BF16 convolution tail.
        let gdnState = Int64(48) * (32 * 128 * 128) * 4
        let convState = Int64(48) * 3 * (2 * 16 * 128 + 32 * 128) * 2
        let state = kv + gdnState + convState
        let expected = state + state / 4
        #expect(headroom == expected)
        // The old all-layers-are-attention count priced this at ~20 GiB.
        #expect(headroom < 8 * 1024 * 1024 * 1024)
    }

    @Test("bailing_hybrid: layer-group rule + MLA dims replace the 24-MHA-layer overprice")
    func bailingHybridMLAHeadroom() throws {
        let dir = try makeIsolatedDir()
        // Real Raptor geometry: 24 layers, group size 4 => 6 MLA + 18 KDA;
        // MLA caches 16 heads x (128 nope + 64 rope + 128 v) per token.
        let config = """
            {
              "model_type": "bailing_hybrid",
              "architectures": ["BailingMoeV3ForCausalLM"],
              "num_hidden_layers": 24,
              "layer_group_size": 4,
              "num_attention_heads": 16,
              "num_key_value_heads": 16,
              "head_dim": 128,
              "qk_nope_head_dim": 128,
              "qk_rope_head_dim": 64,
              "v_head_dim": 128,
              "max_position_embeddings": 131072
            }
            """
        try Data(config.utf8).write(to: dir.appendingPathComponent("config.json"))
        let headroom = ModelRuntime.estimatedKVHeadroomBytes(
            forWeights: 6 * 1024 * 1024 * 1024,
            modelDirectory: dir,
            kvRetentionCap: 65_536
        )
        let mlaKV = Int64(6) * 65_536 * Int64(16 * (128 + 64 + 128)) * 2
        // 18 KDA layers carry FP32 recurrent state plus BF16 short-conv tails.
        let kdaState = Int64(18) * Int64(16 * 128 * 128) * 4
        let convState = Int64(18) * Int64(3 * 3 * 16 * 128) * 2
        let expected = Int64(Double(mlaKV + kdaState + convState) * 1.25)
        #expect(headroom == expected)
        // The old MHA-every-layer count priced this at ~16 GiB — enough to
        // false-refuse a 16 GB Mac that actually runs Raptor fine.
        #expect(headroom < 6 * 1024 * 1024 * 1024)
    }

    @Test("whole-model sliding window clamp is preserved for configs without layer_types")
    func wholeModelSlidingClampStillApplies() throws {
        let dir = try makeIsolatedDir()
        let config = """
            {
              "model_type": "mimo_style",
              "num_hidden_layers": 32,
              "num_attention_heads": 32,
              "num_key_value_heads": 8,
              "head_dim": 128,
              "sliding_window_size": 8192,
              "max_position_embeddings": 262144
            }
            """
        try Data(config.utf8).write(to: dir.appendingPathComponent("config.json"))
        let headroom = ModelRuntime.estimatedKVHeadroomBytes(
            forWeights: 1024,
            modelDirectory: dir,
            kvRetentionCap: 65_536
        )
        let expected = Int64(Double(32 * 8_192 * (2 * 8 * 128) * 2) * 1.25)
        #expect(headroom == expected)
    }
}
