//
//  SubagentCore.swift
//  OsaurusCore — Subagent framework
//
//  Foundation value types shared by every nested subagent KIND (spawn,
//  image, computer_use). Generalized from the most-mature
//  computer_use scaffolding so all paths funnel through one host
//  (`SubagentSession`) and one compact-result contract (`SubagentResult`)
//  instead of four bespoke implementations.
//
//  This file is intentionally behavior-free: it declares the contract the
//  kinds + host agree on. Wiring (the kinds, the feed binding, the handoff
//  middleware, the capability registry) lands in the dedicated files.
//

import Foundation

// MARK: - Scope

/// Identifies one nested subagent run and the chat scope it belongs to.
///
/// Resolved once from `ChatExecutionContext` (with fresh fallbacks outside
/// chat — HTTP / eval — so the loop still runs, just without the row
/// binding). Every subagent kind binds to its chat row the same way
/// `computer_use` does today.
public struct SubagentScope: Sendable, Equatable {
    /// The chat session whose tool call started this subagent.
    public let sessionId: String
    /// The originating tool-call id — the key the live feed/interrupt and
    /// the chat row are addressed by.
    public let toolCallId: String
    /// The agent whose model/settings scope the run.
    public let agentId: UUID
    /// Exact model selected by the parent turn. Nil on surfaces that do not
    /// publish a local parent (remote/API/eval calls).
    public let parentModelName: String?
    /// Explicit parent-turn Thinking choice. Nil preserves the nested model's
    /// own bundle default; true/false must survive every reconstructed step.
    public let enableThinking: Bool?
    public let reasoningEffort: String?
    /// Explicit parent-turn speculative decoding choice (adaptive on/off).
    public let speculativeDecoding: Bool?
    /// Explicit parent-turn keep-cache-in-RAM choice.
    public let keepCacheInRAM: Bool?
    /// Explicit parent-turn TREX routed-expert SSD offload choice.
    public let expertOffload: TrexExpertOffloadOverride?
    /// The tools the workflow step that started this run lists, when it
    /// runs inside a workflow. Installing the workflow authorized them, so
    /// a kind whose tool is here skips its per-agent enable flag.
    public let workflowGrantedToolNames: Set<String>?

    public init(
        sessionId: String,
        toolCallId: String,
        agentId: UUID,
        parentModelName: String? = nil,
        enableThinking: Bool? = nil,
        reasoningEffort: String? = nil,
        speculativeDecoding: Bool? = nil,
        keepCacheInRAM: Bool? = nil,
        expertOffload: TrexExpertOffloadOverride? = nil,
        workflowGrantedToolNames: Set<String>? = nil
    ) {
        self.sessionId = sessionId
        self.toolCallId = toolCallId
        self.agentId = agentId
        self.parentModelName = parentModelName
        self.enableThinking = enableThinking
        self.reasoningEffort = reasoningEffort
        self.speculativeDecoding = speculativeDecoding
        self.keepCacheInRAM = keepCacheInRAM
        self.expertOffload = expertOffload
        self.workflowGrantedToolNames = workflowGrantedToolNames
    }

    /// Whether a workflow step listing one of `capability`'s tools started
    /// this run.
    public func isGrantedByWorkflow(_ capability: SubagentCapability) -> Bool {
        guard let granted = workflowGrantedToolNames else { return false }
        return capability.toolNames.contains(where: granted.contains)
    }

    /// Resolve from the active chat execution context. Outside chat we fall
    /// back to fresh ids and the default agent, so kinds the Default agent may
    /// run (spawn / image) still work from HTTP / eval surfaces — they just
    /// won't bind to a chat row.
    ///
    /// The Default-agent fallback is NOT neutral for custom-agent-only kinds:
    /// `ComputerUseKind` / `BrowserUseKind` authorize against `agentId` and
    /// refuse `Agent.defaultId`. Two surfaces may run them: a custom agent
    /// bound on `ChatExecutionContext.currentAgentId` with the kind enabled
    /// (the chat turn, `AgentDelegationDispatcher`, `/agents/{id}/run`, the
    /// Claude Code bridge grant), and a workflow step that lists the kind's
    /// tool (`workflowGrantedToolNames`), whoever called the workflow. A
    /// bare `/v1` tool execution with neither is refused with the
    /// Default-agent message.
    public static func current() -> SubagentScope {
        SubagentScope(
            sessionId: ChatExecutionContext.currentSessionId ?? UUID().uuidString,
            toolCallId: ChatExecutionContext.currentToolCallId ?? UUID().uuidString,
            agentId: ChatExecutionContext.currentAgentId ?? Agent.defaultId,
            parentModelName: ChatExecutionContext.currentModelName,
            enableThinking: ChatExecutionContext.currentEnableThinking,
            reasoningEffort: ChatExecutionContext.currentReasoningEffort,
            speculativeDecoding: ChatExecutionContext.currentSpeculativeDecoding,
            keepCacheInRAM: ChatExecutionContext.currentKeepCacheInRAM,
            expertOffload: ChatExecutionContext.currentExpertOffload,
            workflowGrantedToolNames: ChatExecutionContext.workflowGrantedToolNames
        )
    }

