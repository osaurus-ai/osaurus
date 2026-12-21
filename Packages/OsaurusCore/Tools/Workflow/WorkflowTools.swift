//
//  WorkflowTools.swift
//  osaurus
//
//  Calling installed workflows. Each workflow a custom agent enables is a
//  `workflow_<slug>` tool whose parameters are the workflow's input schema;
//  the Orchestrator has one `run_workflow` tool for the workflows marked
//  visible to it. Both check setup before every call and answer with a
//  `WorkflowCallResult`. A chat waits for the run (its forms show inline);
//  a Work Mode task, or a chat's routed run, gets `awaiting_user` when the
//  run stops for a form and resumes when the run ends.
//

import Foundation

enum WorkflowToolCall {
    static func caller(kind: WorkflowCaller.Kind) async -> WorkflowCaller {
        let agentID = ChatExecutionContext.currentAgentId
        let agentName = await MainActor.run { agentID.flatMap { AgentManager.shared.agent(for: $0)?.name } }
        let inOpenHarnessChat = await isInOpenHarnessChat()
        var caller = WorkflowCaller(
            kind: kind, agentID: agentID, agentName: agentName, sessionID: ChatExecutionContext.currentSessionId,
            background: ChatExecutionContext.currentBackgroundId != nil || (isHeadless && !inOpenHarnessChat),
            toolCallID: ChatExecutionContext.currentToolCallId,
            isExternalSurface: ChatExecutionContext.isExternalSurface,
            hasRemoteReviewer: ChatExecutionContext.hasRemoteReviewer,
            isUnattendedDispatch: ChatExecutionContext.isUnattendedDispatch,
            folderPath: ChatExecutionContext.currentFolderRoot?.path)
        caller.deniesUnapprovedPrompts = ChatExecutionContext.denyUnapprovedToolPrompts
        if let participant = sharedRunCaller {
            caller.onBehalfOf = participant
            caller.workspaceId = sharedRunWorkspaceId
        }
        return caller
    }

    /// The person or agent driving this call through one of this Mac's
    /// shared agents (`/agents/{id}/run` with a teammate, guest or remote
    /// agent as caller). nil for the owner, their own devices, channel
    /// senders and every in-app surface.
    static var sharedRunCaller: Participant? {
        guard ChatExecutionContext.isExternalSurface, let participant = ChatExecutionContext.currentParticipant
        else { return nil }
        switch participant.kind {
        case .teammate, .invitePeer, .remoteAgent: return participant
        default: return nil
        }
    }

    /// The workspace a shared run came through; nil for guests.
    static var sharedRunWorkspaceId: String? {
        let id =
            ChatExecutionContext.ownerApprovalRoute?.workspaceId
            ?? ChatExecutionContext.workspaceBillingContext?.workspaceId
        guard let id, !id.isEmpty else { return nil }
        return id
    }

    /// `.ask` for a shared run of a workflow the owner opened to teammates,
    /// so the call reaches the owner through the agent's teammate approval
    /// (`OwnerApprovalService`) and is denied when that is off. A workflow
    /// that is not open to teammates resolves `.auto` here and is refused
    /// with a clear message by `run` before anything starts.
    static func sharedRunPolicy(workflowID: UUID?) async -> ToolPermissionPolicy {
        guard sharedRunCaller != nil, let workflowID else { return .auto }
        let open = await MainActor.run { InstalledWorkflowStore.shared.workflow(id: workflowID)?.teammatesCanRun }
        return open == true ? .ask : .auto
    }

    static func teammateRefusal(workflow: String, tool: String) -> String {
        ToolEnvelope.failure(
            kind: .rejected,
            message: "\(workflow) is not open to people this agent is shared with, so it did not run. "
                + "Tell them its owner has not allowed it; do not try another workflow in its place.",
            tool: tool, retryable: false)
    }

    /// Every start, finish, and refusal of a run someone else started (a
    /// teammate or an invite-link guest) lands in Insights → Interactions
    /// with who it was; a teammate's also goes to the workspace audit log.
    static func auditTeammateRun(
        _ event: WorkspaceAuditEventKind, caller: WorkflowCaller, workflow: String, runID: UUID?,
        details: [String: String] = [:]
    ) {
        if let interaction = interaction(event, caller: caller, workflow: workflow, runID: runID, details: details) {
            InsightsService.logEgress(
                category: .interaction, source: WorkflowActivityLogger.source(for: caller),
                method: interaction.method, path: interaction.path, statusCode: interaction.statusCode,
                durationMs: 0, egress: EgressInfo(details: interaction.details), locality: .local,
                attribution: InsightsService.ActivityAttribution(
                    agentId: caller.agentID, sessionId: caller.sessionID.flatMap(UUID.init(uuidString:)),
                    workflowRunId: runID, participant: caller.onBehalfOf))
        }
        guard let participant = caller.onBehalfOf, let workspaceId = caller.workspaceId else { return }
        let agentID = caller.agentID
        Task {
            let agent = await MainActor.run { agentID.flatMap { AgentManager.shared.agent(for: $0) } }
            await WorkspaceAuditLog.shared.recordWorkflowRun(
                event, workspaceId: workspaceId, caller: participant, agentAddress: agent?.agentAddress,
                agentName: agent?.name ?? caller.agentName, workflowName: workflow, runId: runID, details: details)
        }
    }

    struct Interaction: Equatable {
        var method: String
        var path: String
        var statusCode: Int
        var details: [String: String]
    }

    /// The Interactions row for a run someone else started; nil for the
    /// owner's own runs.
    static func interaction(
        _ event: WorkspaceAuditEventKind, caller: WorkflowCaller, workflow: String, runID: UUID?,
        details: [String: String] = [:]
    ) -> Interaction? {
        guard let participant = caller.onBehalfOf else { return nil }
        var row = details
        row["kind"] = "workflow_run"
        row["workflow"] = workflow
        row["requester"] = ParticipantFormatter.short(participant)
        row["requester_kind"] = participant.kind.rawValue
        if let workspaceId = caller.workspaceId { row["workspace_id"] = workspaceId }
        if let runID { row["run_id"] = runID.uuidString }
        switch event {
        case .workflowRunStarted:
            return Interaction(method: "START", path: "/workflows/run", statusCode: 202, details: row)
        case .workflowRunRefused:
            return Interaction(method: "REFUSE", path: "/workflows/run", statusCode: 403, details: row)
        default:
            let ok = details["success"] == "true"
            return Interaction(method: "FINISH", path: "/workflows/run", statusCode: ok ? 200 : 500, details: row)
        }
    }

