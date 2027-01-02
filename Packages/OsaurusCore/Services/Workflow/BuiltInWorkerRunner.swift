//
//  BuiltInWorkerRunner.swift
//  osaurus
//
//  Runs a built-in worker for the one step of its wrapper workflow. The
//  research, files, and code workers run on `HiddenAgentHandoffRunner`
//  (fixed persona and tools, fresh context, the run's feed); the browser
//  and computer workers are `browser_use` and `computer_use` themselves.
//  Like the Configurator, a worker skips only the spawn-pool permission:
//  every tool it calls keeps its own ask/allow policy and approval cards.
//  With no working folder the code worker runs as its own standing sandbox
//  member (`worker-code`) under a fixed policy, so it works with no custom
//  agent configured; with one, it works in that folder on this Mac.
//

import Foundation

enum BuiltInWorkerRunner {

    /// The Computer helper clicks and types on this Mac, so only a person
    /// at the Mac may start it: never a background task, a schedule, a
    /// channel, HTTP, or a shared agent's caller.
    static func computerCanRun(for caller: WorkflowCaller) -> Bool {
        caller.isAttended && caller.channelReply == nil
    }

    static let computerUnattendedMessage = "The Computer helper runs only from a chat open on this Mac."

    static let filesNeedsFolderMessage =
        "The Files helper works in this chat's working folder, and none is attached. "
        + "Pick one with Add folder in the chat input's + menu."

    static func run(_ worker: BuiltInWorker, task: String, context: WorkflowNodeContext) async throws
        -> AgentNodeExecutor.Delegated
    {
        // With a working folder the Code helper works in it on this Mac, so
        // its sandbox member never starts for folder work.
        let inFolder = context.hasWorkingFolder
        if worker == .computer, !computerCanRun(for: context.caller) {
            throw WorkflowNodeError.toolFailed(
                tool: "agent", kind: "unavailable", message: computerUnattendedMessage, retryable: false)
        }
        // The Files helper's whole job is the chat's working folder; without
        // one it would report an empty folder that was never there.
        if worker == .files, !inFolder {
            throw WorkflowNodeError.toolFailed(
                tool: "agent", kind: "unavailable", message: filesNeedsFolderMessage, retryable: false)
        }
        if worker == .code, !inFolder {
            context.onProgress?(WorkflowNodeProgress(fraction: nil, detail: L("Starting the sandbox")))
            do {
                try await SandboxToolRegistrar.shared.prepareCodeWorker()
            } catch {
                throw WorkflowNodeError.toolFailed(
                    tool: "agent", kind: "unavailable",
                    message: L("The Code worker's sandbox could not start: \(error.localizedDescription)"),
                    retryable: true)
            }
            context.onProgress?(WorkflowNodeProgress(fraction: nil, detail: L("Asking \(worker.displayName)")))
        }
        let feedID = WorkflowCallFeed.agentFeedID(
            runID: context.runID, nodeID: context.node.id, attempt: context.attempt)
        let sessionID = context.caller.sessionID ?? context.runID.uuidString
        let handoff: HiddenAgentHandoffKind? =
            worker.runsOwnTool
            ? nil
            : HiddenAgentHandoffKind(
                target: await target(for: worker, timeout: context.timeout, inFolder: inFolder),
                seedUserContent: task)
        let envelope = await ChatExecutionContext.$currentToolCallId.withValue(feedID) {
            await ChatExecutionContext.$currentSessionId.withValue(sessionID) {
                await ChatExecutionContext.$currentFolderRoot.withValue(context.folderRoot) {
                    await ChatExecutionContext.$toolExecutionScope.withValue(nil) {
                        await SubagentSession.$activeKindId.withValue(nil) {
                            if let handoff {
                                return await HiddenAgentHandoffRunner.run(handoff, tool: "agent")
                            }
                            return await runOwnTool(worker, task: task, shownIn: context.caller.toolCallID)
                        }
                    }
                }
            }
        }
        return try delegated(from: envelope, worker: worker, model: handoff?.resolvedModelName)
    }

    /// `browser_use` or `computer_use` under the helper's own id, granted the
    /// way a workflow step grants a tool. Each tool keeps its own approval
    /// and autonomy policy. A browser run's card shows in the chat row of the
    /// call that started the workflow.
    private static func runOwnTool(_ worker: BuiltInWorker, task: String, shownIn hostToolCallId: String?)
        async -> String
    {
        let args = JSONValue.object(["goal": .string(task)]).compactJSONString
        let tool: any OsaurusTool = worker == .computer ? ComputerUseTool() : BrowserUseTool()
        return await BrowserRunHost.$toolCallId.withValue(hostToolCallId) {
            await ChatExecutionContext.$currentAgentId.withValue(worker.agentId) {
                await ChatExecutionContext.$workflowGrantedToolNames.withValue([tool.name]) {
                    do {
                        return try await tool.execute(argumentsJSON: args)
                    } catch {
                        return ToolEnvelope.fromError(error, tool: tool.name)
                    }
                }
            }
        }
    }

    /// The worker's target. Steps and time follow the Orchestrator's
    /// delegation budgets, capped by the step's remaining time.
    @MainActor
    static func target(for worker: BuiltInWorker, timeout: TimeInterval, inFolder: Bool = false)
        -> HiddenAgentTarget
    {
        let budgets = SpawnFanOutPolicy.effectiveBudgets(
            scope: SubagentScope(sessionId: "", toolCallId: "", agentId: Agent.defaultId))
        return HiddenAgentTarget(
            agentId: worker.agentId,
            capability: SubagentCapabilityRegistry.worker(worker),
            feedTitle: worker.displayName,
            maxSteps: max(1, budgets.maxDelegateTurns),
            wallClockSeconds: min(TimeInterval(max(1, budgets.maxElapsedSeconds)), max(1, timeout)),
            systemPrompt: { worker.persona(inFolder: inFolder) },
            toolNames: { worker.toolNames(inFolder: inFolder) },
            configuredModel: { nil },
            temperature: { nil },
            classify: { _, digest, _ in .answer(digest) })
    }

    /// The worker's reply as an agent step's result, or the step's failure.
    static func delegated(from envelope: String, worker: BuiltInWorker, model: String? = nil) throws
        -> AgentNodeExecutor.Delegated
    {
        guard ToolEnvelope.isSuccess(envelope), let payload = ToolEnvelope.successPayload(envelope) as? [String: Any]
        else {
            throw AgentNodeExecutor.stepError(
                from: envelope, fallback: L("The \(worker.displayName) worker did not finish."), model: model)
        }
        var text =
            (payload["text"] as? String) ?? (payload["summary"] as? String) ?? (payload["result"] as? String) ?? ""
        if payload["partial"] as? Bool == true {
            text += "\n\n" + continueNote(worker)
        }
        let usage = payload["usage"] as? [String: Any]
        return AgentNodeExecutor.Delegated(
            sessionID: UUID(), text: text, needsInput: false,
            completionTokens: usage?["completion_tokens"] as? Int, artifacts: [])
    }

    /// Appended to a browser or computer run that stopped at its step or time
    /// limit, so the caller continues instead of restarting.
    static func continueNote(_ worker: BuiltInWorker) -> String {
        "This run stopped before finishing. To finish, run the \(worker.displayName) helper again with a task "
            + "that covers only the remaining work, starting from where this run ended. "
            + "Do not repeat the original task from the beginning."
    }
}
