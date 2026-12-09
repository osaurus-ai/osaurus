//
//  FavoriteModelsStoreStarterSeedTests.swift
//  osaurusTests
//
//  Pins the one-time Osaurus Cloud starter favourites: new users start with
//  the encrypted models (the default one first, up to three) or, without
//  any, DeepSeek V4.1 Flash, then Claude Opus 5.5, GPT-6 Astra and Gemini 4
//  Neon; users who already curated favourites are never touched; models the
//  Router adds later still land; a removed starter is not re-seeded.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct FavoriteModelsStoreStarterSeedTests {

    private static let routerSourceKey =
        "remote-\(RemoteProviderManager.osaurusRouterProviderId.uuidString)"

    private static let fullCatalog = [
        "osaurus/gpt-6-astra",
        "osaurus/claude-opus-5-5",
        "osaurus/deepseek-v4-1-flash",
        "osaurus/claude-sonnet-5",
        "osaurus/gemini-4-neon",
    ]

    /// Encrypted models, cheapest first, as `RemoteProviderManager` passes them.
    private static let encrypted = [
        "osaurus/qwen3-5-122b-a10b",
        "osaurus/glm-5-2",
        "osaurus/deepseek-v4-1-flash-1017",
        "osaurus/gpt-oss-120b",
    ]

    private func makeStore() -> (FavoriteModelsStore, UserDefaults) {
        let suite = "ai.osaurus.tests.favorites-seed.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (FavoriteModelsStore(userDefaults: defaults), defaults)
    }

    private func key(_ modelId: String) -> String {
        FavoriteModelsStore.key(sourceKey: Self.routerSourceKey, modelId: modelId)
    }

    @Test func starterSlugsLeadWithFirstRunModel() {
        #expect(
            FavoriteModelsStore.starterOsaurusCloudSlugs == [
                "deepseek-v4-1-flash", "claude-opus-5-5", "gpt-6-astra", "gemini-4-neon",
            ]
        )
        #expect(
            FavoriteModelsStore.starterOsaurusCloudSlugs.first
                == RemoteProviderManager.firstRunOsaurusModelSlug
        )
    }

    /// Empty store + full catalog: every starter seeded in starter order (not
    /// catalog order), keyed to the Router source.
    @Test func emptyStoreSeedsAllStartersInOrder() {
        let (store, _) = makeStore()
        store.seedStarterFavoritesIfNeeded(
            routerModelIds: Self.fullCatalog,
            routerSourceKey: Self.routerSourceKey
        )

        #expect(
            store.favoriteKeys == [
                key("osaurus/deepseek-v4-1-flash"),
                key("osaurus/claude-opus-5-5"),
                key("osaurus/gpt-6-astra"),
                key("osaurus/gemini-4-neon"),
            ]
        )
        #expect(store.seededStarterSlugs == FavoriteModelsStore.starterOsaurusCloudSlugs)

        // Idempotent.
        store.seedStarterFavoritesIfNeeded(
            routerModelIds: Self.fullCatalog,
            routerSourceKey: Self.routerSourceKey
        )
        #expect(store.favoriteKeys.count == 4)
    }

    /// With encrypted models offered they take the first-run slot: the
    /// default encrypted model first, then the cheapest others, three at
    /// most, and no DeepSeek Flash.
    @Test func encryptedModelsLeadTheStarters_defaultFirst_capped() {
        let (store, _) = makeStore()
        store.seedStarterFavoritesIfNeeded(
            routerModelIds: Self.fullCatalog + Self.encrypted,
            encryptedModelIds: Self.encrypted,
            routerSourceKey: Self.routerSourceKey
        )
        #expect(
            store.favoriteKeys == [
                key("osaurus/deepseek-v4-1-flash-1017"),
                key("osaurus/qwen3-5-122b-a10b"),
                key("osaurus/glm-5-2"),
                key("osaurus/claude-opus-5-5"),
                key("osaurus/gpt-6-astra"),
                key("osaurus/gemini-4-neon"),
            ]
        )
        #expect(!store.isFavorite(key("osaurus/deepseek-v4-1-flash")))
        #expect(!store.isFavorite(key("osaurus/gpt-oss-120b")))
    }

    /// The cap holds across catalog refreshes: a cheaper encrypted model that
    /// arrives later is not added as a fourth encrypted starter.
    @Test func laterCheaperEncryptedModelDoesNotExceedTheCap() {
        let (store, _) = makeStore()
        store.seedStarterFavoritesIfNeeded(
            routerModelIds: Self.fullCatalog + Self.encrypted,
            encryptedModelIds: Self.encrypted,
            routerSourceKey: Self.routerSourceKey
        )
        let cheaper = ["osaurus/llama-5-8b"] + Self.encrypted
        store.seedStarterFavoritesIfNeeded(
            routerModelIds: Self.fullCatalog + cheaper,
            encryptedModelIds: cheaper,
            routerSourceKey: Self.routerSourceKey
        )
        #expect(!store.isFavorite(key("osaurus/llama-5-8b")))
        #expect(store.favoriteKeys.count == 6)
    }

    @Test func encryptedStarterSlugs_moveDefaultFirst_dedupe_cap() {
        #expect(
            FavoriteModelsStore.encryptedStarterSlugs(Self.encrypted) == [
                "deepseek-v4-1-flash-1017", "qwen3-5-122b-a10b", "glm-5-2",
            ]
        )
        #expect(
            FavoriteModelsStore.encryptedStarterSlugs(["osaurus/glm-5-2", "GLM-5-2", "osaurus/gpt-oss-120b"])
                == ["glm-5-2", "gpt-oss-120b"]
        )
        #expect(FavoriteModelsStore.encryptedStarterSlugs([]).isEmpty)
    }

    /// An existing user with their own favourites is left alone, and the
    /// ledger is fully populated so a later catalog never seeds either.
    @Test func existingFavoritesAreNeverTouched() {
        let (store, _) = makeStore()
        let mine = key("osaurus/claude-sonnet-5")
        store.add(mine)

        store.seedStarterFavoritesIfNeeded(
            routerModelIds: Self.fullCatalog,
            routerSourceKey: Self.routerSourceKey
        )
        #expect(store.favoriteKeys == [mine])
        #expect(store.seededStarterSlugs == FavoriteModelsStore.starterOsaurusCloudSlugs)

        store.seedStarterFavoritesIfNeeded(
            routerModelIds: Self.fullCatalog,
            routerSourceKey: Self.routerSourceKey
        )
        #expect(store.favoriteKeys == [mine])
    }

    /// A starter the Router does not offer yet stays pending and is appended
    /// exactly once when a later catalog includes it.
    @Test func missingStarterLandsOnLaterCatalog() {
        let (store, _) = makeStore()
        let withoutOpus = Self.fullCatalog.filter { !$0.contains("opus") }

        store.seedStarterFavoritesIfNeeded(
            routerModelIds: withoutOpus,
            routerSourceKey: Self.routerSourceKey
        )
        #expect(
            store.favoriteKeys == [
                key("osaurus/deepseek-v4-1-flash"),
                key("osaurus/gpt-6-astra"),
                key("osaurus/gemini-4-neon"),
            ]
        )
        #expect(store.seededStarterSlugs == ["deepseek-v4-1-flash", "gpt-6-astra", "gemini-4-neon"])

        store.seedStarterFavoritesIfNeeded(
            routerModelIds: Self.fullCatalog,
            routerSourceKey: Self.routerSourceKey
        )
        #expect(
            store.favoriteKeys == [
                key("osaurus/deepseek-v4-1-flash"),
                key("osaurus/gpt-6-astra"),
                key("osaurus/gemini-4-neon"),
                key("osaurus/claude-opus-5-5"),
            ]
        )
        #expect(
            store.seededStarterSlugs == ["deepseek-v4-1-flash", "gpt-6-astra", "gemini-4-neon", "claude-opus-5-5"])

        store.seedStarterFavoritesIfNeeded(
            routerModelIds: Self.fullCatalog,
            routerSourceKey: Self.routerSourceKey
        )
        #expect(store.favoriteKeys.count == 4)
    }

    /// Once seeded, a starter the user removed is not re-added by the next
    /// catalog arrival — the ledger, not the favourites list, is the gate.
    @Test func removedStarterIsNotReseeded() {
        let (store, _) = makeStore()
        store.seedStarterFavoritesIfNeeded(
            routerModelIds: Self.fullCatalog,
            routerSourceKey: Self.routerSourceKey
        )
        store.remove(key("osaurus/gpt-6-astra"))
        #expect(store.favoriteKeys.count == 3)

        store.seedStarterFavoritesIfNeeded(
            routerModelIds: Self.fullCatalog,
            routerSourceKey: Self.routerSourceKey
        )
        #expect(!store.isFavorite(key("osaurus/gpt-6-astra")))
        #expect(store.favoriteKeys.count == 3)
    }

    /// Matching is by final path component, case-insensitively, so both the
    /// picker-prefixed id and a bare id resolve; the favourite key keeps the
    /// id exactly as the catalog spelled it.
    @Test func slugMatchingIgnoresPrefixAndCase() {
        let (store, _) = makeStore()
        store.seedStarterFavoritesIfNeeded(
            routerModelIds: ["GPT-6-Astra", "osaurus/venice/Deepseek-V4-1-Flash"],
            routerSourceKey: Self.routerSourceKey
        )
        #expect(store.isFavorite(key("GPT-6-Astra")))
        #expect(store.isFavorite(key("osaurus/venice/Deepseek-V4-1-Flash")))
        #expect(store.seededStarterSlugs == ["deepseek-v4-1-flash", "gpt-6-astra"])

        #expect(FavoriteModelsStore.slug(of: "osaurus/deepseek-v4-1-flash") == "deepseek-v4-1-flash")
        #expect(FavoriteModelsStore.slug(of: "gpt-6-astra") == "gpt-6-astra")
    }

    /// The first-run slot follows the newest DeepSeek Flash the Router
    /// offers, and a Flash already seeded fills it, so a newer version never
    /// adds a second Flash favourite.
    @Test func firstRunSlotSeedsTheNewestFlash_once() {
        let (store, _) = makeStore()
        let newer = Self.fullCatalog + ["osaurus/deepseek-v4-2-flash"]
        store.seedStarterFavoritesIfNeeded(routerModelIds: newer, routerSourceKey: Self.routerSourceKey)
        #expect(store.favoriteKeys.first == key("osaurus/deepseek-v4-2-flash"))
        #expect(!store.isFavorite(key("osaurus/deepseek-v4-1-flash")))
        #expect(store.seededStarterSlugs.first == "deepseek-v4-2-flash")

        let (seeded, _) = makeStore()
        seeded.seedStarterFavoritesIfNeeded(routerModelIds: Self.fullCatalog, routerSourceKey: Self.routerSourceKey)
        seeded.seedStarterFavoritesIfNeeded(
            routerModelIds: Self.fullCatalog + ["osaurus/deepseek-v5-flash"], routerSourceKey: Self.routerSourceKey)
        #expect(seeded.favoriteKeys.count == 4)
        #expect(!seeded.isFavorite(key("osaurus/deepseek-v5-flash")))
    }

    /// The ledger survives a store re-init on the same defaults, so a relaunch
    /// does not seed again.
    @Test func ledgerPersistsAcrossStoreInstances() {
        let (store, defaults) = makeStore()
        store.seedStarterFavoritesIfNeeded(
            routerModelIds: Self.fullCatalog,
            routerSourceKey: Self.routerSourceKey
        )
        store.remove(key("osaurus/claude-opus-5-5"))

        let relaunched = FavoriteModelsStore(userDefaults: defaults)
        relaunched.seedStarterFavoritesIfNeeded(
            routerModelIds: Self.fullCatalog,
            routerSourceKey: Self.routerSourceKey
        )
        #expect(relaunched.favoriteKeys.count == 3)
        #expect(!relaunched.isFavorite(key("osaurus/claude-opus-5-5")))
    }
}
