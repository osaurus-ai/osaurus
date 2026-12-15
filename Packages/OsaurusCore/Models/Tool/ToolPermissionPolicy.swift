//
//  ToolPermissionPolicy.swift
//  osaurus
//
//  Permission model for tools and optional capability requirements.
//

import Foundation

public enum ToolPermissionPolicy: String, Codable, Sendable, CaseIterable {
    case auto
    case ask
    case deny

    var displayName: String {
        switch self {
        case .auto: return L("Auto")
        case .ask: return L("Ask")
        case .deny: return L("Deny")
        }
    }
}

/// Global "auto-allow all tool calls" chat setting (default off). When on,
/// tools whose effective policy is `.ask` run without showing the interactive
/// approval card. It only replaces the interactive prompt: `.deny` policies,
/// external-surface / headless denials, and non-tool security confirmations
/// (e.g. provider credential moves, spawn first-use prompts) are unaffected.
enum ToolApprovalSettings {
    static let autoAllowAllDefaultsKey = "chatAutoAllowAllTools"

    static var autoAllowAll: Bool {
        UserDefaults.standard.bool(forKey: autoAllowAllDefaultsKey)
    }
}

/// A custom agent's approval-card behaviour for `.ask` tools. Raw values are
/// the persisted and declarative (`agents[].tool_approvals`) spelling.
public enum AgentToolApprovalMode: String, Codable, Sendable, CaseIterable {
    /// Follow the global Auto-Allow All Tool Calls switch.
    case useGlobal = "use_global"
    /// Show the card for `.ask` tools even when the global switch is on.
    case ask
    /// Run `.ask` tools without the card, within the same limits as the
    /// global switch.
    case neverAsk = "never_ask"

    var displayName: String {
        switch self {
        case .useGlobal: return L("Use Global Setting")
        case .ask: return L("Ask")
        case .neverAsk: return L("Never Ask")
        }
    }
}

/// Why an `.ask`-policy tool ran without showing its approval card.
public enum ToolApprovalSkipReason: String, Codable, Sendable {
    /// The agent's Tool Approvals is Never Ask.
    case agentNeverAsk = "agent_never_ask"
    /// The agent's own policy for this tool is Auto where the global one asks.
    case agentToolPolicy = "agent_tool_policy"
    /// The global Auto-Allow All Tool Calls switch.
    case globalAutoAllow = "global_auto_allow"

    var displayDetail: String {
        switch self {
        case .agentNeverAsk: return L("This agent's Tool Approvals is set to Never Ask.")
        case .agentToolPolicy: return L("This agent's policy for this tool is Auto.")
        case .globalAutoAllow: return L("Auto-Allow All Tool Calls is on.")
        }
    }
}

/// The approval settings of the custom agent a tool call runs as.
struct AgentToolApprovalScope: Sendable, Equatable {
    let agentId: UUID
    let agentName: String
    let mode: AgentToolApprovalMode
    let policies: [String: ToolPermissionPolicy]

    var approvalChoice: ToolPermissionPromptService.AgentApprovalChoice {
        approvalChoice(offersNeverAsk: true)
    }

    func approvalChoice(offersNeverAsk: Bool) -> ToolPermissionPromptService.AgentApprovalChoice {
        .init(agentId: agentId, agentName: agentName, offersNeverAsk: offersNeverAsk)
    }
}

/// Resolves how one tool call's approval composes the global settings with
/// the calling custom agent's Tool Approvals and per-tool policies.
///
/// A workflow run, a built-in agent, or a call with no agent has no agent
/// scope: the global settings apply exactly as before. With a scope:
///   * the agent's policy for a tool replaces the global one, except that a
///     global Deny always wins;
///   * Ask keeps the card even when the global switch is on;
///   * Never Ask skips the card the way the global switch does. The gate
///     consults it only where a card would have been shown, so per-call
///     tools, Deny, and headless / external / teammate outcomes still win.
@MainActor
enum ToolApprovalResolver {
    static func scope(agentId: UUID?, inWorkflowRun: Bool) -> AgentToolApprovalScope? {
        guard !inWorkflowRun, let agentId, let agent = AgentManager.shared.agent(for: agentId),
            !agent.isBuiltIn
        else { return nil }
        return AgentToolApprovalScope(
            agentId: agentId,
            agentName: agent.displayName,
            mode: agent.settings.toolApprovalMode,
            policies: agent.settings.toolPolicies
        )
    }

    static var currentScope: AgentToolApprovalScope? {
        scope(
            agentId: ChatExecutionContext.currentAgentId,
            inWorkflowRun: ChatExecutionContext.currentWorkflowRunId != nil
        )
    }

