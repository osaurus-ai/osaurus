//
//  EventNeedsSetupTests.swift
//  OsaurusCoreTests
//
//  An automation that cannot run until the person fixes it (no agent, a
//  deleted agent, a workflow that needs setup) is in a needs-attention
//  state: its first refusal is recorded, later fires are not, and a fixed
//  automation runs again.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct EventNeedsSetupTests {
    private static let hook = WebhookSourceConfig(verification: .none)

    @Test func noAgentAndAWorkflowNeedingSetupAreProblemsOfTheAutomation() {
        let agentless = OsaurusEvent(name: "A", source: .webhook(Self.hook), action: EventPipelineFixtures.agentAction(nil))
        #expect(EventInspection.targetProblem(agentless, lookup: EventTargetLookup()) == .agentNotSelected)
        #expect(EventTargetProblem.agentNotSelected.reason == "agent_not_selected")

        let workflow = OsaurusEvent(
            name: "W", source: .webhook(Self.hook), action: .workflow(WorkflowEventAction(workflowID: UUID())))
        let needsSetup = EventTargetLookup(workflowExists: { _ in true }, workflowNeedsSetup: { _ in true })
        #expect(EventInspection.targetProblem(workflow, lookup: needsSetup) == .workflowNeedsSetup)
        #expect(
            EventInspection.targetProblem(workflow, lookup: needsSetup, includingSetup: false) == nil,
            "the workflow library shows setup itself")
        for problem in [EventTargetProblem.agentNotSelected, .workflowNeedsSetup] {
            #expect(!problem.message.isEmpty)
        }
    }

    @Test func aRepeatedRefusalIsRecordedOnceUntilTheAutomationIsFixed() async throws {
        let (manager, runner) = try EventPipelineFixtures.manager()
        let event = manager.create(
            OsaurusEvent(name: "Watch", source: .webhook(Self.hook), action: EventPipelineFixtures.agentAction(nil)))
        let first = manager.submit(EventOccurrence(eventId: event.id, payload: .null))
        #expect(first.reason == "agent_not_selected")
        #expect(await manager.run(id: first.runId)?.reason == "agent_not_selected")

        let second = manager.submit(EventOccurrence(eventId: event.id, payload: .null))
        #expect(second.status == .suppressed)
        #expect(second.reason == "agent_not_selected")
        #expect(await manager.run(id: second.runId) == nil, "a repeat is not another run")

        let manual = manager.submit(EventOccurrence(eventId: event.id, payload: .null, trigger: .manual))
        #expect(await manager.run(id: manual.runId)?.reason == "agent_not_selected", "Run Now always answers")

        var fixed = event
        fixed.action = EventPipelineFixtures.agentAction()
        manager.update(fixed)
        let admitted = manager.submit(EventOccurrence(eventId: event.id, payload: .null))
        #expect(await EventPipelineFixtures.settled(manager, admitted.runId)?.status == .succeeded)
        #expect(runner.fired.count == 1)

        var broken = fixed
        broken.action = EventPipelineFixtures.agentAction(nil)
        manager.update(broken)
        let again = manager.submit(EventOccurrence(eventId: event.id, payload: .null))
        #expect(await manager.run(id: again.runId)?.reason == "agent_not_selected", "breaking it again is news")
    }

    @Test func aStaleSetupFlagIsRecheckedBeforeRefusing() throws {
        let (manager, _) = try EventPipelineFixtures.manager()
        var stillBlocked = true
        var rechecks = 0
        manager.targetLookup = EventTargetLookup(
            agentExists: { _ in true }, workflowExists: { _ in true }, workflowNeedsSetup: { _ in true },
            workflowStillNeedsSetup: { _ in
                rechecks += 1
                return stillBlocked
            })
        let event = manager.create(
            OsaurusEvent(
                name: "Digest", source: .webhook(Self.hook), action: .workflow(WorkflowEventAction(workflowID: UUID()))))
        let refused = manager.submit(EventOccurrence(eventId: event.id, payload: .null))
        #expect(refused.reason == "workflow_needs_setup")
        #expect(rechecks == 1)

        stillBlocked = false
        let cleared = manager.admissionRejection(event: event, occurrence: EventOccurrence(eventId: event.id, payload: .null))
        #expect(rechecks == 2)
        #expect(cleared?.reason != "workflow_needs_setup", "a flag nothing stands behind does not refuse")
    }
}
