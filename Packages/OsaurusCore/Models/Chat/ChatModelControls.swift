import Foundation

/// Explicit model-picker choices for one conversation and model. Missing values inherit
/// the saved agent and model/server defaults. These never update those default stores.
public struct ChatModelControls: Codable, Equatable, Sendable {
    public var enableThinking: Bool?
    public var reasoningEffort: String?
    public var speculativeDecoding: Bool?

    public init(enableThinking: Bool? = nil, reasoningEffort: String? = nil,
        speculativeDecoding: Bool? = nil) {
        self.enableThinking = enableThinking
        self.reasoningEffort = reasoningEffort
        self.speculativeDecoding = speculativeDecoding
    }

    static func key(for modelID: String) -> String { modelID.lowercased() }

    var hasReasoningOverride: Bool { enableThinking != nil || reasoningEffort != nil }
    var isEmpty: Bool { !hasReasoningOverride && speculativeDecoding == nil }

    /// An effort level replaces any Thinking choice; nil inherits again.
    mutating func chooseReasoningEffort(_ effort: String?) {
        enableThinking = nil
        reasoningEffort = effort
    }

    /// A Thinking choice replaces any effort level; nil inherits again.
    mutating func chooseThinking(_ enabled: Bool?) {
        enableThinking = enabled
        reasoningEffort = nil
    }

    /// Reuse the existing agent/request composition without changing the saved agent.
    /// Switching reasoning controls replaces its aliases, preserving unrelated template values.
    func applying(to saved: AgentGenerationSettings?) -> AgentGenerationSettings? {
        guard !isEmpty else { return saved }
        var effective = saved ?? AgentGenerationSettings()
        if hasReasoningOverride {
            effective.enableThinking = enableThinking
            effective.reasoningEffort = reasoningEffort
            if var kwargs = effective.templateKwargs {
                for key in ["enable_thinking", "thinking", "reasoning_effort", "reasoning_strength"] {
                    kwargs.removeValue(forKey: key)
                }
                effective.templateKwargs = kwargs.isEmpty ? nil : kwargs
            }
        }
        if let speculativeDecoding { effective.speculativeDecoding = speculativeDecoding }
        return effective
    }
}

/// The explicit "Save as default" step for a conversation's reasoning choice.
/// The choice goes to the layer that would otherwise shadow it: the agent when
/// it saves its own reasoning, else the model's default shared by every agent
/// and chat that inherits.
enum ChatReasoningDefault {
    enum Target: Equatable {
        case agent(UUID)
        case model
    }

    static func target(agentId: UUID, savedAgentSettings: AgentGenerationSettings?) -> Target {
        savedAgentSettings?.hasReasoningOverride == true ? .agent(agentId) : .model
    }

    /// Writes the conversation's reasoning choice for `model` as a lasting default.
    /// The caller clears the conversation's choice afterwards.
    @MainActor
    @discardableResult
    static func save(
        _ controls: ChatModelControls,
        model: String,
        agentId: UUID,
        agentManager: AgentManager = .shared
    ) throws -> Target {
        guard controls.hasReasoningOverride else {
            throw ChatTurnOverrides.ValidationError.invalid("Choose a Thinking or reasoning effort setting first.")
        }
        let target = target(agentId: agentId, savedAgentSettings: agentManager.effectiveGenerationSettings(for: agentId))
        switch target {
        case .agent(let id):
            agentManager.updateReasoning(enableThinking: controls.enableThinking, effort: controls.reasoningEffort, for: id)
        case .model:
            try ModelOptionsSnapshot.saveReasoningDefault(
                model: model, enableThinking: controls.enableThinking, effort: controls.reasoningEffort)
        }
        return target
    }

    /// Whether the stored per-model options carry a saved reasoning default.
    static func hasModelDefault(_ storedOptions: [String: ModelOptionValue]) -> Bool {
        storedOptions.keys.contains { ChatTurnGenerationControls.reasoningOptionKeys.contains($0) }
    }
}
