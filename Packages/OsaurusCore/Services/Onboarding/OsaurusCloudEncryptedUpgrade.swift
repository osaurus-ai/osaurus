//
//  OsaurusCloudEncryptedUpgrade.swift
//  osaurus
//
//  Moves every stored model on the retired Osaurus Cloud default (plain
//  DeepSeek Flash, which has no encryption) to the default encrypted model,
//  once. Earlier builds pinned the Orchestrator, the starter team and the
//  other model settings to it, so their turns went out unencrypted after the
//  default changed. Runs on each Router catalog refresh until the encrypted
//  model is offered with encrypted chat on; a later pick of the old model
//  stays.
//

import Foundation

@MainActor
enum OsaurusCloudEncryptedUpgrade {
    static let appliedKey = "osaurusCloudEncryptedDefaultApplied"

    /// One stored model id and how to replace it.
    struct Slot {
        var model: String?
        var set: @MainActor (String) -> Void
    }

    /// Where stored model ids live: the Orchestrator, the Architect, the
    /// Configurator, the last-used model of custom agents with none set, the seed model
    /// for new agents, and the core and compaction models.
    struct Store {
        var slots: @MainActor () -> [Slot]

        static var live: Store {
            Store {
                var slots: [Slot] = [
                    Slot(model: DefaultAgentConfigurationStore.load().defaultModel) {
                        AgentManager.shared.updateDefaultModel(for: Agent.defaultId, model: $0)
                    },
                    Slot(model: ArchitectConfigurationStore.load().model) {
                        AgentManager.shared.updateDefaultModel(for: Agent.architectId, model: $0)
                    },
                    Slot(model: ConfiguratorConfigurationStore.load().model) { model in
                        ConfiguratorConfigurationStore.update { $0.model = model }
                    },
                ]
                for agent in AgentManager.shared.agents where !agent.isBuiltIn && agent.defaultModel == nil {
                    let id = agent.id
                    slots.append(Slot(model: agent.lastUsedModel) { AgentManager.shared.updateLastUsedModel(for: id, model: $0) })
                }
                let chat = ChatConfigurationStore.load()
                slots.append(
                    Slot(model: chat.defaultModel) { model in
                        var config = ChatConfigurationStore.load()
                        config.defaultModel = model
                        ChatConfigurationStore.save(config)
                    })
                slots.append(
                    Slot(model: chat.coreModelIdentifier) { model in
                        var config = ChatConfigurationStore.load()
                        let parts = split(model)
                        config.coreModelProvider = parts.provider
                        config.coreModelName = parts.name
                        ChatConfigurationStore.save(config)
                    })
                slots.append(
                    Slot(model: chat.compactionModelIdentifier) { model in
                        var config = ChatConfigurationStore.load()
                        let parts = split(model)
                        config.compactionModelProvider = parts.provider
                        config.compactionModelName = parts.name
                        ChatConfigurationStore.save(config)
                    })
                return slots
            }
        }
    }

    /// Moves every slot on the retired default to the default encrypted
    /// model among `routerItems`, then records that it ran. Returns how many
    /// moved; nil when it already ran or no Router model goes encrypted.
    @discardableResult
    static func apply(
        routerItems: [ModelPickerItem],
        encryptedChatEnabled: Bool = OsaurusRouter.isEncryptedChatEnabled,
        defaults: UserDefaults = .standard,
        store: Store = .live
    ) -> Int? {
        guard !defaults.bool(forKey: appliedKey),
            let target = RemoteProviderManager.defaultEncryptedOsaurusModel(
                in: routerItems, encryptedChatEnabled: encryptedChatEnabled)
        else { return nil }
        let routerPrefix = split(target.id).provider
        var moved = 0
        for slot in store.slots() {
            guard let model = slot.model, isRetiredDefault(model, routerPrefix: routerPrefix) else { continue }
            slot.set(target.id)
            moved += 1
        }
        defaults.set(true, forKey: appliedKey)
        return moved
    }

    /// Whether `modelId` is a plain DeepSeek Flash on the Router, picker
    /// prefixed as `routerPrefix`. A build such as `…-flash-1017` is not.
    nonisolated static func isRetiredDefault(_ modelId: String, routerPrefix: String?) -> Bool {
        let id = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let routerPrefix, split(id).provider?.caseInsensitiveCompare(routerPrefix) == .orderedSame else {
            return false
        }
        return RemoteProviderManager.isFirstRunOsaurusModelId(id)
    }

    /// `provider/name` split at the first slash, as the core and compaction
    /// settings store it.
    nonisolated static func split(_ modelId: String) -> (provider: String?, name: String) {
        guard let slash = modelId.firstIndex(of: "/") else { return (nil, modelId) }
        return (String(modelId[..<slash]), String(modelId[modelId.index(after: slash)...]))
    }
}