    /// The parent turn's explicit Thinking choice, scoped to the model it was
    /// actually made FOR. `enableThinking` is the toggle state of the PARENT
    /// model's composer; forwarding it verbatim to a delegated run overrode
    /// the delegated model's own configured reasoning — a parent running
    /// Thinking-off forced a child configured Thinking-on into no-think, and
    /// vice versa (reported live: spawn enforcement not following the
    /// reasoning set for delegated models). The parent's choice survives only
    /// when the delegated model IS the parent's model (the documented
    /// reconstructed-step contract); any other child resolves its own
    /// persisted per-model options + bundle default through ChatEngine's
    /// agent-options path, exactly like the visible picker.
    private static func matchesModel(_ lhs: String, _ rhs: String) -> Bool {
        if lhs.caseInsensitiveCompare(rhs) == .orderedSame { return true }
        let lTail = lhs.split(separator: "/").last.map(String.init) ?? lhs
        let rTail = rhs.split(separator: "/").last.map(String.init) ?? rhs
        return lTail.caseInsensitiveCompare(rTail) == .orderedSame
    }

    public func enableThinking(forDelegatedModel model: String?) -> Bool? {
        guard let parent = parentModelName, let model, Self.matchesModel(model, parent) else { return nil }
        return enableThinking
    }

    /// The same model scope applies to effort Off/Low/etc. A different child
    /// must use its own choices, not the parent's possibly unsupported levels.
    public func reasoningEffort(forDelegatedModel model: String?) -> String? {
        guard let parent = parentModelName, let model, Self.matchesModel(model, parent) else { return nil }
        return reasoningEffort
    }

    /// Same-model speculative-decoding preference (adaptive MTP/DFlash/DSpark/DFly2 on/off).
    public func speculativeDecoding(forDelegatedModel model: String?) -> Bool? {
        guard let parent = parentModelName, let model, Self.matchesModel(model, parent) else { return nil }
        return speculativeDecoding
    }

    /// Same-model keep-cache-in-RAM preference.
    public func keepCacheInRAM(forDelegatedModel model: String?) -> Bool? {
        guard let parent = parentModelName, let model, Self.matchesModel(model, parent) else { return nil }
        return keepCacheInRAM
    }

    /// Same-model TREX routed-expert SSD offload preference.
    public func expertOffload(forDelegatedModel model: String?) -> TrexExpertOffloadOverride? {
        guard let parent = parentModelName, let model, Self.matchesModel(model, parent) else { return nil }
        return expertOffload
    }
}

// MARK: - Resolved model

/// The model a kind resolved for its run, validated BEFORE any residency
/// eviction (reject-before-evict). `isLocal` drives whether the optional
/// handoff middleware needs to free GPU residency first.
public struct ResolvedModel: Sendable, Equatable {
    /// User-facing model name (what the runner sends as `model`).
    public let name: String
    /// Stable installed-model id when known (local bundles); `nil` for
    /// remote/router models.
    public let id: String?
    /// True when this is an installed local bundle (so the handoff
    /// middleware may need single-GPU-residency eviction).
    public let isLocal: Bool

    public init(name: String, id: String? = nil, isLocal: Bool) {
        self.name = name
        self.id = id
        self.isLocal = isLocal
    }
}

// MARK: - Permission

/// Outcome of a kind's permission step. Each kind owns its consent UX (a
/// config gate, an interactive prompt, or a rich per-action gate inside
/// `run`); the host only needs the final allow/deny verdict.
public enum SubagentDecision: Sendable, Equatable {
    /// Proceed to (optional handoff +) run.
    case allow
    /// Refuse by policy (configuration). Maps to a `rejected` envelope.
    case denied(String)
    /// Refuse because the user explicitly declined an approval prompt. Maps
    /// to a `user_denied` envelope.
    case userDenied(String)
    /// Approved, but there is no capacity for this member right now (a
    /// sibling wave exceeded the launcher's local or remote fan-out limit).
    /// Maps to a retryable `unavailable` envelope: the model may run the
    /// work after the admitted siblings finish.
    case unavailable(String)
}

