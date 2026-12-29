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
        let remoteMeta: RemoteMeta
        if resolvedLocal {
            remoteMeta = RemoteMeta()
        } else {
            let providers = await MainActor.run { RemoteProviderManager.shared.configuration.providers }
            remoteMeta = RemoteMeta(modelID: modelID, providers: providers)
        }
        var choices = resolved(
            modelID: modelID,
            localCapability: local,
            efforts: ModelProfileRegistry.reasoningCapabilities(for: modelID),
            options: ModelProfileRegistry.options(for: modelID),
            isLocal: resolvedLocal,
            ollamaCapabilities: remoteMeta.ollamaCapabilities,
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

    private struct RemoteMeta {
        var ollamaCapabilities: Set<String>? = nil
        var isOpenWorld = false

        init() {}

        init(modelID: String, providers: [RemoteProvider]) {
            ollamaCapabilities = OllamaModelCatalog.capabilities(forPrefixedModelId: modelID, providers: providers)
            isOpenWorld = RemoteReasoningPolicy.isOpenWorldRemoteModel(modelID: modelID, providers: providers)
        }
    }

    /// The same contract dispatch resolves, from state the UI already holds.
    /// Remote models get remote rules (open-world and Ollama metadata included).
    @MainActor
    static func resolvedForPresentation(
        modelID: String,
        isLocal: Bool,
        localCapability: LocalReasoningCapability.Capability,
        efforts: ModelReasoningCapabilities?,
        options: [ModelOptionDefinition]
    ) -> Self {
        let remoteMeta = isLocal
            ? RemoteMeta()
            : RemoteMeta(modelID: modelID, providers: RemoteProviderManager.shared.configuration.providers)
        return resolved(
            modelID: modelID,
            localCapability: isLocal ? localCapability : .none,
            efforts: efforts,
            options: options,
            isLocal: isLocal,
            ollamaCapabilities: remoteMeta.ollamaCapabilities,
            isOpenWorldRemote: remoteMeta.isOpenWorld
        )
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
        if isLocal {
            return Self(
                modelID: modelID,
                efforts: efforts ?? staticEfforts,
                supportsThinking: localCapability.isToggleableThinking,
                thinkingControlIsCanonical: hasCatalogToggle,
                allowsUnadvertisedEffort: false
            )
        }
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
        if let effort = settings.reasoningEffort, !accepts(effort: effort) {
            return .effort(effort)
        }
        if settings.enableThinking != nil, !supportsThinking {
            return .thinking
        }
        return nil
    }

    private func accepts(effort: String) -> Bool {
        let normalized = effort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return efforts?.levels.contains(where: { $0.id == effort || $0.id == normalized }) == true
            || (Self.isOffEffort(normalized) && efforts?.levels.contains(where: { $0.id == "none" }) == true)
            || (allowsUnadvertisedEffort && Self.standardOpenWorldEffortIds.contains(normalized))
    }

    // MARK: - Portable translation

    /// Every spelling of "no reasoning" a model family uses for its effort rail.
    static let offEffortIds: Set<String> = ["none", "off", "instruct", "no_think", "no-think"]

    static func isOffEffort(_ effort: String) -> Bool {
        offEffortIds.contains(effort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// This model's own spelling of "no reasoning" on its effort rail, if it has one.
    var offEffortId: String? {
        if let level = efforts?.levels.first(where: { Self.offEffortIds.contains($0.id.lowercased()) }) {
            return level.id
        }
        return allowsUnadvertisedEffort ? "none" : nil
    }

    struct ReasoningTranslation: Equatable, Sendable {
        enum Change: Equatable, Sendable {
            /// A saved Off was carried over in the new model's vocabulary.
            case translatedOff(to: String)
            /// A saved value the new model does not offer was cleared back to Inherit.
            case cleared(String)
        }

        var settings: AgentGenerationSettings
        var changes: [Change]

        var isChanged: Bool { !changes.isEmpty }
    }

    /// Carry saved Thinking/effort over to this model. "Off" is portable across
    /// vocabularies (effort `none`/`instruct`/`no_think`, Thinking off); any other
    /// value survives only as an exact match. Nothing is mapped to a "nearest" level.
    func translate(_ settings: AgentGenerationSettings) -> ReasoningTranslation {
        var result = settings
        var changes: [ReasoningTranslation.Change] = []
        let thinkingFits = supportsThinking
        let offEffort = offEffortId

        if let effort = settings.reasoningEffort, !accepts(effort: effort) {
            result.reasoningEffort = nil
            if Self.isOffEffort(effort), thinkingFits, settings.enableThinking != true {
                result.enableThinking = false
                changes.append(.translatedOff(to: Self.thinkingOffLabel))
            } else if Self.isOffEffort(effort), let offEffort {
                result.reasoningEffort = offEffort
                changes.append(.translatedOff(to: Self.effortLabel(offEffort)))
            } else {
                changes.append(.cleared(Self.effortLabel(effort)))
            }
        }

        if let enabled = settings.enableThinking, !thinkingFits {
            result.enableThinking = nil
            if !enabled, result.reasoningEffort == nil, let offEffort {
                result.reasoningEffort = offEffort
                changes.append(.translatedOff(to: Self.effortLabel(offEffort)))
            } else if !enabled, result.reasoningEffort.map(Self.isOffEffort) == true {
                // The effort rail already carries Off; the redundant switch just goes away.
            } else {
                changes.append(.cleared(enabled ? Self.thinkingOnLabel : Self.thinkingOffLabel))
            }
        }

        return ReasoningTranslation(settings: result, changes: changes)
    }

    static var thinkingOnLabel: String { L("Thinking on") }
    static var thinkingOffLabel: String { L("Thinking off") }

    static func effortLabel(_ effort: String) -> String {
        isOffEffort(effort) ? L("Off") : ModelReasoningCapabilities.displayLabel(forEffort: effort)
    }
}

extension AgentGenerationReasoningChoices.ReasoningTranslation {
    var clearedLabels: [String] {
        changes.compactMap { change -> String? in
            guard case .cleared(let label) = change else { return nil }
            return label
        }
    }

    /// Toast copy for values that were reset to Inherit; nil when everything carried over.
    func clearedNotice(agentName: String, modelName: String) -> (title: String, message: String)? {
        let cleared = clearedLabels
        guard !cleared.isEmpty else { return nil }
        let values = ListFormatter.localizedString(byJoining: cleared)
        return (
            L("Reasoning reset for \(agentName)"),
            L("\(modelName) doesn't offer \(values), so this agent now uses the model's default.")
        )
    }
}
