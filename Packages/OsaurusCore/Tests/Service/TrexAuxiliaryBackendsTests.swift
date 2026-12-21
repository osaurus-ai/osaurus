//
//  TrexAuxiliaryBackendsTests.swift
//  OsaurusCoreTests
//
//  Exhaustive unit & contract tests for TREX auxiliary backends:
//    1. `TrexAuxiliaryRegistration.registerIfAvailable()` populating all 4 slots
//    2. `TrexImageVideoBackend.inspect(directory:)` on synthetic FLUX 3,
//       Ideogram 4.6, Qwen-Image 2.1 Turbo, SeedVR2, Wan 2.1, and MiniMax-H3
//       Turbo bundles (zero GPU weight loading) + request mapping contracts
//    3. `TrexPrivacyNERBackend` Rampart `unkFraction < 0.5` & 17->7 mapping,
//       AIguard 21->8 mapping & CJK windowing, and OpenAI PrivacyFilter
//       synthetic token logits -> `BIOESDecoder` (+ `viterbi_calibration.json`)
//    4. `TrexEmbeddingBackend` pooling mapping, `@TaskLocal EmbeddingRole.current`
//       prefix formatting, and 16-text chunk boundary splitting
//    5. `TrexDecisionBackend` request/box JSON envelopes & missing vision weight
//       error handling
//

import Foundation
import MLXLMCommon
import Testing

@testable import OsaurusCore

#if canImport(TrexLM)
import TrexLM
#endif

@Suite("TREX Auxiliary Backends", .serialized)
struct TrexAuxiliaryBackendsTests {