    /// An external caller (HTTP agent run, MCP bridge) has no window to
    /// show a form in, so its runs park like Work Mode's. The owner's
    /// paired phone answers forms over the relay, so its calls still wait.
    static var isHeadless: Bool {
        ChatExecutionContext.isExternalSurface && !ChatExecutionContext.hasRemoteReviewer
    }

    /// A harness bridge call from a chat open in a window: its forms ask
    /// in that chat (`syncWorkflowDialogs`) instead of parking.
    static func isInOpenHarnessChat() async -> Bool {
        guard let chatId = ChatExecutionContext.harnessChatId else { return false }
        return await MainActor.run { HarnessBridgeCall.openChat(chatId) != nil }
    }

    /// Checks setup and input, runs the workflow, and encodes the outcome.
    /// `routed`: see `follow`.
    static func run(
        workflowID: UUID, input: JSONValue, caller: WorkflowCaller, tool: String, routed: Bool = false
    ) async -> String {
        let started = await start(workflowID: workflowID, input: input, caller: caller, tool: tool)
        let runID: UUID
        switch started {
        case .failure(let failure): return failure.envelope
        case .success(let id): runID = id
        }
        let workflow = await MainActor.run { InstalledWorkflowStore.shared.workflow(id: workflowID) }
        return await follow(runID, workflow: workflow, caller: caller, tool: tool, routed: routed)
    }

