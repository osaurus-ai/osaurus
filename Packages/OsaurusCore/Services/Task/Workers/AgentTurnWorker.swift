//
//  AgentTurnWorker.swift
//  osaurus
//
//  Runs an automation's agent turn: builds the dispatch request (prompt,
//  session key, folder, load intent), hands it to `BackgroundTaskManager`
//  under the task's admission, and waits for it to end. Channel agent
//  turns do not come here — `AgentChannelInboundRelay` owns those
//  (steering, reattach, reply delivery).
//

import Foundation

@MainActor
enum AgentTurnWorker: TaskWorker {
    /// nil when the target can run, otherwise the suppression reason.
    static func agentRejection(_ target: AgentDispatchTarget?, eventName: String) -> String? {
        guard let target else { return "agent_not_selected" }
        if case .local(let id) = target,
            Agent.rejectBuiltInForExternalSurface(id, source: "event/\(eventName)") != nil
        {
            return "agent_unavailable"
        }
        return nil
    }

    static func agentPrompt(event: OsaurusEvent, action: AgentEventAction, occurrence: EventOccurrence) -> String {
        if let prompt = occurrence.agentPrompt { return prompt }
        return wrappedPrompt(event: event, instructions: action.instructions, occurrence: occurrence)
    }

    /// The rendered instructions, then the trigger's untrusted content
    /// wrapped so the model reads it as data.
    static func wrappedPrompt(event: OsaurusEvent, instructions template: String, occurrence: EventOccurrence)
        -> String
    {
        let instructions = EventTemplate.render(template, payload: occurrence.payload)
        guard
            let untrusted = event.sourceKind.descriptor.untrustedContent(
                payload: occurrence.payload, eventName: event.name)
        else { return instructions }
        let wrapped = ChannelRemoteSafetyGate.wrapUntrustedContent(untrusted.content, source: untrusted.source)
        return instructions.isEmpty ? wrapped : instructions + "\n\n" + wrapped
    }

    static func sessionKey(event: OsaurusEvent, occurrence: EventOccurrence) -> (key: String, reattach: Bool) {
        let fresh = event.action.agent?.freshSessionPerFire ?? true
        if let conversation = occurrence.conversationKey, event.sourceKind.descriptor.usesConversationSessions {
            return ("\(event.id.uuidString):\(conversation)", true)
        }
        return (event.id.uuidString, !fresh)
    }

    /// Schedule and folder automations fire with nobody watching; a webhook
    /// or mail automation has a sender on the other end.
    static func isUnattended(event: OsaurusEvent, occurrence: EventOccurrence) -> Bool {
        !occurrence.isExternal && (event.sourceKind == .schedule || event.sourceKind == .folder)
    }

    /// Automation sessions persist as `.automation` with the kind beside it;
    /// a channel message stays a `.channel` conversation.
    static func persistedSource(_ kind: EventSourceKind) -> SessionSource {
        kind.sessionSource == .channel ? .channel : .automation
    }

    /// The run an agent event starts. A folder occurrence works in the
    /// watched folder; anything else uses the action's working folder.
    static func dispatchRequest(
        event: OsaurusEvent,
        action: AgentEventAction,
        occurrence: EventOccurrence,
        taskId: UUID = UUID()
    ) -> DispatchRequest {
        if let wake = SelfScheduleAutomations.dispatchRequest(event: event, occurrence: occurrence, taskId: taskId) {
            return wake
        }
        let key = sessionKey(event: event, occurrence: occurrence)
        return DispatchRequest(
            id: taskId,
            prompt: agentPrompt(event: event, action: action, occurrence: occurrence),
            target: action.target,
            title: event.name,
            parameters: event.parameters,
            folderPath: occurrence.folderPath ?? action.folderPath,
            folderBookmark: occurrence.folderPath != nil ? occurrence.folderBookmark : action.folderBookmark,
            source: persistedSource(event.sourceKind),
            automationKind: event.sourceKind,
            externalSessionKey: key.key,
            reattachSession: key.reattach,
            externalSurface: occurrence.isExternal,
            loadIntent: occurrence.loadIntent,
            unattended: isUnattended(event: event, occurrence: occurrence),
            queueId: event.delivery.queueId,
            taskOrigin: .automation,
            subscriptionId: event.id
        )
    }

