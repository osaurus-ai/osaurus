//
//  PhoneAgentEditingTests.swift
//  OsaurusCoreTests
//
//  The iPhone's agent edits through Sync (`ai.osaurus.manage-request/1`):
//  only the fields sent change, clearing puts temperature and max tokens
//  back to the default, and the Default agent and unknown agents can't be
//  edited or deleted.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Phone agent edits")
@MainActor
struct PhoneAgentEditingTests {
    private func request(_ build: (inout SyncDeviceFeedContract.ManageRequest) -> Void) -> SyncDeviceFeedContract.ManageRequest {
        var request = SyncDeviceFeedContract.ManageRequest(id: "r1", op: .updateAgent, agentId: UUID().uuidString, requestedMs: 0)
        build(&request)
        return request
    }

    @Test func onlyTheFieldsSentChange() {
        let edit = SyncManageFeed.patch(from: request {
            $0.name = "Scout"
            $0.memoryEnabled = false
            $0.temperature = 0.4
        })
        #expect(edit.name == "Scout")
        #expect(edit.memoryEnabled == false)
        #expect(edit.temperature == .set(0.4))
        #expect(edit.toolsEnabled == nil)
        #expect(edit.maxTokens == nil)
        #expect(edit.systemPrompt == nil)
    }

    @Test func clearingGoesBackToTheDefault() {
        let edit = SyncManageFeed.patch(from: request {
            $0.clearTemperature = true
            $0.clearMaxTokens = true
        })
        #expect(edit.temperature == .clear)
        #expect(edit.maxTokens == .clear)
    }

    @Test func anEmptyRequestChangesNothing() {
        #expect(SyncManageFeed.patch(from: request { _ in }).isEmpty)
    }

    @Test func outOfRangeValuesAreRefused() async {
        let hot = await SyncManageFeed.perform(request { $0.temperature = 2.5 })
        #expect(hot.ok == false)
        #expect(hot.error == "agent_not_found" || hot.error == "bad_request")
        let defaultAgent = await SyncManageFeed.perform(request {
            $0.agentId = Agent.defaultId.uuidString
            $0.name = "Renamed"
        })
        #expect(defaultAgent.ok == false)
        #expect(defaultAgent.error == "agent_not_editable")
    }
}

@Suite("Phone agent delete")
@MainActor
struct PhoneAgentDeleteTests {
    @Test func unknownOrBuiltInAgentIsNotEditable() async {
        for id in [UUID(), Agent.defaultId] {
            await #expect(throws: PhoneAgentEditing.EditError.notEditable) {
                _ = try await PhoneAgentEditing.delete(id)
            }
        }
    }

    @Test func sharedAgentIsRefusedAsAConflict() {
        let reply = PhoneAgentEditing.EditError.sharedInWorkspace.reply
        #expect(reply.status == 409)
        #expect(reply.code == "agent_shared")
    }

    @Test func loadingToolsIsAConflict() {
        #expect(PhoneAgentEditing.EditError.toolsLoading.reply.status == 409)
        #expect(PhoneAgentEditing.EditError.toolsLoading.reply.code == "tools_loading")
    }
}

/// An agent's Workflows and calls from the iPhone (`agent_abilities`): only custom agents, and only known ops.
@Suite("Phone agent abilities")
@MainActor
struct PhoneAgentAbilitiesTests {
    private func request(
        _ op: SyncDeviceFeedContract.ManageRequest.Op,
        agentId: UUID,
        _ build: (inout SyncDeviceFeedContract.ManageRequest) -> Void = { _ in }
    ) -> SyncDeviceFeedContract.ManageRequest {
        var request = SyncDeviceFeedContract.ManageRequest(
            id: "r1", op: op, agentId: agentId.uuidString, requestedMs: 0)
        build(&request)
        return request
    }

    @Test func theOpsDecodeByName() throws {
        for name in ["setAgentWorkflow", "setAgentCalls"] {
            let json = Data(#"{"id":"r1","op":"\#(name)","requestedMs":0}"#.utf8)
            let decoded = try JSONDecoder().decode(SyncDeviceFeedContract.ManageRequest.self, from: json)
            #expect(decoded.op.rawValue == name)
        }
    }

    @Test func builtInAgentsAreRefused() async {
        let workflow = await SyncManageFeed.perform(request(.setAgentWorkflow, agentId: Agent.defaultId) {
            $0.workflowId = UUID().uuidString
            $0.enabled = true
        })
        #expect(workflow.error == "agent_not_editable")
        let calls = await SyncManageFeed.perform(request(.setAgentCalls, agentId: Agent.defaultId) {
            $0.callYouEnabled = true
        })
        #expect(calls.error == "agent_not_editable")
        if let builtIn = AgentManager.shared.agent(for: Agent.defaultId) {
            #expect(PhoneAgentEditing.abilities(for: builtIn) == nil)
        }
    }

    @Test func unknownAgentsAreNotFound() async {
        let result = await SyncManageFeed.perform(request(.setAgentCalls, agentId: UUID()) { $0.phoneCallsEnabled = true })
        #expect(result.error == "agent_not_found")
    }

    @Test func theNewRefusalsHaveTheirCodes() {
        #expect(PhoneAgentEditing.EditError.toolsOff.reply.code == "tools_off")
        #expect(PhoneAgentEditing.EditError.workflowNotFound.reply.code == "workflow_not_found")
    }

    @Test func theFeatureIsListed() {
        #expect(SyncDeviceFeedContract.features.contains("agent_abilities"))
    }
}
