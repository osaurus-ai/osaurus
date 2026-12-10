//
//  RemoteProviderModelDiscoveryTests.swift
//  osaurusTests
//
//  Covers OpenAI-compatible model discovery fallbacks for providers whose
//  `/models` endpoint is absent or not OpenAI-schema-compatible.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Remote provider model discovery")
struct RemoteProviderModelDiscoveryTests {

    @Test func emptyOllamaCatalog_nullDataDecodesAsNoModels() throws {
        // Ollama with zero models pulled serializes the list as
        // `"data": null` (Go nil slice), not `[]`; that's a reachable,
        // protocol-correct server and must not read as a decode failure.
        let body = Data(#"{"object":"list","data":null}"#.utf8)

        let models = try RemoteProviderService.decodeOpenAICompatibleModelsResponse(
            data: body,
            statusCode: 200,
            provider: makeProvider()
        )

        #expect(models.isEmpty)
    }

    @Test func openAICompatibleDiscovery_usesManualModelsWhenModelsEndpointIsMissing() throws {
        let provider = makeProvider(
            manualModelIds: [" MiniMax-Text-01 ", "", "minimax-text-01"]
        )
        let body = Data(#"{"error":{"message":"not found"}}"#.utf8)

        let models = try RemoteProviderService.decodeOpenAICompatibleModelsResponse(
            data: body,
            statusCode: 404,
            provider: provider
        )

        #expect(models == ["MiniMax-Text-01"])
    }

    @Test func openResponsesDiscovery_usesManualModelsWhenModelsSchemaIsIncompatible() throws {
        let provider = makeProvider(
            providerType: .openResponses,
            manualModelIds: ["direct-chat"]
        )
        let body = Data(#"{"models":["not-openai-shape"]}"#.utf8)

        let models = try RemoteProviderService.decodeOpenAICompatibleModelsResponse(
            data: body,
            statusCode: 200,
            provider: provider
        )

        #expect(models == ["direct-chat"])
    }

    @Test func openAICompatibleDiscovery_doesNotFallbackForUnauthorizedModelsResponse() {
        let provider = makeProvider(manualModelIds: ["direct-chat"])
        let body = Data(#"{"error":{"message":"bad key"}}"#.utf8)

        #expect(throws: RemoteProviderServiceError.self) {
            try RemoteProviderService.decodeOpenAICompatibleModelsResponse(
                data: body,
                statusCode: 401,
                provider: provider
            )
        }
    }

    @Test func openAICompatibleDiscovery_doesNotFallbackWithoutManualModels() {
        let provider = makeProvider()
        let body = Data(#"{"error":{"message":"not found"}}"#.utf8)

        #expect(throws: RemoteProviderServiceError.self) {
            try RemoteProviderService.decodeOpenAICompatibleModelsResponse(
                data: body,
                statusCode: 404,
                provider: provider
            )
        }
    }

    @Test func nonOpenAICompatibleDiscovery_doesNotUseManualModelsFallback() {
        let provider = makeProvider(providerType: .anthropic, manualModelIds: ["direct-chat"])
        let body = Data(#"{"error":{"message":"not found"}}"#.utf8)

        #expect(throws: RemoteProviderServiceError.self) {
            try RemoteProviderService.decodeOpenAICompatibleModelsResponse(
                data: body,
                statusCode: 404,
                provider: provider
            )
        }
    }

    @Test func lemonadeModelsPath_canBeRepresentedByBasePath() throws {
        let provider = makeProvider(
            providerProtocol: .http,
            port: 8000,
            basePath: "/api/v1"
        )

        #expect(provider.url(for: "/models")?.absoluteString == "http://127.0.0.1:8000/api/v1/models")
    }

    @Test func modelDiscoveryRequest_carriesBoundedTimeoutAndProviderHeaders() throws {
        let url = try #require(URL(string: "http://127.0.0.1:8000/v1/models"))

        let request = RemoteProviderService.modelDiscoveryRequest(
            url: url,
            headers: ["Authorization": "Bearer test", "X-Test": "one"],
            timeout: 45
        )

        #expect(request.httpMethod == "GET")
        #expect(request.timeoutInterval == 30)
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test")
        #expect(request.value(forHTTPHeaderField: "X-Test") == "one")
    }

    @Test func modelDiscoveryTimeout_clampsInvalidAndTinyValues() {
        #expect(RemoteProviderService.modelDiscoveryTimeout(.infinity) == 30)
        #expect(RemoteProviderService.modelDiscoveryTimeout(0) == 1)
        #expect(RemoteProviderService.modelDiscoveryTimeout(10) == 10)
    }

    @Test func lemonadeModelsResponse_parsesOpenAIListWithExtraFields() throws {
        let provider = makeProvider(basePath: "/api/v1")
        let body = Data(
            """
            {
              "object": "list",
              "data": [
                {
                  "id": "lemonade-chat",
                  "object": "model",
                  "created": 0,
                  "owned_by": "lemonade",
                  "context_length": 131072,
                  "capabilities": ["chat"]
                }
              ]
            }
            """.utf8
        )

        let models = try RemoteProviderService.decodeOpenAICompatibleModelsResponse(
            data: body,
            statusCode: 200,
            provider: provider
        )

        #expect(models == ["lemonade-chat"])
    }

    @Test func lemonadeModelsResponse_ignoresFractionalSizeMetadata() throws {
        let provider = makeProvider(basePath: "/api/v1")
        let body = Data(
            """
            {
              "object": "list",
              "data": [
                {
                  "id": "Cogito-v2-llama-109B-MoE-GGUF",
                  "object": "model",
                  "created": 1234567890,
                  "owned_by": "lemonade",
                  "size": 65.3,
                  "labels": ["vision"],
                  "checkpoint": "unsloth/cogito-v2-preview-llama-109B-MoE-GGUF:Q4_K_M"
                },
                {
                  "id": "Devstral-Small-2507-GGUF",
                  "object": "model",
                  "created": 1234567890,
                  "owned_by": "lemonade",
                  "size": 14.3,
                  "suggested": true
                }
              ]
            }
            """.utf8
        )

        let models = try RemoteProviderService.decodeOpenAICompatibleModelsResponse(
            data: body,
            statusCode: 200,
            provider: provider
        )

        #expect(models == ["Cogito-v2-llama-109B-MoE-GGUF", "Devstral-Small-2507-GGUF"])
    }

    @Test func lemonadeIssuePayload_parsesMixedRecipesAndMissingSize() throws {
        let provider = makeProvider(basePath: "/api/v1")
        let body = Data(
            """
            {
              "object": "list",
              "data": [
                {
                  "checkpoint": "black-forest-labs/FLUX.2-klein-4B:flux-2-klein-4b.safetensors",
                  "checkpoints": {
                    "main": "black-forest-labs/FLUX.2-klein-4B:flux-2-klein-4b.safetensors",
                    "text_encoder": "Comfy-Org/vae-text-encorder-for-flux-klein-4b:split_files/text_encoders/qwen_3_4b.safetensors",
                    "vae": "Comfy-Org/vae-text-encorder-for-flux-klein-4b:split_files/vae/flux2-vae.safetensors"
                  },
                  "created": 1234567890,
                  "downloaded": true,
                  "id": "Flux-2-Klein-4B",
                  "image_defaults": {"cfg_scale": 1.0, "height": 1024, "steps": 4, "width": 1024},
                  "labels": ["image"],
                  "object": "model",
                  "owned_by": "lemonade",
                  "recipe": "sd-cpp",
                  "recipe_options": {"cfg_scale": 1.0, "height": 1024, "steps": 4, "width": 1024},
                  "size": 16.0,
                  "suggested": true
                },
                {
                  "checkpoint": "",
                  "checkpoints": {"main": ""},
                  "composite_models": ["gpt-oss-20b-mxfp4-GGUF", "SDXL-Turbo"],
                  "created": 1234567890,
                  "downloaded": true,
                  "id": "Lemonade Medium",
                  "labels": [],
                  "object": "model",
                  "owned_by": "lemonade",
                  "recipe": "experience",
                  "recipe_options": {},
                  "suggested": false
                },
                {
                  "checkpoint": "ggerganov/whisper.cpp:ggml-large-v3-turbo.bin",
                  "checkpoints": {
                    "main": "ggerganov/whisper.cpp:ggml-large-v3-turbo.bin",
                    "npu_cache": "amd/whisper-large-turbo-onnx-npu:ggml-large-v3-turbo-encoder-vitisai.rai"
                  },
                  "created": 1234567890,
                  "downloaded": true,
                  "id": "Whisper-Large-v3-Turbo",
                  "labels": ["audio", "transcription", "hot"],
                  "object": "model",
                  "owned_by": "lemonade",
                  "recipe": "whispercpp",
                  "recipe_options": {},
                  "size": 1.55,
                  "suggested": true
                }
              ]
            }
            """.utf8
        )

        let models = try RemoteProviderService.decodeOpenAICompatibleModelsResponse(
            data: body,
            statusCode: 200,
            provider: provider
        )

        #expect(models == ["Flux-2-Klein-4B", "Lemonade Medium", "Whisper-Large-v3-Turbo"])
    }

    @Test func vllmModelsResponse_capturesMaxModelLenAsContextLength() throws {
        let provider = makeProvider()
        let body = Data(
            """
            {
              "object": "list",
              "data": [
                {
                  "id": "DeepSeek4-Flash",
                  "object": "model",
                  "created": 1234567890,
                  "owned_by": "vllm",
                  "root": "DeepSeek4-Flash",
                  "max_model_len": 524288
                },
                {
                  "id": "no-window-model",
                  "object": "model",
                  "created": 1234567890,
                  "owned_by": "vllm"
                }
              ]
            }
            """.utf8
        )

        let discovery = try RemoteProviderService.decodeOpenAICompatibleModelsDiscovery(
            data: body,
            statusCode: 200,
            provider: provider
        )

        #expect(discovery.models == ["DeepSeek4-Flash", "no-window-model"])
        #expect(discovery.contextLengths == ["DeepSeek4-Flash": 524288])
    }

    @Test func openAICompatibleDiscovery_readsDeclaredInputModalities() throws {
        let body = Data(
            """
            {
              "data": [
                {"id": "Qwen/Qwen3.8-27B", "input_modalities": ["text", "image"],
                 "architecture": {"inputModalities": ["text", "image"]}},
                {"id": "openrouter-style", "architecture": {"input_modalities": ["Text", "Image", "Video"]}},
                {"id": "camel-only", "architecture": {"inputModalities": ["text"]}},
                {"id": "no-claim"},
                {"id": "empty-claim", "input_modalities": []},
                {"id": "off-spec", "input_modalities": "text", "architecture": "transformer"}
              ]
            }
            """.utf8
        )

        let discovery = try RemoteProviderService.decodeOpenAICompatibleModelsDiscovery(
            data: body, statusCode: 200, provider: makeProvider())

        #expect(discovery.models.count == 6)
        #expect(
            discovery.inputModalities == [
                "Qwen/Qwen3.8-27B": ["text", "image"],
                "openrouter-style": ["text", "image", "video"],
                "camel-only": ["text"],
            ])
    }

    @Test func openAICompatibleDiscovery_prefersVendorContextKeysInOrder() throws {
        let provider = makeProvider()
        let body = Data(
            """
            {
              "data": [
                {"id": "both-keys", "max_model_len": 32768, "context_length": 131072},
                {"id": "openrouter-style", "context_length": 131072},
                {"id": "llamacpp-style", "max_context_length": 8192},
                {"id": "gateway-style", "context_window": 200000},
                {"id": "window-loses-to-len", "context_window": 200000, "max_model_len": 32768},
                {"id": "zero-window", "context_length": 0}
              ]
            }
            """.utf8
        )

        let discovery = try RemoteProviderService.decodeOpenAICompatibleModelsDiscovery(
            data: body,
            statusCode: 200,
            provider: provider
        )

        #expect(
            discovery.contextLengths == [
                "both-keys": 32768,
                "openrouter-style": 131072,
                "llamacpp-style": 8192,
                "gateway-style": 200_000,
                "window-loses-to-len": 32768,
            ]
        )
    }

    @Test func offSpecContextValues_degradeToNilWithoutFailingDiscovery() throws {
        let provider = makeProvider()
        let body = Data(
            """
            {
              "data": [
                {"id": "float-window", "max_model_len": 131072.0},
                {"id": "string-window", "context_length": "32768"},
                {"id": "garbage-window", "max_model_len": "unlimited"},
                {"id": "null-window", "context_length": null}
              ]
            }
            """.utf8
        )

        let discovery = try RemoteProviderService.decodeOpenAICompatibleModelsDiscovery(
            data: body,
            statusCode: 200,
            provider: provider
        )

        #expect(
            discovery.models == [
                "float-window", "string-window", "garbage-window", "null-window",
            ]
        )
        #expect(
            discovery.contextLengths == [
                "float-window": 131072,
                "string-window": 32768,
            ]
        )
    }

    @Test func deepInfraModelsResponse_capturesNestedMetadataContextLength() throws {
        let provider = makeProvider()
        let body = Data(
            """
            {
              "object": "list",
              "data": [
                {
                  "id": "deepseek-ai/DeepSeek-V4.1-Flash",
                  "object": "model",
                  "created": 0,
                  "owned_by": "deepinfra",
                  "metadata": {
                    "context_length": 1048576,
                    "max_tokens": 163840,
                    "pricing": {"input_tokens": 0.5},
                    "tags": ["chat", "reasoning"]
                  }
                },
                {"id": "top-level-wins", "context_length": 131072, "metadata": {"context_length": 8192}},
                {"id": "string-nested", "metadata": {"context_length": "163840"}},
                {"id": "null-nested", "metadata": {"context_length": null, "max_tokens": null}},
                {"id": "zero-nested", "metadata": {"context_length": 0}},
                {"id": "max-tokens-only", "metadata": {"max_tokens": 4096}}
              ]
            }
            """.utf8
        )

        let discovery = try RemoteProviderService.decodeOpenAICompatibleModelsDiscovery(
            data: body,
            statusCode: 200,
            provider: provider
        )

        #expect(discovery.models.count == 6)
        #expect(
            discovery.contextLengths == [
                "deepseek-ai/DeepSeek-V4.1-Flash": 1_048_576,
                "top-level-wins": 131072,
                "string-nested": 163840,
            ]
        )
    }

    @Test func nonObjectMetadata_degradesToNilWithoutFailingDiscovery() throws {
        let provider = makeProvider()
        let body = Data(
            """
            {
              "data": [
                {"id": "null-metadata", "metadata": null},
                {"id": "string-metadata", "metadata": "chat"},
                {"id": "array-metadata", "metadata": ["chat"]},
                {"id": "number-metadata", "metadata": 7},
                {"id": "empty-metadata", "metadata": {}},
                {"id": "metadata-beside-window", "metadata": "chat", "max_model_len": 32768}
              ]
            }
            """.utf8
        )

        let discovery = try RemoteProviderService.decodeOpenAICompatibleModelsDiscovery(
            data: body,
            statusCode: 200,
            provider: provider
        )

        #expect(
            discovery.models == [
                "null-metadata", "string-metadata", "array-metadata", "number-metadata",
                "empty-metadata", "metadata-beside-window",
            ]
        )
        #expect(discovery.contextLengths == ["metadata-beside-window": 32768])
    }

    @Test func manualModelFallback_reportsNoContextLengths() throws {
        let provider = makeProvider(manualModelIds: ["manual-model"])
        let body = Data(#"{"error":{"message":"not found"}}"#.utf8)

        let discovery = try RemoteProviderService.decodeOpenAICompatibleModelsDiscovery(
            data: body,
            statusCode: 404,
            provider: provider
        )

        #expect(discovery.models == ["manual-model"])
        #expect(discovery.contextLengths.isEmpty)
    }

    private func makeProvider(
        providerProtocol: RemoteProviderProtocol = .https,
        port: Int? = nil,
        basePath: String = "/v1",
        providerType: RemoteProviderType = .openaiLegacy,
        manualModelIds: [String] = []
    ) -> RemoteProvider {
        RemoteProvider(
            name: "Test Provider",
            host: "127.0.0.1",
            providerProtocol: providerProtocol,
            port: port,
            basePath: basePath,
            authType: .none,
            providerType: providerType,
            manualModelIds: manualModelIds
        )
    }
}
