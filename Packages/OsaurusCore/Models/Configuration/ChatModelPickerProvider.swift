//
//  ChatModelPickerProvider.swift
//  osaurus
//
//  Provider-column projection for the chat picker. Input is the real picker
//  cache (already scoped to available connections), never a provider catalog.
//

import Foundation

@MainActor
struct ChatModelPickerProvider: Identifiable, Equatable {
    enum Kind: Equatable {
        case local
        case osaurusCloud
        case connected
        case harness(HarnessKind)
    }

    let id: String
    let title: String
    let kind: Kind
    /// Selectable models for this provider. Cloud may be narrowed by an
    /// explicit shortlist; an empty shortlist must not silently show all.
    let models: [ModelPickerItem]
    /// All currently available models, including Cloud models outside the
    /// shortlist. Lets Explore use the same live data without inventing rows.
    let availableModels: [ModelPickerItem]
    /// Rows for a harness runtime column; empty for model providers.
    var harnessOptions: [ChatHarnessPickerOption] = []
    /// A Claude Code column whose CLI isn't signed in: picking a row signs
    /// in first.
    var needsSignIn = false
    /// Models whose turns go end-to-end encrypted; they lead `models`.
    var encryptedModelIDs: Set<String> = []

    var encryptedModels: [ModelPickerItem] { models.filter { encryptedModelIDs.contains($0.id) } }
    var otherModels: [ModelPickerItem] { models.filter { !encryptedModelIDs.contains($0.id) } }
    /// Section titles the model column shows: "Encrypted", plus "Other
    /// models" when both groups have rows.
    var groupTitleCount: Int {
        let encrypted = encryptedModels.count
        guard encrypted > 0 else { return 0 }
        return encrypted < models.count ? 2 : 1
    }

    var isActive: Bool { !models.isEmpty || !harnessOptions.isEmpty }
    var isLocal: Bool { kind == .local }
    var isOsaurusCloud: Bool { kind == .osaurusCloud }
    var isHarness: Bool {
        if case .harness = kind { return true }
        return false
    }
    var rowCount: Int { models.count + harnessOptions.count + (needsSignIn ? 1 : 0) }
    /// Cloud rows carry a price line, which makes them taller.
    var showsPrices: Bool { isOsaurusCloud && models.contains { $0.inputPriceMicroPerMTok != nil } }

    /// One column per registered harness runtime. `current` is the agent's
    /// runtime and Claude Code model, so a full model id the agent runs on
    /// still has a row to mark.
    ///
    /// With `availability`, a Claude Code column shows only once its CLI is
    /// known to be installed, except for the agent's current runtime, which
    /// always keeps its column so the choice stays visible and reversible.
    /// Nil skips that filter.
    static func harnessProviders(
        runtimes: [HarnessRuntime],
        current: (runtimeId: UUID, claudeModel: String)? = nil,
        availability: [UUID: HarnessRuntimeAvailability.State]? = nil
    ) -> [ChatModelPickerProvider] {
        runtimes.compactMap { runtime in
            let isCurrent = current?.runtimeId == runtime.id
            let state = availability?[runtime.id]
            if runtime.kind == .claudeCode, availability != nil, !isCurrent,
                state == nil || state == .notInstalled
            {
                return nil
            }
            let claudeModel = isCurrent ? current?.claudeModel : nil
            return ChatModelPickerProvider(
                id: "harness-\(runtime.id.uuidString)",
                title: runtime.displayName,
                kind: .harness(runtime.kind),
                models: [],
                availableModels: [],
                harnessOptions: ChatHarnessPickerOption.options(for: runtime, currentClaudeModel: claudeModel),
                needsSignIn: runtime.kind == .claudeCode && state == .needsSignIn
            )
        }
    }

