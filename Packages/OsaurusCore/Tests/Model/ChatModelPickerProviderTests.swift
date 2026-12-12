//
//  ChatModelPickerProviderTests.swift
//  osaurusTests
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct ChatModelPickerProviderTests {
    private let providerA = UUID(uuidString: "10000000-0000-0000-0000-000000000001")!
    private let providerB = UUID(uuidString: "10000000-0000-0000-0000-000000000002")!

    private func remote(_ id: String, providerID: UUID, name: String) -> ModelPickerItem {
        ModelPickerItem(id: id, displayName: id, source: .remote(providerName: name, providerId: providerID))
    }

    private func cloud(_ id: String) -> ModelPickerItem {
        remote(id, providerID: RemoteProviderManager.osaurusRouterProviderId, name: "Osaurus")
    }

    private func encryptedCloud(_ id: String) -> ModelPickerItem {
        ModelPickerItem(
            id: id, displayName: id,
            source: .remote(providerName: "Osaurus", providerId: RemoteProviderManager.osaurusRouterProviderId),
            privacyLevel: .e2ee, supportsEncryptedChat: true, encryptedUpstreamModel: "upstream/\(id)")
    }

    @Test func encryptedCloudModelsLeadAndFormTheirOwnGroup() {
        let items = [cloud("osaurus/a-plain"), encryptedCloud("osaurus/z-sealed"), cloud("osaurus/b-plain")]
        let on = ChatModelPickerProvider.groups(from: items, encryptedChatEnabled: true)
            .first { $0.isOsaurusCloud }!
        #expect(on.models.first?.id == "osaurus/z-sealed")
        #expect(on.encryptedModelIDs == ["osaurus/z-sealed"])
        #expect(on.encryptedModels.map(\.id) == ["osaurus/z-sealed"])
        #expect(Set(on.otherModels.map(\.id)) == ["osaurus/a-plain", "osaurus/b-plain"])
        #expect(on.groupTitleCount == 2)

        let off = ChatModelPickerProvider.groups(from: items, encryptedChatEnabled: false)
            .first { $0.isOsaurusCloud }!
        #expect(off.encryptedModelIDs.isEmpty)
        #expect(off.groupTitleCount == 0)
        #expect(off.models.first?.id != "osaurus/z-sealed")
    }

    @Test func onlyEncryptedModels_showOneGroupTitle() {
        let cloudGroup = ChatModelPickerProvider.groups(
            from: [encryptedCloud("osaurus/a"), encryptedCloud("osaurus/b")], encryptedChatEnabled: true
        ).first { $0.isOsaurusCloud }!
        #expect(cloudGroup.groupTitleCount == 1)
    }

    /// The Cloud browser lists encrypted models first until a column is
    /// sorted; then the column orders every row, and a model missing the
    /// sorted value stays last in either direction.
    @Test func cloudBrowserRowsSortByColumn() {
        func priced(_ id: String, _ input: Int64?, context: Int? = nil, encrypted: Bool = false) -> ModelPickerItem {
            ModelPickerItem(
                id: id, displayName: id,
                source: .remote(providerName: "Osaurus", providerId: RemoteProviderManager.osaurusRouterProviderId),
                inputPriceMicroPerMTok: input, outputPriceMicroPerMTok: input.map { 5_000_000 - $0 },
                contextLength: context,
                privacyLevel: encrypted ? .e2ee : nil, supportsEncryptedChat: encrypted,
                encryptedUpstreamModel: encrypted ? "upstream/\(id)" : nil)
        }
        let items = [
            priced("c-cheap", 100_000, context: 32_000), priced("a-dear", 3_000_000, context: 1_000_000),
            priced("b-unpriced", nil),
            priced("y-sealed-dear", 900_000, encrypted: true), priced("z-sealed-cheap", 50_000, encrypted: true),
        ]
        func rows(_ key: CloudModelSortKey? = nil, ascending: Bool = true, encrypted: Bool = true) -> [String] {
            ChatModelPickerProvider.cloudBrowserRows(
                items, sort: key.map { ($0, ascending) }, encryptedChatEnabled: encrypted
            ).map(\.id)
        }

        #expect(rows() == ["y-sealed-dear", "z-sealed-cheap", "a-dear", "b-unpriced", "c-cheap"])
        #expect(rows(encrypted: false) == ["a-dear", "b-unpriced", "c-cheap", "y-sealed-dear", "z-sealed-cheap"])
        #expect(rows(.name, ascending: false) == ["z-sealed-cheap", "y-sealed-dear", "c-cheap", "b-unpriced", "a-dear"])
        #expect(rows(.input) == ["z-sealed-cheap", "c-cheap", "y-sealed-dear", "a-dear", "b-unpriced"])
        #expect(rows(.input, ascending: false) == ["a-dear", "y-sealed-dear", "c-cheap", "z-sealed-cheap", "b-unpriced"])
        // Output prices run opposite to input here, so the order flips.
        #expect(rows(.output) == ["a-dear", "y-sealed-dear", "c-cheap", "z-sealed-cheap", "b-unpriced"])
        // Unknown context sorts last, keeping name order among those rows.
        #expect(rows(.context, ascending: false) == ["a-dear", "c-cheap", "b-unpriced", "y-sealed-dear", "z-sealed-cheap"])
    }

    @Test func cloudRowsShowPricesOnlyWhenTheCatalogIsPriced() {
        let unpriced = ChatModelPickerProvider.groups(from: [cloud("osaurus/a")], encryptedChatEnabled: true)
            .first { $0.isOsaurusCloud }!
        #expect(!unpriced.showsPrices)
        let pricedItem = ModelPickerItem(
            id: "osaurus/b", displayName: "b",
            source: .remote(providerName: "Osaurus", providerId: RemoteProviderManager.osaurusRouterProviderId),
            inputPriceMicroPerMTok: 290_000)
        let priced = ChatModelPickerProvider.groups(from: [pricedItem], encryptedChatEnabled: true)
            .first { $0.isOsaurusCloud }!
        #expect(priced.showsPrices)
    }

    /// The shortlist keeps the encrypted-first order too.
    @Test func cloudShortlistKeepsEncryptedFirst() {
        let items = [cloud("osaurus/a-plain"), encryptedCloud("osaurus/z-sealed")]
        let cloudGroup = ChatModelPickerProvider.groups(
            from: items, cloudModelIDs: ["osaurus/a-plain", "osaurus/z-sealed"], encryptedChatEnabled: true
        ).first { $0.isOsaurusCloud }!
        #expect(cloudGroup.models.map(\.id) == ["osaurus/z-sealed", "osaurus/a-plain"])
    }

    @Test func emptyCacheRetainsOnlyInactiveDiscoveryEntries() {
        let groups = ChatModelPickerProvider.groups(from: [])
        #expect(groups.map(\.kind) == [.local, .osaurusCloud])
        #expect(groups.allSatisfy { !$0.isActive && $0.models.isEmpty && $0.availableModels.isEmpty })
    }

    @Test func activeBuiltInsLeadAndConnectionsKeepTheirIncomingOrder() {
        let groups = ChatModelPickerProvider.groups(from: [
            remote("b/model", providerID: providerB, name: "Provider B"),
            cloud("osaurus/model"),
            remote("a/model", providerID: providerA, name: "Provider A"),
            .foundation(),
        ])
        #expect(groups.map(\.title) == ["Local", "Osaurus Cloud", "Provider B", "Provider A"])
        #expect(groups.allSatisfy { $0.isActive })
    }

    @Test func cloudWithoutLocalLeadsConnectionsAndInactiveLocalMovesLast() {
        let groups = ChatModelPickerProvider.groups(from: [
            remote("a/model", providerID: providerA, name: "Provider A"),
            cloud("osaurus/model"),
        ])
        #expect(groups.map(\.kind) == [.osaurusCloud, .connected, .local])
        #expect(groups.last?.isActive == false)
    }

    @Test func inactiveBuiltInsFollowRealConnectionsInLocalThenCloudOrder() {
        let groups = ChatModelPickerProvider.groups(from: [
            remote("a/model", providerID: providerA, name: "Provider A")
        ])
        #expect(groups.map(\.kind) == [.connected, .local, .osaurusCloud])
        #expect(groups.filter { $0.kind == .connected }.count == 1)
    }

    @Test func cloudUsesProviderIdentityEvenWhenRenamedOrImpersonatedByTitle() {
        let realCloud = remote(
            "renamed/model", providerID: RemoteProviderManager.osaurusRouterProviderId, name: "My Cloud"
        )
        let sameTitle = remote("another/model", providerID: providerA, name: "Osaurus")
        let groups = ChatModelPickerProvider.groups(from: [sameTitle, realCloud])
        #expect(groups.first?.kind == .osaurusCloud)
        #expect(groups.first?.models == [realCloud])
        #expect(groups.first?.title == "Osaurus Cloud")
        #expect(groups.first { $0.kind == .connected }?.models == [sameTitle])
    }

    @Test func explicitCloudShortlistIntersectsAvailableModelsWithoutAddingStaleIDs() {
        let chosen = cloud("osaurus/chosen")
        let hidden = cloud("osaurus/other")
        let otherProvider = remote("osaurus/chosen", providerID: providerA, name: "Separate Route")
        let groups = ChatModelPickerProvider.groups(
            from: [hidden, otherProvider, chosen],
            cloudModelIDs: [chosen.id, "osaurus/no-longer-available"]
        )
        let cloudGroup = groups.first { $0.isOsaurusCloud }
        #expect(cloudGroup?.models == [chosen])
        #expect(cloudGroup?.availableModels == [chosen, hidden])
        #expect(groups.first { $0.kind == .connected }?.models == [otherProvider])
    }

    @Test func nilAndEmptyCloudShortlistsHaveDifferentMeaning() {
        let model = cloud("osaurus/model")
        let all = ChatModelPickerProvider.groups(from: [model])
        let none = ChatModelPickerProvider.groups(from: [model], cloudModelIDs: [])
        #expect(all.first?.models == [model])
        #expect(all.first?.isActive == true)
        #expect(none.map(\.kind) == [.local, .osaurusCloud])
        #expect(none.last?.models.isEmpty == true)
        #expect(none.last?.availableModels == [model])
        #expect(none.last?.isActive == false)
    }

    @Test func localIncludesFoundationAndReadyImagesButRejectsUnusableBundles() {
        let regular = ModelPickerItem(id: "mlx/zeta", displayName: "Zeta", source: .local)
        let image = ModelPickerItem(
            id: "image/alpha", displayName: "Alpha", source: .imageGeneration, imageReady: true
        )
        let incompleteImage = ModelPickerItem(id: "image/missing", displayName: "Missing", source: .imageGeneration)
        let nonMLX = ModelPickerItem(id: "gguf", displayName: "GGUF", source: .local, isMLXFormat: false)
        let encoder = ModelPickerItem(id: "encoder", displayName: "Encoder", source: .local, isEmbedding: true)
        let retired = ModelPickerItem(
            id: "OsaurusAI/Osaurus-AppleScript-16B-A4B-JANG_4M", displayName: "Scripts", source: .local
        )
        let groups = ChatModelPickerProvider.groups(
            from: [regular, incompleteImage, nonMLX, encoder, retired, image, .foundation()]
        )
        #expect(groups.first?.models.map(\.id) == ["foundation", "image/alpha", "mlx/zeta"])
        #expect(groups.first?.availableModels == groups.first?.models)
    }

    @Test func groupingPreservesRouteIDsSourcesAndMetadataAcrossProviders() {
        let first = ModelPickerItem(
            id: "same/model", displayName: "Zeta", source: .remote(providerName: "Same Name", providerId: providerA),
            contextLength: 64_000,
            reasoningCapabilities: ModelReasoningCapabilities(levels: [.init(id: "high")], defaultLevelId: "high")
        )
        let second = remote("same/model", providerID: providerB, name: "Same Name")
        let input = [first, second]
        let groups = ChatModelPickerProvider.groups(from: input)
        let connected = groups.filter { $0.kind == .connected }
        #expect(connected.count == 2)
        #expect(Set(connected.map(\.id)).count == 2)
        #expect(connected.flatMap(\.models) == input)
        #expect(groups.first { $0.isLocal }?.models.isEmpty == true)
    }
}
