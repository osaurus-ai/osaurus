//
//  ComputerUseKind.swift
//  OsaurusCore — Subagent framework
//
//  The desktop-automation subagent kind that serves `computer_use`. It runs
//  the unchanged `ComputerUseLoop` (perceive → decide → gate → act → verify)
//  on the shared `SubagentSession` host so the recursion guard, the live
//  `SubagentFeed`, the interrupt token, and the compact-result contract are
//  shared with spawn / image.
//
//  What stays computer-use specific (NOT generalized):
//    - The per-action `ComputerUseGate` + the `ComputerUsePromptQueue` confirm
//      / cloud-vision consent overlay. The host permission is `.allow` — the
//      real consent surface is the gate inside `run`, exactly as before.
//
//  `modelSource = .inheritsParent` is the DEFAULT source: the loop drives the
//  parent chat model unless the agent set a per-agent `computer_use` model
//  override (the standard model-pick axis). When the resolved model is a
//  DIFFERENT local bundle than the resident chat model, `makeHandoff()` vends a
//  `ResidencyHandoff` via the shared `SubagentResidency` layer (unload the chat
//  model for the run, reload after); otherwise it stays passthrough. The vision
//  posture is computed from the RESOLVED model so screenshot escalation tracks
//  the chosen model.
//

import Foundation

/// Eval-only dependency injection for `ComputerUseKind`. Production callers
/// (`ComputerUseTool`) never set this; the OsaurusEvals `subagent` /
/// `computer_use` lane does. Bundling it lets `resolveModel` short-circuit the
/// MainActor agent/policy/vision lookups (there is no live agent in a headless
/// eval) and lets `run` drive the real `ComputerUseLoop` against a scripted,
/// in-memory `MacDriver` + a permissive gate. The host wrapper
/// (`SubagentSession` recursion guard, live feed, envelope mapping, compact
/// result) and the loop itself are exercised end to end, deterministically —
/// the desktop is never touched.
public struct ComputerUseEvalHarness: @unchecked Sendable {
    /// The model the loop drives (the eval run model, so the lane varies
    /// across the local-vs-frontier matrix even though the production kind
    /// inherits the parent agent's model).
    public let modelId: String
    /// The in-memory driver (e.g. `ScriptedCUDriver`) the loop perceives/acts on.
    public let driver: MacDriver
    /// The autonomy gate (typically a permissive `autonomous` preset).
    public let gate: ComputerUseGating
    /// Vision posture; `.none` keeps the loop on AX text only.
    public let vision: VisionContext
    /// Raw `agent_action` arguments-JSON strings that drive the loop with NO
    /// model call (the deterministic, CI-safe path). `nil` → the live `modelId`
    /// drives the loop (the model-planning lane).
    public let scriptedActions: [String]?

    public init(
        modelId: String,
        driver: MacDriver,
        gate: ComputerUseGating,
        vision: VisionContext = .none,
        scriptedActions: [String]? = nil
    ) {
        self.modelId = modelId
        self.driver = driver
        self.gate = gate
        self.vision = vision
        self.scriptedActions = scriptedActions
    }
}

