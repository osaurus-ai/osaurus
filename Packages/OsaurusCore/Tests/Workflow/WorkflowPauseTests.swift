//
//  WorkflowPauseTests.swift
//  osaurusTests
//
//  A paused workflow: nothing starts it on its own (agents, Osaurus,
//  automations, Shortcuts, other workflows' steps, teammates' links), Fire
//  Now and Run Now still do, and its page, sidebar and menu say so.
//

import Foundation
import SwiftUI
import Testing

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct WorkflowPauseTests {
    private func install(_ name: String = "Pause") throws -> InstalledWorkflow {
        try InstalledWorkflowStore.shared.install(
            WF.template(WF.intake(), name: "\(name) \(UUID().uuidString.prefix(6))"), bindings: InstallBindings())
    }

    @Test func pausingIsSaved_andAnOlderRecordReadsAsOn() throws {
        let store = InstalledWorkflowStore.shared
        let installed = try install()
        defer { store.delete(id: installed.id) }
        #expect(installed.isPaused == false)

        try store.setPaused(true, id: installed.id)
        let paused = try #require(store.workflow(id: installed.id))
        #expect(paused.isPaused)
        let decoded = try JSONDecoder().decode(InstalledWorkflow.self, from: JSONEncoder().encode(paused))
        #expect(decoded.isPaused)

        var raw = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(paused)) as? [String: Any])
        raw.removeValue(forKey: "is_paused")
        raw.removeValue(forKey: "input_defaults")
        let older = try JSONDecoder().decode(
            InstalledWorkflow.self, from: JSONSerialization.data(withJSONObject: raw))
        #expect(older.isPaused == false)
        #expect(older.inputDefaults.isEmpty)
    }

    @Test func agentsAndOsaurusAreRefusedWhilePaused() async throws {
        let store = InstalledWorkflowStore.shared
        let installed = try install()
        defer { store.delete(id: installed.id) }
        try store.setPaused(true, id: installed.id)

        for kind in [WorkflowCaller.Kind.agent, .orchestrator] {
            let result = await WorkflowToolCall.start(
                workflowID: installed.id, input: .object(["client": .string("Acme")]),
                caller: WorkflowCaller(kind: kind, background: true), tool: installed.toolName)
            guard case .failure(let failure) = result else {
                Issue.record("a paused workflow must refuse \(kind)")
                continue
            }
            #expect(failure.envelope.contains("paused"))
        }
    }

    @Test func itsAutomationsSkipQuietly_butFireNowStillRuns() async throws {
        let store = InstalledWorkflowStore.shared
        let installed = try install()
        defer { store.delete(id: installed.id) }
        try store.setPaused(true, id: installed.id)
        let event = AutomationDefaults.event(for: installed, source: AutomationDefaults.schedule)

        let skipped = await WorkflowRunWorker.run(
            taskId: UUID(),
            input: AutomationWorkInput(event: event, occurrence: EventOccurrence(eventId: event.id, payload: .object([:]))),
            onStarted: { _, _ in Issue.record("a paused workflow's automation must not start a run") })
        #expect(skipped.status == .suppressed)
        #expect(skipped.reason == "workflow_paused")

        let manual = await WorkflowRunWorker.run(
            taskId: UUID(),
            input: AutomationWorkInput(
                event: event, occurrence: EventOccurrence(eventId: event.id, payload: .object([:]), trigger: .manual)),
            onStarted: { _, _ in })
        #expect(manual.reason != "workflow_paused")
    }

    @Test func shortcutsAreRefusedWhilePaused() throws {
        let store = InstalledWorkflowStore.shared
        let installed = try install()
        defer { store.delete(id: installed.id) }
        try store.setPaused(true, id: installed.id)

        let result = WorkflowLocalStart.start(
            workflowID: installed.id, text: "Acme", values: nil,
            report: { _ in SetupReport(subjectId: installed.id, items: []) },
            launch: { _, _, _ in
                Issue.record("a paused workflow must not launch")
                return UUID()
            })
        #expect(result == .failure(.paused))
        #expect(WorkflowLocalStart.Failure.paused.status == 409)
        #expect(WorkflowLocalStart.Failure.paused.code == "workflow_paused")
    }

    @Test func anotherWorkflowsStepCantRunIt() async throws {
        var child = InstalledWorkflow(template: WF.template(WF.intake()), bindings: InstallBindings())
        child.isPaused = true
        let resolved = child
        let runtime = SubworkflowNodeExecutor.Runtime(
            resolve: { _ in SubworkflowNodeExecutor.Resolved(workflow: resolved, setupProblems: []) },
            run: { _, _, _, _ in
                Issue.record("a paused workflow must not be run by another one's step")
                return nil
            })
        let node = WorkflowNode(id: "child", name: "Child", kind: .workflow(SubworkflowSpec(workflow: "x")))
        let context = WorkflowNodeContext(
            runID: UUID(), workflowID: UUID(), workflowName: "Parent", node: node,
            input: .object(["client": .string("Acme")]), bindings: BindingContext(input: .object([:]), outputs: [:]),
            model: nil, secretAccounts: [:], caller: WorkflowCaller(kind: .user), workspace: WF.tempDir(), attempt: 1,
            timeout: 30)
        do {
            _ = try await SubworkflowNodeExecutor.run(
                spec: SubworkflowSpec(workflow: "x"), context: context, awaitingUser: { _ in }, runtime: runtime)
            Issue.record("a paused workflow must refuse")
        } catch {
            #expect(String(describing: error).contains("paused"))
        }
    }

    @Test func aTeammatesLinkIsRefusedBeforeTheOwnerIsAsked() {
        var workflow = InstalledWorkflow(template: WF.template(WF.intake(), name: "Intake"), bindings: InstallBindings())
        workflow.teammatesCanRun = true
        workflow.isPaused = true
        let paused = workflow
        var agent = Agent(name: "Helper")
        agent.settings.enabledWorkflowIDs = [paused.id]
        agent.sharedToolApproval = SharedToolApprovalPolicy(mode: .askOwner)
        let helper = agent
        var runtime = HostedWorkflowHost.Runtime(
            askOwner: { _, _, _ in
                Issue.record("a paused workflow must not ask its owner")
                return .approved
            },
            start: { _, _, _, _ in
                Issue.record("a paused workflow must not start")
                return .success(UUID())
            })
        runtime.agent = { _ in helper }
        runtime.workflow = { _ in paused }
        let caller = HostedWorkflowHost.Caller(
            participant: Participant(kind: .invitePeer, handle: "guest"), workspaceId: nil, key: "key-a")
        guard case .failure(let refusal) = HostedWorkflowHost.admit(
            agentId: helper.id, workflowID: paused.id, caller: caller, runtime: runtime)
        else {
            Issue.record("a paused workflow must be refused")
            return
        }
        #expect(refusal.status == 409)
        #expect(refusal.code == "workflow_paused")
    }

    @Test func itsPageSidebarAndMenuSaySo() throws {
        let line = WorkflowStatusLine.line(needsSetup: false, isPaused: true, automations: [], lastRun: nil)
        #expect(line.text == "Paused. Nothing starts it on its own until you turn it back on.")
        #expect(line.tone == .warning)
        #expect(WorkflowStatusLine.line(needsSetup: true, isPaused: true, automations: [], lastRun: nil).tone == .warning)

        let installed = try install()
        defer { InstalledWorkflowStore.shared.delete(id: installed.id) }
        var paused = installed
        paused.isPaused = true
        #expect(WorkflowsSidebarModel.status(paused, automations: []) == .paused)
        #expect(WorkflowsSidebarModel.subtitle(status: .paused, automations: []) == "Paused")
        var event = AutomationDefaults.event(for: installed, source: AutomationDefaults.schedule)
        event.isEnabled = true
        #expect(WorkflowAutomationState.line(event, isPaused: true).text == "Paused with the workflow")

        #expect(WorkflowMenuModel(.init(origin: .mine, isPaused: true)).items.contains(.pause(isPaused: true)))
        #expect(WorkflowMenuModel(.init(origin: .mine)).items.contains(.pause(isPaused: false)))
    }
}