    /// Runs an agent's wrapper (`AgentWrapperCatalog`) for its launcher. A
    /// teammate driving one of this Mac's shared agents can't reach the
    /// Orchestrator's agents through it; a custom agent's own hand-off
    /// waits for the owner's approval in the step instead.
    static func runWrapper(_ wrapper: AgentWrapper, input: JSONValue, caller: WorkflowCaller, tool: String) async
        -> String
    {
        guard caller.onBehalfOf == nil || caller.kind == .agent else {
            await recordRefusal(
                caller: caller, target: "wrapper", reason: "not_open_to_teammates", agentTarget: wrapperAgentTarget(wrapper))
            return teammateRefusal(workflow: wrapper.name, tool: tool)
        }
        let installed = wrapper.installed
        let issues = JSONSchemaValidator.validate(input, against: installed.definition.inputSchema)
        if let first = issues.first {
            await recordRefusal(
                caller: caller, target: "wrapper", reason: "invalid_input", agentTarget: wrapperAgentTarget(wrapper))
            let shape =
                wrapper.worker == nil
                ? "`\(AgentWrapperCatalog.taskInput)` (the request in the user's words) and, for a follow-up, "
                    + "`\(AgentWrapperCatalog.continueInput)` (a `session_id` it returned). "
                : "one input, `\(AgentWrapperCatalog.taskInput)`: the request in the user's words. "
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "\(wrapper.name) takes " + shape + issues.map(\.description).joined(separator: "; "),
                field: first.path, tool: tool)
        }
        let parentModel = ChatExecutionContext.currentModelName
        let refusal: (reason: String, envelope: String)? = await MainActor.run {
            wrapperPreflight(wrapper, caller: caller, parentModel: parentModel, tool: tool, input: input)
        }
        if let refusal {
            await MainActor.run {
                FeatureTelemetry.workflowRunRefused(
                    caller: caller.kind.rawValue, target: "wrapper", reason: refusal.reason,
                    agentTarget: wrapperAgentTarget(wrapper), setupBlocker: setupBlocker(inRefusal: refusal.envelope))
            }
            return refusal.envelope
        }
        let runID = await MainActor.run { WorkflowRunService.shared.startWrapper(wrapper, input: input, caller: caller) }
        return await follow(runID, workflow: installed, caller: caller, tool: tool, routed: true)
    }

    /// What would stop a wrapper's one step before it does any work, so the
    /// call is refused instead of starting a run that fails at once: the
    /// agent is gone or no longer allowed, a custom agent still needs
    /// first-run setup or runs on a harness, `continue` names no session
    /// the agent can pick up, a helper can't run for this caller (Files
    /// with no folder, Computer with nobody at the Mac), or nothing names a
    /// model for it to run on. A model that is named but not reachable yet
    /// is left to the step, which waits for a provider still connecting. A
    /// teammate's shared agent runs on their Mac's model.
    @MainActor
    static func wrapperPreflight(
        _ wrapper: AgentWrapper, caller: WorkflowCaller, parentModel: String?, tool: String,
        input: JSONValue = .object([:]),
        agentModel: (UUID) -> String? = { AgentManager.shared.effectiveModel(for: $0) },
        setupCheck: (Agent) -> SetupReport = { SetupChecker.check($0) },
        hasFolder: (WorkflowCaller) -> Bool = { WorkflowRunService.hasCallerFolder($0) },
        resumeCheck: (UUID, AgentDispatchTarget, String) throws -> Void = {
            _ = try AgentDelegationDispatcher.validateResumeSession($0, target: $1, targetAgentName: $2)
        }
    ) -> (reason: String, envelope: String)? {
        let model: String?
        if let worker = wrapper.worker {
            if worker == .computer, !BuiltInWorkerRunner.computerCanRun(for: caller) {
                return (
                    "agent_unavailable",
                    ToolEnvelope.failure(
                        kind: .unavailable, message: BuiltInWorkerRunner.computerUnattendedMessage, tool: tool,
                        retryable: false)
                )
            }
            if worker == .files || worker == .code, ChatExecutionContext.folderAccessIssue != nil {
                return ("agent_unavailable", FolderToolHelpers.noActiveFolderEnvelope(tool: tool))
            }
            if worker == .files, !hasFolder(caller) {
                return (
                    "needs_setup",
                    ToolEnvelope.failure(
                        kind: .unavailable, message: BuiltInWorkerRunner.filesNeedsFolderMessage, tool: tool,
                        retryable: false,
                        metadata: [
                            "needs_user_action": true,
                            "blockers": [
                                ["kind": "working_folder", "detail": BuiltInWorkerRunner.filesNeedsFolderMessage]
                            ],
                        ])
                )
            }
            model = parentModel ?? agentModel(Agent.defaultId)
        } else {
            let spec = AgentNodeSpec(agent: wrapper.name, workspace: wrapper.workspace, task: "")
            switch AgentNodeExecutor.resolve(
                spec.requirement, binding: wrapper.workspace?.key ?? wrapper.agentID.uuidString, in: .live())
            {
            case .unavailable(let message):
                return (
                    "agent_unavailable",
                    ToolEnvelope.failure(
                        kind: .unavailable, message: "\(wrapper.name) can't take this: \(message)", tool: tool,
                        retryable: false)
                )
            case .target(let target):
                let launcher = caller.agentID ?? Agent.defaultId
                guard AgentNodeExecutor.isAllowed(target, launcher: launcher) else {
                    return (
                        "agent_unavailable",
                        ToolEnvelope.failure(
                            kind: .unavailable,
                            message: AgentNodeExecutor.notAllowedMessage(
                                target.name, isDefault: launcher == Agent.defaultId),
                            tool: tool, retryable: false)
                    )
                }
                if case .local(let id, _) = target {
                    if let refusal = agentSetupRefusal(agentID: id, tool: tool, check: setupCheck) {
                        return ("needs_setup", refusal)
                    }
                    if let harness = AgentManager.shared.harnessUnsupportedError(for: id) {
                        return (
                            "harness_unsupported",
                            ToolEnvelope.failure(
                                kind: .unavailable, message: harness.localizedDescription, field: "agent",
                                tool: tool, retryable: false)
                        )
                    }
                }
                if let refusal = continueRefusal(input, target: target, tool: tool, resumeCheck: resumeCheck) {
                    return ("invalid_input", refusal)
                }
            }
            if wrapper.workspace != nil { return nil }
            model = agentModel(wrapper.agentID) ?? parentModel
        }
        guard (model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty else { return nil }
        return (
            "no_model",
            envelope(
                WorkflowCallResult(
                    status: .needsSetup, reasons: [L("No model is selected for \(wrapper.name) to run on.")],
                    noModel: true),
                workflow: wrapper.name, tool: tool)
        )
    }

    /// The refusal for a wrapper call whose `continue` names no session
    /// `target` can pick up: not a session id, or one the step would turn
    /// down (missing, still running, another agent's). Nil to proceed.
    @MainActor
    static func continueRefusal(
        _ input: JSONValue, target: AgentNodeExecutor.Target, tool: String,
        resumeCheck: (UUID, AgentDispatchTarget, String) throws -> Void
    ) -> String? {
        let raw =
            input.objectValue?[AgentWrapperCatalog.continueInput]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !raw.isEmpty else { return nil }
        guard let sessionID = UUID(uuidString: raw) else {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: L("`continue` must be a `session_id` an earlier run of “\(target.name)” returned. Omit it to start a new task."),
                field: AgentWrapperCatalog.continueInput, tool: tool)
        }
        do {
            try resumeCheck(sessionID, target.dispatchTarget, target.name)
            return nil
        } catch let error as SubagentError {
            return error.envelope(tool: tool)
        } catch {
            return ToolEnvelope.fromError(error, tool: tool)
        }
    }

    /// Non-nil when `agentID` is still flagged for first-run setup AND the
    /// readiness check finds a blocking item. A clean check clears the flag
    /// so this costs nothing on later hand-offs; advisory-only items let the
    /// run proceed.
    @MainActor
    static func agentSetupRefusal(
        agentID: UUID, tool: String, check: (Agent) -> SetupReport = { SetupChecker.check($0) }
    ) -> String? {
        guard SetupStateStore.shared.needsSetup(agentID),
            let agent = AgentManager.shared.agent(for: agentID)
        else { return nil }
        let report = check(agent)
        if report.isClean {
            SetupStateStore.shared.clear(agentID)
            return nil
        }
        guard report.hasBlockers else { return nil }
        let blockers = report.blocking
        _ = ToastManager.shared.action(
            L("Setup needed for \(agent.name)"),
            message: blockers.map(\.detail).joined(separator: " "),
            action: .openSettings(tab: "agents"),
            buttonTitle: L("Open Agent Settings")
        )
        return ToolEnvelope.failure(
            kind: .unavailable,
            message: "Agent `\(agent.name)` cannot run yet: "
                + blockers.map { "\($0.title.lowercased()): \($0.detail)" }.joined(separator: " ")
                + " Only the user can fix this, in Osaurus (Agents → \(agent.name)). Tell them what is "
                + "needed and stop; do not retry until they confirm it is done.",
            tool: tool,
            retryable: false,
            metadata: [
                "needs_user_action": true,
                "agent_id": agent.id.uuidString,
                "blockers": blockers.map { ["kind": $0.kind.rawValue, "value": $0.value, "detail": $0.detail] },
            ]
        )
    }

    /// The `agent_target` token of a wrapper's agent.
    static func wrapperAgentTarget(_ wrapper: AgentWrapper) -> String {
        if let worker = wrapper.worker { return "helper_" + worker.rawValue }
        return wrapper.workspace != nil ? "workspace" : "custom"
    }

    /// The first blocker's kind in an `agentSetupRefusal` envelope.
    static func setupBlocker(inRefusal envelope: String) -> String? {
        guard let object = JSONValue.parse(envelope)?.objectValue,
            case .array(let blockers)? = object["blockers"]
        else { return nil }
        return blockers.first?.objectValue?["kind"]?.stringValue
    }

    /// `workflow_run_refused` for a request turned away before a run
    /// started. `target` is `installed`, `wrapper`, or `prepared`.
    static func recordRefusal(
        caller: WorkflowCaller, target: String, reason: String, agentTarget: String? = nil
    ) async {
        await recordRefusal(callerKind: caller.kind, target: target, reason: reason, agentTarget: agentTarget)
    }

    static func recordRefusal(
        callerKind: WorkflowCaller.Kind, target: String, reason: String, agentTarget: String? = nil
    ) async {
        await MainActor.run {
            FeatureTelemetry.workflowRunRefused(
                caller: callerKind.rawValue, target: target, reason: reason, agentTarget: agentTarget)
        }
    }

    @MainActor
    static func recordRefusalNow(
        caller: WorkflowCaller, target: String, reason: String, report: SetupReport? = nil
    ) {
        FeatureTelemetry.workflowRunRefused(
            caller: caller.kind.rawValue, target: target, reason: reason,
            setupBlocker: report?.blocking.first?.kind.rawValue)
    }

    /// The `workflow_run_refused` reason for a blocking setup report.
    static func refusalReason(_ report: SetupReport) -> String {
        if SetupChecker.onlyKeysMissing(report) { return "missing_keys" }
        if report.blocking.contains(where: \.hasNoModel) { return "no_model" }
        return "needs_setup"
    }

    /// Runs a first-run ask (`PreparedAskCatalog`) by id. Owner only, with
    /// the same setup and input checks an installed workflow gets.
    static func runPrepared(_ workflow: InstalledWorkflow, input: JSONValue, caller: WorkflowCaller, tool: String)
        async -> String
    {
        guard caller.onBehalfOf == nil else {
            await recordRefusal(caller: caller, target: "prepared", reason: "not_open_to_teammates")
            return teammateRefusal(workflow: workflow.name, tool: tool)
        }
        let failure: String? = await MainActor.run { () -> String? in
            let report = SetupChecker.check(
                workflow, secrets: .caller(caller.credentialAgentID), attended: caller.isAttended)
            if !report.blocking.isEmpty {
                recordRefusalNow(caller: caller, target: "prepared", reason: refusalReason(report), report: report)
                return envelope(setupResult(report), workflow: workflow.name, tool: tool)
            }
            let issues = JSONSchemaValidator.validate(input, against: workflow.definition.inputSchema)
            if let first = issues.first {
                recordRefusalNow(caller: caller, target: "prepared", reason: "invalid_input")
                return ToolEnvelope.failure(
                    kind: .invalidArgs, message: issues.map(\.description).joined(separator: "; "),
                    field: first.path, tool: tool)
            }
            return nil
        }
        if let failure { return failure }
        let runID = await MainActor.run {
            WorkflowRunService.shared.startPrepared(workflow, input: input, caller: caller)
        }
        return await follow(runID, workflow: workflow, caller: caller, tool: tool, routed: true)
    }

    /// Waits for a started run (the calling chat's tool card follows it)
    /// and encodes the outcome. A routed run (the Orchestrator's) parks a
    /// chat turn on a form, as Work Mode does: the call
    /// answers `awaiting_user` and the chat resumes with the result
    /// (`WorkflowWorkModeResume`). A custom agent's workflow tool keeps the
    /// turn and its form inline. `planning` is the inline Architect's draft,
    /// kept as the card's first step.
    static func follow(
        _ runID: UUID, workflow: InstalledWorkflow?, caller: WorkflowCaller, tool: String, routed: Bool = false,
        planning: WorkflowCallFeed.Planning? = nil
    ) async -> String {
        let liveFeed: WorkflowCallFeed? = await MainActor.run {
            guard let toolCallID = caller.toolCallID, !isHeadless, let workflow else { return nil }
            return WorkflowCallFeed.attach(
                runID: runID, toolCallID: toolCallID, workflow: workflow, caller: caller, planning: planning)
        }
        // A harness turn can't be resumed later, so its call waits inline.
        let parksChatTurn =
            routed && !caller.background && caller.sessionID != nil && caller.toolCallID != nil
            && ChatExecutionContext.harnessChatId == nil
        let run = await withTaskCancellationHandler {
            caller.background || parksChatTurn
                ? await WorkflowRunService.shared.settledOrParked(runID)
                : await WorkflowRunService.shared.result(of: runID)
        } onCancel: {
            Task { @MainActor in WorkflowRunService.shared.cancel(runID) }
        }
        await MainActor.run { liveFeed?.finish(run) }
        let name = workflow?.name ?? tool
        guard let run else {
            return ToolEnvelope.failure(
                kind: .executionError, message: "The workflow run was lost.", tool: tool,
                metadata: ["run_id": runID.uuidString])
        }
        auditFinished(run, caller: caller, workflow: name)
        return envelope(
            WorkflowCallResult(run: run), workflow: name, tool: tool,
            resumes: ChatExecutionContext.currentBackgroundId != nil || parksChatTurn,
            waitingOn: caller.onBehalfOf != nil ? .owner : .user)
    }

    /// The checks every call makes before a run starts (installed, open
    /// to the caller, set up, valid input), then the start itself.
    static func start(
        workflowID: UUID, input: JSONValue, caller: WorkflowCaller, tool: String
    ) async -> Result<UUID, WorkflowCallFailure> {
        let access = await askForAccess(workflowID: workflowID, caller: caller, tool: tool)
        if let refusal = access.refusal { return .failure(refusal) }
        return await MainActor.run {
            guard let workflow = InstalledWorkflowStore.shared.workflow(id: workflowID) else {
                recordRefusalNow(caller: caller, target: "installed", reason: "not_installed")
                return .failure(.init(ToolEnvelope.failure(
                    kind: .unavailable, message: "This workflow is no longer installed.", tool: tool,
                    retryable: false)))
            }
            if workflow.isPaused {
                recordRefusalNow(caller: caller, target: "installed", reason: "paused")
                return .failure(.init(ToolEnvelope.failure(
                    kind: .unavailable,
                    message: "This workflow is paused. Its owner turned it off for now, so it can't run until they turn it back on.",
                    tool: tool, retryable: false)))
            }
            if caller.onBehalfOf != nil, !workflow.teammatesCanRun {
                auditTeammateRun(
                    .workflowRunRefused, caller: caller, workflow: workflow.name, runID: nil,
                    details: ["reason": "not_open_to_teammates"])
                recordRefusalNow(caller: caller, target: "installed", reason: "not_open_to_teammates")
                return .failure(.init(teammateRefusal(workflow: workflow.name, tool: tool)))
            }
            var report = SetupChecker.check(
                workflow, secrets: .caller(caller.credentialAgentID), attended: caller.isAttended)
            if access.asked {
                // The person settled access on the card; what is still off
                // is a step that may fail.
                report = SetupReport(
                    subjectId: report.subjectId, items: report.items.filter { $0.kind != .systemPermission })
            }
            guard report.blocking.isEmpty else {
                // A key this caller lacks is not the workflow's setup:
                // another agent, or the shared Keys, may have it.
                let keysOnly = SetupChecker.onlyKeysMissing(report)
                if !keysOnly { InstalledWorkflowStore.shared.setNeedsSetup(true, id: workflow.id) }
                recordRefusalNow(caller: caller, target: "installed", reason: refusalReason(report), report: report)
                return .failure(
                    .init(envelope(setupResult(report), workflow: workflow.name, tool: tool, keysOnly: keysOnly)))
            }
            if workflow.needsSetup { InstalledWorkflowStore.shared.setNeedsSetup(false, id: workflow.id) }
            let issues = JSONSchemaValidator.validate(input, against: workflow.definition.inputSchema)
            if let first = issues.first {
                recordRefusalNow(caller: caller, target: "installed", reason: "invalid_input")
                return .failure(.init(ToolEnvelope.failure(
                    kind: .invalidArgs, message: issues.map(\.description).joined(separator: "; "),
                    field: first.path, tool: tool)))
            }
            let runID = WorkflowRunService.shared.start(workflow, input: input, caller: caller)
            auditTeammateRun(.workflowRunStarted, caller: caller, workflow: workflow.name, runID: runID)
            return .success(runID)
        }
    }

    /// A run the person starts from chat asks for the macOS access it needs
    /// first, on the same card Run shows in the app, instead of failing at
    /// the step. `asked`: the card settled access for this run. Not Now is
    /// a typed refusal naming the permissions, with no run started.
    @MainActor
    static func askForAccess(
        workflowID: UUID, caller: WorkflowCaller, tool: String
    ) async -> (asked: Bool, refusal: WorkflowCallFailure?) {
        guard caller.isAttended, caller.onBehalfOf == nil, WorkflowAccessPrompt.canPresent,
            let workflow = InstalledWorkflowStore.shared.workflow(id: workflowID)
        else { return (false, nil) }
        let needs = WorkflowRunAccess.missing(workflow)
        guard !needs.isEmpty else { return (true, nil) }
        if await WorkflowAccessPrompt.ask(workflow) { return (true, nil) }
        let required = needs.filter { !$0.optional }
        let named = required.isEmpty ? needs : required
        recordRefusalNow(caller: caller, target: "installed", reason: "permission_denied")
        return (
            true,
            .init(
                ToolEnvelope.failure(
                    kind: .permissionDenied,
                    message:
                        "The person chose Not Now when asked to allow \(WorkflowRunAccess.list(named)) for \(workflow.name), so it did not run. Do not call it again unless they ask.",
                    tool: tool, retryable: false,
                    metadata: [
                        "permission": named[0].permission.rawValue,
                        "permissions": named.map(\.permission.rawValue).joined(separator: ","),
                        "permission_outcome": "not_now",
                    ]))
        )
    }

    static func setupResult(_ report: SetupReport) -> WorkflowCallResult {
        WorkflowCallResult(
            status: .needsSetup, reasons: report.blocking.map { "\($0.title): \($0.detail)" },
            noModel: report.blocking.contains(where: \.hasNoModel) ? true : nil)
    }

    static func auditFinished(_ run: WorkflowRun, caller: WorkflowCaller, workflow: String) {
        guard caller.onBehalfOf != nil else { return }
        auditTeammateRun(
            .workflowRunFinished, caller: caller, workflow: workflow, runID: run.id,
            details: [
                "status": run.status.rawValue,
                "success": run.status == .completed ? "true" : "false",
            ])
    }

    /// Who a parked run's form is waiting for: the person in this chat, or
    /// (on a teammate's shared run) the agent's owner on their Mac.
    enum FormAnswerer { case user, owner }

    /// Completed and parked runs are successes; everything else is a typed
    /// failure that still carries the run id and status. `resumes` is false
    /// for headless callers, which nothing continues when a parked run ends.
    static func envelope(
        _ result: WorkflowCallResult, workflow: String, tool: String, resumes: Bool = true, keysOnly: Bool = false,
        waitingOn: FormAnswerer = .user
    ) -> String {
        let payload = (try? JSONSerialization.jsonObject(with: Data(result.jsonString.utf8))) as? [String: Any] ?? [:]
        switch result.status {
        case .completed:
            guard let files = result.filesShown, !files.isEmpty else {
                return ToolEnvelope.success(tool: tool, result: payload)
            }
            var shown = payload
            shown["message"] =
                "The user already sees \(files.joined(separator: ", ")) as attachments in this chat. "
                + "Refer to them by name; do not share them again."
            return ToolEnvelope.success(tool: tool, result: shown)
        case .awaitingUser:
            var parked = payload
            parked["message"] =
                waitingOn == .owner
                ? "\(workflow) is waiting for this agent's owner to answer it on their Mac (a form, an approval, "
                    + "or a permission request), and this call cannot wait for it. Tell the person you are talking "
                    + "to that the owner has to answer it; the run finishes on its own once they do."
                : resumes
                ? "\(workflow) is waiting for the user to answer it in Osaurus (a form, an approval, or a permission "
                    + "request). This task resumes with the result when the run ends."
                : "\(workflow) is waiting for the user to answer it in Osaurus (a form, an approval, or a permission "
                    + "request), and this call cannot wait for it. The run finishes on its own once they answer; "
                    + "tell the user it is waiting for them. "
                    + "GET /workflows/runs/\(result.runID?.uuidString ?? "{run_id}") returns the result when it ends."
            return ToolEnvelope.success(tool: tool, result: parked)
        case .needsSetup:
            let reasons = result.reasons ?? []
            let fix =
                keysOnly
                ? "The user adds the missing keys in Settings → Vault, shared by all agents or only for this agent."
                : result.noModel == true
                ? "No model is set up to run it. The user chooses one with Choose a Model on this card or in the "
                    + "chat's model picker, then asks again."
                : "The user finishes it in Main window → Workflows."
            return ToolEnvelope.failure(
                kind: .unavailable,
                message: "\(workflow) needs setup before it can run: \(reasons.joined(separator: "; ")). " + fix,
                tool: tool, retryable: false, metadata: payload)
        case .failed:
            let reason = result.error.map { e in e.nodeID.map { "[\($0)] \(e.reason)" } ?? e.reason } ?? "The run failed."
            return ToolEnvelope.failure(
                kind: .executionError, message: "\(workflow) failed: \(reason)", tool: tool, retryable: false,
                metadata: payload)
        case .cancelled:
            return ToolEnvelope.failure(
                kind: .executionError, message: "\(workflow) was cancelled.", tool: tool, retryable: false,
                metadata: payload)
        }
    }

    /// The run a workflow tool result refers to.
    static func runID(inResult result: String) -> UUID? {
        guard let object = JSONValue.parse(result)?.objectValue else { return nil }
        let raw = object["result"]?.objectValue?["run_id"]?.stringValue ?? object["run_id"]?.stringValue
        return raw.flatMap(UUID.init(uuidString:))
    }

    static func isWorkflowCall(_ toolName: String) -> Bool {
        toolName == RunWorkflowTool.toolName
            || (toolName.hasPrefix(WorkflowTool.namePrefix) && !ToolRegistry.architectToolNames.contains(toolName))
            // The Architect's handoff runs what it drafted.
            || toolName == ArchitectHandoffTool.toolName
    }

    /// Runs a teammate's hosted workflow on their Mac and waits for it.
    /// Only for this Mac's owner: a teammate driving one of this Mac's
    /// shared agents can't pass a run on to someone else's Mac.
    static func runHosted(link: HostedWorkflowLink, input: JSONValue, tool: String, trackID: UUID = UUID()) async -> String {
        guard sharedRunCaller == nil else {
            return ToolEnvelope.failure(
                kind: .rejected,
                message: "\(link.name) runs on \(link.hostLabel) for this agent's owner only, so it did not run.",
                tool: tool, retryable: false)
        }
        let issues = JSONSchemaValidator.validate(input, against: link.inputs)
        if let first = issues.first {
            return ToolEnvelope.failure(
                kind: .invalidArgs, message: issues.map(\.description).joined(separator: "; "), field: first.path,
                tool: tool)
        }
        let target = HostedWorkflowClient.Target(
            ref: link.ref, remoteWorkflowID: link.remoteWorkflowID, name: link.name, agentName: link.agentName,
            hostLabel: link.hostLabel)
        await MainActor.run { _ = HostedWorkflowRunCenter.shared.begin(link, id: trackID) }
        let outcome = await HostedWorkflowClient.run(target, input: input) { status in
            await MainActor.run { HostedWorkflowRunCenter.shared.update(trackID, phase: status.phase) }
        }
        await MainActor.run { HostedWorkflowRunCenter.shared.end(trackID) }
        switch outcome {
        case .success(let status):
            guard let result = status.result else {
                return ToolEnvelope.failure(
                    kind: .executionError, message: "\(link.name) ended without a result.", tool: tool,
                    retryable: false)
            }
            return envelope(result, workflow: link.name, tool: tool, resumes: false, waitingOn: .owner)
        case .failure(let failure):
            let kind: ToolEnvelope.Kind
            switch failure {
            case .refused: kind = .rejected
            case .cancelled: kind = .executionError
            case .unreachable, .tooOld: kind = .unavailable
            }
            return ToolEnvelope.failure(
                kind: kind, message: "\(link.name) runs on \(link.hostLabel): \(failure.message)", tool: tool,
                retryable: { if case .unreachable = failure { return true } else { return false } }())
        }
    }

    struct WorkflowCallFailure: Error {
        let envelope: String
        init(_ envelope: String) { self.envelope = envelope }
    }
}