final class ComputerUseKind: SubagentKind, SubagentPostAdmissionResidencyPlanning, SubagentContextAdmission,
    @unchecked Sendable
{
    let capability = SubagentCapabilityRegistry.computerUse

    private let goal: String
    /// The app the caller named; `nil` means the frontmost app, once the user
    /// agrees to hand it over.
    private let app: String?
    private let limits: RunLimits
    /// Eval seam (nil in production). When set, `resolveModel`/`run` use the
    /// injected model + scripted driver/gate instead of the live desktop.
    private let evalHarness: ComputerUseEvalHarness?

    /// Snapshot resolved on the main actor in `resolveModel`, consumed by
    /// `run`. Captured once so a mid-run settings edit can't change the rules
    /// under the running loop.
    private struct RunConfig {
        let ceiling: AutonomyCeiling?
        let policy: AutonomyPolicy
        let vision: VisionContext
        let policySummary: String
    }
    private var config: RunConfig?
    /// Residency plan resolved in `resolveModel` (reject-before-evict), run by
    /// `makeHandoff()`. `.none` when no swap is needed (parent model, a remote
    /// override, or the same local model already resident).
    private var residencyPlan: ResidencyPlan = .none
    private var invokingParentModelName: String?
    /// The history-window ceiling the loop enforces and admission prices:
    /// the resolved model window, or less when admission fitted it to the
    /// memory left. `nil` until `resolveModel` (and for evals).
    private var contextPositions: Int?
    private(set) var minimumAdmissionContextPositions: Int?
    private(set) var admissionContextWasMemoryFitted = false

    /// Funnel attribution for `ComputerUseTool`. `loopStarted` flips the
    /// moment `run` hands control to `ComputerUseLoop` (from then on the run
    /// emits its own `computer_use_run`); `refusalStage` names the gate that
    /// refused inside this kind so the tool can report it without parsing
    /// the failure envelope. Host-level refusals (recursion, admission, RAM
    /// safety) are classified from the envelope instead.
    private(set) var loopStarted = false
    private(set) var refusalStage: ComputerUseRefusalStage?

    /// Idle-wait budget (seconds) for the residency unload to wait for chat to
    /// go idle before giving up. The loop itself is step-capped (`RunLimits`),
    /// so this bounds only the pre-unload wait, not the run.
    private static let residencyIdleWaitSeconds = 120

    init(goal: String, app: String? = nil, limits: RunLimits, evalHarness: ComputerUseEvalHarness? = nil) {
        self.goal = goal
        self.app = app
        self.limits = limits
        self.evalHarness = evalHarness
    }

    var feedTitle: String { goal }

    func resolveModel(_ scope: SubagentScope) async throws -> ResolvedModel {
        invokingParentModelName = scope.parentModelName
        // Eval seam: the harness supplies the model directly, so the headless
        // run never depends on a live agent / policy store. Same-model kind, so
        // `isLocal` is irrelevant (no residency handoff).
        if let evalHarness {
            return ResolvedModel(name: evalHarness.modelId, id: nil, isLocal: false)
        }
        let agentId = scope.agentId
        // Defense in depth for stale/direct invocations that did not pass
        // through a request ToolExecutionScope. Computer Use is custom-agent
        // only and remains governed by both its per-agent flag and Tools.
        // Each refusal names its own gate: one shared "not enabled" string
        // sent users to the per-agent toggle when the real fix was switching
        // off the Default agent or turning Tools back on.
        try await validateAuthority(scope)
        // One shared path for precedence (per-agent `computer_use` override →
        // Model Defaults → Computer Use Model → the parent agent's model), the
        // fail-closed check on an assigned model, and the live
        // residency decision (reject-before-evict; a remote override / the
        // inherited model needs no swap). The chat model is already idle here —
        // the parent turn is awaiting this tool result. `evalModel` is nil: the
        // eval harness is handled by the early-return above (it carries a
        // driver/gate/vision, not just a model).
        let resolved: SubagentModelResolution.Resolved
        do {
            resolved = try await SubagentModelResolution.resolve(
                capabilityId: capability.id,
                agentId: agentId,
                evalModel: nil,
                invokingParentModelName: scope.parentModelName,
                idleWaitSeconds: Self.residencyIdleWaitSeconds,
                deniedMessage:
                    "Running Computer Use on a different local model requires \"Swap Local Models for "
                    + "Subagents\" enabled in Settings → Agents → Delegation (so the chat model can unload to "
                    + "make room).",
                unavailableMessage:
                    "No model is selected for this agent, so Computer Use can't run. Pick a model first.",
                assignedUnavailableMessage: { id in
                    "Computer Use is set to use \(id), which isn't installed or connected. Download it in "
                        + "Local Models → Computer Use, reconnect its provider, or choose another model in "
                        + "Model Defaults → Computer Use Model or this agent's Computer Use settings."
                },
                defaultModel: { scope.parentModelName ?? AgentManager.shared.effectiveModel(for: agentId) }
            )
        } catch SubagentError.denied(let message) {
            refusalStage = .handoffDenied
            throw SubagentError.denied(message)
        } catch SubagentError.unavailable(let message, let reason) {
            refusalStage = .modelUnavailable
            throw SubagentError.unavailable(message, reason: reason)
        }
        let modelId = resolved.model
        // Snapshot the run rules from the RESOLVED model in a second main-actor
        // hop: the agent's autonomy ceiling, a snapshot of the user policy, and
        // the vision context (image support + local-vs-cloud posture +
        // cloud-vision consent) so screenshot escalation tracks the chosen model.
        let snapshot = await MainActor.run {
            () -> (ceiling: AutonomyCeiling?, policy: AutonomyPolicy, vision: VisionContext) in
            let ceiling = AgentManager.shared.agent(for: agentId)?.settings.computerUseCeiling
            let policy = ComputerUsePolicyStore.load()
            return (ceiling, policy, VisionContext.resolved(for: modelId))
        }
        self.config = RunConfig(
            ceiling: snapshot.ceiling,
            policy: snapshot.policy,
            vision: snapshot.vision,
            policySummary: ComputerUseTool.policySummary(
                policy: snapshot.policy,
                ceiling: snapshot.ceiling
            )
        )
        self.residencyPlan = resolved.decision.plan
        let window = await AgentLoopBudget.resolveContextWindow(modelId: modelId)
        contextPositions = window
        minimumAdmissionContextPositions = min(
            window,
            ComputerUseLoop.minimumStepPositions(
                goal: goal, policySummary: config?.policySummary ?? "", vision: snapshot.vision
            )
        )
        admissionContextWasMemoryFitted = false
        return ResolvedModel(name: modelId, id: resolved.installedModelID, isLocal: resolved.decision.isLocal)
    }

    func admissionRequestEstimate() -> SubagentChildRequestEstimate? {
        contextPositions.map {
            SubagentChildRequestEstimate(seedCharacters: nil, maxOutputTokens: nil, enforcedPositionCeiling: $0)
        }
    }

    func tightenAdmissionContextPositions(to limit: Int) -> Bool {
        guard let current = contextPositions, let minimum = minimumAdmissionContextPositions,
            limit >= minimum, limit < current
        else { return false }
        contextPositions = limit
        admissionContextWasMemoryFitted = true
        return true
    }

    func refreshedResidencyPlanAfterAdmission(for resolved: ResolvedModel) async throws -> ResidencyPlan {
        residencyPlan = try await SubagentResidency.refreshedPlan(
            for: resolved,
            invokingParentModelName: invokingParentModelName,
            idleWaitSeconds: Self.residencyIdleWaitSeconds,
            deniedMessage: "Computer Use could not safely hand off the invoking model."
        )
        return residencyPlan
    }

    /// The stage-specific refusal for a direct/stale invocation, or `nil` when
    /// the agent may run Computer Use. Pure over the resolved agent so the
    /// message contract is unit-testable without `AgentManager`.
    static func authorizationRefusal(agentId: UUID, agent: Agent?) -> String? {
        if agentId == Agent.defaultId {
            return "Computer Use is not available to the built-in Default agent. "
                + "Switch to a custom agent that has Computer Use enabled "
                + "(Agents → the agent → Abilities → Subagents → Computer Use)."
        }
        guard let agent else {
            return "Computer Use is not enabled for this custom agent: the agent could not be "
                + "found, so its Computer Use setting cannot be checked."
        }
        if !agent.toolsEnabled {
            return "Computer Use is paused for this custom agent because Tools is off. "
                + "Turn Tools on for the agent to use Computer Use."
        }
        if !agent.settings.computerUseEnabled {
            return "Computer Use is not enabled for this custom agent. Enable it under "
                + "Agents → the agent → Abilities → Subagents → Computer Use."
        }
        return nil
    }

    func makeHandoff() -> SubagentHandoff {
        SubagentResidency.handoff(for: residencyPlan)
    }

    func validateExecutionAuthority(_ scope: SubagentScope, resolved: ResolvedModel) async throws {
        try await validateAuthority(scope)
    }

    private func validateAuthority(_ scope: SubagentScope) async throws {
        guard evalHarness == nil else { return }
        if scope.isGrantedByWorkflow(capability) { return }
        let refusal = await MainActor.run {
            Self.authorizationRefusal(
                agentId: scope.agentId, agent: AgentManager.shared.agent(for: scope.agentId)
            )
        }
        if let refusal {
            refusalStage = .agentAuth
            throw SubagentError.denied(refusal)
        }
    }

    func admissionClass(_ resolved: ResolvedModel) -> SubagentAdmissionClass {
        SubagentResidency.admissionClass(isLocal: resolved.isLocal, plan: residencyPlan)
    }

    /// `.allow` at the host level: the consent surface is the per-action gate
    /// (`ComputerUseGate` + confirm overlay) wired inside `run`, not a per-call
    /// approval card. Accessibility preflight stays on the tool's
    /// `PermissionedTool` gate before the host is even reached.
    func permission(_ scope: SubagentScope, _ resolved: ResolvedModel) async -> SubagentDecision {
        .allow
    }

    /// Mints a child-scoped session ID so Computer Use's screenshot turns never
    /// overwrite or evict the parent chat's SSD prefix cache chain.
    static func childSessionId(for scope: SubagentScope) -> String {
        "computer-use-\(scope.agentId.uuidString)-\(UUID().uuidString)"
    }

    func run(
        _ scope: SubagentScope,
        _ resolved: ResolvedModel,
        feed: SubagentFeed,
        interrupt: InterruptToken
    ) async throws -> SubagentResult {
        let childSessionId = Self.childSessionId(for: scope)
        // Eval seam: drive the real loop against the injected scripted driver +
        // gate. No prompt queue (auto-approve), no telemetry, no desktop — the
        // host wrapper + loop + result contract are still exercised in full.
        if let evalHarness {
            let result = await ComputerUseLoop.run(
                goal: goal,
                modelId: resolved.name,
                driver: evalHarness.driver,
                gate: evalHarness.gate,
                feed: feed,
                interrupt: interrupt,
                confirm: { _ in true },
                targetApp: app,
                limits: limits,
                policySummary: "",
                vision: evalHarness.vision,
                sessionId: childSessionId,
                enableThinking: scope.enableThinking(forDelegatedModel: resolved.name),
                reasoningEffort: scope.reasoningEffort(forDelegatedModel: resolved.name),
                nextAction: evalHarness.scriptedActions.map {
                    ComputerUseLoop.scriptedProvider(rawArguments: $0)
                }
            )
            return try Self.mapOutcome(result, model: resolved.name, maxSteps: limits.maxSteps)
        }

        guard let config else {
            throw SubagentError.unavailable("Computer Use could not resolve its run configuration.")
        }
        loopStarted = true
        let toolCallId = scope.toolCallId
        // The confirm/consent overlay drains off `ComputerUsePromptQueue`; clear
        // any pending prompts for this run on Stop and when it ends (mirrors the
        // old tool's defer). The host only unregisters the feed + interrupt.
        let promptCancel = ComputerUsePromptQueue.cancelOnInterrupt(interrupt, toolCallId: toolCallId)
        defer {
            interrupt.removeInterruptObserver(promptCancel)
            Task { @MainActor in
                ComputerUsePromptQueue.shared.cancelAll(forToolCallId: toolCallId)
            }
        }

        var limits = limits
        limits.contextPositions = contextPositions
        let locksTarget = config.policy.lockAppWhileWorking
        let takeover = await MainActor.run {
            TakeoverController(locksTarget: locksTarget, onStop: { interrupt.interrupt() })
        }

        let result = await ComputerUseLoop.run(
            goal: goal,
            modelId: resolved.name,
            driver: NativeMacDriver(),
            gate: ComputerUseGate(policy: config.policy, ceiling: config.ceiling),
            feed: feed,
            interrupt: interrupt,
            confirm: { preview in
                await ComputerUsePromptQueue.shared.requestConfirmation(
                    preview,
                    toolCallId: toolCallId
                )
            },
            requestCloudVisionConsent: {
                await ComputerUsePromptQueue.shared.requestCloudVisionConsent(toolCallId: toolCallId)
            },
            confirmUnavailable: {
                await MainActor.run {
                    // The paired phone shows the card for its own runs.
                    ComputerUsePromptQueue.shared.canPresent || ChatExecutionContext.hasRemoteReviewer
                        ? nil
                        : "no chat window is open to show the approval card"
                }
            },
            targetApp: app,
            confirmTakeover: { appName in
                await ComputerUsePromptQueue.shared.requestConfirmation(
                    ActionPreview(
                        appName: appName,
                        actionLabel: L("Take over"),
                        targetLabel: nil,
                        effect: .navigate,
                        note: L("Computer Use will work in this app until it finishes or you press Stop.")
                    ),
                    toolCallId: toolCallId
                )
            },
            limits: limits,
            policySummary: config.policySummary,
            vision: config.vision,
            sessionId: childSessionId,
            enableThinking: scope.enableThinking(forDelegatedModel: resolved.name),
            reasoningEffort: scope.reasoningEffort(forDelegatedModel: resolved.name),
            presenter: TakeoverPresenter(controller: takeover)
        )

        await MainActor.run {
            FeatureTelemetry.computerUseRun(
                result.metrics,
                outcome: ComputerUseTool.outcomeToken(result.outcome)
            )
        }
        return try Self.mapOutcome(result, model: resolved.name, maxSteps: limits.maxSteps)
    }

    /// Map a finished `ComputerUseLoop` run onto the shared subagent result
    /// contract: `done` → a compact success payload; `interrupted` → a
    /// `user_denied` envelope; every other non-completion → a non-retryable
    /// `execution_error` carrying the loop's own reason so the parent can
    /// pivot without a blind retry. Shared by the production and eval paths so
    /// the envelope mapping the `subagent` eval lane asserts is the real one.
    static func mapOutcome(
        _ result: ComputerUseRunResult,
        model: String,
        maxSteps: Int
    ) throws -> SubagentResult {
        switch result.outcome {
        case .done(let summary):
            return SubagentResult(
                payload: [
                    "kind": "computer_use",
                    "model": model,
                    "summary": summary,
                    "steps": result.metrics.steps,
                    "max_steps": maxSteps,
                ] as [String: Any],
                summary: summary
            )
        case .interrupted:
            throw SubagentError.userDenied("Computer Use was stopped by the user.", reason: .userStopped)
        case .declined:
            throw SubagentError.userDenied(result.outcome.summary, reason: .approvalDeclined)
        case let outcome where outcome.isBudgetExhausted:
            return partialResult(result, model: model, maxSteps: maxSteps)
        case .gaveUp, .deadEnd, .stepCapReached, .failed:
            var message = result.outcome.summary
            if let report = result.progress.report {
                message += "\n\nProgress before stopping:\n" + report
            }
            throw SubagentError.executionFailed(message: message, retryable: false)
        }
    }

    static let continueInstruction =
        "To finish, call computer_use again with a goal that covers only the remaining work, starting from "
        + "where this run ended. Do not repeat the original goal from the beginning."

    /// A run that ran out of steps or time: what it did and where it ended,
    /// so the parent continues the work instead of starting over.
    private static func partialResult(
        _ result: ComputerUseRunResult,
        model: String,
        maxSteps: Int
    ) -> SubagentResult {
        let stopped =
            result.outcome == .stepCapReached
            ? "Stopped after all \(maxSteps) steps without finishing."
            : "Stopped at the time limit after \(result.metrics.steps) of \(maxSteps) steps without finishing."
        var summary = stopped
        if let report = result.progress.report {
            summary += "\n" + report
        }
        var payload: [String: Any] = [
            "kind": "computer_use",
            "model": model,
            "summary": summary,
            "success": false,
            "partial": true,
            "steps": result.metrics.steps,
            "max_steps": maxSteps,
            "completed": result.progress.lines(),
            "next": continueInstruction,
        ]
        if let app = result.progress.app { payload["current_app"] = app }
        if let window = result.progress.window { payload["current_window"] = window }
        return SubagentResult(payload: payload, summary: stopped)
    }
}
