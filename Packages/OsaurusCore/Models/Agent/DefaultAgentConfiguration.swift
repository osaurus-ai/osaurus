//
//  DefaultAgentConfiguration.swift
//  osaurus
//
//  Settings that apply specifically to the built-in Default agent
//  (`Agent.defaultId`). Historically these lived on `ChatConfiguration`
//  alongside truly global chat fields (hotkey, core-model selection,
//  etc.), which:
//    1. blurred the trust boundary for Phase A's external-surface
//       lockdown (every reach into `ChatConfiguration` had to know
//       which fields meant "global" vs "default-agent only"); and
//    2. made the Settings UI dishonest — default-agent tweaks
//       were stored in `chat.json` next to "Global Chat" knobs.
//
//  The Default agent is in-memory only and never serialized to disk
//  as an `Agent.json`, so its settings live here in their own file.
//

import Foundation

/// Settings for the built-in Default agent. The Default agent is
/// user-editable via Settings → Chat and via the `osaurus_settings`
/// configure tool (scope `default_agent`); the `osaurus_agent` tool
/// still refuses to target it. See `AgentManager.effective*` for the
/// routing of these values into the runtime.
public struct DefaultAgentConfiguration: Codable, Equatable, Sendable {
    /// Custom display name for the built-in Orchestrator agent. `nil`
    /// or blank falls back to the localized "Osaurus". Cosmetic only:
    /// the agent's identity (`Agent.defaultId`) and behavior are
    /// unaffected by the name.
    public var displayName: String?

    /// Mascot id (`AgentMascot`) for the Orchestrator. `nil` keeps the
    /// stock green dino. Cosmetic only, like `displayName`.
    public var avatar: String?

    /// Custom avatar image under `agents/avatars/`; wins over `avatar`.
    public var customAvatarFilename: String?

    /// System prompt prepended to every turn with the Default agent.
    /// The configure-agent prompt addendum (rendered by
    /// `DefaultAgentSystemPromptBuilder`) is prepended at compose time
    /// when this field is set — the user's value still wins for tone.
    public var systemPrompt: String

    /// Model id used by the Default agent when the user hasn't
    /// overridden it per-turn. `nil` falls back to the first available
    /// installed local model (same fallback used by custom agents).
    public var defaultModel: String?

    /// Per-turn temperature override for the Default agent. `nil`
    /// defers to the global chat default.
    public var temperature: Float?

    /// Per-turn max-tokens cap for the Default agent. `nil` defers to
    /// the model's `generation_config.json` default and never imposes
    /// a synthetic Osaurus cap.
    public var maxTokens: Int?

    /// Autonomous-exec policy for the Default agent's sandbox.
    /// `nil` keeps autonomous off.
    public var autonomousExec: AutonomousExecConfig?
    /// Claude Code backend behavior for the Default agent.
    public var claudeCode: ClaudeCodeAgentConfig?
    /// Which loop runs the Default agent's chats. Nil = built-in loop.
    public var runtime: AgentRuntime?

    /// Tool selection mode (auto / manual). `nil` defaults to `.auto`.
    public var toolSelectionMode: ToolSelectionMode?

    /// Tool name allowlist used in manual mode (and as the seeded
    /// enabled set in auto mode after the user has visited the
    /// capability picker). `nil` means "no allowlist persisted yet"
    /// and the runtime falls back to the live registry.
    public var manualToolNames: [String]?

    /// The Orchestrator's working folder (security-scoped bookmark). The
    /// Orchestrator itself only READS here (`file_read` / `file_search`) to
    /// understand and plan; subagents it spawns that have no working folder
    /// of their own inherit this folder with full read/write file tools.
    /// Set from the composer folder chip or Settings → Orchestrator.
    public var workingFolderBookmark: Data?
    /// Plain-path fallback / display value for `workingFolderBookmark`.
    public var workingFolderPath: String?

    /// How the Orchestrator runs: the router, or agent mode (Settings →
    /// Orchestrator → Agent mode, a beta). A missing or unrecognized value is
    /// `.router`. The app changes it with `AgentManager.setOrchestratorMode`.
    public var orchestratorMode: OrchestratorMode

    /// Which chats are agent mode's. Nil until it has been on once.
    public var agentModeConversations: AgentModeConversations?

    /// Agent mode: capability names promoted from the gateway to native
    /// tools. Read only at an idle rebuild (`CapabilityIndexStore`), so an
    /// edit never changes a running session's schema. Empty by default.
    public var capabilityHotSet: [String]