    // MARK: - Helpers

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-trex-aux-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeJSON(_ url: URL, _ object: Any) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try data.write(to: url)
    }

    private func writeSafetensors(_ url: URL, tensors: [(String, String, [Int], Data)]) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var header: [String: Any] = [:]
        var payload = Data()
        for (name, dtype, shape, bytes) in tensors {
            let start = payload.count
            payload.append(bytes)
            let end = payload.count
            header[name] = ["dtype": dtype, "shape": shape, "data_offsets": [start, end]]
        }
        let headerData = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        var file = Data(capacity: 8 + headerData.count + payload.count)
        var headerLen = UInt64(headerData.count).littleEndian
        withUnsafeBytes(of: &headerLen) { file.append(contentsOf: $0) }
        file.append(headerData)
        file.append(payload)
        try file.write(to: url)
    }

    // MARK: - 1. Registration

    @Test func auxiliaryRegistrationPopulatesAllFourSlotsWhenTrexLinked() async {
        await TrexBackendRegistryTestLock.shared.withLock {
            let prevEmbedding = LocalRuntimeBackends.trexEmbedding
            let prevDecision = LocalRuntimeBackends.trexDecision
            let prevPrivacy = LocalRuntimeBackends.trexPrivacyNER
            let prevImageVideo = LocalRuntimeBackends.trexImageVideo
            defer {
                LocalRuntimeBackends.registerTrexEmbedding(prevEmbedding)
                LocalRuntimeBackends.registerTrexDecision(prevDecision)
                LocalRuntimeBackends.registerTrexPrivacyNER(prevPrivacy)
                LocalRuntimeBackends.registerTrexImageVideo(prevImageVideo)
            }

            TrexAuxiliaryRegistration.unregisterAll()
            #expect(LocalRuntimeBackends.trexEmbedding == nil)
            #expect(LocalRuntimeBackends.trexDecision == nil)
            #expect(LocalRuntimeBackends.trexPrivacyNER == nil)
            #expect(LocalRuntimeBackends.trexImageVideo == nil)

            TrexAuxiliaryRegistration.registerIfAvailable()

            #if canImport(TrexLM)
                #expect(LocalRuntimeBackends.trexEmbedding != nil)
                #expect(LocalRuntimeBackends.trexDecision != nil)
                #expect(LocalRuntimeBackends.trexPrivacyNER != nil)
                #expect(LocalRuntimeBackends.trexImageVideo != nil)
                #expect(LocalRuntimeBackends.trexEmbedding?.engine == .trex)
                #expect(LocalRuntimeBackends.trexDecision?.engine == .trex)
                #expect(LocalRuntimeBackends.trexPrivacyNER?.engine == .trex)
                #expect(LocalRuntimeBackends.trexImageVideo?.engine == .trex)
                #expect(LocalRuntimeBackends.isTrexAvailable(for: .embedding))
                #expect(LocalRuntimeBackends.isTrexAvailable(for: .decision))
                #expect(LocalRuntimeBackends.isTrexAvailable(for: .privacyNER))
                #expect(LocalRuntimeBackends.isTrexAvailable(for: .imageVideo))
            #else
                #expect(LocalRuntimeBackends.trexEmbedding == nil)
                #expect(LocalRuntimeBackends.trexDecision == nil)
                #expect(LocalRuntimeBackends.trexPrivacyNER == nil)
                #expect(LocalRuntimeBackends.trexImageVideo == nil)
            #endif
        }
    }

    #if canImport(TrexLM)

    // MARK: - 2. Image & Video Inspection + Request Mapping

    @Test func inspectSyntheticFlux3Ideogram46Qwen21TurboSeedVR2Wan21MiniMaxH3Turbo() async throws {
        let root = try makeTempDir("media-root")
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = TrexImageVideoBackend(
            metalGate: MetalGate.makeForTesting(),
            modelsRootProvider: { root }
        )

        // 1. FLUX 3 Klein
        let flux3Dir = root.appendingPathComponent("flux3-klein-4bit", isDirectory: true)
        try writeJSON(flux3Dir.appendingPathComponent("model_index.json"), [
            "osaurus_image": [
                "family": "flux3-image-klein",
                "quantization_bits": 4,
                "defaults": ["steps": 12, "width": 1024, "height": 1024],
            ]
        ])
        try writeSafetensors(flux3Dir.appendingPathComponent("transformer/model.safetensors"), tensors: [
            ("txt_mode_blocks.0.attn.to_q.weight", "BF16", [4, 4], Data(repeating: 0, count: 32)),
            ("target_timestep_embedder.linear_1.weight", "BF16", [4, 4], Data(repeating: 0, count: 32)),
        ])
        let flux3Detailed = try await backend.inspectDetailed(directory: flux3Dir)
        let flux3Bundle = try await backend.inspect(directory: flux3Dir)
        #expect(flux3Detailed.family == "flux3")
        #expect(flux3Detailed.kind == "imageGen")
        #expect(flux3Detailed.defaultSteps == 12)
        #expect(flux3Detailed.supportsLoRA == true)
        #expect(flux3Detailed.supportsTurbo == false)
        #expect(flux3Detailed.supportsAudio == false)
        #expect(flux3Detailed.totalWeightBytes > 0)
        #expect(flux3Detailed.estimatedPeakBytes > flux3Detailed.totalWeightBytes)
        #expect(flux3Bundle.supportsTextToImage == true)
        #expect(flux3Bundle.supportsImageEdit == true)
        #expect(flux3Bundle.info.quantizationBits == 4)

        // 2. Ideogram 4.6
        let ideo46Dir = root.appendingPathComponent("ideogram-4.6-fp8", isDirectory: true)
        try writeJSON(ideo46Dir.appendingPathComponent("model_index.json"), [
            "_class_name": "Ideogram46Pipeline",
            "osaurus_image": [
                "family": "ideogram-4.6",
                "defaults": ["steps": 14, "width": 1280, "height": 960],
                "limits": ["size_multiple": 16, "min_side": 256],
            ],
        ])
        try writeSafetensors(ideo46Dir.appendingPathComponent("transformer/model.safetensors"), tensors: [
            ("w", "F8_E4M3", [16], Data(repeating: 0, count: 16)),
        ])
        try writeSafetensors(ideo46Dir.appendingPathComponent("text_encoder/model.safetensors"), tensors: [
            ("w", "F8_E4M3", [16], Data(repeating: 0, count: 16)),
        ])
        let ideo46Detailed = try await backend.inspectDetailed(directory: ideo46Dir)
        #expect(ideo46Detailed.family == "ideogram_46")
        #expect(ideo46Detailed.kind == "imageGen")
        #expect(ideo46Detailed.defaultSteps == 14)
        #expect(ideo46Detailed.defaultWidth == 1280)
        #expect(ideo46Detailed.defaultHeight == 960)
        #expect(ideo46Detailed.supportsLoRA == true)
        #expect(ideo46Detailed.supportsTurbo == false)
        #expect(ideo46Detailed.supportsAudio == false)
        #expect(ideo46Detailed.estimatedPeakBytes > ideo46Detailed.totalWeightBytes)

        // 3. Qwen-Image 2.1 Turbo
        let qwen21Dir = root.appendingPathComponent("qwen-image-2.1-turbo", isDirectory: true)
        try writeJSON(qwen21Dir.appendingPathComponent("model_index.json"), [
            "osaurus_image": ["family": "qwen-image-2.1-turbo"],
            "sample_sigmas": [1.0, 0.87, 0.75, 0.62, 0.50, 0.37, 0.25, 0.12],
        ])
        try writeJSON(qwen21Dir.appendingPathComponent("text_encoder/config.json"), [
            "vision_config": ["depth": 27],
        ])
        try writeSafetensors(qwen21Dir.appendingPathComponent("transformer/model.safetensors"), tensors: [
            ("w", "BF16", [8], Data(repeating: 0, count: 16)),
        ])
        let qwen21Detailed = try await backend.inspectDetailed(directory: qwen21Dir)
        #expect(qwen21Detailed.family == "qwen_image_21")
        #expect(qwen21Detailed.kind == "imageGen")
        #expect(qwen21Detailed.defaultSteps == 8)
        #expect(qwen21Detailed.supportsLoRA == true)
        #expect(qwen21Detailed.supportsTurbo == true)
        #expect(qwen21Detailed.supportsAudio == false)
        #expect(qwen21Detailed.bundle.supportsImageEdit == true)
        #expect(qwen21Detailed.estimatedPeakBytes > qwen21Detailed.totalWeightBytes)

        // 4. SeedVR2 upscaler
        let seedvr2Dir = root.appendingPathComponent("seedvr2-upscale", isDirectory: true)
        let smallTensor: [(String, String, [Int], Data)] = [("w", "BF16", [4], Data(repeating: 0, count: 8))]
        try writeSafetensors(seedvr2Dir.appendingPathComponent("transformer.safetensors"), tensors: smallTensor)
        try writeSafetensors(seedvr2Dir.appendingPathComponent("vae.safetensors"), tensors: smallTensor)
        try writeSafetensors(seedvr2Dir.appendingPathComponent("pos_emb.safetensors"), tensors: smallTensor)
        let seedvr2Detailed = try await backend.inspectDetailed(directory: seedvr2Dir)
        #expect(seedvr2Detailed.family == "seedvr2")
        #expect(seedvr2Detailed.kind == "imageUpscale")
        #expect(seedvr2Detailed.defaultSteps == 1)
        #expect(seedvr2Detailed.supportsLoRA == false)
        #expect(seedvr2Detailed.supportsTurbo == false)
        #expect(seedvr2Detailed.supportsAudio == false)
        #expect(seedvr2Detailed.bundle.supportsUpscale == true)
        #expect(seedvr2Detailed.bundle.supportsTextToImage == false)
        #expect(seedvr2Detailed.estimatedPeakBytes > seedvr2Detailed.totalWeightBytes)

        // 5. Wan 2.1 T2V
        let wanDir = root.appendingPathComponent("wan-2.1-t2v", isDirectory: true)
        try writeJSON(wanDir.appendingPathComponent("model_index.json"), [
            "_class_name": "WanPipeline",
            "expand_timesteps": false,
        ])
        try writeJSON(wanDir.appendingPathComponent("transformer/config.json"), [
            "_class_name": "WanTransformer3DModel",
            "in_channels": 16,
            "out_channels": 16,
            "num_attention_heads": 40,
            "attention_head_dim": 128,
            "text_dim": 4096,
            "freq_dim": 256,
            "ffn_dim": 13824,
            "num_layers": 40,
            "patch_size": [1, 2, 2],
            "qk_norm": "rms_norm_across_heads",
        ])
        try writeSafetensors(wanDir.appendingPathComponent("transformer/model.safetensors"), tensors: smallTensor)
        let wanDetailed = try await backend.inspectDetailed(directory: wanDir)
        #expect(wanDetailed.family == "wan")
        #expect(wanDetailed.kind == "videoGen")
        #expect(wanDetailed.defaultSteps == 50)
        #expect(wanDetailed.supportsLoRA == true)
        #expect(wanDetailed.supportsTurbo == true)
        #expect(wanDetailed.supportsAudio == false)
        #expect(wanDetailed.bundle.supportsTextToVideo == true)
        #expect(wanDetailed.bundle.supportsImageToVideo == false)
        #expect(wanDetailed.estimatedPeakBytes > wanDetailed.totalWeightBytes)

        // 6. MiniMax-H3 Turbo (joint audio/video)
        let minimaxDir = root.appendingPathComponent("minimax-h3-turbo", isDirectory: true)
        try writeJSON(minimaxDir.appendingPathComponent("model_index.json"), [
            "_class_name": "MiniMaxH3Pipeline",
            "is_turbo": true,
        ])
        try writeJSON(minimaxDir.appendingPathComponent("scheduler/scheduler_config.json"), [
            "num_train_timesteps": 1000,
            "flow_shift": 12.0,
            "is_turbo": true,
            "default_steps": 8,
        ])
        try writeJSON(minimaxDir.appendingPathComponent("audio_vae/config.json"), [
            "sample_rate": 32000,
        ])
        try writeJSON(minimaxDir.appendingPathComponent("hf_quant_config.json"), [
            "quantization": ["quant_algo": "FP8"],
        ])
        try writeSafetensors(minimaxDir.appendingPathComponent("transformer/model.safetensors"), tensors: [
            ("w", "F8_E4M3", [8], Data(repeating: 0, count: 8)),
        ])
        let minimaxDetailed = try await backend.inspectDetailed(directory: minimaxDir)
        #expect(minimaxDetailed.family == "minimax_h3")
        #expect(minimaxDetailed.kind == "videoGen")
        #expect(minimaxDetailed.defaultSteps == 8)
        #expect(minimaxDetailed.supportsLoRA == true)
        #expect(minimaxDetailed.supportsTurbo == true)
        #expect(minimaxDetailed.defaultTurbo == true)
        #expect(minimaxDetailed.supportsAudio == true)
        #expect(minimaxDetailed.audioSampleRate == 32000)
        #expect(minimaxDetailed.supportsI2V == true)
        #expect(minimaxDetailed.supportsRefImages == true)
        #expect(minimaxDetailed.estimatedPeakBytes > minimaxDetailed.totalWeightBytes)

        // `serves(model:)` discovers all 6 installed bundles without GPU weight loading
        for name in [
            "flux3-klein-4bit", "ideogram-4.6-fp8", "qwen-image-2.1-turbo",
            "seedvr2-upscale", "wan-2.1-t2v", "minimax-h3-turbo",
        ] {
            #expect(await backend.serves(model: name) == true, "Expected serves(\(name)) == true")
        }
        #expect(await backend.serves(model: "nonexistent-bundle") == false)

        // Unknown empty directory throws cleanly
        let emptyDir = try makeTempDir("empty-media")
        defer { try? FileManager.default.removeItem(at: emptyDir) }
        await #expect(throws: (any Error).self) {
            _ = try await backend.inspect(directory: emptyDir)
        }

        // Request mapping contracts (image generate / edit / upscale / video)
        let loraURL = URL(fileURLWithPath: "/tmp/style.safetensors")
        let genParams = ImageGenerationParameters(
            model: "flux3-klein-4bit",
            prompt: "a red fox in snow",
            negativePrompt: "blurry",
            width: 1024,
            height: 768,
            steps: 12,
            guidance: 3.5,
            seed: 42,
            numImages: 2,
            adapters: [ImageAdapterParameters(url: loraURL, scale: 0.75, target: .transformer)]
        )
        let genReq = TrexImageVideoBackend.mapImageGenerateRequest(genParams, info: flux3Detailed.bundle.info)
        #expect(genReq.prompt == "a red fox in snow")
        #expect(genReq.width == 1024)
        #expect(genReq.height == 768)
        #expect(genReq.n == 2)
        #expect(genReq.loras == [TrexLoraAdapter(path: "/tmp/style.safetensors", scale: 0.75, target: "transformer")])

        let pngStub = Data([0x89, 0x50, 0x4E, 0x47])
        let editParams = ImageEditParameters(
            model: "qwen-image-2.1-turbo",
            prompt: "make the sky sunset",
            sourceImages: [pngStub],
            maskImage: pngStub,
            strength: 0.85,
            steps: 8,
            adapters: [ImageAdapterParameters(url: loraURL, scale: 0.5, target: .both)]
        )
        let editReq = TrexImageVideoBackend.mapImageEditRequest(editParams, info: qwen21Detailed.bundle.info)
        #expect(editReq.sourceImages == [pngStub])
        #expect(editReq.maskPng == pngStub)
        #expect(editReq.strength == 0.85)
        #expect(editReq.loras.first?.target == "both")

        let upReq = TrexImageVideoBackend.mapImageUpscaleRequest(
            ImageUpscaleParameters(model: "seedvr2-upscale", sourceImage: pngStub, scale: 4, steps: 1, seed: 9)
        )
        #expect(upReq.scale == 4)
        #expect(upReq.sourceImages == [pngStub])
        #expect(upReq.seed == 9)

        let minimaxVideoReq = try TrexImageVideoBackend.mapVideoRequest(
            MediaVideoGenerationRequest(
                target: MediaModelTarget(backend: .local, modelID: "minimax-h3-turbo"),
                prompt: "ocean waves with crashing surf",
                sourceImage: pngStub,
                referenceImages: [MediaSourceImage(data: pngStub, mimeType: "image/png")],
                duration: "2s",
                audio: true,
                turbo: true,
                fps: 24,
                steps: 8,
                seed: 77
            ),
            inspection: minimaxDetailed
        )
        #expect(minimaxVideoReq.turbo == true)
        #expect(minimaxVideoReq.firstImagePng == pngStub)
        #expect(minimaxVideoReq.refImagesPng == [pngStub])
        #expect(minimaxVideoReq.numFrames == 48)
        #expect(minimaxVideoReq.steps == 8)

        // Audio requested on audio-less Wan 2.1 bundle fails closed.
        #expect(throws: MediaGenerationError.self) {
            _ = try TrexImageVideoBackend.mapVideoRequest(
                MediaVideoGenerationRequest(
                    target: MediaModelTarget(backend: .local, modelID: "wan-2.1-t2v"),
                    prompt: "waves",
                    duration: "3.0625s",
                    audio: true
                ),
                inspection: wanDetailed
            )
        }
    }

    // MARK: - 3. Privacy NER (Rampart, AIguard, OpenAI PrivacyFilter)

    @Test func rampartUnkFractionFilteringAnd17To7Mapping() {
        // Verify all 17 Rampart fine-grained types map onto Osaurus's 7 covered categories.
        let rampartExpected: [String: EntityCategory] = [
            "GIVEN_NAME": .person,
            "SURNAME": .person,
            "EMAIL": .email,
            "PHONE": .phone,
            "URL": .url,
            "BUILDING_NUMBER": .address,
            "STREET_NAME": .address,
            "SECONDARY_ADDRESS": .address,
            "CITY": .address,
            "STATE": .address,
            "ZIP_CODE": .address,
            "BANK_ACCOUNT": .accountNumber,
            "ROUTING_NUMBER": .accountNumber,
            "TAX_ID": .secret,
            "GOVERNMENT_ID": .secret,
            "PASSPORT": .secret,
            "DRIVERS_LICENSE": .secret,
        ]
        #expect(rampartExpected.count == 17)
        let coveredCategories = Set(rampartExpected.values)
        #expect(coveredCategories.count == 7)
        #expect(!coveredCategories.contains(.date))
        for (raw, expected) in rampartExpected {
            #expect(TrexPrivacyNERBackend.rampartCategory(for: raw) == expected)
        }
        #expect(TrexPrivacyNERBackend.rampartCategory(for: "UNKNOWN_LABEL") == nil)

        // Verify `unkFraction < 0.5` filtering, coalescing (GIVEN_NAME + SURNAME), and fragment drop.
        let text = "Contact Alice Smith or 张三 at alice@example.com."
        func span(_ type: String, substring: String, unk: Float) -> TrexEntitySpan {
            let range = text.range(of: substring)!
            let bStart = UInt64(text.utf8.distance(from: text.startIndex, to: range.lowerBound))
            let bEnd = UInt64(text.utf8.distance(from: text.startIndex, to: range.upperBound))
            let uStart = UInt64(text.utf16.distance(from: text.startIndex, to: range.lowerBound))
            let uEnd = UInt64(text.utf16.distance(from: text.startIndex, to: range.upperBound))
            return TrexEntitySpan(
                entityType: type,
                text: substring,
                byteStart: bStart,
                byteEnd: bEnd,
                utf16Start: uStart,
                utf16End: uEnd,
                score: 0.95,
                minScore: 0.9,
                unkFraction: unk
            )
        }

        let inputSpans: [TrexEntitySpan] = [
            span("GIVEN_NAME", substring: "Alice", unk: 0.0),
            span("SURNAME", substring: "Smith", unk: 0.25),
            // Exactly 0.5 and > 0.5 must be rejected (unreadable CJK `[UNK]` tokens).
            span("GIVEN_NAME", substring: "张三", unk: 0.5),
            span("EMAIL", substring: "alice@example.com", unk: 0.49),
        ]
        let mapped = TrexPrivacyNERBackend.mapRampartEntitySpans(inputSpans, in: text)
        #expect(mapped.count == 2)
        // GIVEN_NAME + SURNAME coalesce into a single `.person` span covering "Alice Smith".
        let personRange = TrexPrivacyNERBackend.stringRange(for: mapped[0].characterRange, in: text)!
        #expect(mapped[0].category == .person)
        #expect(String(text[personRange]) == "Alice Smith")
        let emailRange = TrexPrivacyNERBackend.stringRange(for: mapped[1].characterRange, in: text)!
        #expect(mapped[1].category == .email)
        #expect(String(text[emailRange]) == "alice@example.com")

        // Verify 1,500-char line-aligned windowing preserves full text.
        let line = String(repeating: "a", count: 400) + "\n"
        let longText = String(repeating: line, count: 6)
        let windows = TrexPrivacyNERBackend.rampartWindows(of: longText)
        #expect(windows.count == 2)
        #expect(windows.map { String($0.text) }.joined() == longText)
    }

    @Test func aiguard21To8MappingAndCJKWindowing() {
        let aiguardTypes: [String: EntityCategory] = [
            "name": .person,
            "address": .address,
            "mobile": .phone,
            "email": .email,
            "birth_date": .date,
            "bank_card": .accountNumber,
            "credit_card": .accountNumber,
            "insurance_policy": .accountNumber,
            "taobao_order": .accountNumber,
            "jd_order": .accountNumber,
            "pdd_order": .accountNumber,
            "ems_tracking": .accountNumber,
            "sf_tracking": .accountNumber,
            "yto_tracking": .accountNumber,
            "plate_number": .accountNumber,
            "id_card": .secret,
            "passport": .secret,
            "hkmtp_pass": .secret,
            "social_security": .secret,
            "drivers_license": .secret,
            "bank_password": .secret,
        ]
        #expect(aiguardTypes.count == 21)
        for (raw, expected) in aiguardTypes {
            #expect(TrexPrivacyNERBackend.aiguardCategory(for: raw) == expected)
        }
        // Plus `"url"` -> `.url` completing all 8 Osaurus EntityCategory cases.
        #expect(TrexPrivacyNERBackend.aiguardCategory(for: "url") == .url)
        let allMapped = Set(aiguardTypes.values).union([TrexPrivacyNERBackend.aiguardCategory(for: "url")!])
        #expect(allMapped.count == 8)
        #expect(TrexPrivacyNERBackend.aiguardCategory(for: "not_a_type") == nil)

        // Multi-byte CJK UTF-8 span mapping + single-char rejection.
        let text = "我叫张三，电话13800138000，住在北京市朝阳区。"
        let nameRange = text.range(of: "张三")!
        let phoneRange = text.range(of: "13800138000")!
        let oneCharRange = text.range(of: "北")!
        func makeSpan(_ type: String, _ range: Range<String.Index>) -> TrexEntitySpan {
            TrexEntitySpan(
                entityType: type,
                text: String(text[range]),
                byteStart: UInt64(text.utf8.distance(from: text.startIndex, to: range.lowerBound)),
                byteEnd: UInt64(text.utf8.distance(from: text.startIndex, to: range.upperBound)),
                utf16Start: UInt64(text.utf16.distance(from: text.startIndex, to: range.lowerBound)),
                utf16End: UInt64(text.utf16.distance(from: text.startIndex, to: range.upperBound)),
                score: 0.99,
                minScore: 0.95,
                unkFraction: 0
            )
        }
        let spans = TrexPrivacyNERBackend.mapAIguardEntitySpans(
            [
                makeSpan("name", nameRange),
                makeSpan("mobile", phoneRange),
                makeSpan("address", oneCharRange),  // 1-char fragment must drop
            ],
            in: text
        )
        #expect(spans.count == 2)
        #expect(spans[0].category == .person)
        #expect(String(text[TrexPrivacyNERBackend.stringRange(for: spans[0].characterRange, in: text)!]) == "张三")
        #expect(spans[1].category == .phone)
        #expect(String(text[TrexPrivacyNERBackend.stringRange(for: spans[1].characterRange, in: text)!]) == "13800138000")

        // 800-char sentence-aligned CJK windowing.
        let sentence = "今天天气很好，我去超市买了苹果、香蕉和牛奶，顺便在公园散步了一个小时。"
        let paragraph = String(repeating: sentence, count: 40)
        let windows = TrexPrivacyNERBackend.aiguardWindows(of: paragraph, cap: 800)
        #expect(windows.count > 1)
        #expect(windows.map { String($0.text) }.joined() == paragraph)
        for window in windows.dropLast() {
            #expect(window.text.hasSuffix("。"))
        }
    }

    @Test func openAIPrivacyFilterLogitsFeedIntoBIOESDecoderAndViterbiCalibration() throws {
        // Labels matching OpenAI PrivacyFilter's BIOES schema (O + B/I/E/S for person & email).
        let id2label: [Int: String] = [
            0: "O",
            1: "B-private_person",
            2: "I-private_person",
            3: "E-private_person",
            4: "S-private_person",
            5: "S-private_email",
        ]
        let labelTable = try BIOESLabelTable(idToLabel: id2label)
        var biases = ViterbiBiases()
        biases.backgroundStay = 0.1
        biases.insideToEnd = 0.2
        let transitions = BIOESDecoder.validityMask(labels: labelTable, biases: biases)

        let text = "Hello Alice Smith, email alice@example.com!"
        let pieces: [(substring: String, hotLabelId: Int)] = [
            ("Hello ", 0),
            ("Alice ", 1),  // B-private_person
            ("Smith", 3),   // E-private_person
            (", email ", 0),
            ("alice@example.com", 5),  // S-private_email
            ("!", 0),
        ]

        var cursor = text.startIndex
        var tokens: [TrexTokenClassification] = []
        for (idx, piece) in pieces.enumerated() {
            let end = text.index(cursor, offsetBy: piece.substring.count)
            let bStart = UInt64(text.utf8.distance(from: text.startIndex, to: cursor))
            let bEnd = UInt64(text.utf8.distance(from: text.startIndex, to: end))
            let uStart = UInt64(text.utf16.distance(from: text.startIndex, to: cursor))
            let uEnd = UInt64(text.utf16.distance(from: text.startIndex, to: end))
            var logits = [Float](repeating: -6.0, count: labelTable.count)
            logits[piece.hotLabelId] = 8.0
            var probs = [Float](repeating: 0.01, count: labelTable.count)
            probs[piece.hotLabelId] = 0.95
            tokens.append(
                TrexTokenClassification(
                    tokenId: UInt32(idx + 10),
                    tokenIndex: UInt64(idx),
                    labelId: UInt64(piece.hotLabelId),
                    label: id2label[piece.hotLabelId]!,
                    score: 0.95,
                    probabilities: probs,
                    logits: logits,
                    byteStart: bStart,
                    byteEnd: bEnd,
                    utf16Start: uStart,
                    utf16End: uEnd
                )
            )
            cursor = end
        }

        let entities = TrexPrivacyNERBackend.decodeOpenAIPrivacyTokens(
            tokens,
            text: text,
            labels: labelTable,
            transitions: transitions
        )
        #expect(entities.count == 2)
        #expect(entities[0].type == .person)
        #expect(entities[0].text == "Alice Smith")
        #expect(entities[1].type == .email)
        #expect(entities[1].text == "alice@example.com")

        // Verify constrained Viterbi rejects impossible O -> E-private_person jump.
        var badLogits = [Float](repeating: -5.0, count: labelTable.count)
        badLogits[3] = 5.0  // E-private_person with no preceding B-
        let invalidSeq = [
            TrexTokenClassification(
                tokenId: 1, tokenIndex: 0, labelId: 3, label: "E-private_person",
                score: 0.9, probabilities: [0, 0, 0, 1, 0, 0], logits: badLogits,
                byteStart: 0, byteEnd: 5, utf16Start: 0, utf16End: 5
            )
        ]
        let decodedInvalid = TrexPrivacyNERBackend.decodeOpenAIPrivacyTokens(
            invalidSeq,
            text: "Smith",
            labels: labelTable,
            transitions: transitions
        )
        #expect(decodedInvalid.isEmpty)
    }

    // MARK: - 4. Embeddings (Pooling, Role Prefix, Chunking, Model2Vec detection)

    @Test func embeddingPoolingMappingRolePrefixesAnd16TextChunking() throws {
        // Pooling mapping
        #expect(TrexEmbeddingBackend.mapPooling(.firstToken) == .cls)
        #expect(TrexEmbeddingBackend.mapPooling(.mean) == .mean)
        #expect(TrexEmbeddingBackend.mapPooling(.max) == .max)
        #expect(TrexEmbeddingBackend.mapPooling(.lastToken) == .lastToken)

        // Role prefix formatting
        let texts = ["first doc", "second doc"]
        #expect(
            TrexEmbeddingBackend.formatInputs(texts, role: .query, queryPrefix: "query: ", documentPrefix: "passage: ")
                == ["query: first doc", "query: second doc"]
        )
        #expect(
            TrexEmbeddingBackend.formatInputs(texts, role: .document, queryPrefix: "query: ", documentPrefix: "passage: ")
                == ["passage: first doc", "passage: second doc"]
        )
        #expect(
            TrexEmbeddingBackend.formatInputs(texts, role: .raw, queryPrefix: "query: ", documentPrefix: "passage: ")
                == texts
        )

        // Bundle `config_sentence_transformers.json` prefix lookup + Model2Vec detection
        let stDir = try makeTempDir("st-embed")
        defer { try? FileManager.default.removeItem(at: stDir) }
        try writeJSON(stDir.appendingPathComponent("config.json"), [
            "model_type": "modernbert",
            "hidden_size": 768,
        ])
        try writeJSON(stDir.appendingPathComponent("config_sentence_transformers.json"), [
            "prompts": [
                "search_query": "search_query: ",
                "search_document": "search_document: ",
            ]
        ])
        let prefixes = TrexEmbeddingBackend.prefixes(for: "custom/modernbert", directory: stDir)
        #expect(prefixes.query == "search_query: ")
        #expect(prefixes.document == "search_document: ")
        #expect(TrexEmbeddingBackend.isModel2Vec(directory: stDir) == false)

        let m2vDir = try makeTempDir("m2v-embed")
        defer { try? FileManager.default.removeItem(at: m2vDir) }
        try writeJSON(m2vDir.appendingPathComponent("config.json"), [
            "model_type": "model2vec",
            "hidden_dim": 128,
        ])
        #expect(TrexEmbeddingBackend.isModel2Vec(directory: m2vDir) == true)

        // TaskLocal EmbeddingRole.current binding
        EmbeddingRole.$current.withValue(.query) {
            let formatted = TrexEmbeddingBackend.formatInputs(
                ["what is TREX?"],
                role: EmbeddingRole.current,
                queryPrefix: prefixes.query,
                documentPrefix: prefixes.document
            )
            #expect(formatted == ["search_query: what is TREX?"])
        }

        // 16-text chunk boundary splitting
        #expect(TrexEmbeddingBackend.chunkRanges(count: 0) == [])
        #expect(TrexEmbeddingBackend.chunkRanges(count: 1) == [0 ..< 1])
        #expect(TrexEmbeddingBackend.chunkRanges(count: 16) == [0 ..< 16])
        #expect(TrexEmbeddingBackend.chunkRanges(count: 17) == [0 ..< 16, 16 ..< 17])
        #expect(TrexEmbeddingBackend.chunkRanges(count: 35) == [0 ..< 16, 16 ..< 32, 32 ..< 35])
    }

    // MARK: - 5. Decision Request / Box JSON Envelopes & Missing Vision Error Handling

    @Test func decisionEnvelopesAndMissingVisionWeightsHandling() throws {
        // Request JSON wrapping
        let question: OsaurusCore.JSONValue = .object([
            "type": .string("choice"),
            "instructions": .string("Pick one"),
            "criteria": .array([.string("a"), .string("b")]),
        ])
        let wrapped = try TrexDecisionBackend.wrapSingleQuestionJSON(question, key: "q1")
        let decodedWrapped = try JSONDecoder().decode(OsaurusCore.JSONValue.self, from: Data(wrapped.utf8))
        #expect(decodedWrapped == .object(["q1": question]))

        // Rejects non-object question
        #expect(throws: TrexDecisionError.self) {
            _ = try TrexDecisionBackend.wrapSingleQuestionJSON(.string("not-an-object"))
        }

        // Parse standard decision response JSON
        let decisionWire = """
        {
          "answers": {
            "q1": {
              "type": "choice",
              "choice": "a",
              "confidence": 0.94
            }
          },
          "usage": {
            "input_tokens": 128,
            "state_tokens": 64,
            "output_tokens": 0
          }
        }
        """
        let parsed = try TrexDecisionBackend.parseDecisionResponse(
            decisionWire,
            questionKey: "q1",
            elapsedSeconds: 0.5
        )
        #expect(parsed.inputTokens == 128)
        #expect(parsed.stateTokens == 64)
        #expect(parsed.promptTokensPerSecond == 256.0)
        if case .object(let ans) = parsed.answer {
            #expect(ans["choice"] == .string("a"))
        } else {
            Issue.record("Expected object answer, got \(parsed.answer)")
        }

        // Parse bounding-box response JSON
        let boxWire = """
        {
          "type": "box",
          "box": { "top": 0.1, "bottom": 0.6, "left": 0.2, "right": 0.8 },
          "confidence": 0.88,
          "usage": { "input_tokens": 512, "output_tokens": 0 }
        }
        """
        let parsedBox = try TrexDecisionBackend.parseDecisionBoxResponse(boxWire, elapsedSeconds: 0.25)
        #expect(parsedBox.box["top"] == 0.1)
        #expect(parsedBox.box["bottom"] == 0.6)
        #expect(parsedBox.box["left"] == 0.2)
        #expect(parsedBox.box["right"] == 0.8)
        #expect(parsedBox.confidence == 0.88)
        #expect(parsedBox.inputTokens == 512)

        // Malformed / missing box object throws typed invalidResponse
        #expect(throws: TrexDecisionError.self) {
            _ = try TrexDecisionBackend.parseDecisionBoxResponse(#"{"type":"box","box":{}}"#, elapsedSeconds: 0.1)
        }

        // Missing vision weights error handling
        let textOnlyDir = try makeTempDir("decision-text-only")
        defer { try? FileManager.default.removeItem(at: textOnlyDir) }
        try writeJSON(textOnlyDir.appendingPathComponent("config.json"), [
            "model_type": "qwen3_5",
            "hidden_size": 16,
        ])
        #expect(TrexDecisionBackend.bundleDeclaresVision(at: textOnlyDir) == false)

        // Text-only query without media succeeds validation
        try TrexDecisionBackend.validateVisionRequirement(
            hasVision: false,
            imageCount: 0,
            videoCount: 0,
            isBox: false,
            directory: textOnlyDir
        )

        // Image attachment, video attachment, or box query without vision weights throws missingVisionWeights
        do {
            try TrexDecisionBackend.validateVisionRequirement(
                hasVision: false,
                imageCount: 1,
                videoCount: 0,
                isBox: false,
                directory: textOnlyDir
            )
            Issue.record("Expected missingVisionWeights for image input on text-only bundle")
        } catch let error as TrexDecisionError {
            guard case .missingVisionWeights = error else {
                Issue.record("Unexpected error variant: \(error)")
                return
            }
        }

        do {
            try TrexDecisionBackend.validateVisionRequirement(
                hasVision: false,
                imageCount: 0,
                videoCount: 1,
                isBox: false,
                directory: textOnlyDir
            )
            Issue.record("Expected missingVisionWeights for video input on text-only bundle")
        } catch let error as TrexDecisionError {
            guard case .missingVisionWeights = error else {
                Issue.record("Unexpected error variant: \(error)")
                return
            }
        }

        do {
            try TrexDecisionBackend.validateVisionRequirement(
                hasVision: false,
                imageCount: 0,
                videoCount: 0,
                isBox: true,
                directory: textOnlyDir
            )
            Issue.record("Expected missingVisionWeights for box query on text-only bundle")
        } catch let error as TrexDecisionError {
            guard case .missingVisionWeights = error else {
                Issue.record("Unexpected error variant: \(error)")
                return
            }
        }

        // Vision-enabled bundle passes all media/box checks
        let visionDir = try makeTempDir("decision-vision")
        defer { try? FileManager.default.removeItem(at: visionDir) }
        try writeJSON(visionDir.appendingPathComponent("config.json"), [
            "model_type": "qwen3_5",
            "vision_config": ["depth": 12],
        ])
        #expect(TrexDecisionBackend.bundleDeclaresVision(at: visionDir) == true)
        try TrexDecisionBackend.validateVisionRequirement(
            hasVision: true,
            imageCount: 1,
            videoCount: 1,
            isBox: true,
            directory: visionDir
        )
    }

    // MARK: - 6. F4 Fixes: Embeddings (nomic_bert, gemma3*, GGUF on TREX)

    @Test func embeddingDetectionAdmitsNomicBertGemma3AndGGUFWhenTrexIsActive() async throws {
        try await TrexBackendRegistryTestLock.shared.withLock {
            let prevSettings = LocalRuntimeBackendStore.shared.settings()
            let prevEmbedding = LocalRuntimeBackends.trexEmbedding
            let prevInspector = LocalRuntimeBackends.trexBundleInspector
            defer {
                LocalRuntimeBackendStore.shared.save(prevSettings)
                LocalRuntimeBackends.registerTrexEmbedding(prevEmbedding)
                LocalRuntimeBackends.registerTrexBundleInspector(prevInspector)
            }

            TrexRegistration.register()
            TrexAuxiliaryRegistration.registerIfAvailable()

            let nomicDir = try makeTempDir("embed-nomic")
            let gemmaTextDir = try makeTempDir("embed-gemma3-text")
            let gemmaDir = try makeTempDir("embed-gemma3")
            let gemmaNDir = try makeTempDir("embed-gemma3n")
            let ggufDir = try makeTempDir("embed-gguf")
            defer {
                for d in [nomicDir, gemmaTextDir, gemmaDir, gemmaNDir, ggufDir] {
                    try? FileManager.default.removeItem(at: d)
                }
            }

            for (dir, modelType) in [
                (nomicDir, "nomic_bert"),
                (gemmaTextDir, "gemma3_text"),
                (gemmaDir, "gemma3"),
                (gemmaNDir, "gemma3n"),
            ] {
                try writeJSON(dir.appendingPathComponent("config.json"), [
                    "model_type": modelType,
                    "hidden_size": 768,
                    "max_position_embeddings": 2048,
                ])
                try Data(repeating: 1, count: 64).write(to: dir.appendingPathComponent("model.safetensors"))
                try Data("{}".utf8).write(to: dir.appendingPathComponent("tokenizer.json"))
            }

            // Minimal valid GGUF v3 header with architecture + embedding_length (no config.json, no safetensors).
            try writeMinimalGGUF(
                to: ggufDir.appendingPathComponent("nomic-embed.gguf"),
                architecture: "nomic_bert",
                embeddingLength: 768,
                contextLength: 2048
            )

            // On vMLX, nomic_bert & gemma3* remain refused.
            var vmlxSettings = prevSettings
            vmlxSettings.defaultChoice = .vmlx
            vmlxSettings.modelOverrides = [:]
            LocalRuntimeBackendStore.shared.save(vmlxSettings)
            #expect(!EmbeddingDetection.runtimeSupport(at: nomicDir, modelId: "nomic-ai/nomic-embed-text-v1.5").isSupported)
            #expect(!EmbeddingDetection.runtimeSupport(at: gemmaTextDir, modelId: "google/embeddinggemma-300m").isSupported)
            #expect(!EmbeddingDetection.runtimeSupport(at: ggufDir, modelId: "custom/nomic-gguf").isSupported)

            // Per-model TREX override admits nomic_bert and gemma3* when modelId is supplied.
            var perModelSettings = vmlxSettings
            perModelSettings.modelOverrides["nomic-ai/nomic-embed-text-v1.5"] = .trex
            perModelSettings.modelOverrides["google/embeddinggemma-300m"] = .trex
            LocalRuntimeBackendStore.shared.save(perModelSettings)

            #expect(
                EmbeddingDetection.runtimeSupport(at: nomicDir, modelId: "nomic-ai/nomic-embed-text-v1.5")
                    == .transformer(modelType: "nomic_bert")
            )
            #expect(
                EmbeddingDetection.runtimeSupport(at: gemmaTextDir, modelId: "google/embeddinggemma-300m")
                    == .transformer(modelType: "gemma3_text")
            )
            let nomicProfile = try EmbeddingProfileResolver.profile(
                modelId: "nomic-ai/nomic-embed-text-v1.5",
                directory: nomicDir,
                catalogEntry: nil
            ).get()
            #expect(nomicProfile.modelType == "nomic_bert")
            #expect(nomicProfile.dimension == 768)

            // Global TREX admits gemma3, gemma3n, and GGUF embedders without config.json.
            var trexSettings = prevSettings
            trexSettings.defaultChoice = .trex
            trexSettings.modelOverrides = [:]
            LocalRuntimeBackendStore.shared.save(trexSettings)

            #expect(EmbeddingDetection.runtimeSupport(at: gemmaDir) == .transformer(modelType: "gemma3"))
            #expect(EmbeddingDetection.runtimeSupport(at: gemmaNDir) == .transformer(modelType: "gemma3n"))

            LocalRuntimeBackends.registerTrexBundleInspector(
                StubGGUFEmbeddingInspector(directory: ggufDir, modelType: "nomic_bert", contextLength: 2048)
            )
            #expect(
                EmbeddingDetection.runtimeSupport(at: ggufDir, modelId: "custom/nomic-gguf")
                    == .transformer(modelType: "nomic_bert")
            )
            let ggufProfile = try EmbeddingProfileResolver.resolve(
                settings: EmbeddingSettings(
                    selectedModelId: "custom/nomic-gguf",
                    selectedModelPath: ggufDir.path
                ),
                locate: { _ in nil }
            ).get()
            #expect(ggufProfile.backend == .transformer)
            #expect(ggufProfile.modelType == "nomic_bert")
            #expect(ggufProfile.dimension == 768)
            #expect(ggufProfile.maxSequenceLength == 2048)
            #expect(ggufProfile.weightBytes > 0)
        }
    }

    // MARK: - 7. F4 Fixes: PrivacyFilter Fail-Closed & Active-Engine isLoaded

    @Test func privacyFilterEngineFailsClosedOnTrexRampartAIguardAndTracksActiveEngineIsLoaded() async throws {
        try await OsaurusTestGlobals.withPathsLock {
            try await TrexBackendRegistryTestLock.shared.withLock {
            let prevSettings = LocalRuntimeBackendStore.shared.settings()
            let prevPrivacy = LocalRuntimeBackends.trexPrivacyNER
            let prevRoot = OsaurusPaths.overrideRoot
            let tempRoot = try makeTempDir("privacy-root")
            OsaurusPaths.overrideRoot = tempRoot
            await MainActor.run { PrivacyFilterEngine.shared.unload() }
            defer {
                OsaurusPaths.overrideRoot = prevRoot
                LocalRuntimeBackendStore.shared.save(prevSettings)
                LocalRuntimeBackends.registerTrexPrivacyNER(prevPrivacy)
                try? FileManager.default.removeItem(at: tempRoot)
            }

            // Create minimal on-disk required files for Rampart & AIguard bundles.
            let rampartDir = RampartModelManager.directoryURL()
            try FileManager.default.createDirectory(at: rampartDir, withIntermediateDirectories: true)
            for file in RampartModelManager.requiredFiles {
                try Data("{}".utf8).write(to: rampartDir.appendingPathComponent(file))
            }
            let aiguardDir = AIguardModelManager.directoryURL()
            try FileManager.default.createDirectory(at: aiguardDir, withIntermediateDirectories: true)
            for file in AIguardModelManager.requiredFiles {
                try Data("{}".utf8).write(to: aiguardDir.appendingPathComponent(file))
            }

            let mockBackend = MockTrexPrivacyNERBackend(failOnKinds: [.rampart, .aiguard])
            LocalRuntimeBackends.registerTrexPrivacyNER(mockBackend)
            var trexSettings = prevSettings
            trexSettings.defaultChoice = .trex
            trexSettings.modelOverrides = [:]
            LocalRuntimeBackendStore.shared.save(trexSettings)

            // Warm via managers must hit TREX (no vMLX GPU double-load).
            try await RampartModelManager.shared.loadIfNeeded()
            try await AIguardModelManager.shared.loadIfNeeded()
            let loadedKinds = await mockBackend.loadedKinds
            #expect(loadedKinds.contains(.rampart))
            #expect(loadedKinds.contains(.aiguard))

            // FAIL CLOSED: TREX errors on .rampart and .aiguard MUST throw detectionFailed (never []).
            let map = RedactionMap(conversationID: UUID())
            do {
                _ = try await PrivacyFilterEngine.shared.detect(
                    in: "Contact Alice Smith immediately.",
                    map: map,
                    skipCodeBlocks: false,
                    useModel: true,
                    backend: .rampart
                )
                Issue.record("Expected Rampart TREX error to fail closed with detectionFailed")
            } catch let error as PrivacyFilterEngineError {
                guard case .detectionFailed(let detail) = error else {
                    Issue.record("Expected detectionFailed, got \(error)")
                    return
                }
                #expect(detail.contains("simulated rampart failure"))
            }

            do {
                _ = try await PrivacyFilterEngine.shared.detect(
                    in: "联系人张三",
                    map: map,
                    skipCodeBlocks: false,
                    useModel: true,
                    backend: .aiguard
                )
                Issue.record("Expected AIguard TREX error to fail closed with detectionFailed")
            } catch let error as PrivacyFilterEngineError {
                guard case .detectionFailed(let detail) = error else {
                    Issue.record("Expected detectionFailed, got \(error)")
                    return
                }
                #expect(detail.contains("simulated aiguard failure"))
            }

            // Engine-switch tracking: load .openai on TREX -> isLoaded true on .trex.
            // Switching .privacyNER to .vmlx triggers cross-engine cleanup of the
            // inactive TREX backend via `LocalRuntimeBackendStore.didChangeNotification`.
            let openAIDir = try makeTempDir("openai-pf")
            defer { try? FileManager.default.removeItem(at: openAIDir) }
            try await PrivacyFilterEngine.shared.loadIfNeeded(bundle: openAIDir)
            let loadedOnTrex = await MainActor.run { PrivacyFilterEngine.shared.isLoaded }
            #expect(loadedOnTrex == true)

            var vmlxSettings = trexSettings
            vmlxSettings.defaultChoice = .vmlx
            LocalRuntimeBackendStore.shared.save(vmlxSettings)
            // Drive deterministic handler completion (observer runs in an async MainActor task).
            await PrivacyFilterEngine.shared.handleLocalRuntimeBackendSettingsChanged()
            await RampartModelManager.shared.handleLocalRuntimeBackendSettingsChanged()
            await AIguardModelManager.shared.handleLocalRuntimeBackendSettingsChanged()
            let loadedOnVmlx = await MainActor.run { PrivacyFilterEngine.shared.isLoaded }
            #expect(loadedOnVmlx == false)
            #expect(await mockBackend.loadedKinds.isEmpty)

            // Switching back to TREX starts clean until reloaded, and `unloadAndWait()`
            // drains every loaded kind on the TREX privacy backend cleanly.
            LocalRuntimeBackendStore.shared.save(trexSettings)
            try await PrivacyFilterEngine.shared.loadIfNeeded(bundle: openAIDir)
            try await RampartModelManager.shared.loadIfNeeded()
            try await AIguardModelManager.shared.loadIfNeeded()
            #expect(await mockBackend.loadedKinds == Set([.openAIPrivacyFilter, .rampart, .aiguard]))

            await PrivacyFilterEngine.shared.unloadAndWait()
            let afterUnload = await MainActor.run { PrivacyFilterEngine.shared.isLoaded }
            #expect(afterUnload == false)
            #expect(await mockBackend.loadedKinds.isEmpty)

            // Empty-token self-test must fail closed on non-empty input.
            #expect(throws: PrivacyFilterEngineError.self) {
                try TrexPrivacyNERBackend.validateOpenAITokens([], text: "Alice Smith", expectedLabelCount: 6)
            }
            }
        }
    }

    // MARK: - 8. F4 Fixes: Decision Single-Pass Batching & JANG Vision Config

    @Test func decisionSinglePassMultiQuestionBatchingAndJangVisionDetection() async throws {
        // JANG layout `decision/decision_config.json` vision detection.
        let jangVisionDir = try makeTempDir("decision-jang-vision")
        let jangBoxDir = try makeTempDir("decision-jang-box")
        let rootVisionDir = try makeTempDir("decision-root-vision")
        let jangTextOnlyDir = try makeTempDir("decision-jang-text")
        defer {
            for d in [jangVisionDir, jangBoxDir, rootVisionDir, jangTextOnlyDir] {
                try? FileManager.default.removeItem(at: d)
            }
        }

        try writeJSON(jangVisionDir.appendingPathComponent("decision/decision_config.json"), [
            "has_vision": true,
            "attention_mode": "prefix_bidir",
        ])
        try writeJSON(jangBoxDir.appendingPathComponent("decision/decision_config.json"), [
            "systemone": ["question_types": ["choice", "box"]],
        ])
        try writeJSON(rootVisionDir.appendingPathComponent("decision_config.json"), [
            "has_vision": true,
        ])
        try writeJSON(jangTextOnlyDir.appendingPathComponent("decision/decision_config.json"), [
            "has_vision": false,
            "systemone": ["question_types": ["choice", "score"]],
        ])

        #expect(TrexDecisionBackend.bundleDeclaresVision(at: jangVisionDir) == true)
        #expect(TrexDecisionBackend.bundleDeclaresVision(at: jangBoxDir) == true)
        #expect(TrexDecisionBackend.bundleDeclaresVision(at: rootVisionDir) == true)
        #expect(TrexDecisionBackend.bundleDeclaresVision(at: jangTextOnlyDir) == false)

        // Single-pass batching submits ALL valid questions (choice + score + box) in ONE call.
        let recorder = DecisionBatchCallRecorder()
        let questions: [TrexDecisionBackend.BatchQuestion] = [
            .init(
                key: "q_choice",
                type: "choice",
                isBox: false,
                boxInstructions: nil,
                rawQuestionJson: #"{"type":"choice","instructions":"Pick","criteria":["a","b"]}"#,
                preValidationError: nil
            ),
            .init(
                key: "q_score",
                type: "score",
                isBox: false,
                boxInstructions: nil,
                rawQuestionJson: #"{"type":"score","instructions":"Rate","criteria":["low","high"]}"#,
                preValidationError: nil
            ),
            .init(
                key: "q_box",
                type: "box",
                isBox: true,
                boxInstructions: "Find the cat",
                rawQuestionJson: #"{"type":"box","instructions":"Find the cat"}"#,
                preValidationError: nil
            ),
            .init(
                key: "q_pre_err",
                type: "choice",
                isBox: false,
                boxInstructions: nil,
                rawQuestionJson: #"{}"#,
                preValidationError: "missing criteria"
            ),
        ]

        let batchResponse = """
        {
          "answers": {
            "q_choice": {"type": "choice", "choice": "a", "confidence": 0.91},
            "q_score": {"type": "score", "score": 0.75},
            "q_box": {"type": "box", "box": {"top": 0.1, "bottom": 0.5, "left": 0.2, "right": 0.7}, "confidence": 0.89}
          },
          "usage": {
            "input_tokens": 180,
            "state_tokens": 100,
            "output_tokens": 0
          }
        }
        """

        let encoded = try await TrexDecisionBackend.runBatchExecution(
            directory: jangVisionDir,
            modelName: "d3-vision",
            stateJson: #"{"topic":"pets"}"#,
            questions: questions,
            hasVision: true,
            imageCount: 1,
            videoCount: 0,
            isPrefixBidirectional: true,
            decideBatch: { _, combinedJson in
                await recorder.recordBatch(combinedJson)
                return batchResponse
            },
            decideSingle: { _, _ in
                await recorder.recordSingle()
                Issue.record("decideSingle should not run when batched call succeeds")
                return "{}"
            },
            decideBox: { _, _ in
                await recorder.recordBox()
                Issue.record("decideBox should not run when batched call succeeds")
                return "{}"
            }
        )

        #expect(await recorder.batchCalls.count == 1)
        #expect(await recorder.singleCalls == 0)
        #expect(await recorder.boxCalls == 0)

        let combinedPayload = try #require(await recorder.batchCalls.first)
        let combinedObj = try JSONDecoder().decode(OsaurusCore.JSONValue.self, from: Data(combinedPayload.utf8))
        if case .object(let map) = combinedObj {
            #expect(Set(map.keys) == Set(["q_choice", "q_score", "q_box"]))
        } else {
            Issue.record("Expected combined JSON object")
        }

        let decoded = try JSONDecoder().decode(OsaurusCore.JSONValue.self, from: encoded)
        guard case .object(let root) = decoded,
            case .object(let answers)? = root["answers"],
            case .object(let usage)? = root["usage"]
        else {
            Issue.record("Malformed batch response")
            return
        }
        #expect(usage["input_tokens"] == .number(180))
        #expect(answers["q_choice"] != nil)
        #expect(answers["q_score"] != nil)
        #expect(answers["q_box"] != nil)
        if case .object(let preErr)? = answers["q_pre_err"] {
            #expect(preErr["error"] == .string("invalid_question"))
        } else {
            Issue.record("Expected pre-validation error entry for q_pre_err")
        }

        // Invalid-question error on batch falls back per-question to isolate the bad entry.
        let fallbackRecorder = DecisionBatchCallRecorder()
        let fallbackData = try await TrexDecisionBackend.runBatchExecution(
            directory: jangTextOnlyDir,
            modelName: "d3-text",
            stateJson: #"{}"#,
            questions: [
                .init(
                    key: "q_ok",
                    type: "choice",
                    isBox: false,
                    boxInstructions: nil,
                    rawQuestionJson: #"{"type":"choice","instructions":"Ok","criteria":["y","n"]}"#,
                    preValidationError: nil
                ),
                .init(
                    key: "q_bad",
                    type: "choice",
                    isBox: false,
                    boxInstructions: nil,
                    rawQuestionJson: #"{"type":"choice","instructions":"Bad","criteria":[]}"#,
                    preValidationError: nil
                ),
            ],
            hasVision: false,
            imageCount: 0,
            videoCount: 0,
            isPrefixBidirectional: true,
            decideBatch: { _, combined in
                await fallbackRecorder.recordBatch(combined)
                throw TrexError.InvalidArgument(
                    message: "empty criteria",
                    parameter: "questions.q_bad",
                    remedy: "provide at least two criteria"
                )
            },
            decideSingle: { _, wrapped in
                await fallbackRecorder.recordSingle()
                if wrapped.contains("q_bad") {
                    throw TrexError.InvalidArgument(
                        message: "empty criteria",
                        parameter: "questions.q_bad",
                        remedy: "provide at least two criteria"
                    )
                }
                return #"{"answers":{"q_ok":{"type":"choice","choice":"y"}},"usage":{"input_tokens":50,"state_tokens":20}}"#
            },
            decideBox: { _, _ in "{}" }
        )
        #expect(await fallbackRecorder.batchCalls.count == 1)
        #expect(await fallbackRecorder.singleCalls == 2)
        let fallbackRoot = try JSONDecoder().decode(OsaurusCore.JSONValue.self, from: fallbackData)
        if case .object(let obj) = fallbackRoot, case .object(let fbAnswers)? = obj["answers"] {
            if case .object(let okAns)? = fbAnswers["q_ok"] {
                #expect(okAns["choice"] == .string("y"))
            } else {
                Issue.record("Expected valid answer for q_ok after fallback")
            }
            if case .object(let badAns)? = fbAnswers["q_bad"] {
                #expect(badAns["error"] == .string("invalid_question"))
            } else {
                Issue.record("Expected invalid_question error for q_bad after fallback")
            }
        }
    }

    // MARK: - 9. F4 Fixes: Image & Video (MiniMax-H3 audio, base64 audio, I2V, dynamic durations, TREX-only image families)

    @Test func imageVideoMiniMaxH3AudioValidationSuppressionBase64I2VAndDynamicDurations() async throws {
        try await TrexBackendRegistryTestLock.shared.withLock {
            let prevSettings = LocalRuntimeBackendStore.shared.settings()
            let prevImageVideo = LocalRuntimeBackends.trexImageVideo
            defer {
                LocalRuntimeBackendStore.shared.save(prevSettings)
                LocalRuntimeBackends.registerTrexImageVideo(prevImageVideo)
            }

            TrexAuxiliaryRegistration.registerIfAvailable()

            let root = try makeTempDir("f4-media-root")
            defer { try? FileManager.default.removeItem(at: root) }

            // 1. MiniMax-H3 Turbo bundle (joint A/V + dual T2V/I2V + dynamic durations)
            let minimaxDir = root.appendingPathComponent("minimax-h3-turbo", isDirectory: true)
            try writeJSON(minimaxDir.appendingPathComponent("model_index.json"), [
                "_class_name": "MiniMaxH3Pipeline",
                "is_turbo": true,
            ])
            try writeJSON(minimaxDir.appendingPathComponent("scheduler/scheduler_config.json"), [
                "num_train_timesteps": 1000,
                "flow_shift": 12.0,
                "is_turbo": true,
                "default_steps": 8,
            ])
            try writeJSON(minimaxDir.appendingPathComponent("audio_vae/config.json"), [
                "sample_rate": 32000,
            ])
            try writeSafetensors(minimaxDir.appendingPathComponent("transformer/model.safetensors"), tensors: [
                ("w", "F8_E4M3", [8], Data(repeating: 0, count: 8)),
            ])

            // 2. SD3.5 image bundle (TREX-only family not registered in vMLXFlux)
            let sd35Dir = root.appendingPathComponent("sd3.5-large", isDirectory: true)
            try writeJSON(sd35Dir.appendingPathComponent("model_index.json"), [
                "_class_name": "StableDiffusion3Pipeline",
                "transformer": ["diffusers", "SD3Transformer2DModel"],
                "vae": ["diffusers", "AutoencoderKL"],
                "text_encoder": ["transformers", "CLIPTextModelWithProjection"],
            ])
            try writeJSON(sd35Dir.appendingPathComponent("transformer/config.json"), [
                "_class_name": "SD3Transformer2DModel",
                "in_channels": 16,
                "out_channels": 16,
                "num_layers": 38,
                "num_attention_heads": 38,
                "attention_head_dim": 64,
                "joint_attention_dim": 4096,
                "pooled_projection_dim": 2048,
                "caption_projection_dim": 2432,
                "patch_size": 2,
            ])
            try writeSafetensors(sd35Dir.appendingPathComponent("transformer/model.safetensors"), tensors: [
                ("w", "BF16", [4], Data(repeating: 0, count: 8)),
            ])

            // Verify pure-I2V vs dual T2V+I2V pipeline inference.
            #expect(
                TrexImageVideoBackend.inferSupportsTextToVideo(
                    family: "wan",
                    pipeline: "WanImageToVideoPipeline",
                    kind: "video_gen",
                    supportsI2V: true
                ) == false
            )
            #expect(
                TrexImageVideoBackend.inferSupportsTextToVideo(
                    family: "wan",
                    pipeline: "i2v",
                    kind: "video_gen",
                    supportsI2V: true
                ) == false
            )
            #expect(
                TrexImageVideoBackend.inferSupportsTextToVideo(
                    family: "wan",
                    pipeline: "ti2v",
                    kind: "video_gen",
                    supportsI2V: true
                ) == true
            )
            #expect(
                TrexImageVideoBackend.inferSupportsTextToVideo(
                    family: "minimax_h3",
                    pipeline: "MiniMaxH3Pipeline",
                    kind: "video_gen",
                    supportsI2V: true
                ) == true
            )

            // Verify dynamic duration generation (non-Wan does NOT hardcode Wan 2.1's 3.0625s/5.0625s).
            let minimaxInspection = try TrexImageVideoBackend.inspectDirectory(minimaxDir)
            let minimaxDurations = TrexImageVideoBackend.supportedDurations(for: minimaxInspection)
            #expect(!minimaxDurations.isEmpty)
            #expect(minimaxDurations != ["3.0625s", "5.0625s"])

            // Verify audio: false suppresses output WAV muxing while true/nil preserves it.
            let sampleWAV = LocalMediaCodecs.encodePCMToWAV(samples: [0.0, 0.25, -0.25, 0.0], sampleRate: 16000)
            #expect(TrexImageVideoBackend.effectiveOutputAudioWAV(requestedAudio: false, outputAudioWAV: sampleWAV) == nil)
            #expect(TrexImageVideoBackend.effectiveOutputAudioWAV(requestedAudio: true, outputAudioWAV: sampleWAV) == sampleWAV)
            #expect(TrexImageVideoBackend.effectiveOutputAudioWAV(requestedAudio: nil, outputAudioWAV: sampleWAV) == sampleWAV)

            // Verify base64 `data:audio/wav;base64,...` decoding in mapVideoRequest.
            let audioDataURL = "data:audio/wav;base64,\(sampleWAV.base64EncodedString())"
            let mappedWithAudio = try TrexImageVideoBackend.mapVideoRequest(
                MediaVideoGenerationRequest(
                    target: MediaModelTarget(backend: .local, modelID: "minimax-h3-turbo"),
                    prompt: "ocean waves",
                    referenceAudioURLs: [audioDataURL],
                    duration: "2s",
                    audio: true,
                    turbo: true,
                    fps: 24,
                    steps: 8
                ),
                inspection: minimaxInspection
            )
            #expect(mappedWithAudio.refAudioWav == sampleWAV)
            #expect(mappedWithAudio.turbo == true)

            // Malformed base64 audio data URL fails closed.
            #expect(throws: MediaGenerationError.self) {
                _ = try TrexImageVideoBackend.decodeReferenceAudio("data:text/plain;base64,aGVsbG8=")
            }

            // Per-model discovery works EVEN when global defaultChoice is `.automatic` (vMLX).
            var autoSettings = prevSettings
            autoSettings.defaultChoice = .automatic
            autoSettings.modelOverrides = [
                "minimax-h3-turbo": .trex,
                "sd3.5-large": .trex,
            ]
            LocalRuntimeBackendStore.shared.save(autoSettings)

            let service = ImageGenerationService()
            let discoveredModels = try await service.availableModels(in: root)
            #expect(discoveredModels.contains { $0.id == "sd3.5-large" && $0.ready })
            #expect(discoveredModels.contains { $0.id == "minimax-h3-turbo" && $0.ready })

            // availableVideoModels emits BOTH .textToVideo and .imageToVideo for dual MiniMax-H3
            // with dynamic durations and audio/turbo capabilities.
            let videoModels = try await service.availableVideoModels(in: root)
            let minimaxEntries = videoModels.filter { $0.target.modelID == "minimax-h3-turbo" }
            #expect(Set(minimaxEntries.map(\.kind)) == Set([.textToVideo, .imageToVideo]))
            for entry in minimaxEntries {
                #expect(entry.constraints.supportsAudio == true)
                #expect(entry.constraints.audioConfigurable == true)
                #expect(entry.constraints.supportsTurbo == true)
                #expect(entry.constraints.durations == minimaxDurations)
            }

            // MiniMax-H3 `audio: true` validates cleanly through ImageGenerationService.validateVideo.
            let validatedInfo = try await service.validateVideo(
                MediaVideoGenerationRequest(
                    target: MediaModelTarget(backend: .local, modelID: "minimax-h3-turbo"),
                    prompt: "rain on tin roof",
                    referenceAudioURLs: [audioDataURL],
                    duration: "2s",
                    audio: true,
                    turbo: true,
                    fps: 24,
                    steps: 8
                ),
                in: root
            )
            #expect(validatedInfo.id == "minimax-h3-turbo")
            #expect(validatedInfo.kind == "videoGen")

            // TREX-only image family (`sd3.5-large`) resolves cleanly in samplingCapabilities & generateHTTP.
            let sampling = try await service.samplingCapabilities(for: "sd3.5-large", in: root)
            #expect(!sampling.samplers.isEmpty || sampling.maxSourceImages >= 1)

            let stubMediaBackend = StubTrexImageVideoBackend()
            LocalRuntimeBackends.registerTrexImageVideo(stubMediaBackend)
            let dto = try JSONDecoder().decode(
                ImageGenerationRequestDTO.self,
                from: Data(#"{"model":"sd3.5-large","prompt":"alpine sunrise"}"#.utf8)
            )
            let prepared = await service.generateHTTP(
                dto,
                modelID: "sd3.5-large",
                jobID: "test-sd35-job",
                in: root
            )
            #expect(prepared.width != nil && prepared.height != nil)
            for try await _ in prepared.stream {}
            #expect(await stubMediaBackend.generatedModels == ["sd3.5-large"])
        }
    }

    // MARK: - 10. Wave 2B: Isolation, Auxiliary Memory Safety, Job Drain & Cross-Engine Cleanup

    @Test func computerUseChildSessionAndCalibrationAuxiliaryCacheIntent() async throws {
        let parentScope = SubagentScope(
            sessionId: "parent-chat-session-42",
            toolCallId: "tool-call-1",
            agentId: UUID()
        )
        let childA = ComputerUseKind.childSessionId(for: parentScope)
        let childB = ComputerUseKind.childSessionId(for: parentScope)
        #expect(childA.hasPrefix("computer-use-\(parentScope.agentId.uuidString)-"))
        #expect(childA != parentScope.sessionId)
        #expect(childB != parentScope.sessionId)
        #expect(childA != childB)

        // Verify `ComputerUseLoop.modelStep` threads `auxiliaryCacheIntent` accurately
        // (calibration probes pass `true`, regular loop steps default to `false`).
        let capture = CapturingResponsesEngine()
        _ = try await ComputerUseLoop.modelStep(
            engine: capture,
            modelId: "stub-vlm",
            sessionId: childA,
            messages: [ChatMessage(role: "user", content: "locate target")],
            enableThinking: nil,
            reasoningEffort: nil,
            auxiliaryCacheIntent: true
        )
        _ = try await ComputerUseLoop.modelStep(
            engine: capture,
            modelId: "stub-vlm",
            sessionId: childA,
            messages: [ChatMessage(role: "user", content: "click button")],
            enableThinking: nil,
            reasoningEffort: nil
        )
        let requests = await capture.requests
        #expect(requests.count == 2)
        #expect(requests[0].sessionID == childA)
        #expect(requests[0].context.auxiliaryCacheIntent == true)
        #expect(requests[1].sessionID == childA)
        #expect(requests[1].context.auxiliaryCacheIntent == false)
    }

    @Test func promptRunWorkerAndAgenticNodeExecutorCacheAndLoadIsolation() {
        let promptReq = PromptRunWorker.makeCompletionRequest(
            model: "local-llm",
            messages: [ChatMessage(role: "user", content: "Summarize release notes")]
        )
        #expect(promptReq.auxiliaryCacheIntent == true)
        #expect(promptReq.backgroundModelLoad == true)
        #expect(promptReq.samplingParametersAreImplicit == true)
        #expect(promptReq.session_id == nil)

        let runID = UUID()
        let wfSessionID = AgenticNodeExecutor.stepSessionID(runID: runID, nodeID: "research")
        #expect(wfSessionID == "workflow-\(runID.uuidString)-node-research")
        let stepReq = AgenticNodeExecutor.makeStepRequest(
            model: "local-llm",
            messages: [ChatMessage(role: "user", content: "Look up account")],
            tools: [],
            sessionID: wfSessionID
        )
        #expect(stepReq.auxiliaryCacheIntent == true)
        #expect(stepReq.session_id == wfSessionID)
        #expect(stepReq.isAgentRequest == true)
    }

    @Test func conversationResidencyHoldDetachesAcrossAuxiliaryAndSubagentBoundaries() async {
        let parentHold = ConversationResidencyHold()
        let probe = DetachedHoldSubagentKind()
        await ConversationResidencyHoldContext.$current.withValue(parentHold) {
            #expect(ConversationResidencyHoldContext.current?.id == parentHold.id)

            let insideHelper = await ConversationResidencyHoldContext.withDetachedHold {
                ConversationResidencyHoldContext.current
            }
            #expect(insideHelper == nil)
            #expect(ConversationResidencyHoldContext.current?.id == parentHold.id)

            _ = await SubagentSession.run(probe, tool: "detached_hold_probe")
            #expect(ConversationResidencyHoldContext.current?.id == parentHold.id)
        }
        let observed = await probe.observedHoldIDs
        #expect(observed.resolve == nil)
        #expect(observed.permission == nil)
        #expect(observed.run == nil)
        #expect(observed.ran == true)
    }

    @Test func auxiliaryMemorySafetyAdmissionForDecisionEmbeddingAndTrexVideo() async throws {
        try await TrexBackendRegistryTestLock.shared.withLock {
            let prevInspector = LocalRuntimeBackends.trexBundleInspector
            defer { LocalRuntimeBackends.registerTrexBundleInspector(prevInspector) }

            let host = MemoryStatus.snapshot()
            var tightSettings = VMLXServerRuntimeSettings()
            tightSettings.memorySafety.mode = .strict
            tightSettings.memorySafety.customPhysicalMemoryFraction = 0.00001

            var spaciousSettings = VMLXServerRuntimeSettings()
            spaciousSettings.memorySafety.mode = .performance

            // 1. DecisionService memory admission BEFORE TREX branch:
            //    Oversized bundle (reported via TrexBundleInspector) must be refused;
            //    small bundle must be admitted.
            let decisionDir = try makeTempDir("decision-mem-safety")
            defer { try? FileManager.default.removeItem(at: decisionDir) }
            try writeJSON(decisionDir.appendingPathComponent("config.json"), ["model_type": "qwen3_5"])
            try Data(repeating: 0, count: 64).write(to: decisionDir.appendingPathComponent("model.safetensors"))

            LocalRuntimeBackends.registerTrexBundleInspector(
                StubSizedDecisionInspector(directory: decisionDir, gpuResidentWeightBytes: 512 << 30)
            )
            do {
                _ = try DecisionService.admitMemory(
                    directory: decisionDir,
                    settings: tightSettings,
                    host: host,
                    isTrex: true
                )
                Issue.record("Expected DecisionService.admitMemory to refuse oversized TREX decision bundle")
            } catch let error as DecisionRuntimeError {
                #expect(error.localizedDescription.contains("Memory Safety"))
            }

            LocalRuntimeBackends.registerTrexBundleInspector(
                StubSizedDecisionInspector(directory: decisionDir, gpuResidentWeightBytes: 64 << 20)
            )
            let admittedDecision = try DecisionService.admitMemory(
                directory: decisionDir,
                settings: spaciousSettings,
                host: host,
                isTrex: true
            )
            #expect(admittedDecision.plan.blockingIssues.isEmpty)

            // 2. TrexEmbeddingBackend memory admission refuses transformer over budget, skips static model2vec.
            let transformerDir = try makeTempDir("embed-mem-transformer")
            let staticDir = try makeTempDir("embed-mem-m2v")
            defer {
                try? FileManager.default.removeItem(at: transformerDir)
                try? FileManager.default.removeItem(at: staticDir)
            }
            try writeJSON(transformerDir.appendingPathComponent("config.json"), [
                "model_type": "modernbert",
                "hidden_size": 768,
            ])
            try Data(repeating: 1, count: 1024).write(to: transformerDir.appendingPathComponent("model.safetensors"))

            try writeJSON(staticDir.appendingPathComponent("config.json"), [
                "model_type": "model2vec",
                "hidden_dim": 128,
            ])
            try Data(repeating: 1, count: 1024).write(to: staticDir.appendingPathComponent("model.safetensors"))

            do {
                try TrexEmbeddingBackend.admitMemory(
                    modelId: "custom/modernbert-embed",
                    directory: transformerDir,
                    settings: tightSettings,
                    host: host
                )
                Issue.record("Expected TrexEmbeddingBackend.admitMemory to refuse transformer embedder on tight budget")
            } catch let error as EmbeddingProfileError {
                guard case .memoryRefused(let id, _, _) = error else {
                    Issue.record("Expected memoryRefused, got \(error)")
                    return
                }
                #expect(id == "custom/modernbert-embed")
            }

            // Static model2vec / built-in potion-base-4M skips transformer memory gate.
            try TrexEmbeddingBackend.admitMemory(
                modelId: "minishlab/potion-base-4M",
                directory: staticDir,
                settings: tightSettings,
                host: host
            )
            // Normal budget admits transformer embedder.
            try TrexEmbeddingBackend.admitMemory(
                modelId: "custom/modernbert-embed",
                directory: transformerDir,
                settings: spaciousSettings,
                host: host
            )

            // 3. TrexImageVideoBackend.generateVideo enforces ImageGenerationService.admitMemory before load.
            let prevRuntimeDir = ServerRuntimeSettingsStore.overrideDirectory
            let runtimeDir = try makeTempDir("video-mem-settings")
            ServerRuntimeSettingsStore.overrideDirectory = runtimeDir
            defer {
                ServerRuntimeSettingsStore.overrideDirectory = prevRuntimeDir
                try? FileManager.default.removeItem(at: runtimeDir)
            }
            var impossibleVideoBudget = VMLXServerRuntimeSettings()
            impossibleVideoBudget.memorySafety.mode = .strict
            impossibleVideoBudget.memorySafety.customPhysicalMemoryFraction = 0.00001
            ServerRuntimeSettingsStore.save(impossibleVideoBudget)

            let videoRoot = try makeTempDir("video-mem-root")
            defer { try? FileManager.default.removeItem(at: videoRoot) }
            let wanDir = videoRoot.appendingPathComponent("wan-2.1-t2v", isDirectory: true)
            try writeJSON(wanDir.appendingPathComponent("model_index.json"), [
                "_class_name": "WanPipeline",
                "expand_timesteps": false,
            ])
            try writeJSON(wanDir.appendingPathComponent("transformer/config.json"), [
                "_class_name": "WanTransformer3DModel",
                "in_channels": 16,
                "out_channels": 16,
                "num_attention_heads": 40,
                "attention_head_dim": 128,
                "text_dim": 4096,
                "freq_dim": 256,
                "ffn_dim": 13824,
                "num_layers": 40,
                "patch_size": [1, 2, 2],
                "qk_norm": "rms_norm_across_heads",
            ])
            try writeSafetensors(wanDir.appendingPathComponent("transformer/model.safetensors"), tensors: [
                ("w", "BF16", [4], Data(repeating: 0, count: 8)),
            ])

            let videoBackend = TrexImageVideoBackend(
                metalGate: MetalGate.makeForTesting(),
                modelsRootProvider: { videoRoot }
            )
            do {
                _ = try await videoBackend.generateVideo(
                    MediaVideoGenerationRequest(
                        target: MediaModelTarget(backend: .local, modelID: "wan-2.1-t2v"),
                        prompt: "waves at sunset",
                        duration: "3.0625s"
                    ),
                    jobID: "video-mem-refusal-job",
                    interrupt: nil,
                    progress: { _ in }
                )
                Issue.record("Expected TrexImageVideoBackend.generateVideo to refuse load via admitMemory")
            } catch let error as ImageGenerationError {
                guard case .memoryAdmission = error else {
                    Issue.record("Expected memoryAdmission error, got \(error)")
                    return
                }
            }
        }
    }

    @Test func trexImageAndVideoJobsTrackProducerDrainAndCrossEngineCleanup() async throws {
        try await TrexBackendRegistryTestLock.shared.withLock {
            let prevSettings = LocalRuntimeBackendStore.shared.settings()
            let prevImageVideo = LocalRuntimeBackends.trexImageVideo
            let prevEmbedding = LocalRuntimeBackends.trexEmbedding
            defer {
                LocalRuntimeBackendStore.shared.save(prevSettings)
                LocalRuntimeBackends.registerTrexImageVideo(prevImageVideo)
                LocalRuntimeBackends.registerTrexEmbedding(prevEmbedding)
            }

            var trexSettings = prevSettings
            trexSettings.defaultChoice = .trex
            trexSettings.modelOverrides = [:]
            LocalRuntimeBackendStore.shared.save(trexSettings)

            // 1. TREX image job cancellation still waits for producer drain in `waitForJobDrain`.
            let controllable = ControllableTrexImageVideoBackend()
            LocalRuntimeBackends.registerTrexImageVideo(controllable)
            let service = ImageGenerationService()

            let stream = await service.generate(
                ImageGenerationParameters(model: "flux3-klein-4bit", prompt: "fox"),
                jobID: "trex-drain-img"
            )
            let consumer = Task {
                var events: [ImageGenerationEvent] = []
                for try await event in stream { events.append(event) }
                return events
            }
            await controllable.waitUntilImageStarted()
            consumer.cancel()

            let drainFinished = LockFlag()
            let drainWaiter = Task {
                await service.waitForJobDrain(jobID: "trex-drain-img")
                drainFinished.setTrue()
            }
            try await Task.sleep(for: .milliseconds(30))
            // Producer is still blocked draining GPU work, so `waitForJobDrain` must NOT have returned.
            #expect(drainFinished.value == false)
            #expect(await controllable.cancelledJobIDs.contains("trex-drain-img"))

            await controllable.releaseImage()
            await drainWaiter.value
            _ = try? await consumer.value
            #expect(drainFinished.value == true)

            // 2. TREX video job passes a real non-nil `jobID` and drains cleanly.
            let videoTask = Task {
                try await service.generateVideo(
                    MediaVideoGenerationRequest(
                        target: MediaModelTarget(backend: .local, modelID: "wan-2.1-t2v"),
                        prompt: "waves",
                        duration: "3.0625s"
                    ),
                    interrupt: nil,
                    progress: { _ in }
                )
            }
            await controllable.waitUntilVideoStarted()
            let passedVideoJobID = await controllable.lastVideoJobID
            #expect(passedVideoJobID != nil)
            #expect(passedVideoJobID?.isEmpty == false)

            videoTask.cancel()
            let videoDrainFinished = LockFlag()
            let videoDrainWaiter = Task {
                await service.waitForJobDrain(jobID: "unrelated-coordinator-id")
                videoDrainFinished.setTrue()
            }
            try await Task.sleep(for: .milliseconds(30))
            #expect(videoDrainFinished.value == false)
            await controllable.releaseVideo()
            await videoDrainWaiter.value
            _ = try? await videoTask.value
            #expect(videoDrainFinished.value == true)

            // 3. Cross-engine switch (.imageVideo: trex -> vmlx) unloads inactive TREX backend.
            var vmlxSettings = trexSettings
            vmlxSettings.defaultChoice = .vmlx
            LocalRuntimeBackendStore.shared.save(vmlxSettings)
            await service.handleLocalRuntimeBackendSettingsChanged()
            #expect(await controllable.unloadCallCount >= 1)

            // 4. `strictSingleModel` gating for direct vs delegated / retained media loads.
            #expect(
                ImageGenerationService.shouldUnloadIdleLLMsForDirectMediaJob(
                    policy: .strictSingleModel,
                    hasParentRetention: false,
                    isSubagentActive: false
                ) == true
            )
            #expect(
                ImageGenerationService.shouldUnloadIdleLLMsForDirectMediaJob(
                    policy: .manualMultiModel,
                    hasParentRetention: false,
                    isSubagentActive: false
                ) == false
            )
            #expect(
                ImageGenerationService.shouldUnloadIdleLLMsForDirectMediaJob(
                    policy: .strictSingleModel,
                    hasParentRetention: true,
                    isSubagentActive: false
                ) == false
            )
            #expect(
                ImageGenerationService.shouldUnloadIdleLLMsForDirectMediaJob(
                    policy: .strictSingleModel,
                    hasParentRetention: false,
                    isSubagentActive: true
                ) == false
            )

            // 5. MetalSafeEmbedder unloads inactive TREX embedding backend on switch to vMLX.
            let spyEmbedding = SpyTrexEmbeddingBackend()
            LocalRuntimeBackends.registerTrexEmbedding(spyEmbedding)
            let embedProfile = EmbeddingProfile(
                modelId: "custom/test-embed",
                backend: .transformer,
                dimension: 128,
                modelType: "modernbert",
                pooling: .mean,
                directory: nil
            )
            let safeEmbedder = MetalSafeEmbedder(
                inner: UnavailableEmbedder(error: .modelNotInstalled(modelId: "custom/test-embed")),
                profile: embedProfile
            )
            await safeEmbedder.handleLocalRuntimeBackendSettingsChanged()
            #expect(await spyEmbedding.unloadedModelIDs.contains("custom/test-embed"))

            // 6. Critical memory pressure auxiliary cleanup executes cleanly across TREX backends.
            await MemoryPressureResponder.shared.unloadIdleAuxiliaryModelsUnderCriticalPressure()
        }
    }

    // MARK: - F4 test helpers

    private func writeMinimalGGUF(
        to url: URL,
        architecture: String,
        embeddingLength: UInt32,
        contextLength: UInt32
    ) throws {
        var data = Data()
        data.append(contentsOf: "GGUF".utf8)
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendGGUFString(_ string: String) {
            let utf8 = Data(string.utf8)
            appendLE(UInt64(utf8.count))
            data.append(utf8)
        }
        appendLE(UInt32(3))  // GGUF v3
        appendLE(UInt64(0))  // tensor_count
        appendLE(UInt64(3))  // metadata_kv_count

        // 1. general.architecture (STRING = 8)
        appendGGUFString("general.architecture")
        appendLE(UInt32(8))
        appendGGUFString(architecture)

        // 2. <arch>.embedding_length (UINT32 = 4)
        appendGGUFString("\(architecture).embedding_length")
        appendLE(UInt32(4))
        appendLE(embeddingLength)

        // 3. <arch>.context_length (UINT32 = 4)
        appendGGUFString("\(architecture).context_length")
        appendLE(UInt32(4))
        appendLE(contextLength)

        try data.write(to: url)
    }

    #endif
}