// MARK: - workflow_<slug>

final class WorkflowTool: OsaurusTool, ContextualPermissionedTool, @unchecked Sendable {
    static let namePrefix = "workflow_"

    let workflowID: UUID
    let name: String
    let description: String
    let parameters: JSONValue?
    var bypassRegistryTimeout: Bool { true }
    let requirements: [String] = []
    let defaultPermissionPolicy: ToolPermissionPolicy = .auto

    func resolveContextualPermissionPolicy(argumentsJSON: String) async -> ToolPermissionPolicy {
        await WorkflowToolCall.sharedRunPolicy(workflowID: workflowID)
    }

    init(_ workflow: InstalledWorkflow) {
        workflowID = workflow.id
        name = workflow.toolName
        let summary = workflow.summary.map { " \($0)" } ?? ""
        description =
            "Run the workflow \"\(workflow.name)\".\(summary) Arguments are the workflow's input; "
            + "returns its output as JSON. It may ask the user to fill in a form while it runs."
        parameters = Self.parameters(for: workflow.definition.inputSchema)
    }

    /// The input schema as a tool schema: always an object, closed unless
    /// the workflow declares otherwise.
    static func parameters(for schema: JSONValue) -> JSONValue {
        var object = schema.objectValue ?? [:]
        object["type"] = .string("object")
        if object["properties"] == nil { object["properties"] = .object([:]) }
        if object["additionalProperties"] == nil { object["additionalProperties"] = .bool(false) }
        return .object(object)
    }

