//
//  OsaurusCloudEncryptedUpgradeTests.swift
//  osaurusTests
//
//  Stored models on the retired unencrypted Cloud default move to the
//  default encrypted model once; everything else stays.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct OsaurusCloudEncryptedUpgradeTests {
    private static let encryptedId = "osaurus/deepseek-v4-1-flash-1017"

    private final class Box {
        var models: [String: String?]
        init(_ models: [String: String?]) { self.models = models }
    }

    private func store(_ box: Box) -> OsaurusCloudEncryptedUpgrade.Store {
        OsaurusCloudEncryptedUpgrade.Store {
            box.models.keys.sorted().map { key in
                OsaurusCloudEncryptedUpgrade.Slot(model: box.models[key] ?? nil) { box.models[key] = $0 }
            }
        }
    }

    private func defaults() -> UserDefaults {
        let name = "osaurus-cloud-encrypted-upgrade-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func router(_ id: String, encrypted: Bool) -> ModelPickerItem {
        ModelPickerItem(
            id: id, displayName: id,
            source: .remote(providerName: "Osaurus", providerId: RemoteProviderManager.osaurusRouterProviderId),
            inputPriceMicroPerMTok: 1, outputPriceMicroPerMTok: 1, contextLength: 65_536,
            supportsToolCalling: true, privacyLevel: encrypted ? .e2ee : nil,
            supportsEncryptedChat: encrypted,
            encryptedUpstreamModel: encrypted ? RemoteProviderManager.defaultEncryptedOsaurusUpstreamModel : nil)
    }

    private var catalog: [ModelPickerItem] {
        [router("osaurus/deepseek-v4-1-flash", encrypted: false), router(Self.encryptedId, encrypted: true)]
    }

    @Test func movesEveryStoredOldDefault() {
        let box = Box([
            "orchestrator": "osaurus/deepseek-v4-1-flash",
            "scout": "osaurus/deepseek-v4-1-flash",
            "architect": "osaurus/deepseek-v4-2-flash",
            "seed": "osaurus/deepseek-v4-1-flash",
            "core": " osaurus/deepseek-v4-1-flash ",
        ])
        let moved = OsaurusCloudEncryptedUpgrade.apply(
            routerItems: catalog, encryptedChatEnabled: true, defaults: defaults(), store: store(box))
        #expect(moved == 5)
        #expect(box.models.values.allSatisfy { $0 == Self.encryptedId })
    }

    @Test func leavesOtherModelsAlone() {
        let box = Box([
            "claude": "osaurus/claude-opus-5-5",
            "build": Self.encryptedId,
            "local": "mlx-community/deepseek-v4-1-flash",
            "byok": "openrouter/deepseek-v4-1-flash",
            "unset": nil,
        ])
        let before = box.models
        let moved = OsaurusCloudEncryptedUpgrade.apply(
            routerItems: catalog, encryptedChatEnabled: true, defaults: defaults(), store: store(box))
        #expect(moved == 0)
        #expect(box.models == before)
    }

    @Test func waitsForEncryptionAndAnEncryptedModel() {
        let box = Box(["scout": "osaurus/deepseek-v4-1-flash"])
        let defaults = defaults()
        #expect(
            OsaurusCloudEncryptedUpgrade.apply(
                routerItems: catalog, encryptedChatEnabled: false, defaults: defaults, store: store(box)) == nil)
        #expect(
            OsaurusCloudEncryptedUpgrade.apply(
                routerItems: [router("osaurus/deepseek-v4-1-flash", encrypted: false)],
                encryptedChatEnabled: true, defaults: defaults, store: store(box)) == nil)
        #expect(box.models["scout"] == "osaurus/deepseek-v4-1-flash")
        #expect(!defaults.bool(forKey: OsaurusCloudEncryptedUpgrade.appliedKey))

        #expect(
            OsaurusCloudEncryptedUpgrade.apply(
                routerItems: catalog, encryptedChatEnabled: true, defaults: defaults, store: store(box)) == 1)
        #expect(box.models["scout"] == Self.encryptedId)
    }

    @Test func runsOnlyOnce() {
        let defaults = defaults()
        let first = Box(["scout": "osaurus/deepseek-v4-1-flash"])
        _ = OsaurusCloudEncryptedUpgrade.apply(
            routerItems: catalog, encryptedChatEnabled: true, defaults: defaults, store: store(first))
        let later = Box(["scout": "osaurus/deepseek-v4-1-flash"])
        #expect(
            OsaurusCloudEncryptedUpgrade.apply(
                routerItems: catalog, encryptedChatEnabled: true, defaults: defaults, store: store(later)) == nil)
        #expect(later.models["scout"] == "osaurus/deepseek-v4-1-flash")
    }

    @Test func splitsProviderAndName() {
        let router = OsaurusCloudEncryptedUpgrade.split(Self.encryptedId)
        #expect(router.provider == "osaurus")
        #expect(router.name == "deepseek-v4-1-flash-1017")
        let local = OsaurusCloudEncryptedUpgrade.split("foundation")
        #expect(local.provider == nil)
        #expect(local.name == "foundation")
    }
}
