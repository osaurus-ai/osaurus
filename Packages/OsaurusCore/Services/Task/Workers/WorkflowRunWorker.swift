//
//  WorkflowRunWorker.swift
//  osaurus
//
//  Runs an automation's workflow: maps the occurrence to the workflow's
//  input, starts the run through `WorkflowRunService`, and waits until it
//  settles or parks on a form.
//

import Foundation

@MainActor
enum WorkflowRunWorker: TaskWorker {
    /// The input a workflow event hands its workflow, or the reason it
    /// cannot run.
    /// `agentId` is the automation's Run as agent, whose keys override the
    /// shared ones; nil checks the shared keys only.
    /// `widgetScope` reads a placed widget's inputs by id (nil: it is gone).
    static func workflowInput(
        _ action: WorkflowEventAction, payload: JSONValue, agentId: UUID? = nil,
        widgetScope: @MainActor (UUID) -> [String: JSONValue]? = liveWidgetScope
    ) -> Result<(InstalledWorkflow, JSONValue), TaskOutcome> {
        guard let workflow = InstalledWorkflowStore.shared.workflow(id: action.workflowID) else {
            return .failure(TaskOutcome(status: .suppressed, reason: "workflow_unavailable"))
        }
        var scope: [String: JSONValue] = [:]
        if let widget = action.widgetInstanceID {
            guard let found = widgetScope(widget) else {
                return .failure(TaskOutcome(status: .suppressed, reason: "widget_removed"))
            }
            scope = found
        }
        let report = SetupChecker.check(workflow, secrets: .caller(agentId))
        guard report.blocking.isEmpty else {
            let keysOnly = SetupChecker.onlyKeysMissing(report)
            if !keysOnly { InstalledWorkflowStore.shared.setNeedsSetup(true, id: workflow.id) }
            return .failure(
                TaskOutcome(
                    status: .failed,
                    error: (keysOnly ? L("The workflow is missing keys: ") : L("The workflow needs setup: "))
                        + report.blocking.map { "\($0.title): \($0.detail)" }.joined(separator: "; "),
                    reason: keysOnly ? "workflow_missing_keys" : "workflow_needs_setup"))
        }
        let schema = workflow.definition.inputSchema
        var input = WorkflowInputMapper.input(mapping: action.inputMapping, payload: payload, schema: schema)
        if !workflow.inputDefaults.isEmpty, let given = input.objectValue {
            input = .object(WorkflowFormFields.withDefaults(given, workflow.inputDefaults))
        }
        if !scope.isEmpty {
            input = .object((input.objectValue ?? [:]).merging(scope) { _, widget in widget })
        }
        let issues = JSONSchemaValidator.validate(input, against: schema)
        guard issues.isEmpty else {
            return .failure(
                TaskOutcome(status: .failed, error: inputProblem(issues, schema: schema), reason: "invalid_input"))
        }
        return .success((workflow, input))
    }

    /// What is wrong with the automation's input, by the names its inputs
    /// show under on the automation.
    nonisolated static func inputProblem(_ issues: [SchemaIssue], schema: JSONValue) -> String {
        let labels = Dictionary(
            WorkflowFormFields.fields(fromInputSchema: schema).map { ($0.key, $0.label) }, uniquingKeysWith: { a, _ in a })
        func names(_ issues: [SchemaIssue]) -> [String] {
            var names: [String] = []
            for issue in issues {
                let parts = issue.path.split(separator: ".", maxSplits: 2)
                guard parts.count > 1, parts[0] == "$" else { continue }
                let key = String(parts[1])
                let name = labels[key] ?? key
                if !names.contains(name) { names.append(name) }
            }
            return names
        }
        let missing = names(issues.filter { $0.message == "is required" })
        let wrong = names(issues.filter { $0.message != "is required" }).filter { !missing.contains($0) }
        var sentences: [String] = []
        if !missing.isEmpty {
            sentences.append(L("The automation leaves out \(ListFormatter.localizedString(byJoining: missing))."))
        }
        if !wrong.isEmpty {
            sentences.append(
                L("The automation gives \(ListFormatter.localizedString(byJoining: wrong)) a value the workflow does not accept."))
        }
        return sentences.isEmpty ? L("The automation's input does not fit the workflow.") : sentences.joined(separator: " ")
    }

    /// The inputs of the placed widget `id` on this Mac's boards.
    static func liveWidgetScope(_ id: UUID) -> [String: JSONValue]? {
        let store = SpaceBoardStore.shared
        return store.entry(id: id).map { store.scope(of: $0.entry) }
    }

    static func workflowCaller(event: OsaurusEvent, occurrence: EventOccurrence, taskId: UUID? = nil)
        -> WorkflowCaller
    {
        var caller = WorkflowCaller(
            kind: .event,
            background: true,
            isExternalSurface: occurrence.isExternal,
            // Unattended unlocks narrow auto-approvals; never for a caller
            // outside the app, and not for a hand-pressed Fire now.
            isUnattendedDispatch: !occurrence.isExternal && occurrence.trigger == .source,
            folderPath: occurrence.folderPath,
            eventID: event.id,
            eventName: event.name,
            channelReply: occurrence.channelReplyTarget
        )
        caller.taskId = taskId
        caller.widgetInstanceID = event.action.workflow?.widgetInstanceID
        // The Run as agent when the automation has one; otherwise the run
        // uses the keys shared by all agents.
        if let agentId = event.action.workflow?.runAsAgentId {
            caller.agentID = agentId
            caller.agentName = AgentManager.shared.agent(for: agentId)?.name
        }
        return caller
    }

