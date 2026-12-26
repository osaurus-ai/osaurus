//
//  ModelOptionsSnapshot.swift
//  osaurus
//
//  The composer picker's "Model Options" section as data, for the paired
//  phone (docs/MOBILE_PROTOCOL.md §12.3). Mirrors FloatingInputCard's
//  `modelPickerOptionsControl`: the semantic Thinking row, then every other
//  option the model's profile or live catalog exposes. Reads and writes the
//  same per-model `ModelOptionsStore` the Mac composer does, which is also
//  what ChatEngine applies to agent runs.
//

import Foundation

struct ModelOptionsSnapshot: Encodable, Equatable {
    struct Thinking: Encodable, Equatable {
        /// Effective state: the explicit choice, else the model's default.
        let enabled: Bool
        /// Whether an explicit choice is stored (false shows "Default").
        let explicit: Bool
        /// Offers Default / On / Off rather than a plain switch.
        let tristate: Bool
    }

    struct Segment: Encodable, Equatable {
        let id: String
        let label: String
        /// Catalog copy for an effort level, when the provider publishes it.
        let description: String?
    }

    struct Option: Encodable, Equatable {
        let id: String
        let label: String
        let icon: String?
        let help: String?
        /// `segmented | toggle`
        let kind: String
        let segments: [Segment]?
        /// Effective segment id (segmented).
        let selected: String?
        /// Effective state (toggle).
        let on: Bool?
        let explicit: Bool
    }

    let model: String
    let thinking: Thinking?
    let options: [Option]

    /// Option id the phone sends to set the semantic Thinking row.
    static let thinkingOptionId = "thinking"

    enum ApplyError: Error {
        case unknownOption
        case invalidValue
    }

    /// Option id of the Native MTP row, the composer's
    /// `FloatingInputCard.nativeMTPOptionID`.
    static let nativeMTPOptionId = "nativeMTPDepth"

    /// What the model's bundle offers for Native MTP, as composer selection
    /// reads it: nil without an MTP head, `blocked` when its tuning artifact
    /// refuses MTP.
    struct NativeMTP: Equatable, Sendable {
        let blocked: Bool
        /// The bundle is in the family the default turns on (Qwen3.8 Flash-Next, Hy4.1 DFly2, etc.):
        /// under `mtp.mode == .familyDefault` it runs Adaptive without a user choice.
        var familyDefaultOn: Bool = false
        /// Method badge (`"DFly 2"`, `"DFlash 2"`, `"DSpark"`, `"Native MTP"`, etc.) shown in picker rows.
        var methodBadge: String? = nil

        /// File-only bundle inspection; run it off the main thread.
        static func inspect(model: String) -> NativeMTP? {
            guard let status = ModelRuntime.inspectLoadingModelMTP(name: model),
                status.speculationAvailable
            else { return nil }
            return NativeMTP(
                blocked: status.speculationBlocked,
                familyDefaultOn: status.familyDefaultOn,
                methodBadge: status.speculationMethodBadge)
        }
    }

    /// Built after `LocalReasoningCapability.resolveForDispatch` so local
    /// bundles report their real thinking / effort contract, not the cold
    /// main-thread miss.
    @MainActor
    static func make(for model: String, nativeMTP: NativeMTP? = nil) -> ModelOptionsSnapshot {
        let values = ModelProfileRegistry.normalizedOptions(
            for: model,
            persisted: ModelOptionsStore.shared.loadOptions(for: model)
        )
        let capabilities = reasoningCapabilities(for: model)
        let thinkingId = ModelProfileRegistry.profile(for: model)?.thinkingOption?.id
        let definitions = ModelProfileRegistry.options(for: model)

        var thinking: Thinking?
        if let thinkingId, definitions.contains(where: { $0.id == thinkingId }) {
            let capability = LocalReasoningCapability.capability(forModelId: model)
            // Phone chats run as agent chats, so the agent reasoning default
            // applies, as it does in a tool-capable Mac chat.
            thinking = Thinking(
                enabled: AgentReasoningPolicy.effectiveEnableThinkingForPresentation(
                    isAgentOrToolRequest: true,
                    modelOptions: values,
                    capability: capability
                ),
                explicit: ModelProfileRegistry.thinkingEnabled(for: model, values: values) != nil,
                tristate: capability.preservesOmittedThinking
            )
        }

        // Display-only defaults: the catalog default for effort, otherwise
        // the static profile's.
        var defaults = ModelProfileRegistry.defaults(for: model)
        if let capabilities {
            defaults = [:]
            if let level = capabilities.defaultLevelId {
                defaults["reasoningEffort"] = .string(level)
            }
        }

        let options = definitions.filter { $0.id != thinkingId }.map { definition -> Option in
            let explicit = values[definition.id] != nil
            switch definition.kind {
            case .segmented(let segments):
                let levels = definition.id == "reasoningEffort" ? capabilities?.levels : nil
                return Option(
                    id: definition.id,
                    label: definition.label,
                    icon: definition.icon,
                    help: definition.help,
                    kind: "segmented",
                    segments: segments.map { segment in
                        Segment(
                            id: segment.id,
                            label: segment.label,
                            description: levels?.first { $0.id == segment.id }?.description
                        )
                    },
                    selected: values[definition.id]?.stringValue
                        ?? defaults[definition.id]?.stringValue
                        ?? segments.first?.id,
                    on: nil,
                    explicit: explicit
                )
            case .toggle(let defaultValue):
                return Option(
                    id: definition.id,
                    label: definition.label,
                    icon: definition.icon,
                    help: definition.help,
                    kind: "toggle",
                    segments: nil,
                    selected: nil,
                    on: values[definition.id]?.boolValue
                        ?? defaults[definition.id]?.boolValue
                        ?? defaultValue,
                    explicit: explicit
                )
            }
        }
        return ModelOptionsSnapshot(
            model: model,
            thinking: thinking,
            options: options + [nativeMTP.map(nativeMTPOption)].compactMap { $0 }
        )
    }