#if canImport(TrexLM)
private struct StubGGUFEmbeddingInspector: LocalBundleInspector {
    let engine: LocalInferenceEngine = .trex
    let directory: URL
    let modelType: String
    let contextLength: Int

    func inspect(directory: URL) throws -> LocalBundleInspection {
        LocalBundleInspection(
            directory: directory,
            modelType: modelType,
            format: .gguf,
            supportedEngines: [.trex],
            modalities: LocalBundleModalities(text: true, embedding: true),
            totalWeightBytes: 1024,
            gpuResidentWeightBytes: 1024,
            contextLength: contextLength
        )
    }

    func canLoad(directory: URL) -> Bool {
        directory.standardizedFileURL == self.directory.standardizedFileURL
    }
}

private actor MockTrexPrivacyNERBackend: LocalPrivacyNERBackend {
    nonisolated let engine: LocalInferenceEngine = .trex
    private let failOnKinds: Set<LocalPrivacyNERModelKind>
    private(set) var loadedKinds: Set<LocalPrivacyNERModelKind> = []

    enum SimulatedError: LocalizedError {
        case failure(String)
        var errorDescription: String? {
            if case .failure(let msg) = self { return msg }
            return nil
        }
    }

    init(failOnKinds: Set<LocalPrivacyNERModelKind>) {
        self.failOnKinds = failOnKinds
    }

    func loadIfNeeded(kind: LocalPrivacyNERModelKind, directory: URL) async throws {
        loadedKinds.insert(kind)
    }

    func isLoaded(kind: LocalPrivacyNERModelKind, directory: URL) async -> Bool {
        loadedKinds.contains(kind)
    }

    func detectEntities(
        kind: LocalPrivacyNERModelKind,
        directory: URL,
        text: String
    ) async throws -> [LocalPrivacyNERSpan] {
        if failOnKinds.contains(kind) {
            throw SimulatedError.failure("simulated \(kind.rawValue) failure")
        }
        return []
    }

    func classifyTokenLogits(
        kind: LocalPrivacyNERModelKind,
        directory: URL,
        inputIds: [Int]
    ) async throws -> LocalPrivacyTokenLogits {
        LocalPrivacyTokenLogits(logits: [])
    }

    func unload(kind: LocalPrivacyNERModelKind?) async {
        if let kind {
            loadedKinds.remove(kind)
        } else {
            loadedKinds.removeAll()
        }
    }
}

