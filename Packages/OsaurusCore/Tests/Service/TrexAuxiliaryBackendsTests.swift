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

    #endif
}
