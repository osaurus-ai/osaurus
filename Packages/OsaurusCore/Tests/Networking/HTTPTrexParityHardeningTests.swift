//
//  HTTPTrexParityHardeningTests.swift
//  OsaurusCoreTests
//
//  Covers Wave O2 HTTP API parity & hardening:
//  - /v1/embeddings encoding_format: "base64" & dimensions projection/validation
//  - Ollama /api/embeddings legacy flat {"embedding":[...]} vs /api/embed batch
//  - /v1/rerank strict request/document validation & cosine-similarity reranking
//  - /v1/images/* capability-gated mask, strict output_format, cleanup policy,
//    base64 log redaction, and accurate media/image HTTP error status mapping
//  - Anthropic zero-arg tool-call empty input_json_delta normalization (inbound + outbound)
//

import CoreGraphics
import Foundation
import ImageIO
@preconcurrency import NIOCore
import NIOEmbedded
import NIOHTTP1
import NIOPosix
import Testing
import UniformTypeIdentifiers

@testable import OsaurusCore

@Suite(.serialized)
struct HTTPTrexParityHardeningTests {

    // MARK: - 1. /v1/embeddings base64 & dimensions

    @Test func embeddingVector_base64RoundTripsExactIEEE754Floats() throws {
        let original: [Float] = [0.0, -0.0, 1.0, -1.0, 0.12345679, -42.75, 3.1415927, Float.leastNormalMagnitude]
        let encoded = EmbeddingVector.encodeBase64(original)
        let decoded = try #require(EmbeddingVector.decodeBase64(encoded))
        #expect(decoded.count == original.count)
        for (lhs, rhs) in zip(original, decoded) {
            #expect(lhs.bitPattern == rhs.bitPattern)
        }

        // Verify JSON Codable round-trip for both .base64 and .float cases.
        let base64Obj = OpenAIEmbeddingObject(embedding: original, index: 0, encodingFormat: .base64)
        let base64JSON = try JSONEncoder.osaurusCanonical().encode(base64Obj)
        let roundTrippedBase64 = try JSONDecoder().decode(OpenAIEmbeddingObject.self, from: base64JSON)
        #expect(roundTrippedBase64.embedding == .base64(encoded))
        #expect(roundTrippedBase64.embedding.floatValues?.map(\.bitPattern) == original.map(\.bitPattern))

        let floatObj = OpenAIEmbeddingObject(embedding: original, index: 1, encodingFormat: .float)
        let floatJSON = try JSONEncoder.osaurusCanonical().encode(floatObj)
        let roundTrippedFloat = try JSONDecoder().decode(OpenAIEmbeddingObject.self, from: floatJSON)
        #expect(roundTrippedFloat.embedding == .float(original))
    }