private actor DecisionBatchCallRecorder {
    private(set) var batchCalls: [String] = []
    private(set) var singleCalls = 0
    private(set) var boxCalls = 0

    func recordBatch(_ json: String) {
        batchCalls.append(json)
    }

    func recordSingle() {
        singleCalls += 1
    }

    func recordBox() {
        boxCalls += 1
    }
}

private actor StubTrexImageVideoBackend: LocalImageVideoBackend {
    nonisolated let engine: LocalInferenceEngine = .trex
    private(set) var generatedModels: [String] = []

    func inspect(directory: URL) async throws -> LocalMediaBundleInspection {
        try TrexImageVideoBackend.inspectDirectory(directory).bundle
    }

    func serves(model: String) async -> Bool { true }

    nonisolated func generate(
        _ params: ImageGenerationParameters,
        jobID: String?,
        interrupt: InterruptToken?
    ) -> AsyncThrowingStream<ImageGenerationEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await self.recordGenerate(params.model)
                continuation.yield(.cancelled)
                continuation.finish()
            }
        }
    }

    nonisolated func edit(
        _ params: ImageEditParameters,
        jobID: String?,
        interrupt: InterruptToken?
    ) -> AsyncThrowingStream<ImageGenerationEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.cancelled)
            continuation.finish()
        }
    }

    nonisolated func upscale(
        _ params: ImageUpscaleParameters,
        jobID: String?,
        interrupt: InterruptToken?
    ) -> AsyncThrowingStream<ImageGenerationEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.cancelled)
            continuation.finish()
        }
    }

    func generateVideo(
        _ request: MediaVideoGenerationRequest,
        jobID: String?,
        interrupt: InterruptToken?,
        progress: @escaping @Sendable (MediaGenerationEvent) -> Void
    ) async throws -> GeneratedMedia {
        throw CancellationError()
    }

    func cancel(jobID: String) async {}
    func unload() async {}

    private func recordGenerate(_ model: String) {
        generatedModels.append(model)
    }
}