    @MainActor
    static func toolNames(enabled ids: [UUID]) -> [String] {
        ids.compactMap {
            InstalledWorkflowStore.shared.workflow(id: $0)?.toolName ?? HostedWorkflowLinkStore.shared.link(id: $0)?.toolName
        }
    }

    func execute(argumentsJSON: String) async throws -> String {
        let agentID = ChatExecutionContext.currentAgentId
        let enabled = await MainActor.run {
            agentID.flatMap { AgentManager.shared.agent(for: $0)?.settings.enabledWorkflowIDs.contains(workflowID) }
                ?? false
        }
        guard enabled else {
            await WorkflowToolCall.recordRefusal(callerKind: .agent, target: "installed", reason: "not_enabled")
            return ToolEnvelope.failure(
                kind: .unavailable, message: "\(name) is not enabled for this agent.", tool: name, retryable: false)
        }
        let trimmed = argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let input = JSONValue.parse(trimmed.isEmpty ? "{}" : trimmed), input.objectValue != nil else {
            return ToolEnvelope.failure(kind: .invalidArgs, message: "Arguments must be a JSON object.", tool: name)
        }
        let caller = await WorkflowToolCall.caller(kind: .agent)
        return await WorkflowToolCall.run(workflowID: workflowID, input: input, caller: caller, tool: name)
    }
}