    /// The composer's Native MTP row. MTP lives in the global server
    /// settings, not the per-model store, so the selection is read there;
    /// a blocked bundle only offers Off.
    @MainActor
    private static func nativeMTPOption(_ nativeMTP: NativeMTP) -> Option {
        let off = Segment(id: "off", label: L("Off (AR)"), description: nil)
        let adaptive = Segment(id: "auto", label: L("On (Adaptive)"), description: nil)
        let mode = ServerController.runtimeSettingsForConfigureTool().settings.mtp.mode
        // `.familyDefault` shows what the engine will actually run for THIS bundle.
        let effectiveOn = mode == .familyDefault ? nativeMTP.familyDefaultOn : mode != .off
        let selected = nativeMTP.blocked || !effectiveOn ? "off" : "auto"
        let label = nativeMTP.methodBadge.map {
            "\(L("Speculative Decoding")) (\($0))"
        } ?? L("Speculative Decoding")
        return Option(
            id: nativeMTPOptionId,
            label: label,
            icon: "hare",
            // The phone shows the choice alone, without the composer's copy.
            help: nil,
            kind: "segmented",
            segments: nativeMTP.blocked ? [off] : [off, adaptive],
            selected: selected,
            on: nil,
            // Only an explicit Off / On choice is an override; the family default is not.
            explicit: mode != .familyDefault
        )
    }

    /// Stores a Native MTP choice through the composer's and Settings' one
    /// route. A nil value restores the bundle-aware default.
    @MainActor
    static func applyNativeMTP(_ value: ModelOptionValue?, nativeMTP: NativeMTP?) async throws {
        guard let nativeMTP else { throw ApplyError.unknownOption }
        guard value == nil || value?.stringValue != nil,
            let mode = NativeMTPSelectionDefault.mode(for: value?.stringValue),
            mode != .auto || !nativeMTP.blocked
        else {
            throw ApplyError.invalidValue
        }
        var settings = ServerController.runtimeSettingsForConfigureTool().settings
        settings.mtp.mode = mode
        settings.mtp.draftTokenLimit = nil
        settings.mtp.explicitDepth = nil
        _ = await ServerController.applyRuntimeSettingsFromConfigureTool(
            settings, mtpSelectionIsFamilyDefault: mode == .familyDefault)
    }

    /// Stores one choice the way the Mac composer's picker rows do. A nil
    /// value removes the override so the model's default applies again.
    @MainActor
    static func apply(model: String, optionId: String, value: ModelOptionValue?) throws {
        var updated = ModelProfileRegistry.normalizedOptions(
            for: model,
            persisted: ModelOptionsStore.shared.loadOptions(for: model)
        )
        let thinkingOption = ModelProfileRegistry.profile(for: model)?.thinkingOption
        if optionId == thinkingOptionId {
            guard let thinkingOption else { throw ApplyError.unknownOption }
            if let value {
                guard let enabled = value.boolValue,
                    let stored = ModelProfileRegistry.thinkingStoredOption(for: model, enabled: enabled)
                else { throw ApplyError.invalidValue }
                updated[stored.id] = stored.value
            } else {
                updated.removeValue(forKey: thinkingOption.id)
            }
        } else {
            guard optionId != thinkingOption?.id,
                let definition = ModelProfileRegistry.options(for: model).first(where: { $0.id == optionId })
            else { throw ApplyError.unknownOption }
            if let value {
                switch definition.kind {
                case .segmented(let segments):
                    guard let id = value.stringValue, segments.contains(where: { $0.id == id })
                    else { throw ApplyError.invalidValue }
                case .toggle:
                    guard value.boolValue != nil else { throw ApplyError.invalidValue }
                }
                updated[optionId] = value
            } else {
                updated.removeValue(forKey: optionId)
            }
            if optionId == "reasoningEffort" {
                updated.removeValue(forKey: "disableThinking")
            }
        }
        ModelOptionsStore.shared.saveOptions(updated, for: model)
        NotificationCenter.default.post(name: .modelOptionsChanged, object: model)
    }

