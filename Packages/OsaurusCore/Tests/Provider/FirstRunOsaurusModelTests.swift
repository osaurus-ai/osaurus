//
//  FirstRunOsaurusModelTests.swift
//  OsaurusCoreTests
//
//  The first-run Osaurus Cloud model: the newest DeepSeek Flash in the
//  Router catalog, never older than V4.1, with its product name.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct FirstRunOsaurusModelTests {
    private func newest(_ ids: [String]) -> String? {
        RemoteProviderManager.newestFirstRunOsaurusModelId(in: ids)
    }

    @Test
    func theFixedSlugAlone_resolvesToItself() {
        #expect(newest(["osaurus/claude-opus-5-5", "osaurus/deepseek-v4-1-flash"]) == "osaurus/deepseek-v4-1-flash")
    }

    @Test
    func aNewerFlash_wins_byVersionNotOrder() {
        #expect(
            newest(["osaurus/deepseek-v4-2-flash", "osaurus/deepseek-v4-1-flash"]) == "osaurus/deepseek-v4-2-flash")
        #expect(
            newest(["osaurus/deepseek-v4-1-flash", "osaurus/deepseek-v4-10-flash", "osaurus/deepseek-v4-9-flash"])
                == "osaurus/deepseek-v4-10-flash")
        #expect(newest(["osaurus/deepseek-v4-2-flash", "osaurus/deepseek-v5-flash"]) == "osaurus/deepseek-v5-flash")
        #expect(newest(["osaurus/venice/DeepSeek-V4-2-Flash"]) == "osaurus/venice/DeepSeek-V4-2-Flash")
    }

    @Test
    func noFlash_orOnlyARetiredOne_resolvesToNothing() {
        #expect(newest(["osaurus/claude-opus-5-5", "osaurus/gpt-6-astra"]) == nil)
        #expect(newest(["osaurus/deepseek-v4-flash", "osaurus/deepseek-v4-0-flash"]) == nil)
        #expect(newest(["osaurus/deepseek-v4-2-pro", "osaurus/deepseek-v4-x-flash", "osaurus/deepseek-v-flash"]) == nil)
    }

    @Test
    func displayName_comesFromTheId() {
        #expect(RemoteProviderManager.firstRunOsaurusModelDisplayName("osaurus/deepseek-v4-1-flash") == "DeepSeek V4.1 Flash")
        #expect(RemoteProviderManager.firstRunOsaurusModelDisplayName("osaurus/deepseek-v4-2-flash") == "DeepSeek V4.2 Flash")
        #expect(RemoteProviderManager.firstRunOsaurusModelDisplayName("osaurus/deepseek-v5-flash") == "DeepSeek V5 Flash")
        #expect(RemoteProviderManager.firstRunOsaurusModelDisplayName("osaurus/gpt-6-astra") == nil)
    }

    @Test
    func displayName_dropsABuildSuffix() {
        #expect(
            RemoteProviderManager.firstRunOsaurusModelDisplayName("osaurus/deepseek-v4-1-flash-1017")
                == "DeepSeek V4.1 Flash")
        #expect(RemoteProviderManager.firstRunOsaurusModelDisplayName("osaurus/deepseek-v4-1-flash-10") == nil)
        #expect(RemoteProviderManager.firstRunOsaurusModelDisplayName("osaurus/glm-5-2-1017") == nil)
    }

    /// A build of the Flash is not a Flash version for the first-run ledger.
    @Test
    func aBuildSuffixedFlash_isNotAFirstRunFlash() {
        #expect(!RemoteProviderManager.isFirstRunOsaurusModelId("osaurus/deepseek-v4-1-flash-1017"))
        #expect(newest(["osaurus/deepseek-v4-1-flash-1017"]) == nil)
    }

    private func router(
        _ id: String, price: Int64 = 1, context: Int = 65_536, tools: Bool = true,
        encrypted: Bool = false, upstream: String? = nil
    ) -> ModelPickerItem {
        ModelPickerItem(
            id: id, displayName: id,
            source: .remote(providerName: "Osaurus", providerId: RemoteProviderManager.osaurusRouterProviderId),
            inputPriceMicroPerMTok: price, outputPriceMicroPerMTok: price, contextLength: context,
            supportsToolCalling: tools, privacyLevel: encrypted ? .e2ee : nil,
            supportsEncryptedChat: encrypted, encryptedUpstreamModel: upstream ?? (encrypted ? id : nil))
    }

    @Test
    func theTemporaryCloudModel_isTheNewestFlash() {
        let items = [router("osaurus/deepseek-v4-1-flash"), router("osaurus/deepseek-v4-2-flash"), router("osaurus/x")]
        #expect(
            ChatSession.osaurusRouterValueCandidate(in: items, encryptedChatEnabled: true)?.id
                == "osaurus/deepseek-v4-2-flash")
    }

    @Test
    func theDefaultCloudModel_isTheProductEncryptedModel_whenEncryptedChatIsOn() {
        let items = [
            router("osaurus/deepseek-v4-2-flash", price: 1),
            router("osaurus/glm-5-2", price: 2, encrypted: true),
            router("osaurus/deepseek-v4-1-flash-1017", price: 9, encrypted: true),
        ]
        #expect(
            ChatSession.osaurusRouterValueCandidate(in: items, encryptedChatEnabled: true)?.id
                == "osaurus/deepseek-v4-1-flash-1017")
        #expect(
            ChatSession.osaurusRouterValueCandidate(in: items, encryptedChatEnabled: false)?.id
                == "osaurus/deepseek-v4-2-flash")
    }

    /// The product model also matches by its enclave-side name, so a Router
    /// id rename keeps it the default.
    @Test
    func theProductEncryptedModel_matchesByUpstreamName() {
        let items = [
            router("osaurus/glm-5-2", price: 1, encrypted: true),
            router(
                "osaurus/deepseek-flash-renamed", price: 9, encrypted: true,
                upstream: "deepseek-ai/deepseek-v4.1-flash-1017"),
        ]
        #expect(
            RemoteProviderManager.defaultEncryptedOsaurusModel(in: items, encryptedChatEnabled: true)?.id
                == "osaurus/deepseek-flash-renamed")
    }

    /// Without the product model, the cheapest encrypted model with tools and
    /// at least 32K context.
    @Test
    func withoutTheProductModel_theCheapestCapableEncryptedModelWins() {
        let items = [
            router("osaurus/deepseek-v4-2-flash", price: 1),
            router("osaurus/tiny", price: 1, context: 8_192, encrypted: true),
            router("osaurus/no-tools", price: 1, tools: false, encrypted: true),
            router("osaurus/glm-5-2", price: 5, encrypted: true),
            router("osaurus/qwen3-5-122b", price: 3, encrypted: true),
        ]
        #expect(
            RemoteProviderManager.defaultEncryptedOsaurusModel(in: items, encryptedChatEnabled: true)?.id
                == "osaurus/qwen3-5-122b")
        #expect(RemoteProviderManager.defaultEncryptedOsaurusModel(in: items, encryptedChatEnabled: false) == nil)
        #expect(
            RemoteProviderManager.defaultEncryptedOsaurusModel(
                in: [router("osaurus/deepseek-v4-2-flash")], encryptedChatEnabled: true) == nil)
    }
}