// MARK: - run_workflow

final class RunWorkflowTool: OsaurusTool, ContextualPermissionedTool, @unchecked Sendable {
    static let toolName = "run_workflow"
    let name = RunWorkflowTool.toolName
    let requirements: [String] = []
    let defaultPermissionPolicy: ToolPermissionPolicy = .auto

    func resolveContextualPermissionPolicy(argumentsJSON: String) async -> ToolPermissionPolicy {
        guard WorkflowToolCall.sharedRunCaller != nil,
            let key = JSONValue.parse(argumentsJSON)?.objectValue?["workflow"]?.stringValue
        else { return .auto }
        let id = await MainActor.run { InstalledWorkflowStore.shared.workflow(named: key)?.id }
        return await WorkflowToolCall.sharedRunPolicy(workflowID: id)
    }
    let description =
        "Run a workflow by name and return its output. `status` lists the workflows you can run, with "
        + "their inputs."
    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "workflow": .object(["type": .string("string"), "description": .string("Workflow name.")]),
            "input": .object(["type": .string("object"), "additionalProperties": .bool(true)]),
        ]),
        "required": .array([.string("workflow")]),
    ])
    var bypassRegistryTimeout: Bool { true }

    static let delegationDescription =
        "Hand a task to one of your agents and return its answer. `workflow` is the agent's exact name; "
        + "`input.task` is the complete standalone task; `input.continue` is a `session_id` from an earlier "
        + "answer, to follow up in that agent's session."

    /// The schema a custom agent sees: its agents' names as `workflow`, and
    /// the wrapper input (`task`, optional `continue`). Installed workflows
    /// stay on the agent's own `workflow_<slug>` tools.
    static func delegationSpec(_ tool: Tool, agentNames: [String]) -> Tool {
        var seen = Set<String>()
        let names = agentNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        let input: JSONValue = .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "properties": .object([
                AgentWrapperCatalog.taskInput: .object([
                    "type": .string("string"),
                    "description": .string(
                        "The complete standalone task: goal, inputs, constraints, expected output. "
                            + "The agent cannot see this chat."),
                ]),
                AgentWrapperCatalog.continueInput: .object([
                    "type": .string("string"),
                    "description": .string("Optional `session_id` from this agent's earlier answer."),
                ]),
            ]),
            "required": .array([.string(AgentWrapperCatalog.taskInput)]),
        ])
        var workflow: [String: JSONValue] = [
            "type": .string("string"), "description": .string("The agent's exact name."),
        ]
        if !names.isEmpty { workflow["enum"] = .array(names.map(JSONValue.string)) }
        return Tool(
            type: tool.type,
            function: ToolFunction(
                name: tool.function.name, description: delegationDescription,
                parameters: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "properties": .object(["workflow": .object(workflow), "input": input]),
                    "required": .array([.string("workflow"), .string("input")]),
                ])))
    }

    static func isDelegationSpec(_ tool: Tool) -> Bool {
        tool.function.name == toolName && tool.function.description == delegationDescription
    }

    func execute(argumentsJSON: String) async throws -> String {
        guard let launcher = ChatExecutionContext.currentAgentId else {
            return ToolEnvelope.failure(
                kind: .unavailable, message: "Only the Orchestrator or an agent with delegation on can call "
                    + "run_workflow.", tool: name, retryable: false)
        }
        guard launcher == Agent.defaultId else {
            return await delegate(argumentsJSON: argumentsJSON, launcher: launcher)
        }
        let args = JSONValue.parse(argumentsJSON)?.objectValue ?? [:]
        guard let key = args["workflow"]?.stringValue, !key.isEmpty else {
            return ToolEnvelope.failure(
                kind: .invalidArgs, message: "`workflow` must name an installed workflow.", field: "workflow",
                tool: name)
        }
        // An ask button names its workflow by id: a first-run ask, or an
        // installed workflow (Research Brief for Scout's topic).
        if let id = UUID(uuidString: key) {
            let byID: (prepared: InstalledWorkflow?, installed: UUID?) = await MainActor.run {
                if let prepared = PreparedAskCatalog.installed(id: id) { return (prepared, nil) }
                let installed = InstalledWorkflowStore.shared.workflow(id: id)
                return (nil, installed?.orchestratorVisible == true ? installed?.id : nil)
            }
            let input = args["input"] ?? .object([:])
            guard input.objectValue != nil else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs, message: "`input` must be a JSON object.", field: "input", tool: name)
            }
            let caller = await WorkflowToolCall.caller(kind: .orchestrator)
            if let prepared = byID.prepared {
                return await WorkflowToolCall.runPrepared(prepared, input: input, caller: caller, tool: name)
            }
            if let installed = byID.installed {
                return await WorkflowToolCall.run(
                    workflowID: installed, input: input, caller: caller, tool: name,
                    routed: true)
            }
        }
        let resolved:
            (id: UUID?, link: HostedWorkflowLink?, wrapper: AgentWrapper?, hidden: Bool, visible: [String]) =
                await MainActor.run {
                    let store = InstalledWorkflowStore.shared
                    let links = HostedWorkflowLinkStore.shared
                    let named = store.workflow(named: key)
                    let match = named.flatMap { $0.orchestratorVisible ? $0.id : nil }
                    let link = named == nil ? links.link(named: key) : nil
                    let wrapper = named == nil && link == nil ? AgentWrapperCatalog.wrapper(named: key) : nil
                    return (
                        match, link.flatMap { $0.orchestratorVisible ? $0 : nil }, wrapper,
                        (named != nil && match == nil) || (link != nil && link?.orchestratorVisible == false),
                        RoutableWorkflowCatalog.names()
                    )
                }
        if let wrapper = resolved.wrapper {
            let input = args["input"] ?? .object([:])
            guard input.objectValue != nil else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs, message: "`input` must be a JSON object.", field: "input", tool: name)
            }
            let caller = await WorkflowToolCall.caller(kind: .orchestrator)
            guard JSONSchemaValidator.validate(input, against: wrapper.installed.definition.inputSchema).isEmpty else {
                return await WorkflowToolCall.runWrapper(wrapper, input: input, caller: caller, tool: name)
            }
            let proposal = DelegationReview.Proposal(workflow: wrapper.name, input: input)
            return await runReviewed(proposal, kind: wrapper.worker == nil ? .agent : .helper, caller: caller) {
                await WorkflowToolCall.runWrapper(wrapper, input: $0, caller: caller, tool: self.name)
            }
        }
        if let link = resolved.link {
            let input = args["input"] ?? .object([:])
            guard input.objectValue != nil else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs, message: "`input` must be a JSON object.", field: "input", tool: name)
            }
            return await WorkflowToolCall.runHosted(link: link, input: input, tool: name)
        }
        guard let workflowID = resolved.id else {
            let hiddenLink = await MainActor.run { HostedWorkflowLinkStore.shared.link(named: key) }
            if let hiddenLink, !hiddenLink.orchestratorVisible {
                await WorkflowToolCall.recordRefusal(callerKind: .orchestrator, target: "hosted", reason: "not_visible")
                return ToolEnvelope.failure(
                    kind: .rejected,
                    message: "\"\(key)\" runs on \(hiddenLink.hostLabel) but is not marked \"Osaurus can run this for "
                        + "you\". The user turns that on in Main window → Workflows → All → On teammates' Macs "
                        + "(right-click \(hiddenLink.name)).",
                    tool: name, retryable: false)
            }
            if resolved.hidden {
                await WorkflowToolCall.recordRefusal(callerKind: .orchestrator, target: "installed", reason: "not_visible")
                return ToolEnvelope.failure(
                    kind: .rejected,
                    message: "\"\(key)\" is installed but not marked \"Osaurus can run this for you\". The user turns "
                        + "that on in Main window → Workflows → \(key) → Who Can Start It. An automation can still "
                        + "run it (`automations:` entry with `workflow`).",
                    tool: name, retryable: false)
            }
            let list = resolved.visible.isEmpty ? "none" : resolved.visible.joined(separator: ", ")
            let offered = await MainActor.run { WorkspaceWorkflowCatalog.shared.offeredNames(matching: key) }
            let hint =
                offered.isEmpty
                ? ""
                : " \(offered.joined(separator: "; ")) is shared in a workspace but not added here. The user "
                    + "installs it or adds it in Main window → Workflows → Workspaces."
            await WorkflowToolCall.recordRefusal(callerKind: .orchestrator, target: "unknown", reason: "unknown_workflow")
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "No workflow named \"\(key)\" is visible to the Orchestrator. Visible workflows: \(list).\(hint)",
                field: "workflow", tool: name)
        }
        let input = args["input"] ?? .object([:])
        guard input.objectValue != nil else {
            return ToolEnvelope.failure(
                kind: .invalidArgs, message: "`input` must be a JSON object.", field: "input", tool: name)
        }
        let caller = await WorkflowToolCall.caller(kind: .orchestrator)
        let schema = await MainActor.run { InstalledWorkflowStore.shared.workflow(id: workflowID)?.definition.inputSchema }
        guard let schema, JSONSchemaValidator.validate(input, against: schema).isEmpty else {
            return await WorkflowToolCall.run(
                workflowID: workflowID, input: input, caller: caller, tool: name, routed: true)
        }
        return await runReviewed(
            DelegationReview.Proposal(workflow: key, input: input), kind: .workflow, caller: caller
        ) {
            await WorkflowToolCall.run(
                workflowID: workflowID, input: $0, caller: caller, tool: self.name, routed: true)
        }
    }

    /// A custom agent's hand-off: only the agents on its own Subagents tab,
    /// while its delegation switch is on, and never from a delegated task.
    /// Confirm Before Delegating is the Orchestrator's setting; each step
    /// asks for the agent's own hand-off permission instead.
    private func delegate(argumentsJSON: String, launcher: UUID) async -> String {
        guard ChatExecutionContext.currentSessionSource != .delegation else {
            await WorkflowToolCall.recordRefusal(callerKind: .agent, target: "wrapper", reason: "inside_delegation")
            return ToolEnvelope.failure(
                kind: .unavailable,
                message: "A delegated task cannot hand work on to another agent; finish it with your own tools.",
                tool: name, retryable: false)
        }
        let args = JSONValue.parse(argumentsJSON)?.objectValue ?? [:]
        let key = args["workflow"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolved: (wrapper: AgentWrapper?, names: [String]) = await MainActor.run {
            (
                key.isEmpty ? nil : AgentWrapperCatalog.wrapper(named: key, launcher: launcher),
                AgentWrapperCatalog.live(launcher: launcher).map(\.name)
            )
        }
        guard let wrapper = resolved.wrapper else {
            await WorkflowToolCall.recordRefusal(callerKind: .agent, target: "wrapper", reason: "unknown_agent")
            let list =
                resolved.names.isEmpty
                ? "none: delegation is off for this agent, or its Subagents tab lists no agents"
                : resolved.names.map { "\"\($0)\"" }.joined(separator: ", ")
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: (key.isEmpty ? "`workflow` must name one of your agents. " : "No agent named \"\(key)\" "
                    + "is on your list. ") + "Your agents: \(list). Installed workflows are your `workflow_…` tools.",
                field: "workflow", tool: name)
        }
        let input = args["input"] ?? .object([:])
        guard input.objectValue != nil else {
            return ToolEnvelope.failure(
                kind: .invalidArgs, message: "`input` must be a JSON object with `task`.", field: "input", tool: name)
        }
        let caller = await WorkflowToolCall.caller(kind: .agent)
        return await WorkflowToolCall.runWrapper(wrapper, input: input, caller: caller, tool: name)
    }

    /// Confirm Before Delegating (`DelegationReview`): run the call as
    /// proposed, run the user's edit, or return the refusal. `runProposed`
    /// runs the proposed target with an input; an edit that picks another
    /// target runs the agent or helper the user chose.
    private func runReviewed(
        _ proposal: DelegationReview.Proposal, kind: DelegationReview.TargetKind, caller: WorkflowCaller,
        runProposed: (JSONValue) async -> String
    ) async -> String {
        switch await DelegationReview.gate(proposal, kind: kind, tool: name) {
        case .stop(let envelope):
            return envelope
        case .proceed(let final, let note):
            if final.workflow == proposal.workflow {
                return DelegationReview.annotate(await runProposed(final.input), note: note)
            }
            let target = await MainActor.run { AgentWrapperCatalog.wrapper(named: final.workflow) }
            guard let target else {
                return ToolEnvelope.failure(
                    kind: .unavailable,
                    message: "\(final.workflow), the agent the user picked, is no longer available; nothing ran.",
                    tool: name, retryable: false)
            }
            let result = await WorkflowToolCall.runWrapper(target, input: final.input, caller: caller, tool: name)
            return DelegationReview.annotate(result, note: note)
        }
    }
}