    /// Effective display name: the trimmed custom name, or `nil` when
    /// the built-in default ("Osaurus") should be used.
    public var resolvedDisplayName: String? {
        guard let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
            !name.isEmpty
        else { return nil }
        return name
    }

    /// Whether a working folder is configured (bookmark or path).
    public var hasWorkingFolder: Bool {
        workingFolderBookmark != nil || workingFolderPath?.isEmpty == false
    }

    public init(
        displayName: String? = nil,
        avatar: String? = nil,
        customAvatarFilename: String? = nil,
        systemPrompt: String = "",
        defaultModel: String? = nil,
        temperature: Float? = nil,
        maxTokens: Int? = nil,
        autonomousExec: AutonomousExecConfig? = nil,
        claudeCode: ClaudeCodeAgentConfig? = nil,
        runtime: AgentRuntime? = nil,
        toolSelectionMode: ToolSelectionMode? = nil,
        manualToolNames: [String]? = nil,
        workingFolderBookmark: Data? = nil,
        workingFolderPath: String? = nil,
        orchestratorMode: OrchestratorMode = .router,
        agentModeConversations: AgentModeConversations? = nil,
        capabilityHotSet: [String] = []
    ) {
        self.displayName = displayName
        self.avatar = avatar
        self.customAvatarFilename = customAvatarFilename
        self.systemPrompt = systemPrompt
        self.defaultModel = defaultModel
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.autonomousExec = autonomousExec
        self.claudeCode = claudeCode
        self.runtime = runtime
        self.toolSelectionMode = toolSelectionMode
        self.manualToolNames = manualToolNames
        self.workingFolderBookmark = workingFolderBookmark
        self.workingFolderPath = workingFolderPath?.isEmpty == false ? workingFolderPath : nil
        self.orchestratorMode = orchestratorMode
        self.agentModeConversations = agentModeConversations
        self.capabilityHotSet = capabilityHotSet
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName)
        avatar = try c.decodeIfPresent(String.self, forKey: .avatar)
        customAvatarFilename = try c.decodeIfPresent(String.self, forKey: .customAvatarFilename)
        systemPrompt = try c.decodeIfPresent(String.self, forKey: .systemPrompt) ?? ""
        defaultModel = try c.decodeIfPresent(String.self, forKey: .defaultModel)
        temperature = try c.decodeIfPresent(Float.self, forKey: .temperature)
        maxTokens = try c.decodeIfPresent(Int.self, forKey: .maxTokens)
        autonomousExec = try c.decodeIfPresent(AutonomousExecConfig.self, forKey: .autonomousExec)
        // Added after initial release; absent in older config JSON.
        claudeCode = try c.decodeIfPresent(ClaudeCodeAgentConfig.self, forKey: .claudeCode)
        runtime = try? c.decodeIfPresent(AgentRuntime.self, forKey: .runtime)
        toolSelectionMode = try c.decodeIfPresent(ToolSelectionMode.self, forKey: .toolSelectionMode)
        manualToolNames = try c.decodeIfPresent([String].self, forKey: .manualToolNames)
        // Working folder — added with the Orchestrator rework; absent before.
        workingFolderBookmark = try? c.decodeIfPresent(Data.self, forKey: .workingFolderBookmark)
        let path = try? c.decodeIfPresent(String.self, forKey: .workingFolderPath)
        workingFolderPath = path?.isEmpty == false ? path : nil
        orchestratorMode = (try? c.decodeIfPresent(OrchestratorMode.self, forKey: .orchestratorMode)) ?? .router
        agentModeConversations = try? c.decodeIfPresent(AgentModeConversations.self, forKey: .agentModeConversations)
        capabilityHotSet = (try? c.decodeIfPresent([String].self, forKey: .capabilityHotSet)) ?? []
        // Legacy `manualSkillNames` keys are intentionally ignored: skills are
        // universally available to custom agents.
    }

    public static var `default`: DefaultAgentConfiguration {
        DefaultAgentConfiguration()
    }
}

/// The Orchestrator's operating mode.
public enum OrchestratorMode: String, Codable, Sendable, Equatable, CaseIterable {
    /// Routes each turn to a configured agent or tool set (today's behavior).
    case router
    /// Works as an agent itself, reaching installed capabilities through a gateway.
    case agent
}