private final class LockFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.withLock { flag } }
    func setTrue() { lock.withLock { flag = true } }
}

private actor CapturingResponsesEngine: ResponsesEngineProtocol {
    private(set) var requests: [ResponsesInferenceRequest] = []

    func streamResponses(request: ResponsesInferenceRequest) async throws
        -> AsyncThrowingStream<ResponsesGenerationEvent, Error>
    {
        requests.append(request)
        let call = ResponsesFunctionCall(
            id: "fc-1",
            callID: "call-1",
            name: AgentAction.toolName,
            arguments: #"{"action":"done","summary":"ok"}"#
        )
        return AsyncThrowingStream { continuation in
            continuation.yield(
                .responseCompleted(
                    .init(
                        responseID: "resp-1",
                        status: .completed,
                        functionCalls: [call],
                        tokenCount: 4,
                        tokensPerSecond: 10,
                        unclosedReasoning: false,
                        stopReason: "stop",
                        promptTokensPerSecond: nil,
                        mtp: nil
                    )
                )
            )
            continuation.finish()
        }
    }
}

private actor DetachedHoldSubagentKind: SubagentKind {
    nonisolated let capability = SubagentCapabilityRegistry.computerUse
    nonisolated var feedTitle: String { "Detached Hold Probe" }

    struct Observed: Sendable {
        var resolve: UUID?
        var permission: UUID?
        var run: UUID?
        var ran = false
    }
    private(set) var observedHoldIDs = Observed()

    func resolveModel(_ scope: SubagentScope) async throws -> ResolvedModel {
        observedHoldIDs.resolve = ConversationResidencyHoldContext.current?.id
        return ResolvedModel(name: "probe-remote", id: nil, isLocal: false)
    }

    func permission(_ scope: SubagentScope, _ resolved: ResolvedModel) async -> SubagentDecision {
        observedHoldIDs.permission = ConversationResidencyHoldContext.current?.id
        return .allow
    }

    func run(
        _ scope: SubagentScope,
        _ resolved: ResolvedModel,
        feed: SubagentFeed,
        interrupt: InterruptToken
    ) async throws -> SubagentResult {
        observedHoldIDs.run = ConversationResidencyHoldContext.current?.id
        observedHoldIDs.ran = true
        return SubagentResult(payload: ["ok": true], summary: "ok")
    }
}