    /// The policy before argument-aware narrowing and per-call forcing.
    static func policy(
        tool: String,
        global: ToolPermissionPolicy,
        scope: AgentToolApprovalScope?
    ) -> ToolPermissionPolicy {
        guard global != .deny, let override = scope?.policies[tool] else { return global }
        return override
    }

    /// Why an `.auto` result ran without asking when the global policy alone
    /// would have shown the card. Nil when nothing was loosened.
    static func policySkipReason(
        tool: String,
        global: ToolPermissionPolicy,
        effective: ToolPermissionPolicy,
        scope: AgentToolApprovalScope?
    ) -> ToolApprovalSkipReason? {
        guard effective == .auto, global == .ask, scope?.policies[tool] == .auto else { return nil }
        return .agentToolPolicy
    }

    /// Whether an `.ask` card that would otherwise be shown is skipped.
    /// Per-call and blanket-exempt tools never are.
    static func cardSkipReason(
        scope: AgentToolApprovalScope?,
        blanketExempt: Bool,
        globalAutoAllow: Bool = ToolApprovalSettings.autoAllowAll
    ) -> ToolApprovalSkipReason? {
        guard !blanketExempt else { return nil }
        switch scope?.mode ?? .useGlobal {
        case .neverAsk: return .agentNeverAsk
        case .ask: return nil
        case .useGlobal: return globalAutoAllow ? .globalAutoAllow : nil
        }
    }

    /// Whether `.ask` cards are being skipped for this agent's chats right
    /// now, and why: what the composer indicator shows.
    static func chatSkipReason(
        agentId: UUID?,
        globalAutoAllow: Bool = ToolApprovalSettings.autoAllowAll
    ) -> ToolApprovalSkipReason? {
        cardSkipReason(
            scope: scope(agentId: agentId, inWorkflowRun: false),
            blanketExempt: false,
            globalAutoAllow: globalAutoAllow
        )
    }
}

/// Carries a gate's skip reason from `ToolRegistry` to the chat turn that
/// owns the call, keyed by tool call id. Callers that never collect (HTTP,
/// evals) leave entries behind, so the store keeps only the newest ones.
/// Collected by `ChatTurn.setToolResult`, which is not main-actor bound.
enum ToolApprovalAudit {
    static let capacity = 256
    private static let lock = NSLock()
    nonisolated(unsafe) private static var entries: [(callId: String, reason: ToolApprovalSkipReason)] = []

    static func record(_ reason: ToolApprovalSkipReason?, callId: String?) {
        guard let reason, let callId else { return }
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll { $0.callId == callId }
        entries.append((callId, reason))
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
    }

    static func take(callId: String) -> ToolApprovalSkipReason? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = entries.firstIndex(where: { $0.callId == callId }) else { return nil }
        return entries.remove(at: index).reason
    }

    /// Reads without collecting, for activity rows written while the call
    /// runs; the chat turn still takes it when the result lands.
    static func peek(callId: String) -> ToolApprovalSkipReason? {
        lock.lock()
        defer { lock.unlock() }
        return entries.last(where: { $0.callId == callId })?.reason
    }
}

extension ToolPermissionPolicy {
    /// Strictness rank for strictest-wins composition: `deny` > `ask` > `auto`.
    var strictnessRank: Int {
        switch self {
        case .auto: return 0
        case .ask: return 1
        case .deny: return 2
        }
    }

    /// Strictest-wins combinator. A global user setting can NARROW an
    /// argument-resolved policy (auto → ask, anything → deny) but can never
    /// loosen one — and vice versa.
    static func strictest(
        _ lhs: ToolPermissionPolicy,
        _ rhs: ToolPermissionPolicy
    ) -> ToolPermissionPolicy {
        lhs.strictnessRank >= rhs.strictnessRank ? lhs : rhs
    }
}

/// Optional extension protocol for tools that declare requirements and default policy.
protocol PermissionedTool {
    /// Capability/requirement identifiers, e.g. "permission:web", "permission:folder", "tool:browser"
    var requirements: [String] { get }
    /// Default policy suggested by the tool (host configuration may override)
    var defaultPermissionPolicy: ToolPermissionPolicy { get }
    /// Whether the tool runs its OWN purpose-built interactive approval
    /// inside its body (e.g. `osaurus_config`'s in-chat plan-review card).
    /// When true, an `.ask` policy resolution skips the generic
    /// args-JSON approval panel — showing it would be a redundant double
    /// prompt that hides the real diff. `.deny` still denies, and the
    /// tool body remains responsible for gating headless/external
    /// surfaces. Defaults to `false`.
    var handlesOwnApproval: Bool { get }
}

extension PermissionedTool {
    var handlesOwnApproval: Bool { false }
}