    /// Keeps one reasoning choice as this model's default for every chat and
    /// agent that inherits it. Thinking and effort replace each other, as in
    /// the picker. Throws when the model does not offer the choice.
    @MainActor
    static func saveReasoningDefault(model: String, enableThinking: Bool?, effort: String?) throws {
        var updated = ModelProfileRegistry.normalizedOptions(
            for: model,
            persisted: ModelOptionsStore.shared.loadOptions(for: model)
        )
        if let enableThinking {
            guard let stored = ModelProfileRegistry.thinkingStoredOption(for: model, enabled: enableThinking)
            else { throw ApplyError.unknownOption }
            for key in ChatTurnGenerationControls.reasoningOptionKeys { updated.removeValue(forKey: key) }
            updated[stored.id] = stored.value
        } else if let effort {
            var levels = reasoningCapabilities(for: model)?.levels.map(\.id) ?? []
            if let definition = ModelProfileRegistry.options(for: model).first(where: { $0.id == "reasoningEffort" }),
                case .segmented(let segments) = definition.kind
            {
                levels += segments.map(\.id)
            }
            guard !levels.isEmpty else { throw ApplyError.unknownOption }
            let resolvedEffort: String
            if levels.contains(effort) {
                resolvedEffort = effort
            } else if AgentGenerationReasoningChoices.isOffEffort(effort), levels.contains("none") {
                resolvedEffort = "none"
            } else {
                throw ApplyError.invalidValue
            }
            for key in ChatTurnGenerationControls.reasoningOptionKeys { updated.removeValue(forKey: key) }
            updated["reasoningEffort"] = .string(resolvedEffort)
        } else {
            throw ApplyError.invalidValue
        }
        ModelOptionsStore.shared.saveOptions(updated, for: model)
        NotificationCenter.default.post(name: .modelOptionsChanged, object: model)
    }

    /// Drops a saved Thinking / effort default so the model's own default applies.
    /// Other saved options for the model are kept.
    @MainActor
    static func clearReasoningDefault(model: String) {
        // Raw payload: normalization can hide catalog choices for other options
        // while a provider is still connecting, and those must survive.
        let stored = ModelOptionsStore.shared.storedExplicitOptions(for: model)
            ?? ModelOptionsStore.shared.loadOptions(for: model) ?? [:]
        let updated = stored.filter { !ChatTurnGenerationControls.reasoningOptionKeys.contains($0.key) }
        guard updated != stored else { return }
        ModelOptionsStore.shared.saveOptions(updated, for: model)
        NotificationCenter.default.post(name: .modelOptionsChanged, object: model)
    }

    /// Picker-item capabilities first (Codex catalog, official GPT ids),
    /// then the registry (local bundles' declared effort), as the composer.
    @MainActor
    private static func reasoningCapabilities(for model: String) -> ModelReasoningCapabilities? {
        if let capabilities = ModelPickerItemCache.shared.items.first(where: { $0.id == model })?
            .reasoningCapabilities, !capabilities.isEmpty
        {
            return capabilities
        }
        guard let declared = ModelProfileRegistry.reasoningCapabilities(for: model), !declared.isEmpty
        else { return nil }
        return declared
    }
}

extension ModelOptionsSnapshot {
    /// A model's options for a remote caller (`/models/options`, the iPhone's
    /// `getModelOptions` / `setModelOption` over Sync), after storing
    /// `write` when there is one. An image model has none, and no option to
    /// write.
    static func answer(
        model: String,
        write: (option: String, value: ModelOptionValue?)? = nil
    ) async throws -> ModelOptionsSnapshot {
        var pickerItems = await MainActor.run { ModelPickerItemCache.shared.items }
        if pickerItems.isEmpty { pickerItems = await ModelPickerItemCache.shared.buildModelPickerItems() }
        let isImageModel = pickerItems.contains { item in
            item.id == model && (item.source.isImageGeneration || item.mediaModel?.kind == .image)
        }
        if isImageModel {
            if write != nil { throw ApplyError.unknownOption }
            return ModelOptionsSnapshot(model: model, thinking: nil, options: [])
        }
        // Off-main bundle read, so local models report their real thinking /
        // effort contract instead of the cold-cache miss.
        _ = await LocalReasoningCapability.resolveForDispatch(modelId: model)
        let nativeMTP = NativeMTP.inspect(model: model)
        if let write {
            if write.option == nativeMTPOptionId {
                try await applyNativeMTP(write.value, nativeMTP: nativeMTP)
            } else {
                try await MainActor.run { try apply(model: model, optionId: write.option, value: write.value) }
            }
        }
        return await MainActor.run { make(for: model, nativeMTP: nativeMTP) }
    }
}

extension Notification.Name {
    /// A model's stored options changed outside the composer (the paired
    /// phone). `object` is the model id.
    static let modelOptionsChanged = Notification.Name("modelOptionsChanged")
}