private actor ControllableTrexImageVideoBackend: LocalImageVideoBackend {
    nonisolated let engine: LocalInferenceEngine = .trex
    private(set) var cancelledJobIDs: [String] = []
    private(set) var lastVideoJobID: String?
    private(set) var unloadCallCount = 0

    private var imageStarted = false
    private var imageStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var imageReleased = false
    private var imageReleaseWaiters: [CheckedContinuation<Void, Never>] = []

    private var videoStarted = false
    private var videoStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var videoReleased = false
    private var videoReleaseWaiters: [CheckedContinuation<Void, Never>] = []

    func inspect(directory: URL) async throws -> LocalMediaBundleInspection {
        throw CancellationError()
    }

    func serves(model: String) async -> Bool { true }

    nonisolated func generate(
        _ params: ImageGenerationParameters,
        jobID: String?,
        interrupt: InterruptToken?
    ) -> AsyncThrowingStream<ImageGenerationEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await self.markImageStarted()
                continuation.yield(.step(step: 1, total: 2, etaSeconds: nil))
                await self.waitForImageRelease()
                continuation.yield(.cancelled)
                continuation.finish()
            }
        }
    }

    nonisolated func edit(
        _ params: ImageEditParameters,
        jobID: String?,
        interrupt: InterruptToken?
    ) -> AsyncThrowingStream<ImageGenerationEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    nonisolated func upscale(
        _ params: ImageUpscaleParameters,
        jobID: String?,
        interrupt: InterruptToken?
    ) -> AsyncThrowingStream<ImageGenerationEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func generateVideo(
        _ request: MediaVideoGenerationRequest,
        jobID: String?,
        interrupt: InterruptToken?,
        progress: @escaping @Sendable (MediaGenerationEvent) -> Void
    ) async throws -> GeneratedMedia {
        lastVideoJobID = jobID
        markVideoStarted()
        await waitForVideoRelease()
        throw CancellationError()
    }

    func cancel(jobID: String) async {
        cancelledJobIDs.append(jobID)
    }

    func unload() async {
        unloadCallCount += 1
    }

    func waitUntilImageStarted() async {
        if imageStarted { return }
        await withCheckedContinuation { imageStartWaiters.append($0) }
    }

    func releaseImage() {
        imageReleased = true
        let waiters = imageReleaseWaiters
        imageReleaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func waitUntilVideoStarted() async {
        if videoStarted { return }
        await withCheckedContinuation { videoStartWaiters.append($0) }
    }

    func releaseVideo() {
        videoReleased = true
        let waiters = videoReleaseWaiters
        videoReleaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func markImageStarted() {
        imageStarted = true
        let waiters = imageStartWaiters
        imageStartWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func waitForImageRelease() async {
        if imageReleased { return }
        await withCheckedContinuation { imageReleaseWaiters.append($0) }
    }

    private func markVideoStarted() {
        videoStarted = true
        let waiters = videoStartWaiters
        videoStartWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func waitForVideoRelease() async {
        if videoReleased { return }
        await withCheckedContinuation { videoReleaseWaiters.append($0) }
    }
}

private struct StubSizedDecisionInspector: LocalBundleInspector {
    let engine: LocalInferenceEngine = .trex
    let directory: URL
    let gpuResidentWeightBytes: UInt64

    func inspect(directory: URL) throws -> LocalBundleInspection {
        LocalBundleInspection(
            directory: directory,
            modelType: "qwen3_5",
            format: .safetensors,
            supportedEngines: [.trex],
            modalities: LocalBundleModalities(text: true, decision: true),
            totalWeightBytes: gpuResidentWeightBytes,
            gpuResidentWeightBytes: gpuResidentWeightBytes
        )
    }

    func canLoad(directory: URL) -> Bool {
        directory.standardizedFileURL == self.directory.standardizedFileURL
    }
}

private actor SpyTrexEmbeddingBackend: LocalEmbeddingBackend {
    nonisolated let engine: LocalInferenceEngine = .trex
    private(set) var unloadedModelIDs: [String] = []

    func embed(_ request: LocalEmbeddingRequest) async throws -> LocalEmbeddingBatchResult {
        LocalEmbeddingBatchResult(embeddings: [], dimension: 0, promptTokenCount: 0)
    }

    func unload(modelId: String?) async {
        unloadedModelIDs.append(modelId ?? "<all>")
    }
}
#endif