    /// Pure grouping: does not connect providers, select models, or persist
    /// anything. A nil Cloud shortlist preserves the existing full catalog;
    /// a non-nil set contains exact, provider-prefixed picker model IDs.
    /// Harness columns follow the model providers, ahead of inactive
    /// Explore entries.
    static func groups(
        from items: [ModelPickerItem],
        cloudModelIDs: Set<String>? = nil,
        harnesses: [ChatModelPickerProvider] = [],
        encryptedChatEnabled: Bool = OsaurusRouter.isEncryptedChatEnabled
    ) -> [ChatModelPickerProvider] {
        let cloudID = RemoteProviderManager.osaurusRouterProviderId
        var foundation: [ModelPickerItem] = []
        var local: [ModelPickerItem] = []
        var cloud: [ModelPickerItem] = []
        var connectedModels: [String: [ModelPickerItem]] = [:]
        var connectedOrder: [(id: String, title: String)] = []

        for item in items {
            guard item.isMLXFormat, !item.isRetiredBundle else { continue }
            switch item.source {
            case .foundation:
                foundation.append(item)
            case .local:
                // The live cache already excludes encoders; retain that
                // admission rule if another chat host supplies its own items.
                guard !item.isEmbedding else { continue }
                local.append(item)
            case .imageGeneration:
                guard item.imageReady else { continue }
                local.append(item)
            case .remote(_, let providerID) where providerID == cloudID:
                cloud.append(item)
            case .remote:
                // Provider UUIDs keep same-named connections distinct.
                let key = item.source.uniqueKey
                if connectedModels[key] == nil {
                    connectedOrder.append((key, item.source.displayName))
                }
                connectedModels[key, default: []].append(item)
            }
        }

        let localModels = foundation + sorted(local)
        let cloudCatalog = encryptedFirst(sorted(cloud), enabled: encryptedChatEnabled)
        let cloudModels = cloudCatalog.filter { cloudModelIDs?.contains($0.id) ?? true }
        let localProvider = ChatModelPickerProvider(
            id: "local",
            title: "Local",
            kind: .local,
            models: localModels,
            availableModels: localModels
        )
        let cloudProvider = ChatModelPickerProvider(
            id: "remote-\(cloudID.uuidString)",
            title: "Osaurus Cloud",
            kind: .osaurusCloud,
            models: cloudModels,
            availableModels: cloudCatalog,
            encryptedModelIDs: Set(cloudCatalog.filter { $0.goesEncrypted(enabled: encryptedChatEnabled) }.map(\.id))
        )
        let connected = connectedOrder.map { entry in
            let models = sorted(connectedModels[entry.id] ?? [])
            return ChatModelPickerProvider(
                id: entry.id,
                title: entry.title,
                kind: .connected,
                models: models,
                availableModels: models
            )
        }
        return ordered(local: localProvider, cloud: cloudProvider, connected: connected, harnesses: harnesses)
    }

    /// Keep placement policy separate from membership, so changing where an
    /// inactive discovery entry sits cannot alter which models are selectable.
    private static func ordered(
        local: ChatModelPickerProvider,
        cloud: ChatModelPickerProvider,
        connected: [ChatModelPickerProvider],
        harnesses: [ChatModelPickerProvider]
    ) -> [ChatModelPickerProvider] {
        let builtIns = [local, cloud]
        return builtIns.filter(\.isActive) + connected + harnesses + builtIns.filter { !$0.isActive }
    }

    /// The Cloud browser's groups, matching the compact picker's: encrypted
    /// models, then the rest, each in `order` (name order by default).
    static nonisolated func cloudGroups(
        _ models: [ModelPickerItem],
        order: ModelPickerSortOrder,
        encryptedChatEnabled: Bool
    ) -> (encrypted: [ModelPickerItem], others: [ModelPickerItem]) {
        let byName = sorted(models)
        return (
            byName.filter { $0.goesEncrypted(enabled: encryptedChatEnabled) }.sortedByPrice(order),
            byName.filter { !$0.goesEncrypted(enabled: encryptedChatEnabled) }.sortedByPrice(order)
        )
    }

    /// Stable partition: encrypted models first, each group keeping its order.
    static nonisolated func encryptedFirst(_ models: [ModelPickerItem], enabled: Bool) -> [ModelPickerItem] {
        models.filter { $0.goesEncrypted(enabled: enabled) } + models.filter { !$0.goesEncrypted(enabled: enabled) }
    }

    private static nonisolated func sorted(_ models: [ModelPickerItem]) -> [ModelPickerItem] {
        models.sorted {
            if $0.displayName == $1.displayName { return $0.id < $1.id }
            return $0.displayName < $1.displayName
        }
    }
}