    static func run(taskId: UUID, input: AutomationWorkInput, onStarted: TaskStartedHandler) async -> TaskOutcome {
        let event = input.event
        let occurrence = input.occurrence
        guard case .workflow(let action) = event.action else {
            return TaskOutcome(status: .suppressed, reason: "not_a_workflow_action")
        }
        if let installed = InstalledWorkflowStore.shared.workflow(id: action.workflowID) {
            // Paused: its automations skip, quietly. Fire Now still runs it.
            if installed.isPaused, occurrence.trigger == .source {
                return TaskOutcome(status: .suppressed, reason: "workflow_paused")
            }
            await awaitModelProviders(of: installed)
        }
        let workflow: InstalledWorkflow
        let workflowInput: JSONValue
        switch self.workflowInput(action, payload: occurrence.payload, agentId: action.runAsAgentId) {
        case .failure(let outcome):
            let reason: String
            switch outcome.reason {
            case "workflow_unavailable": reason = "not_installed"
            case "widget_removed": reason = "widget_removed"
            case "workflow_missing_keys": reason = "missing_keys"
            case "invalid_input": reason = "invalid_input"
            default: reason = "needs_setup"
            }
            FeatureTelemetry.workflowRunRefused(caller: WorkflowCaller.Kind.event.rawValue, target: "installed", reason: reason)
            return outcome
        case .success(let value): (workflow, workflowInput) = value
        }
        let runID = UUID()
        if let sink = occurrence.replySink, let target = occurrence.channelReplyTarget {
            ChannelReplyRegistry.shared.register(runID: runID, target: target, sink: sink)
        }
        WorkflowRunService.shared.start(
            workflow, input: workflowInput,
            caller: workflowCaller(event: event, occurrence: occurrence, taskId: taskId), runID: runID)
        onStarted(nil, runID)
        let run = await WorkflowRunService.shared.settledOrParked(runID)
        return outcome(of: run, runID: runID)
    }

    /// A fire right after launch can come before the providers its models
    /// live on have connected, and the setup check would then find no
    /// model. Waits for those still connecting, as a chat request does.
    static func awaitModelProviders(
        of workflow: InstalledWorkflow,
        defaultModel: String? = ChatConfigurationStore.load().defaultModel
            ?? DefaultAgentConfigurationStore.load().defaultModel,
        awaitService: (String) async -> Void = { _ = await RemoteProviderManager.shared.awaitService(forModel: $0) }
    ) async {
        for model in candidateModels(of: workflow, defaultModel: defaultModel) { await awaitService(model) }
    }

    /// The models the setup check may resolve the workflow's slots to.
    static func candidateModels(of workflow: InstalledWorkflow, defaultModel: String?) -> [String] {
        let slots = workflow.template.requirements.models
        guard !slots.isEmpty else { return [] }
        var models: [String] = []
        for raw in slots.flatMap({ [$0.preferred, workflow.bindings.models[$0.slot]] }) + [defaultModel] {
            guard let model = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty,
                !models.contains(model)
            else { continue }
            models.append(model)
        }
        return models
    }

    static func outcome(of run: WorkflowRun?, runID: UUID) -> TaskOutcome {
        guard let run else {
            return TaskOutcome(status: .failed, workflowRunId: runID, error: L("The workflow run was lost."))
        }
        switch run.status {
        case .completed:
            return TaskOutcome(status: .succeeded, workflowRunId: runID)
        case .awaitingUser:
            return TaskOutcome(status: .waitingUser, workflowRunId: runID)
        case .running:
            return TaskOutcome(status: .running, workflowRunId: runID)
        case .cancelled:
            return TaskOutcome(status: .cancelled, workflowRunId: runID)
        case .failed, .needsSetup:
            let reason = run.error.map { e in e.nodeID.map { "[\($0)] \(e.reason)" } ?? e.reason }
            return TaskOutcome(
                status: .failed, workflowRunId: runID, error: reason ?? L("The workflow run failed."))
        }
    }

    /// The text a workflow's output replies with: a string output as is; an
    /// object's `reply` / `message` / `text` / `answer` / `summary` string,
    /// or its only string field; otherwise the output as JSON.
    static func replyText(from output: JSONValue?) -> String? {
        guard let output else { return nil }
        switch output {
        case .null: return nil
        case .string(let text): return text.isEmpty ? nil : text
        case .object(let fields):
            for key in ["reply", "message", "text", "answer", "summary", "response", "result"] {
                if let text = fields[key]?.stringValue, !text.isEmpty { return text }
            }
            let strings = fields.values.compactMap(\.stringValue).filter { !$0.isEmpty }
            if strings.count == 1 { return strings[0] }
            return output.prettyJSONString
        default:
            return EventTemplate.text(of: output)
        }
    }
}