    static func run(taskId: UUID, input: AutomationWorkInput, onStarted: TaskStartedHandler) async -> TaskOutcome {
        let event = input.event
        guard case .agent(let action) = event.action else {
            return TaskOutcome(status: .suppressed, reason: "not_an_agent_action")
        }
        if let rejection = agentRejection(action.target, eventName: event.name) {
            return TaskOutcome(status: .suppressed, reason: rejection)
        }
        let manager = BackgroundTaskManager.shared
        // A provider still connecting (after launch or wake) is waited on,
        // as workflow automations do; a down one fails as before.
        if let agentId = action.target?.localId, let model = AgentManager.shared.effectiveModel(for: agentId) {
            _ = await RemoteProviderManager.shared.awaitService(forModel: model)
        }
        var request = dispatchRequest(event: event, action: action, occurrence: input.occurrence, taskId: taskId)
        var retried = false
        while true {
            // A retry runs under the same admitted task: the automation owns
            // the record, so the first attempt's end only released its slots.
            guard let handle = await manager.dispatchChat(request, admittedTaskId: taskId) else {
                let refusal = action.target?.workspaceRef.flatMap { manager.consumeWorkspaceDispatchRefusal(for: $0) }
                return TaskOutcome(
                    status: .failed, error: refusal ?? L("The agent could not accept the run."),
                    reason: "dispatch_unavailable")
            }
            onStarted(handle.id, nil)
            let retryNote = retried ? [retriedKey: "provider"] : [:]
            let watcher = watch(handle.id, manager: manager)
            let completion = await manager.awaitCompletionWithToolFailure(handle.id, timeoutSeconds: backstopSeconds)
            watcher.cancel()
            let verdict = await watcher.value
            switch completion.result {
            case .completed(let sessionId):
                return TaskOutcome(status: .succeeded, sessionId: sessionId ?? handle.id, summary: retryNote)
            case .cancelled:
                if let verdict, let failure = verdict.failure {
                    return TaskOutcome(
                        status: .failed, sessionId: handle.id, error: verdict.message, reason: verdict.reason,
                        summary: failureSummary(failure).merging(retryNote) { _, new in new })
                }
                return TaskOutcome(status: .cancelled, sessionId: handle.id, summary: retryNote)
            case .failed(let message) where message == BackgroundTaskManager.completionTimeoutMessage:
                manager.cancelTask(handle.id)
                let failure = TurnWatch.Verdict.timedOut.failure
                return TaskOutcome(
                    status: .failed, sessionId: handle.id, error: message, reason: failure?.kind,
                    summary: failureSummary(failure).merging(retryNote) { _, new in new })
            case .failed(let message):
                let session = manager.taskState(for: handle.id)?.chatSession
                let failure = turnFailure(
                    outcome: session?.turns.last?.runOutcome,
                    toolFailure: completion.terminalToolFailure, cause: completion.terminalCause)
                if !retried, !Task.isCancelled, action.target?.isWorkspace != true,
                    ProviderRetryPolicy.shouldRetry(failure, turns: session?.toSessionData().turns ?? [])
                {
                    retried = true
                    await ProviderRetryPolicy.waitBeforeRetry(model: session?.selectedModel)
                    if !Task.isCancelled {
                        request = dispatchRequest(event: event, action: action, occurrence: input.occurrence)
                        continue
                    }
                }
                return TaskOutcome(
                    status: .failed, sessionId: handle.id, error: message,
                    reason: failureReason(failure),
                    summary: failureSummary(failure).merging(retryNote) { _, new in new })
            }
        }
    }

    /// Set on the run row when the turn got its one provider retry.
    static let retriedKey = "retried"

    /// Last resort if the watch itself never ends the turn.
    static let backstopSeconds = UInt64(TurnWatch.activeLimit + TurnWatch.personWaitLimit + 30 * 60)

    /// Polls the turn and stops it when `TurnWatch` says it went wrong;
    /// returns that verdict, or nil when the turn ended on its own.
    private static func watch(_ id: UUID, manager: BackgroundTaskManager) -> Task<TurnWatch.Verdict?, Never> {
        Task { @MainActor in
            var watch = TurnWatch(now: Date())
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(TurnWatch.pollSeconds))
                guard !Task.isCancelled, let state = manager.taskState(for: id), state.status.isActive else {
                    return nil
                }
                let verdict = watch.observe(TurnWatch.Snapshot(state), at: Date())
                guard verdict == .fine else {
                    manager.cancelTask(id)
                    return verdict
                }
            }
            return nil
        }
    }

    /// How a failed turn ended: the chat's run outcome, else the run's typed
    /// cause, else the tool whose failure ended it, else the thrown type.
    static func turnFailure(outcome: ChatRunOutcome?, toolFailure: DelegatedToolFailure?, cause: NodeRunFailure?)
        -> NodeRunFailure?
    {
        if let outcome { return outcome.nodeFailure }
        if let cause, cause.kind != "error" { return cause }
        if let toolFailure {
            let retryable = toolFailure.retryable ?? false
            return NodeRunFailure(
                kind: "tool_failed", retryable: retryable, errorType: "ToolEnvelope." + toolFailure.kind.rawValue,
                fixIn: retryable ? .retry : .workflow, tool: toolFailure.tool)
        }
        return cause
    }

    /// The closed reason a failed turn records: its failure kind when it has
    /// a typed one, else `turn_failed`.
    static func failureReason(_ failure: NodeRunFailure?) -> String {
        guard let kind = failure?.kind, kind != "error" else { return "turn_failed" }
        return kind
    }

    /// Closed tokens for the run row and telemetry; never message text.
    static func failureSummary(_ failure: NodeRunFailure?) -> [String: String] {
        guard let failure else { return [:] }
        var summary = [failureKindKey: failure.kind, errorTypeKey: failure.errorType]
        if let tool = failure.tool { summary[failureToolKey] = tool }
        return summary
    }

    static let failureKindKey = "failure_kind"
    static let errorTypeKey = "error_type"
    static let failureToolKey = "failure_tool"
}
