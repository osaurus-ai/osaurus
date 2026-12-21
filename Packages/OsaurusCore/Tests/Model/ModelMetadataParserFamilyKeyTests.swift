//
//  ModelMetadataParserFamilyKeyTests.swift
//  osaurusTests
//
//  Covers the family-key derivation that collapses precision/quant variants
//  of the same model (MXFP4/MXFP8/QAT/JANGTQ/…) into one catalog card while
//  keeping genuinely different sizes (9B vs 35B, E2B vs E4B) separate.
//

import Foundation
import Testing

@testable import OsaurusCore

struct ModelMetadataParserFamilyKeyTests {

    @Test func precisionVariantsShareOneFamily() {
        let gemma12B = [
            "OsaurusAI/gemma-4-12B-it-MXFP8",
            "OsaurusAI/gemma-4-12B-it-qat-MXFP4",
        ]
        let keys = Set(gemma12B.map(ModelMetadataParser.familyKey(from:)))
        #expect(keys.count == 1)
        #expect(keys.first == "osaurusai/gemma-4-12b-it")
    }

    @Test func mtpAndCaseVariantsShareOneFamily() {
        #expect(
            ModelMetadataParser.familyKey(from: "OsaurusAI/Qwen3.6-35B-A3B-MXFP8-MTP")
                == ModelMetadataParser.familyKey(from: "OsaurusAI/Qwen3.6-35B-A3B-mxfp4")
        )
    }

    @Test func turboQuantVariantsShareOneFamily() {
        #expect(
            ModelMetadataParser.familyKey(from: "OsaurusAI/MiniMax-M2.7-JANGTQ4")
                == ModelMetadataParser.familyKey(from: "OsaurusAI/MiniMax-M2.7-JANGTQ")
        )
        // Lettered TurboQuant flavors (JANGTQ_K, live on the org) collapse too.
        #expect(
            ModelMetadataParser.familyKey(from: "OsaurusAI/MiniMax-M2.7-JANGTQ_K")
                == ModelMetadataParser.familyKey(from: "OsaurusAI/MiniMax-M2.7-JANGTQ")
        )
    }

    @Test func differentSizesStaySeparate() {
        // 27B vs 35B MoE are different models, not precision variants.
        #expect(
            ModelMetadataParser.familyKey(from: "OsaurusAI/Qwen3.6-27B-MXFP4")
                != ModelMetadataParser.familyKey(from: "OsaurusAI/Qwen3.6-35B-A3B-mxfp4")
        )
        // E2B vs E4B edge sizes stay separate.
        #expect(
            ModelMetadataParser.familyKey(from: "OsaurusAI/gemma-4-E2B-it-qat-MXFP4")
                != ModelMetadataParser.familyKey(from: "OsaurusAI/gemma-4-E4B-it-qat-MXFP4")
        )
        // "Small" is a size tier, not a quant token.
        #expect(
            ModelMetadataParser.familyKey(from: "OsaurusAI/MiniMax-M2.7-Small-JANGTQ")
                != ModelMetadataParser.familyKey(from: "OsaurusAI/MiniMax-M2.7-JANGTQ")
        )
    }

    @Test func familiesNeverMergeAcrossOrgs() {
        #expect(
            ModelMetadataParser.familyKey(from: "OsaurusAI/gpt-oss-20b-MXFP4")
                != ModelMetadataParser.familyKey(from: "lmstudio-community/gpt-oss-20b-MXFP4")
        )
    }

    @Test func jangMixedPrecisionCollapses() {
        #expect(
            ModelMetadataParser.familyKey(from: "OsaurusAI/Ornith-1.0-35B-JANG_4M")
                == ModelMetadataParser.familyKey(from: "OsaurusAI/Ornith-1.0-35B-MXFP4")
        )
    }

    @Test func bonsaiLowBitVariantsShareOneNormalizedFamily() {
        let ternary = "OsaurusAI/Bonsai-27b-Ternary-JANG"
        let oneBit = "OsaurusAI/Bonsai-27b-1bit-JANG"
        #expect(ModelMetadataParser.familyKey(from: ternary) == "osaurusai/bonsai-27b")
        #expect(ModelMetadataParser.familyKey(from: ternary) == ModelMetadataParser.familyKey(from: oneBit))
        #expect(ModelMetadataParser.familyDisplayName(from: ternary) == "Bonsai 27b")
        #expect(ModelMetadataParser.familyDisplayName(from: oneBit) == "Bonsai 27b")
    }

    @Test func idWithoutVariantTokensIsItsOwnFamily() {
        #expect(
            ModelMetadataParser.familyKey(from: "OsaurusAI/rampart-mlx")
                == "osaurusai/rampart"
        )
        #expect(
            ModelMetadataParser.familyKey(from: "some-org/plain-model")
                == "some-org/plain-model"
        )
    }

    @Test func familyDisplayNameDropsQuantAndTuningTokens() {
        #expect(
            ModelMetadataParser.familyDisplayName(from: "OsaurusAI/gemma-4-12B-it-qat-MXFP4")
                == "Gemma 4 12B"
        )
        #expect(
            ModelMetadataParser.familyDisplayName(from: "OsaurusAI/MiniMax-M2.7-JANGTQ4")
                == "MiniMax M2.7"
        )
    }

    @Test func familyDisplayNameIsStableAcrossRepeatedCalls() {
        // Cached path must return exactly what the first (uncached) call computed.
        let id = "OsaurusAI/Qwen3.6-35B-A3B-Instruct-4bit-mlx"
        let first = ModelMetadataParser.familyDisplayName(from: id)
        #expect(first == "Qwen 3.6 35B")
        for _ in 0..<50 {
            #expect(ModelMetadataParser.familyDisplayName(from: id) == first)
        }
        #expect(ModelMetadataParser.simpleName(from: "Llama3  8B  Chat  bf16") == "Llama 3 8B")
        #expect(ModelMetadataParser.simpleName(from: "q4_0") == "q4_0")
    }

    @Test func exl3BitrateAndHeadBitVariantsCollapseIntoOneFamilyCard() {
        let variants = [
            "turboderp/Qwen3-32B-4.0bpw-exl3",
            "turboderp/Qwen3-32B-4.25bpw-h6-exl3",
            "turboderp/Qwen3-32B-4.0bpw-h6",
            "turboderp/Qwen3-32B-exl3-4.0bpw",
            "turboderp/Qwen3-32B-EXL3",
        ]
        let keys = Set(variants.map(ModelMetadataParser.familyKey(from:)))
        #expect(keys == ["turboderp/qwen3-32b"])
        for variant in variants {
            #expect(ModelMetadataParser.familyDisplayName(from: variant) == "Qwen 3 32B")
        }
        #expect(
            ModelMetadataParser.simpleName(from: "Qwen3 32B 4.25bpw h6 exl3") == "Qwen 3 32B"
        )
        // Non-EXL3 model names containing `H3` (e.g. MiniMax-H3) must not lose `H3`.
        #expect(ModelMetadataParser.familyKey(from: "MiniMaxAI/MiniMax-H3") == "minimaxai/minimax-h3")
        #expect(ModelMetadataParser.simpleName(from: "MiniMax H3") == "MiniMax H3")
    }
}
