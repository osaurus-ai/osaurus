//
//  OsaurusRouterReasoningContractTests.swift
//  osaurusTests
//
//  Router models take the reasoning levels the router publishes on `/models`,
//  never name-matched static profiles, and the encrypted route applies the
//  contract's upstream fields itself.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct OsaurusRouterReasoningContractTests {
    private static let qwenContract = #"""
        {"efforts":["none","low","medium","xhigh"],"default":"xhigh","upstream":{
          "none":{"chat_template_kwargs":{"enable_thinking":false}},
          "low":{"chat_template_kwargs":{"reasoning_effort":"low"}},
          "medium":{"chat_template_kwargs":{"reasoning_effort":"medium"}},
          "xhigh":{"chat_template_kwargs":{"reasoning_effort":"xhigh"}}}}
        """#

    private static func modelJSON(id: String, reasoning: String?) -> Data {
        let reasoningField = reasoning.map { #","reasoning":\#($0)"# } ?? ""
        return Data(
            #"""
            {"id":"\#(id)","provider":"nearai","context_length":262144,
             "input_micro_per_mtok":"1","output_micro_per_mtok":"2",
             "input_display":"$1","output_display":"$2","stale":false\#(reasoningField)}
            """#.utf8)
    }

    private static func decode(_ data: Data) throws -> OsaurusRouterModel {
        try JSONDecoder().decode(OsaurusRouterModel.self, from: data)
    }

    // MARK: Decoding

    @Test func decodesTheContractIntoCapabilities() throws {
        let model = try Self.decode(Self.modelJSON(id: "qwen-3-8-27b", reasoning: Self.qwenContract))
        let contract = try #require(model.reasoning)
        #expect(contract.efforts == ["none", "low", "medium", "xhigh"])
        #expect(contract.upstream["none"]?["chat_template_kwargs"] == .object(["enable_thinking": .bool(false)]))
        let capabilities = try #require(contract.capabilities)
        #expect(capabilities.levels.map(\.id) == ["none", "low", "medium", "xhigh"])
        #expect(capabilities.defaultLevelId == "xhigh")
    }

    @Test func olderRouterOrMalformedContractKeepsTheModel() throws {
        #expect(try Self.decode(Self.modelJSON(id: "kimi-k3", reasoning: nil)).reasoning == nil)
        let malformed = try Self.decode(Self.modelJSON(id: "kimi-k3", reasoning: #"{"efforts":"low"}"#))
        #expect(malformed.id == "kimi-k3")
        #expect(malformed.reasoning == nil)
        let empty = try Self.decode(Self.modelJSON(id: "kimi-k3", reasoning: #"{"efforts":[]}"#))
        #expect(empty.reasoning?.capabilities == nil)
    }

    @Test func unlistedDefaultIsDropped() throws {
        let model = try Self.decode(
            Self.modelJSON(id: "m", reasoning: #"{"efforts":["low"],"default":"high","upstream":{}}"#))
        #expect(model.reasoning?.defaultEffort == nil)
    }

    // MARK: Picker and profiles

    @Test func routerItemsFollowOnlyTheRouterContract() async throws {
        await RemoteProviderTestLock.shared.run {
            let routerId = RemoteProviderManager.osaurusRouterProviderId
            let suffix = UUID().uuidString.prefix(8)
            // Both ids match a static profile by name; only the router's contract may apply.
            let withContract = "osaurus/qwen-3-8-27b-\(suffix)"
            let withoutContract = "osaurus/deepseek-v4-1-flash-1017-\(suffix)"
            let metadata: [String: OsaurusRouterModel] = [
                "qwen-3-8-27b-\(suffix)": try! Self.decode(
                    Self.modelJSON(id: "qwen-3-8-27b-\(suffix)", reasoning: Self.qwenContract)),
                "deepseek-v4-1-flash-1017-\(suffix)": try! Self.decode(
                    Self.modelJSON(id: "deepseek-v4-1-flash-1017-\(suffix)", reasoning: nil)),
            ]
            #expect(ModelProfileRegistry.profile(for: withoutContract) != nil)

            let result = ModelPickerItemCache.remoteModelItems(
                providers: [
                    RemoteProviderManager.CachedProviderModels(
                        providerId: routerId, providerName: "Osaurus", providerType: .osaurusRouter,
                        host: "router.osaurus.ai", models: [withContract, withoutContract])
                ],
                codexMetadata: [:],
                osaurusRouterProviderId: routerId,
                routerMetadata: { metadata[$0] }
            )
            #expect(result.routerModelIds == [withContract, withoutContract])
            #expect(result.reasoningCapabilities[withContract]?.levels.map(\.id) == ["none", "low", "medium", "xhigh"])
            #expect(result.reasoningCapabilities[withoutContract] == nil)

            let previous = RemoteReasoningCapabilityCatalog.snapshot()
            defer { RemoteReasoningCapabilityCatalog.replaceAll(previous) }
            RemoteReasoningCapabilityCatalog.replaceAll(
                result.reasoningCapabilities, authoritative: result.routerModelIds)

            #expect(ModelProfileRegistry.profile(for: withoutContract) == nil)
            #expect(ModelProfileRegistry.reasoningCapabilities(for: withoutContract) == nil)
            #expect(ModelProfileRegistry.profile(for: withContract) == nil)
            #expect(
                ModelProfileRegistry.reasoningCapabilities(for: withContract)?.levels.map(\.id)
                    == ["none", "low", "medium", "xhigh"])
        }
    }

    // MARK: Request wire

    @Test func routerIsClosedWorldAndPassesItsEffortsThrough() {
        let router = RemoteProvider(
            name: "Osaurus", host: "router.osaurus.ai", providerProtocol: .https, port: nil,
            basePath: "/v1", authType: .none, providerType: .osaurusRouter)
        let pickerId = "\(RemoteProviderManager.pickerPrefix(for: router.name))/qwen-3-8-27b"
        #expect(!RemoteReasoningPolicy.isOpenWorldRemoteModel(modelID: pickerId, providers: [router]))

        let policy = RemoteReasoningPolicy.resolve(
            providerType: .osaurusRouter, host: "router.osaurus.ai", model: "deepseek-v4-1-flash-1017")
        #expect(policy.controls(effort: "none").effort == "none")
        #expect(policy.controls(effort: " XHigh ").effort == "xhigh")
        #expect(policy.controls(effort: nil).effort == nil)
    }

    @Test(arguments: ["none", "xhigh"])
    func plaintextRouterTurnSendsTheEffortUnchanged(effort: String) async throws {
        let service = RemoteProviderService(
            provider: RemoteProvider(
                name: "Osaurus", host: "router.osaurus.ai", providerProtocol: .https, port: nil,
                basePath: "/v1", authType: .none, providerType: .osaurusRouter),
            models: ["qwen-3-8-27b"], resolvedHeaders: [:])
        let request = await service.buildChatRequest(
            messages: [ChatMessage(role: "user", content: "hi")],
            parameters: GenerationParameters(
                temperature: 0.2, maxTokens: 256, modelOptions: ["reasoningEffort": .string(effort)]),
            model: "qwen-3-8-27b", stream: true, tools: nil, toolChoice: nil)
        let payload = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        #expect(payload["reasoning_effort"] as? String == effort)
        #expect(payload["chat_template_kwargs"] == nil)
        #expect(payload["thinking"] == nil)
    }

    @Test func encryptedInnerBodyCarriesTheContractFields() throws {
        let contract = try #require(
            try Self.decode(Self.modelJSON(id: "qwen-3-8-27b", reasoning: Self.qwenContract)).reasoning)
        let key = try TEEReplyKey.generate()
        let signer = TEEVerifiedSigner(
            address: "0x00", publicKey: key.publicKey.dropFirst(), tcbStatus: "UpToDate", advisoryIDs: [])
        let session = TEEChatSession(
            upstreamModel: "Qwen/Qwen3.8-27B",
            attestation: TEEVerifiedAttestation(upstreamModel: "Qwen/Qwen3.8-27B", model: signer, verifiedAt: Date()),
            modelPublicKey: Data(key.publicKey.dropFirst()),
            reasoning: contract)
        let plain: [String: Any] = [
            "model": "osaurus/qwen-3-8-27b", "max_tokens": 256, "stream": true,
            "reasoning_effort": "none", "messages": [["role": "user", "content": "hi"]],
        ]
        let (json, _) = try TEEChatTransport.innerRequest(plain: plain, session: session)
        let inner = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        #expect(inner["model"] as? String == "Qwen/Qwen3.8-27B")
        #expect(inner["reasoning_effort"] == nil)
        #expect((inner["chat_template_kwargs"] as? [String: Bool]) == ["enable_thinking": false])
    }

    @Test func encryptedRouteMapsTheEffortToUpstreamFields() throws {
        let contract = try #require(
            try Self.decode(Self.modelJSON(id: "qwen-3-8-27b", reasoning: Self.qwenContract)).reasoning)

        var off: [String: Any] = ["model": "Qwen/Qwen3.8-27B", "reasoning_effort": "none"]
        try TEEChatTransport.applyReasoning(to: &off, contract: contract)
        #expect(off["reasoning_effort"] == nil)
        #expect((off["chat_template_kwargs"] as? [String: Any])?["enable_thinking"] as? Bool == false)

        var low: [String: Any] = ["reasoning_effort": "low", "chat_template_kwargs": ["keep": 1]]
        try TEEChatTransport.applyReasoning(to: &low, contract: contract)
        let kwargs = try #require(low["chat_template_kwargs"] as? [String: Any])
        #expect(kwargs["reasoning_effort"] as? String == "low")
        #expect(kwargs["keep"] as? Int == 1)

        // Fails the turn instead of resending the prompt in plaintext.
        var unlisted: [String: Any] = ["model": "Qwen/Qwen3.8-27B", "reasoning_effort": "max"]
        #expect(
            throws: TEETransportError.unsupportedRequest(
                "Qwen/Qwen3.8-27B does not offer reasoning effort 'max' (offers: none, low, medium, xhigh)")
        ) {
            try TEEChatTransport.applyReasoning(to: &unlisted, contract: contract)
        }

        var noContract: [String: Any] = ["reasoning_effort": "high"]
        try TEEChatTransport.applyReasoning(to: &noContract, contract: nil)
        #expect(noContract["reasoning_effort"] as? String == "high")
    }
}
