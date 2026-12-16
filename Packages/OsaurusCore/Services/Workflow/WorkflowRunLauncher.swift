//
//  WorkflowRunLauncher.swift
//  osaurus
//
//  Opens a workflow where the user can run it, watch a run, and answer its
//  forms: its run page in a chat window's Workflows view, scoped to the
//  agent the run executed on (the Orchestrator for runs started outside a
//  chat).
//
//  Workflows belong to no agent. A run the person starts uses the keys
//  shared by all agents, unless the window's agent is a custom agent that
//  has the workflow enabled: then the run is that agent's, and its own
//  keys override the shared ones.
//

import Foundation

@MainActor
enum WorkflowRunLauncher {
    static func openTab(workflowID: UUID, runID: UUID? = nil, agentId: UUID = Agent.defaultId) {
        ChatWindowManager.shared.openWorkflowTab(workflowID: workflowID, runID: runID, agentId: agentId)
    }

    /// The agent a run started from `windowAgent`'s window runs as: that
    /// agent when it is a custom agent with the workflow enabled, else none.
    static func runAgent(for workflowID: UUID, windowAgent: UUID) -> UUID? {
        guard let agent = AgentManager.shared.agent(for: windowAgent), !agent.isBuiltIn,
            agent.settings.enabledWorkflowIDs.contains(workflowID)
        else { return nil }
        return agent.id
    }

    /// Settings → Vault, on `agentId`'s view when given.
    static func openKeys(agentId: UUID? = nil) {
        if let agentId { CredentialRegistry.shared.focusAgentId = agentId }
        AppDelegate.shared?.showManagementWindow(initialTab: .keys)
    }

    /// A recorded run. Test runs belong to an Architect draft, which has
    /// no run page of its own; they open the Architect's chat. A hand-off
    /// to an agent opens the chat that agent worked in.
    static func open(runID: UUID) {
        guard let run = WorkflowRunStore.shared.run(id: runID) else { return }
        if AgentWrapperCatalog.isWrapperID(run.workflowID) {
            if let sessionID = handoffSessionID(run) { openChat(sessionID: sessionID) }
            return
        }
        guard !run.isTest, InstalledWorkflowStore.shared.workflow(id: run.workflowID) != nil else {
            ChatWindowManager.shared.openChat(withAgentId: run.caller.agentID ?? Agent.architectId)
            return
        }
        openTab(workflowID: run.workflowID, runID: runID, agentId: run.caller.agentID ?? Agent.defaultId)
    }

    /// False when `open(runID:)` has nowhere to go: a hand-off has no run
    /// page, only the agent's chat, which a hand-off that failed before the
    /// agent started never had.
    static func canOpen(runID: UUID) -> Bool {
        guard let run = WorkflowRunStore.shared.run(id: runID) else { return true }
        return !AgentWrapperCatalog.isWrapperID(run.workflowID) || handoffSessionID(run) != nil
    }

    /// The chat a hand-off's one agent step ran in, from what it returned.
    static func handoffSessionID(_ run: WorkflowRun) -> UUID? {
        run.node(AgentWrapperCatalog.nodeID)?.output?.objectValue?["session_id"]?.stringValue
            .flatMap(UUID.init(uuidString:))
    }

    private static func openChat(sessionID: UUID) {
        let windows = ChatWindowManager.shared
        if windows.revealOpenSession(sessionID) != nil { return }
        guard let data = ChatSessionStore.load(id: sessionID) else { return }
        windows.createWindow(agentId: data.agentId, sessionData: data)
    }

    /// Runs one of the template's examples in a new workflow tab, only on
    /// the user's request from the setup wizard.
    static func runExample(_ example: WorkflowExample, of workflow: InstalledWorkflow) {
        let runID = WorkflowRunService.shared.start(
            workflow, input: example.input, caller: WorkflowCaller(kind: .user, agentID: nil))
        openTab(workflowID: workflow.id, runID: runID)
    }

    private static var stagedPrefill: [UUID: [String: JSONValue]] = [:]

    /// Input the workflow's run form starts with the next time it opens,
    /// instead of the last run's.
    static func stagePrefill(_ input: [String: JSONValue], for workflowID: UUID) {
        stagedPrefill[workflowID] = input
    }

    static func takePrefill(for workflowID: UUID) -> [String: JSONValue]? {
        stagedPrefill.removeValue(forKey: workflowID)
    }

    /// The setup wizard in Main window ▸ Workflows, open on `focus` when it
    /// has that step.
    static func openSetup(_ workflow: InstalledWorkflow, focus: WorkflowSetupWizardView.Step? = nil) {
        ManagementStateManager.shared.pendingSetupSubject = .workflow(setupSubject(workflow, focus: focus))
        AppDelegate.shared?.showManagementWindow(initialTab: .workflows)
    }

    /// The setup wizard over `windowState`'s Workflows, which picks it up
    /// where it is; another surface switches to Workflows first.
    static func openSetup(
        _ workflow: InstalledWorkflow, focus: WorkflowSetupWizardView.Step?, in windowState: ChatWindowState
    ) {
        ManagementStateManager.shared.pendingSetupSubject = .workflow(setupSubject(workflow, focus: focus))
        if windowState.mainSurface != .workflows || !windowState.showsWorkflowLibrary {
            windowState.showWorkflowsHome()
        }
    }

    static func setupSubject(_ workflow: InstalledWorkflow, focus: WorkflowSetupWizardView.Step?) -> WorkflowSetupSubject {
        var subject = WorkflowSetupSubject.setup(workflow)
        subject.focus = focus
        return subject
    }
}