// MARK: - Result

/// The compact result a kind hands back. One shape across the whole
/// subagent family: a structured `payload` (the success `result` object the
/// inline-render bridge + agent-loop nudge read), plus a `summary` mirror
/// for surfaces that only want prose.
///
/// `@unchecked Sendable`: `payload` is a JSON object (scalars / strings /
/// arrays / nested dicts) built right before return, matching the existing
/// `ToolEnvelope.success(result:)` usage across the tools.
public struct SubagentResult: @unchecked Sendable {
    /// The success `result` object handed to `ToolEnvelope.success`.
    public var payload: [String: Any]
    /// Prose digest mirror for the live feed's terminal status + any surface
    /// that doesn't parse the payload. Defaults to the payload's `summary`.
    public var summary: String?

    public init(payload: [String: Any], summary: String? = nil) {
        self.payload = payload
        self.summary = summary ?? (payload["summary"] as? String) ?? (payload["digest"] as? String)
    }
}

// MARK: - Errors

/// Why a subagent run did not succeed, as a closed token. Failure envelopes
/// carry it under `failure_reason`, so a workflow step and telemetry can name
/// the cause after several causes share one envelope kind. (`reason` is a
/// legacy message key in `ToolEnvelope.failureMessage`.)
public enum SubagentFailureReason: String, Sendable, CaseIterable {
    case noReply = "no_reply"
    case parentCancelled = "parent_cancelled"
    case upstreamCancelled = "upstream_cancelled"
    case outputTokens = "output_tokens"
    case repetition
    case reasoningOnly = "reasoning_only"
    case userStopped = "user_stopped"
    case timeout
    case queueTimeout = "queue_timeout"
    case iterationCap = "iteration_cap"
    case overBudget = "over_budget"
    case empty
    case toolRejected = "tool_rejected"
    case childFailed = "child_failed"
    case admissionTimeout = "admission_timeout"
    case admissionCapacity = "admission_capacity"
    case memoryRefusal = "memory_refusal"
    case recursion
    case policyDenied = "policy_denied"
    case approvalDeclined = "approval_declined"
    // Why an `unavailable` target could not run.
    case agentMissing = "agent_missing"
    case noModel = "no_model"
    case modelBusy = "model_busy"
    case sessionBusy = "session_busy"
    case sessionMissing = "session_missing"
    case dispatchRefused = "dispatch_refused"

    public static let envelopeKey = "failure_reason"

    /// The reason a failure envelope carries, or the one its subagent
    /// metadata implies (`cancelled`, `admission`, `recursion`).
    static func carried(in object: [String: JSONValue]) -> SubagentFailureReason? {
        if let raw = object[envelopeKey]?.stringValue { return SubagentFailureReason(rawValue: raw) }
        let kind = object["kind"]?.stringValue
        if object["recursion"]?.boolValue == true { return .recursion }
        switch object["admission"]?.stringValue {
        case "timeout": return .admissionTimeout
        case "capacity_changed": return .admissionCapacity
        case "stable_memory_refusal": return .memoryRefusal
        case "cancelled": return kind == ToolEnvelope.Kind.userDenied.rawValue ? .userStopped : .parentCancelled
        default: break
        }
        if object["cancelled"]?.boolValue == true {
            return kind == ToolEnvelope.Kind.userDenied.rawValue ? .userStopped : .parentCancelled
        }
        return nil
    }
}