/// Argument-aware permission resolution for tools whose approval semantics
/// depend on WHAT is being asked, not just which tool is called (e.g.
/// `agent_channel_publish`, where the referenced destination binding's
/// outbound mode decides between auto / interactive confirm). The registry
/// combines the resolved value with the configured per-tool policy using
/// `ToolPermissionPolicy.strictest`, so a user setting can narrow a binding
/// but a permissive binding can never loosen a user setting.
protocol ContextualPermissionedTool: PermissionedTool {
    /// Resolve the policy for one specific invocation. Must be side-effect
    /// free — it runs before any approval prompt and before execution.
    func resolveContextualPermissionPolicy(argumentsJSON: String) async -> ToolPermissionPolicy

    /// Whether an `.ask` resolution that CANNOT be prompted (an unattended
    /// schedule/watcher dispatch with nobody present to answer a card) may
    /// proceed into the tool body, which must then convert the invocation
    /// into a QUEUED operator approval instead of executing the privileged
    /// action (`agent_channel_publish` records a pending outbox item). This
    /// lets a global `.ask` narrow an autonomous destination to
    /// approval-required on unattended runs instead of stalling or failing
    /// them. Defaults to `false`: unattended `.ask` stays denied for tools
    /// that execute their effect directly. Must be side-effect free.
    func unattendedAskQueuesForApproval(argumentsJSON: String) async -> Bool
}

extension ContextualPermissionedTool {
    func unattendedAskQueuesForApproval(argumentsJSON: String) async -> Bool { false }
}

/// A tool whose approval card renders a domain-specific review surface
/// instead of the generic pretty-printed JSON arguments block.
///
/// Exists because a knowledge write cannot be consented to as JSON: the
/// decision needs paths, create-vs-replace, and a diff. Deliberately narrow —
/// one method, resolved next to `ContextualPermissionedTool` in the registry's
/// `.ask` branch — rather than a general "custom approval view" mechanism
/// nothing else needs yet.
protocol KnowledgeWritePreviewingTool {
    /// Build the manifest for this invocation. Must be side-effect free: it
    /// runs before approval and before execution. Returning nil falls back to
    /// the JSON block, so a preview that cannot be built never blocks the call
    /// from being reviewed at all.
    func approvalPreview(argumentsJSON: String) async -> KnowledgeWritePreview?
}

/// A tool whose approval can never be pre-granted: every single call shows the
/// card, and neither "Allow for This Task" nor "Always Allow" is offered.
///
/// Exists for `delete_knowledge`. Deletion is the highest-blast-radius
/// operation in the knowledge feature, it is irreversible from the user's
/// point of view without going through the write log, and it is exactly what
/// osaurus#2439 asked for ("delete all of them") and got wrong. A lease
/// granted for a bulk WRITE must not silently authorize removal later in the
/// same run, which is what a shared `.ask` gate would do.
///
/// Deliberately narrow. This is not "high risk" as a general concept; it is a
/// specific refusal to let a blanket grant cover destruction.
protocol PerCallApprovalTool {
    /// Marker only. Conformance is the whole contract.
    var requiresApprovalEveryCall: Bool { get }
}

extension PerCallApprovalTool {
    var requiresApprovalEveryCall: Bool { true }
}

/// Argument-aware variant of `PerCallApprovalTool`: the same tool call is
/// pre-grantable for some arguments and per-call for others. `mail_compose`
/// / `mail_reply` create a draft by default (a lease may cover that) but
/// SEND when `send: true`, and a send on the user's behalf must show its
/// card every time — "Allow for this run" taken for a draft must never
/// silently authorise an outgoing email later in the same turn. Must be
/// side-effect free: it runs before approval and before execution.
protocol ArgumentAwarePerCallApprovalTool {
    func requiresApprovalEveryCall(argumentsJSON: String) -> Bool
}

/// A tool whose approval card shows facts it looks up from the arguments
/// (as a JSON object) instead of the arguments the model wrote, so the person
/// approves what will actually happen. Must be side-effect free: it runs
/// before approval. Nil falls back to the arguments.
protocol ApprovalFactsTool {
    func approvalFacts(argumentsJSON: String) async -> String?
}

/// Covered by a grant given to this tool by name (task lease, Always Allow,
/// an agent's own policy), never by a blanket switch (Auto-Allow All Tool
/// Calls, an agent's Never Ask).
///
/// Exists for MCP tools a server declares destructive. Unlike
/// `PerCallApprovalTool`, the user may still pre-grant the tool itself: a
/// connector the user trusts should not cost a click per call. What it
/// refuses is consent that never named it.
protocol BlanketApprovalExemptTool {
    var isExemptFromBlanketApproval: Bool { get }
}