// MARK: - workflow_<slug> for a hosted workflow

/// A teammate's workflow this Mac added from a workspace. Runs on their
/// Mac; enabled per agent like an install.
final class HostedWorkflowTool: OsaurusTool, @unchecked Sendable {
    let linkID: UUID
    let name: String
    let description: String
    let parameters: JSONValue?
    var bypassRegistryTimeout: Bool { true }
    let requirements: [String] = []
    let defaultPermissionPolicy: ToolPermissionPolicy = .auto

    init(_ link: HostedWorkflowLink) {
        linkID = link.id
        name = link.toolName
        let summary = link.summary.map { " \($0)" } ?? ""
        description =
            "Run the workflow \"\(link.name)\" on \(link.hostLabel) (shared in a workspace).\(summary) Arguments are "
            + "the workflow's input; returns its output as JSON. Its owner approves each run first."
        parameters = WorkflowTool.parameters(for: link.inputs)
    }

    func execute(argumentsJSON: String) async throws -> String {
        let agentID = ChatExecutionContext.currentAgentId
        let link: HostedWorkflowLink? = await MainActor.run {
            guard let agentID, AgentManager.shared.agent(for: agentID)?.settings.enabledWorkflowIDs.contains(linkID) == true
            else { return nil }
            return HostedWorkflowLinkStore.shared.link(id: linkID)
        }
        guard let link else {
            return ToolEnvelope.failure(
                kind: .unavailable, message: "\(name) is not enabled for this agent.", tool: name, retryable: false)
        }
        let trimmed = argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let input = JSONValue.parse(trimmed.isEmpty ? "{}" : trimmed), input.objectValue != nil else {
            return ToolEnvelope.failure(kind: .invalidArgs, message: "Arguments must be a JSON object.", tool: name)
        }
        return await WorkflowToolCall.runHosted(link: link, input: input, tool: name)
    }
}
