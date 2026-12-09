import Foundation

/// The selected model's existing catalog/template contract, never a generic effort ladder.
struct AgentGenerationReasoningChoices: Equatable, Sendable {
    var modelID: String? = nil
    var efforts: ModelReasoningCapabilities?
    var supportsThinking: Bool
    var speculation: ModelRuntime.LoadingModelMTPStatus? = nil
    /// Presentation can use a single effort picker while the native template still accepts a boolean.
    var thinkingControlIsCanonical: Bool? = nil
    /// Open-world remote `/v1` & Ollama models whose `/v1/models` endpoint does not
    /// enumerate supported effort levels accept standard/model-defined effort strings.
    var allowsUnadvertisedEffort: Bool = false

    private static let standardOpenWorldEffortIds: Set<String> = [
        "none", "off", "minimal", "low", "medium", "high", "xhigh", "max",
    ]

    var showsThinkingControl: Bool { supportsThinking && thinkingControlIsCanonical != false }

    static func resolve(modelID: String, isLocal: Bool, includeSpeculation: Bool = false) async -> Self {
        let resolvedLocal: Bool
        if isLocal {
            resolvedLocal = true
        } else {
            await ModelManager.awaitLocalModelsCacheReadyForDispatch()
            resolvedLocal = await Task.detached(priority: .utility) {
                LocalReasoningCapability.localDirectory(forModelId: modelID) != nil
            }.value
        }
        let local = resolvedLocal
            ? await LocalReasoningCapability.resolveForDispatch(modelId: modelID)
            : .none
        let remoteMeta: (ollamaCaps: Set<String>?, isOpenWorld: Bool)
        if resolvedLocal {
            remoteMeta = (nil, false)
        } else {
            let providers = await MainActor.run { RemoteProviderManager.shared.configuration.providers }
            remoteMeta = (
                OllamaModelCatalog.capabilities(forPrefixedModelId: modelID, providers: providers),
                RemoteReasoningPolicy.isOpenWorldRemoteModel(modelID: modelID, providers: providers)
            )
        }
        var choices = resolved(
            modelID: modelID,
            localCapability: local,
            efforts: ModelProfileRegistry.reasoningCapabilities(for: modelID),
            options: ModelProfileRegistry.options(for: modelID),
            isLocal: resolvedLocal,
            ollamaCapabilities: remoteMeta.ollamaCaps,
            isOpenWorldRemote: remoteMeta.isOpenWorld
        )
        if resolvedLocal && includeSpeculation {
            choices.speculation = await Task.detached(priority: .utility) {
                if let directory = LocalReasoningCapability.localDirectory(forModelId: modelID) {
                    return ModelRuntime.inspectLoadingModelMTP(name: modelID, directory: directory)
                        ?? ModelRuntime.inspectLoadingModelMTP(name: modelID)
                }
                return ModelRuntime.inspectLoadingModelMTP(name: modelID)
            }.value
        }
        return choices
    }

    static func resolved(
        modelID: String,
        localCapability: LocalReasoningCapability.Capability,
        efforts: ModelReasoningCapabilities?,
        options: [ModelOptionDefinition],
        isLocal: Bool = true,
        ollamaCapabilities: Set<String>? = nil,
        isOpenWorldRemote: Bool = false
    ) -> Self {
        let hasCatalogToggle = options.contains { $0.id == "disableThinking" }
        if isLocal {
            return Self(
                modelID: modelID,
                efforts: efforts,
                supportsThinking: localCapability.isToggleableThinking,
                thinkingControlIsCanonical: hasCatalogToggle,
                allowsUnadvertisedEffort: false
            )
        }
        let staticEfforts: ModelReasoningCapabilities? = {
            guard let opt = options.first(where: { $0.id == "reasoningEffort" }),
                case .segmented(let segments) = opt.kind, !segments.isEmpty
            else { return nil }
            let defaultId = ModelProfileRegistry.defaults(for: modelID)["reasoningEffort"]?.stringValue
            return ModelReasoningCapabilities(
                levels: segments.map { ModelReasoningCapabilities.Level(id: $0.id) },
                defaultLevelId: defaultId
            )
        }()
        let resolvedEfforts = efforts ?? staticEfforts
        let remoteSupportsThinking: Bool
        if let ollamaCapabilities {
            remoteSupportsThinking =
                ollamaCapabilities.contains("thinking") && (resolvedEfforts == nil || hasCatalogToggle)
        } else {
            remoteSupportsThinking = hasCatalogToggle || (isOpenWorldRemote && resolvedEfforts == nil)
        }
        let canonicalToggle = (resolvedEfforts == nil) ? remoteSupportsThinking : hasCatalogToggle
        let openWorldEffortAllowed =
            isOpenWorldRemote && resolvedEfforts == nil
            && (ollamaCapabilities == nil || ollamaCapabilities?.contains("thinking") == true)
        return Self(
            modelID: modelID,
            efforts: resolvedEfforts,
            supportsThinking: remoteSupportsThinking,
            thinkingControlIsCanonical: canonicalToggle,
            allowsUnadvertisedEffort: openWorldEffortAllowed
        )
    }

    func validate(settings: AgentGenerationSettings) throws {
        if settings.speculativeDecoding != nil, speculation == nil {
            throw ChatTurnOverrides.ValidationError.invalid(
                "The selected model has no local speculation capability information. Choose Inherit.")
        }
        if settings.speculativeDecoding == true,
            speculation?.speculationAvailable != true || speculation?.speculationBlocked == true
        {
            throw ChatTurnOverrides.ValidationError.invalid(
                "The selected model has no eligible adaptive speculation path. Choose Inherit or Off (AR).")
        }
        switch reasoningIssue(settings: settings) {
        case .effort(let effort):
            throw ChatTurnOverrides.ValidationError.invalid(
                "The selected model does not advertise reasoning effort '\(effort)'. Choose a supported value or Inherit.")
        case .thinking:
            throw ChatTurnOverrides.ValidationError.invalid(
                "The selected model does not advertise a Thinking switch. Choose Inherit.")
        case nil:
            break
        }
    }

    enum ReasoningIssue: Equatable, Sendable {
        case effort(String)
        case thinking
    }

    /// Check raw saved controls before a model profile can normalize them away.
    func reasoningIssue(settings: AgentGenerationSettings) -> ReasoningIssue? {
        if let effort = settings.reasoningEffort {
            let normalized = effort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let accepted =
                efforts?.levels.contains(where: { $0.id == effort || $0.id == normalized }) == true
                || (normalized == "off" && efforts?.levels.contains(where: { $0.id == "none" }) == true)
                || (allowsUnadvertisedEffort && Self.standardOpenWorldEffortIds.contains(normalized))
            if !accepted {
                return .effort(effort)
            }
        }
        if settings.enableThinking != nil, !supportsThinking {
            return .thinking
        }
        return nil
    }
}