/// Typed non-success outcomes a kind can throw. The host maps each to the
/// canonical `ToolEnvelope` failure kind + retryable default, centralizing
/// the envelope construction while letting each kind keep its own message.
public enum SubagentError: Error, Sendable, LocalizedError {
    /// Policy refusal (configuration / not-spawnable / handoff disabled).
    case denied(String)
    /// User declined an interactive approval / stopped the run.
    case userDenied(String, reason: SubagentFailureReason? = nil)
    /// The kind cannot run right now (no model, tools not registered, agent
    /// missing). Not retryable as-is.
    case unavailable(String, reason: SubagentFailureReason? = nil)
    /// Malformed arguments for the kind's contract.
    case invalidArgs(message: String, field: String? = nil, expected: String? = nil)
    /// Hit a wall-clock / elapsed-time budget. Not retryable when the retry
    /// would get the same fixed budget for the same request.
    case timedOut(String, reason: SubagentFailureReason? = nil, retryable: Bool = true)
    /// Used the whole iteration budget without converging.
    case iterationCap(String)
    /// The inner loop attempted an unavailable child tool.
    case toolRejected(String)
    /// Overflowed the context window even after compaction.
    case overBudget(String)
    /// Returned empty output after tool execution.
    case emptyExhausted(String)
    /// Generic runtime failure; `retryable` chosen by the kind. `cause` is
    /// the failure as classified where it happened (a delegated chat's
    /// provider or model error), when one is known.
    case executionFailed(
        message: String, retryable: Bool = true, reason: SubagentFailureReason? = nil, cause: NodeRunFailure? = nil)

    public var message: String {
        switch self {
        case .denied(let m), .userDenied(let m, _), .unavailable(let m, _), .timedOut(let m, _, _), .iterationCap(let m),
            .toolRejected(let m), .overBudget(let m), .emptyExhausted(let m):
            return m
        case .invalidArgs(let m, _, _), .executionFailed(let m, _, _, _):
            return m
        }
    }

    /// The classified failure an `executionFailed` carries, if any.
    public var cause: NodeRunFailure? {
        if case .executionFailed(_, _, _, let cause) = self { return cause }
        return nil
    }

    /// The closed reason the envelope carries: the one the throw site named,
    /// else the one the case itself implies.
    public var reason: SubagentFailureReason? {
        switch self {
        case .userDenied(_, let reason), .unavailable(_, let reason), .executionFailed(_, _, let reason, _): return reason
        case .timedOut(_, let reason, _): return reason ?? .timeout
        case .iterationCap: return .iterationCap
        case .toolRejected: return .toolRejected
        case .overBudget: return .overBudget
        case .emptyExhausted: return .empty
        case .denied: return .policyDenied
        case .invalidArgs: return nil
        }
    }

    public var errorDescription: String? { message }

    /// The case name, snake_cased, for run records.
    public var kindName: String {
        switch self {
        case .denied: return "denied"
        case .userDenied: return "user_denied"
        case .unavailable: return "unavailable"
        case .invalidArgs: return "invalid_args"
        case .timedOut: return "timed_out"
        case .iterationCap: return "iteration_cap"
        case .toolRejected: return "tool_rejected"
        case .overBudget: return "over_budget"
        case .emptyExhausted: return "empty_exhausted"
        case .executionFailed: return "execution_failed"
        }
    }

    public var retryable: Bool {
        switch self {
        case .denied, .userDenied, .unavailable, .invalidArgs, .toolRejected: return false
        case .iterationCap, .overBudget, .emptyExhausted: return true
        case .timedOut(_, _, let retryable), .executionFailed(_, let retryable, _, _): return retryable
        }
    }

    /// Map to the canonical failure envelope JSON string.
    public func envelope(tool: String) -> String {
        let metadata = reason.map { [SubagentFailureReason.envelopeKey: $0.rawValue] as [String: Any] }
        switch self {
        case .denied(let m):
            return ToolEnvelope.failure(
                kind: .rejected, message: m, tool: tool, retryable: retryable, metadata: metadata)
        case .userDenied(let m, _):
            return ToolEnvelope.failure(
                kind: .userDenied, message: m, tool: tool, retryable: retryable, metadata: metadata)
        case .unavailable(let m, _):
            return ToolEnvelope.failure(
                kind: .unavailable, message: m, tool: tool, retryable: retryable, metadata: metadata)
        case .invalidArgs(let m, let field, let expected):
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: m,
                field: field,
                expected: expected,
                tool: tool
            )
        case .timedOut(let m, _, _):
            return ToolEnvelope.failure(
                kind: .timeout, message: m, tool: tool, retryable: retryable, metadata: metadata)
        case .iterationCap(let m), .overBudget(let m), .emptyExhausted(let m):
            return ToolEnvelope.failure(
                kind: .executionError, message: m, tool: tool, retryable: retryable, metadata: metadata)
        case .toolRejected(let m):
            return ToolEnvelope.failure(
                kind: .rejected, message: m, tool: tool, retryable: retryable, metadata: metadata)
        case .executionFailed(let m, _, _, _):
            return ToolEnvelope.failure(
                kind: .executionError,
                message: m,
                tool: tool,
                retryable: retryable,
                metadata: metadata
            )
        }
    }
}