    @Test func embeddingVector_dimensionsTruncationAndL2Renormalization() throws {
        let vector: [Float] = [3.0, 4.0, 12.0, 0.0]
        let truncated = try EmbeddingVector.project(vector, dimensions: 2)
        #expect(truncated.count == 2)
        #expect(abs(truncated[0] - 0.6) < 1e-5)
        #expect(abs(truncated[1] - 0.8) < 1e-5)
        let norm = sqrt(truncated.reduce(0.0) { $0 + Double($1) * Double($1) })
        #expect(abs(norm - 1.0) < 1e-5)

        // Exact dimension match passes through untouched.
        let untouched = try EmbeddingVector.project(vector, dimensions: 4)
        #expect(untouched == vector)

        // Invalid dimensions throw typed errors.
        #expect(throws: EmbeddingDimensionsError.nonPositive(0)) {
            try EmbeddingVector.project(vector, dimensions: 0)
        }
        #expect(throws: EmbeddingDimensionsError.nonPositive(-3)) {
            try EmbeddingVector.project(vector, dimensions: -3)
        }
        #expect(throws: EmbeddingDimensionsError.exceedsModelDimension(requested: 5, available: 4)) {
            try EmbeddingVector.project(vector, dimensions: 5)
        }
    }

    @Test func embeddingsHTTP_base64MatchesFloatAndHonorsDimensions() async throws {
        let server = try await startServer()
        defer { Task { await server.shutdown() } }

        let model = EmbeddingService.modelName
        let inputText = "Quick brown fox jumps over the lazy dog"

        // 1. Float encoding baseline.
        let (floatData, floatResp) = try await postJSON(
            server: server,
            path: "/v1/embeddings",
            body: ["model": model, "input": inputText, "encoding_format": "float"]
        )
        #expect(floatResp.statusCode == 200)
        let floatDecoded = try JSONDecoder().decode(OpenAIEmbeddingResponse.self, from: floatData)
        #expect(floatDecoded.data.count == 1)
        guard case .float(let expectedFloats) = floatDecoded.data[0].embedding else {
            Issue.record("Expected float array embedding for encoding_format=float")
            return
        }
        #expect(expectedFloats.count == EmbeddingService.embeddingDimension)

        // 2. Base64 encoding decodes to exact IEEE-754 bit-for-bit match.
        let (b64Data, b64Resp) = try await postJSON(
            server: server,
            path: "/v1/embeddings",
            body: ["model": model, "input": inputText, "encoding_format": "base64"]
        )
        #expect(b64Resp.statusCode == 200)
        let b64Decoded = try JSONDecoder().decode(OpenAIEmbeddingResponse.self, from: b64Data)
        #expect(b64Decoded.data.count == 1)
        guard case .base64(let encodedString) = b64Decoded.data[0].embedding else {
            Issue.record("Expected base64 string embedding for encoding_format=base64")
            return
        }
        let decodedFromB64 = try #require(EmbeddingVector.decodeBase64(encodedString))
        #expect(decodedFromB64.map(\.bitPattern) == expectedFloats.map(\.bitPattern))

        // 3. Dimensions truncation + L2 renormalization with base64.
        let targetDim = 32
        let (dimData, dimResp) = try await postJSON(
            server: server,
            path: "/v1/embeddings",
            body: ["model": model, "input": inputText, "encoding_format": "base64", "dimensions": targetDim]
        )
        #expect(dimResp.statusCode == 200)
        let dimDecoded = try JSONDecoder().decode(OpenAIEmbeddingResponse.self, from: dimData)
        let dimFloats = try #require(dimDecoded.data.first?.embedding.floatValues)
        #expect(dimFloats.count == targetDim)
        let norm = sqrt(dimFloats.reduce(0.0) { $0 + Double($1) * Double($1) })
        #expect(abs(norm - 1.0) < 1e-4)

        // 4. Invalid encoding_format -> 400.
        for badFormat in ["int8", "binary", "", "FLOAT"] {
            let (errData, errResp) = try await postJSON(
                server: server,
                path: "/v1/embeddings",
                body: ["model": model, "input": inputText, "encoding_format": badFormat]
            )
            #expect(errResp.statusCode == 400)
            let errObj = try #require(JSONSerialization.jsonObject(with: errData) as? [String: Any])
            let error = try #require(errObj["error"] as? [String: Any])
            #expect(error["param"] as? String == "encoding_format")
        }

        // 5. Invalid dimensions (<= 0 or > model dim) -> 400.
        for badDim in [0, -1, EmbeddingService.embeddingDimension + 1] {
            let (errData, errResp) = try await postJSON(
                server: server,
                path: "/v1/embeddings",
                body: ["model": model, "input": inputText, "dimensions": badDim]
            )
            #expect(errResp.statusCode == 400)
            let errObj = try #require(JSONSerialization.jsonObject(with: errData) as? [String: Any])
            let error = try #require(errObj["error"] as? [String: Any])
            #expect(error["param"] as? String == "dimensions")
        }
    }

    // MARK: - 2. Ollama /api/embeddings legacy vs /api/embed batch

    @Test func embeddingEndpointMode_preservesOllamaLegacyIdentityBeforeStripping() {
        #expect(
            HTTPHandler.embeddingEndpointMode(rawPath: "/api/embeddings", normalizedPath: "/embeddings")
                == .ollamaLegacy
        )
        #expect(
            HTTPHandler.embeddingEndpointMode(rawPath: "/v1/api/embeddings", normalizedPath: "/embeddings")
                == .ollamaLegacy
        )
        #expect(
            HTTPHandler.embeddingEndpointMode(rawPath: "/api/embed", normalizedPath: "/embed")
                == .ollamaBatch
        )
        #expect(
            HTTPHandler.embeddingEndpointMode(rawPath: "/v1/embeddings", normalizedPath: "/embeddings")
                == .openAI
        )
        #expect(
            HTTPHandler.embeddingEndpointMode(rawPath: "/embeddings", normalizedPath: "/embeddings")
                == .openAI
        )
    }

    @Test func ollamaLegacyApiEmbeddings_returnsFlatEmbeddingWhileApiEmbedReturnsBatch() async throws {
        let server = try await startServer()
        defer { Task { await server.shutdown() } }

        let model = EmbeddingService.modelName

        // Legacy /api/embeddings with "prompt" returns flat {"embedding": [Float]}.
        let (legacyData, legacyResp) = try await postJSON(
            server: server,
            path: "/api/embeddings",
            body: ["model": model, "prompt": "Hello from Ollama legacy"]
        )
        #expect(legacyResp.statusCode == 200)
        let legacyJSON = try #require(JSONSerialization.jsonObject(with: legacyData) as? [String: Any])
        #expect(legacyJSON["data"] == nil)
        #expect(legacyJSON["embeddings"] == nil)
        let legacyDecoded = try JSONDecoder().decode(OllamaLegacyEmbeddingResponse.self, from: legacyData)
        #expect(legacyDecoded.embedding.count == EmbeddingService.embeddingDimension)

        // Legacy /api/embeddings also tolerates "input" and returns matching flat vector.
        let (legacyInputData, legacyInputResp) = try await postJSON(
            server: server,
            path: "/api/embeddings",
            body: ["model": model, "input": "Hello from Ollama legacy"]
        )
        #expect(legacyInputResp.statusCode == 200)
        let legacyInputDecoded = try JSONDecoder().decode(OllamaLegacyEmbeddingResponse.self, from: legacyInputData)
        #expect(legacyInputDecoded.embedding == legacyDecoded.embedding)

        // Legacy /api/embeddings rejects missing prompt/input with 400 Ollama error shape.
        let (badLegacyData, badLegacyResp) = try await postJSON(
            server: server,
            path: "/api/embeddings",
            body: ["model": model]
        )
        #expect(badLegacyResp.statusCode == 400)
        let badLegacyJSON = try #require(JSONSerialization.jsonObject(with: badLegacyData) as? [String: Any])
        #expect(badLegacyJSON["error"] is String)

        // Batch /api/embed preserves {"model": ..., "embeddings": [[Float]]}.
        let (batchData, batchResp) = try await postJSON(
            server: server,
            path: "/api/embed",
            body: ["model": model, "input": ["First sentence", "Second sentence"]]
        )
        #expect(batchResp.statusCode == 200)
        let batchDecoded = try JSONDecoder().decode(OllamaEmbedResponse.self, from: batchData)
        #expect(batchDecoded.model == model)
        #expect(batchDecoded.embeddings.count == 2)
        #expect(batchDecoded.embeddings[0].count == EmbeddingService.embeddingDimension)
        #expect(batchDecoded.embeddings[1].count == EmbeddingService.embeddingDimension)
    }

    // MARK: - 3. /v1/rerank strict validation & execution

    @Test func rerankHTTP_strictValidationRejectsMalformedPayloadsWith400() async throws {
        let server = try await startServer()
        defer { Task { await server.shutdown() } }

        let invalidPayloads: [[String: Any]] = [
            // Blank/empty model
            ["model": "", "query": "cats", "documents": ["cats purr"]],
            ["model": "   ", "query": "cats", "documents": ["cats purr"]],
            // Blank/empty query
            ["model": EmbeddingService.modelName, "query": "", "documents": ["cats purr"]],
            ["model": EmbeddingService.modelName, "query": " \n\t ", "documents": ["cats purr"]],
            // Missing or non-array documents
            ["model": EmbeddingService.modelName, "query": "cats"],
            ["model": EmbeddingService.modelName, "query": "cats", "documents": "not-an-array"],
            ["model": EmbeddingService.modelName, "query": "cats", "documents": 42],
            ["model": EmbeddingService.modelName, "query": "cats", "documents": ["text": "object-not-array"]],
            // Empty documents array
            ["model": EmbeddingService.modelName, "query": "cats", "documents": [String]()],
            // Malformed document items
            ["model": EmbeddingService.modelName, "query": "cats", "documents": [123]],
            ["model": EmbeddingService.modelName, "query": "cats", "documents": [""]],
            ["model": EmbeddingService.modelName, "query": "cats", "documents": ["   "]],
            ["model": EmbeddingService.modelName, "query": "cats", "documents": [["wrong_key": "value"]]],
            ["model": EmbeddingService.modelName, "query": "cats", "documents": [["text": ""]]],
            ["model": EmbeddingService.modelName, "query": "cats", "documents": [["text": "   "]]],
            ["model": EmbeddingService.modelName, "query": "cats", "documents": [["text": 99]]],
            ["model": EmbeddingService.modelName, "query": "cats", "documents": ["valid doc", NSNull()]],
            // Invalid top_n
            ["model": EmbeddingService.modelName, "query": "cats", "documents": ["cats purr"], "top_n": 0],
            ["model": EmbeddingService.modelName, "query": "cats", "documents": ["cats purr"], "top_n": -2],
            ["model": EmbeddingService.modelName, "query": "cats", "documents": ["cats purr"], "top_n": 1.5],
            ["model": EmbeddingService.modelName, "query": "cats", "documents": ["cats purr"], "top_n": true],
            // Invalid return_documents
            [
                "model": EmbeddingService.modelName, "query": "cats", "documents": ["cats purr"],
                "return_documents": "yes",
            ],
        ]

        for path in ["/v1/rerank", "/rerank"] {
            for payload in invalidPayloads {
                let (data, resp) = try await postJSON(server: server, path: path, body: payload)
                #expect(resp.statusCode == 400, "Expected 400 for \(path) payload \(payload)")
                let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let error = try #require(json["error"] as? [String: Any])
                #expect(error["type"] as? String == "invalid_request_error")
            }
        }
    }

    @Test func rerankHTTP_ranksLocalEmbeddingDocumentsAndReturns404ForUnknownModel() async throws {
        let server = try await startServer()
        defer { Task { await server.shutdown() } }

        // Unknown model returns typed 404.
        let (notFoundData, notFoundResp) = try await postJSON(
            server: server,
            path: "/v1/rerank",
            body: [
                "model": "nonexistent-reranker-xyz",
                "query": "Swift programming language",
                "documents": ["Swift is a compiled language", "Bananas are yellow"],
            ]
        )
        #expect(notFoundResp.statusCode == 404)
        let nfObj = try #require(JSONSerialization.jsonObject(with: notFoundData) as? [String: Any])
        let nfErr = try #require(nfObj["error"] as? [String: Any])
        #expect(nfErr["code"] as? String == "model_not_found")

        // Active local embedding model ranks mixed string + {"text": ...} documents with top_n & return_documents.
        let docs: [Any] = [
            "Baking sourdough bread in a warm oven",
            ["text": "Swift compiler optimization and memory safety on Apple Silicon"],
            "Gardening tomatoes during summer rainfall",
        ]
        let (okData, okResp) = try await postJSON(
            server: server,
            path: "/v1/rerank",
            body: [
                "model": EmbeddingService.modelName,
                "query": "Swift compiler on Apple Silicon",
                "documents": docs,
                "top_n": 2,
                "return_documents": true,
            ]
        )
        #expect(okResp.statusCode == 200)
        let reranked = try JSONDecoder().decode(RerankResponseDTO.self, from: okData)
        #expect(reranked.id.hasPrefix("rerank-"))
        #expect(reranked.model == EmbeddingService.modelName)
        #expect(reranked.results.count == 2)
        #expect(reranked.results[0].index == 1)
        #expect(reranked.results[0].relevance_score >= reranked.results[1].relevance_score)
        #expect(
            reranked.results[0].document?.text == "Swift compiler optimization and memory safety on Apple Silicon"
        )
        #expect(reranked.usage.total_tokens > 0)

        // return_documents: false omits document field.
        let (compactData, compactResp) = try await postJSON(
            server: server,
            path: "/rerank",
            body: [
                "model": EmbeddingService.modelName,
                "query": "Swift compiler",
                "documents": ["Swift compiler", "Tomatoes"],
                "return_documents": false,
            ]
        )
        #expect(compactResp.statusCode == 200)
        let compact = try JSONDecoder().decode(RerankResponseDTO.self, from: compactData)
        #expect(compact.results.count == 2)
        #expect(compact.results.allSatisfy { $0.document == nil })
    }

    // MARK: - 4. /v1/images/* & /v1/videos/* parity, mask, output_format, cleanup, redaction & error mapping

    @Test func imageHTTPParameterBuilder_rejectsUnknownOutputFormatForAllModels() throws {
        let nonQwenInfo = ImageModelInfo(
            id: "flux-dev",
            canonicalName: "flux-dev",
            displayName: "FLUX Dev",
            kind: "imageGen",
            ready: true,
            quantizationBits: 4,
            defaultSteps: 20,
            defaultGuidance: 3.5,
            capabilities: ImageModelCapabilities(
                textToImage: true,
                imageEdit: true,
                upscale: false,
                negativePrompt: false,
                editNegativePrompt: false,
                editStrength: true,
                dimensionMultiple: 16,
                mask: true,
                multipleSourceImages: false,
                lora: false
            ),
            blockedReasons: [],
            totalBytes: 0
        )

        for valid in [nil, "png", "PNG", "jpeg", "jpg", "webp"] {
            let parsed = try ImageHTTPParameterBuilder.parseOutputFormat(valid)
            #expect([ImageOutputFormat.png, .jpeg, .webp].contains(parsed))
        }

        for invalid in ["bmp", "gif", "tiff", "avif", "", "unknown"] {
            #expect(throws: ImageGenerationError.self) {
                _ = try ImageHTTPParameterBuilder.parseOutputFormat(invalid)
            }
            let genDTO = try JSONDecoder().decode(
                ImageGenerationRequestDTO.self,
                from: Data(#"{"prompt":"sunset","output_format":"\#(invalid)"}"#.utf8)
            )
            #expect(throws: ImageGenerationError.self) {
                _ = try ImageHTTPParameterBuilder.generation(genDTO, info: nonQwenInfo)
            }

            let pngBytes = try makeTinyPNG()
            let editDTO = try JSONDecoder().decode(
                ImageEditRequestDTO.self,
                from: JSONSerialization.data(withJSONObject: [
                    "prompt": "edit",
                    "image": pngBytes.base64EncodedString(),
                    "output_format": invalid,
                ])
            )
            #expect(throws: ImageGenerationError.self) {
                _ = try ImageHTTPParameterBuilder.edit(editDTO, info: nonQwenInfo, decodedSources: [pngBytes])
            }
        }
    }

    @Test func imageHTTPParameterBuilder_maskIsCapabilityGatedAndForwarded() throws {
        let sourcePNG = try makeTinyPNG(red: 0.2)
        let maskPNG = try makeTinyPNG(red: 1.0)
        let maskB64 = maskPNG.base64EncodedString()

        func makeInfo(maskSupported: Bool) -> ImageModelInfo {
            ImageModelInfo(
                id: maskSupported ? "inpaint-model" : "plain-edit-model",
                canonicalName: "flux-dev",
                displayName: "Test Edit Model",
                kind: "imageEdit",
                ready: true,
                quantizationBits: 4,
                defaultSteps: 20,
                defaultGuidance: 3.5,
                capabilities: ImageModelCapabilities(
                    textToImage: false,
                    imageEdit: true,
                    upscale: false,
                    negativePrompt: false,
                    editNegativePrompt: false,
                    editStrength: true,
                    dimensionMultiple: 16,
                    mask: maskSupported,
                    multipleSourceImages: false,
                    lora: false
                ),
                blockedReasons: [],
                totalBytes: 0
            )
        }

        let editDTO = try JSONDecoder().decode(
            ImageEditRequestDTO.self,
            from: JSONSerialization.data(withJSONObject: [
                "prompt": "replace sky",
                "image": sourcePNG.base64EncodedString(),
                "mask": "data:image/png;base64,\(maskB64)",
            ])
        )

        // Model supporting mask receives decoded mask bytes in ImageEditParameters.maskImage.
        let params = try ImageHTTPParameterBuilder.edit(
            editDTO,
            info: makeInfo(maskSupported: true),
            decodedSources: [sourcePNG]
        )
        #expect(params.maskImage == maskPNG)

        // Model NOT supporting mask throws an error that maps to 501 Not Implemented.
        do {
            _ = try ImageHTTPParameterBuilder.edit(
                editDTO,
                info: makeInfo(maskSupported: false),
                decodedSources: [sourcePNG]
            )
            Issue.record("Expected unsupported mask error")
        } catch let error as ImageGenerationError {
            #expect(HTTPHandler.mediaErrorStatus(error).code == 501)
            #expect(HTTPHandler.imageErrorStatus(message: error.description, hfAuth: false).code == 501)
        }

        // Malformed base64 mask throws invalidRequest -> 400 Bad Request.
        let badMaskDTO = try JSONDecoder().decode(
            ImageEditRequestDTO.self,
            from: JSONSerialization.data(withJSONObject: [
                "prompt": "replace sky",
                "image": sourcePNG.base64EncodedString(),
                "mask": "%%%not-valid-base64%%%",
            ])
        )
        do {
            _ = try ImageHTTPParameterBuilder.edit(
                badMaskDTO,
                info: makeInfo(maskSupported: true),
                decodedSources: [sourcePNG]
            )
            Issue.record("Expected invalid mask error")
        } catch let error as ImageGenerationError {
            #expect(HTTPHandler.mediaErrorStatus(error).code == 400)
            #expect(HTTPHandler.imageErrorStatus(message: error.description, hfAuth: false).code == 400)
        }
    }

    @Test func imageEndpointsHTTP_rejectInvalidOutputFormatAndMalformedMaskWith400() async throws {
        let server = try await startServer()
        defer { Task { await server.shutdown() } }

        let pngB64 = try makeTinyPNG().base64EncodedString()

        // Invalid output_format on /v1/images/generations -> 400.
        let (_, genResp) = try await postJSON(
            server: server,
            path: "/v1/images/generations",
            body: ["model": "any-model", "prompt": "a cat", "output_format": "bmp"]
        )
        #expect(genResp.statusCode == 400)

        // Invalid output_format on /v1/images/edits -> 400.
        let (_, editFmtResp) = try await postJSON(
            server: server,
            path: "/v1/images/edits",
            body: ["model": "any-model", "prompt": "edit", "image": pngB64, "output_format": "tiff"]
        )
        #expect(editFmtResp.statusCode == 400)

        // Malformed mask on /v1/images/edits -> 400 (NOT unconditional 501!).
        let (_, badMaskResp) = try await postJSON(
            server: server,
            path: "/v1/images/edits",
            body: ["model": "any-model", "prompt": "edit", "image": pngB64, "mask": "not!valid!base64!"]
        )
        #expect(badMaskResp.statusCode == 400)
    }

    @Test func imageHTTP_cleanupPolicyHonorsFreeMemoryAfterEachJob() {
        #expect(HTTPHandler.shouldUnloadImageAfterLocalHTTPJob(policy: .unloadImageAfterAgentJob) == true)
        #expect(HTTPHandler.shouldUnloadImageAfterLocalHTTPJob(policy: .agentSingleResidency) == true)
        #expect(HTTPHandler.shouldUnloadImageAfterLocalHTTPJob(policy: .manualPanelKeepsImageLoaded) == false)
    }

    @Test func redactedMediaRequestBody_stripsAllBase64ImageAndMaskPayloads() throws {
        let secretPayload = String(repeating: "A", count: 128)
        let bodyData = try JSONSerialization.data(withJSONObject: [
            "prompt": "keep prompt visible",
            "image": secretPayload,
            "images": [secretPayload, "data:image/png;base64,\(secretPayload)"],
            "mask": "data:image/png;base64,\(secretPayload)",
            "source_image": secretPayload,
            "last_frame_image": secretPayload,
            "reference_images": [secretPayload],
            "reference_audios": ["data:audio/wav;base64,\(secretPayload)"],
        ])
        let raw = String(decoding: bodyData, as: UTF8.self)
        let redacted = try #require(HTTPHandler.redactedMediaRequestBody(raw))
        #expect(redacted.contains("keep prompt visible"))
        #expect(!redacted.contains(secretPayload))
        #expect(redacted.contains("[REDACTED IMAGE]"))
        #expect(redacted.contains("[REDACTED AUDIO]"))

        // Malformed non-JSON body with inline data URI also strips base64 payload.
        let malformed = "{\"image\":\"data:image/png;base64,\(secretPayload)"
        let redactedMalformed = try #require(HTTPHandler.redactedMediaRequestBody(malformed))
        #expect(!redactedMalformed.contains(secretPayload))
        #expect(redactedMalformed.contains("[REDACTED MEDIA]"))
    }

    @Test func mediaAndImageErrorStatus_mapsAllDomainErrorsAccuratelyNever500() {
        // ImageGenerationError
        #expect(HTTPHandler.mediaErrorStatus(ImageGenerationError.modelNotFound("flux")).code == 404)
        #expect(HTTPHandler.mediaErrorStatus(ImageGenerationError.unknownModel("mystery")).code == 404)
        #expect(HTTPHandler.mediaErrorStatus(ImageGenerationError.invalidRequest("bad width")).code == 400)
        #expect(
            HTTPHandler.mediaErrorStatus(
                ImageGenerationError.wrongModelKind(expected: "imageEdit", actual: "imageGen")
            ).code == 400
        )
        #expect(
            HTTPHandler.mediaErrorStatus(
                ImageGenerationError.modelIncomplete(model: "flux", reasons: ["missing vae"])
            ).code == 409
        )
        let memError = ImageGenerationError.memoryAdmission(
            field: "load_budget",
            estimatedBytes: 24_000_000_000,
            budgetBytes: 16_000_000_000,
            message: "exceeds budget"
        )
        #expect(HTTPHandler.mediaErrorStatus(memError).code == 503)
        #expect(HTTPHandler.imageErrorStatus(message: memError.description, hfAuth: false).code == 503)
        #expect(
            HTTPHandler.imageErrorStatus(
                message: ImageGenerationError.unknownModel("mystery").description,
                hfAuth: false
            ).code == 404
        )

        // LocalVideoRequestPolicy validation error -> 400
        let invalidVideoRequest = MediaVideoGenerationRequest(
            target: MediaModelTarget(backend: .local, modelID: "wan-2.1"),
            prompt: "ocean waves",
            duration: "3.0625s",
            aspectRatio: "16:9",
            resolution: "480p",
            audio: true
        )
        do {
            _ = try LocalVideoRequestPolicy(invalidVideoRequest)
            Issue.record("Expected LocalVideoRequestPolicy to reject audio=true on Wan 2.1")
        } catch {
            #expect(HTTPHandler.mediaErrorStatus(error).code == 400)
        }

        // ChatResidencyHandoff.HandoffError -> 409 / 503 (never 500)
        #expect(HTTPHandler.mediaErrorStatus(ChatResidencyHandoff.HandoffError.chatBusy).code == 409)
        #expect(
            HTTPHandler.mediaErrorStatus(ChatResidencyHandoff.HandoffError.parentNotReclaimable("qwen")).code == 409
        )
        #expect(
            HTTPHandler.mediaErrorStatus(
                ChatResidencyHandoff.HandoffError.restoreBlocked(parent: "qwen", protectedResidents: ["other"])
            ).code == 409
        )
        let insuffMem = ChatResidencyHandoff.HandoffError.insufficientMemory(neededGB: 32, availableGB: 12)
        #expect(HTTPHandler.mediaErrorStatus(insuffMem).code == 503)
        #expect(HTTPHandler.imageErrorStatus(message: insuffMem.description, hfAuth: false).code == 503)
        #expect(
            HTTPHandler.mediaErrorStatus(ChatResidencyHandoff.HandoffError.restoreFailed(models: ["qwen"])).code == 503
        )
        #expect(
            HTTPHandler.mediaErrorStatus(
                ChatResidencyHandoff.HandoffError.ownedChildCleanupFailed(models: ["flux"])
            ).code == 503
        )

        // SubagentError -> 400 / 409 / 503 (never 500)
        #expect(HTTPHandler.mediaErrorStatus(SubagentError.invalidArgs(message: "bad arg")).code == 400)
        #expect(HTTPHandler.mediaErrorStatus(SubagentError.denied("handoff disabled")).code == 409)
        #expect(HTTPHandler.mediaErrorStatus(SubagentError.userDenied("stopped")).code == 409)
        #expect(HTTPHandler.mediaErrorStatus(SubagentError.unavailable("gpu busy")).code == 503)
        #expect(HTTPHandler.mediaErrorStatus(SubagentError.timedOut("timed out")).code == 503)
        #expect(
            HTTPHandler.mediaErrorStatus(
                SubagentError.executionFailed(message: "oom", reason: .memoryRefusal)
            ).code == 503
        )
        #expect(HTTPHandler.mediaErrorStatus(CancellationError()).code == 409)
    }

    // MARK: - 5. Anthropic empty input_json_delta normalization (inbound + outbound)

    @Test func anthropicInbound_emptyInputJsonDeltaNormalizedAtContentBlockStop() {
        var state = RemoteProviderService.StreamingState(stopSequences: [], trackContent: false)
        var yielded: [String] = []

        let events = [
            #"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_zero","name":"get_current_time","input":{}}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":""}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":""}}"#,
            #"{"type":"content_block_stop","index":0}"#,
            #"{"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null},"usage":{"output_tokens":12}}"#,
        ]

        for event in events {
            let outcome = RemoteProviderService.handleStreamEvent(
                jsonData: Data(event.utf8),
                providerType: .anthropic,
                state: &state,
                yield: { yielded.append($0) }
            )
            guard case .continue = outcome else {
                Issue.record("Expected .continue for \(event), got \(outcome)")
                return
            }
        }

        // At content_block_stop, accumulated args are normalized to "{}" and NO empty arg hints were emitted.
        #expect(state.accumulatedToolCalls[0]?.args == "{}")
        let argHints = yielded.compactMap { StreamingToolHint.decodeArgs($0) }
        #expect(!argHints.contains(""))
        #expect(argHints == ["{}"])

        let stopOutcome = RemoteProviderService.handleStreamEvent(
            jsonData: Data(#"{"type":"message_stop"}"#.utf8),
            providerType: .anthropic,
            state: &state,
            yield: { yielded.append($0) }
        )
        guard case .finishWithToolCall(let invocations) = stopOutcome,
            let invocation = invocations.first
        else {
            Issue.record("Expected complete zero-arg tool call, got \(stopOutcome)")
            return
        }
        #expect(invocation.toolName == "get_current_time")
        #expect(invocation.toolCallId == "toolu_zero")
        #expect(invocation.jsonArguments == "{}")
    }

    @Test func anthropicOutboundSSEWriter_emitsValidSequenceForZeroArgToolCalls() throws {
        // Case A: zero-arg tool call where empty partial_json is passed (or skipped before block stop).
        do {
            let channel = EmbeddedChannel()
            let context = try channel.embeddedContextForParityTest()
            let writer = AnthropicSSEResponseWriter()
            writer.writeMessageStart(messageId: "msg_zero", model: "claude-test", inputTokens: 10, context: context)
            writer.writeToolUseBlockStart(toolId: "toolu_zero", toolName: "get_time", context: context)
            writer.writeToolInputDelta("", context: context)
            writer.writeBlockStop(context: context)
            writer.setOutputTokens(5)
            writer.writeFinish(stopReason: "tool_use", context: context)

            let frames = try collectSSEFrames(from: channel)
            let blockEvents = frames.filter {
                ["content_block_start", "content_block_delta", "content_block_stop"].contains($0["type"] as? String ?? "")
            }
            #expect(blockEvents.map { $0["type"] as? String } == [
                "content_block_start",
                "content_block_delta",
                "content_block_stop",
            ])
            let delta = try #require(blockEvents[1]["delta"] as? [String: Any])
            #expect(delta["type"] as? String == "input_json_delta")
            #expect(delta["partial_json"] as? String == "{}")
            _ = try channel.finish()
        }

        // Case B: non-empty tool call emits its real input_json_delta without duplicating "{}".
        do {
            let channel = EmbeddedChannel()
            let context = try channel.embeddedContextForParityTest()
            let writer = AnthropicSSEResponseWriter()
            writer.writeMessageStart(messageId: "msg_args", model: "claude-test", inputTokens: 10, context: context)
            writer.writeToolUseBlockStart(toolId: "toolu_args", toolName: "lookup", context: context)
            writer.writeToolInputDelta(#"{"q":"swift"}"#, context: context)
            writer.writeBlockStop(context: context)
            writer.setOutputTokens(8)
            writer.writeFinish(stopReason: "tool_use", context: context)

            let frames = try collectSSEFrames(from: channel)
            let deltas = frames
                .filter { $0["type"] as? String == "content_block_delta" }
                .compactMap { ($0["delta"] as? [String: Any])?["partial_json"] as? String }
            #expect(deltas == [#"{"q":"swift"}"#])
            _ = try channel.finish()
        }
    }

    // MARK: - Helpers

    private struct TestServer {
        let group: MultiThreadedEventLoopGroup
        let channel: Channel
        let lease: HTTPServerTestLease
        let host: String
        let port: Int

        func shutdown() async {
            _ = try? await channel.close()
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                group.shutdownGracefully { _ in cont.resume() }
            }
            await lease.release()
        }
    }

    private func startServer() async throws -> TestServer {
        let config = ServerConfiguration.default
        let lease = await HTTPServerTestLock.shared.acquire()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        do {
            let bootstrap = ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.backlog, value: 256)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer { channel in
                    channel.pipeline.configureHTTPServerPipeline().flatMap {
                        channel.pipeline.addHandler(
                            HTTPHandler(
                                configuration: config,
                                apiKeyValidator: .empty,
                                eventLoop: channel.eventLoop,
                                trustLoopback: true
                            )
                        )
                    }
                }
                .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)

            let ch = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
            let port = ch.localAddress?.port ?? 0
            return TestServer(group: group, channel: ch, lease: lease, host: "127.0.0.1", port: port)
        } catch {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                group.shutdownGracefully { _ in cont.resume() }
            }
            await lease.release()
            throw error
        }
    }

    private func postJSON(
        server: TestServer,
        path: String,
        body: [String: Any]
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)\(path)")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        return (data, http)
    }

    private func makeTinyPNG(red: CGFloat = 0.5) throws -> Data {
        let context = try #require(
            CGContext(
                data: nil,
                width: 2,
                height: 2,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        context.setFillColor(CGColor(red: red, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func collectSSEFrames(from channel: EmbeddedChannel) throws -> [[String: Any]] {
        var body = ""
        while let part = try channel.readOutbound(as: HTTPServerResponsePart.self) {
            if case .body(.byteBuffer(var buffer)) = part {
                body += buffer.readString(length: buffer.readableBytes) ?? ""
            }
        }
        return body
            .components(separatedBy: .newlines)
            .filter { $0.hasPrefix("data: ") }
            .compactMap {
                (try? JSONSerialization.jsonObject(with: Data($0.dropFirst(6).utf8))) as? [String: Any]
            }
    }
}

private struct ParityTestCtxBox: @unchecked Sendable {
    let ctx: ChannelHandlerContext
}

private final class ParityTestNoopHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
}

extension EmbeddedChannel {
    fileprivate func embeddedContextForParityTest() throws -> ChannelHandlerContext {
        do {
            return try self.pipeline.context(handlerType: ParityTestNoopHandler.self)
                .map { ParityTestCtxBox(ctx: $0) }
                .wait()
                .ctx
        } catch {
            try self.pipeline.addHandler(ParityTestNoopHandler()).wait()
            return try self.pipeline.context(handlerType: ParityTestNoopHandler.self)
                .map { ParityTestCtxBox(ctx: $0) }
                .wait()
                .ctx
        }
    }
}
