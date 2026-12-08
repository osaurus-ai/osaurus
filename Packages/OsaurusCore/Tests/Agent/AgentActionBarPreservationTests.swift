//
//  AgentActionBarPreservationTests.swift
//  OsaurusCoreTests
//
//  An agent's own Action Bar entries are never lost to hiding the bar or to
//  adding more: hiding keeps the list, and adding only appends.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct ActionBarSuggestionsTests {
    @Test func theRequestNamesTheAgentAndKeepsItsStarters() {
        let request = ActionBarSuggestions.request(agentName: "MCP Helper")
        #expect(request.contains("\"MCP Helper\""))
        #expect(request.contains("Add 4 new starter prompts"))
        #expect(request.contains("Keep the ones it already has"))
        #expect(request.contains("don't repeat existing ones"))
    }
}

private func actions(_ count: Int, prefix: String = "Action") -> [AgentQuickAction] {
    (1...count).map { AgentQuickAction(icon: "star", text: "\(prefix) \($0)", prompt: "Prompt \(prefix) \($0)") }
}

struct AgentActionBarPreservationTests {

    @Test
    func hidingKeepsTheListAndShowingRestoresIt() throws {
        let own = actions(12)
        var agent = Agent(name: "MCP Helper", chatQuickActions: own)
        agent.chatQuickActionsHidden = true
        #expect(agent.isActionBarHidden)
        #expect(agent.actionBarQuickActions(defaults: AgentQuickAction.defaultChatQuickActions).isEmpty)
        #expect(agent.chatQuickActions == own)

        let data = try JSONEncoder().encode(agent)
        var decoded = try JSONDecoder().decode(Agent.self, from: data)
        #expect(decoded.chatQuickActionsHidden == true)
        decoded.chatQuickActionsHidden = nil
        #expect(decoded.actionBarQuickActions(defaults: []) == own)
    }

    @Test
    func aListSavedEmptyByAnOlderBuildReadsAsHidden() throws {
        let json = #"{"id":"\#(UUID().uuidString)","name":"Old","systemPrompt":"","chatQuickActions":[],"#
            + #""isBuiltIn":false,"createdAt":0,"updatedAt":0}"#
        let agent = try JSONDecoder().decode(Agent.self, from: Data(json.utf8))
        #expect(agent.isActionBarHidden)
        #expect(agent.ownQuickActions == nil)
        #expect(agent.actionBarQuickActions(defaults: AgentQuickAction.defaultChatQuickActions).isEmpty)
    }

    @Test
    func appendKeepsEveryExistingActionInOrderWithItsId() {
        let own = actions(12)
        var agent = Agent(name: "MCP Helper", chatQuickActions: own)
        let added = agent.appendQuickActions(actions(4, prefix: "New"))
        #expect(added == 4)
        #expect(Array(agent.chatQuickActions?.prefix(12) ?? []) == own)
        #expect(agent.chatQuickActions?.count == 16)
    }

    @Test
    func appendSkipsDuplicatesByLabelAndPrompt() {
        let own = actions(3)
        var agent = Agent(name: "A", chatQuickActions: own)
        let repeat0 = AgentQuickAction(icon: "bolt", text: "  ACTION 1 ", prompt: "prompt action 1")
        let added = agent.appendQuickActions([repeat0, repeat0])
        #expect(added == 0)
        #expect(agent.chatQuickActions == own)
    }

    @Test
    func appendToTheDefaultsMakesTheListTheAgentsOwn() {
        var agent = Agent(name: "A")
        let incoming = actions(4)
        #expect(agent.appendQuickActions(incoming) == 4)
        #expect(agent.chatQuickActions == incoming)
        #expect(!agent.isActionBarHidden)
    }

    @Test
    func appendKeepsAHiddenBarHidden() {
        var agent = Agent(name: "A", chatQuickActions: [])
        #expect(agent.appendQuickActions(actions(2)) == 2)
        #expect(agent.chatQuickActions?.count == 2)
        #expect(agent.isActionBarHidden)
    }

    @Test @MainActor
    func duplicateRecordCarriesTheHiddenFlag() {
        var agent = Agent(name: "A", chatQuickActions: actions(2))
        agent.chatQuickActionsHidden = true
        let copy = AgentManager.duplicateRecord(from: agent, name: "A copy")
        #expect(copy.chatQuickActions == agent.chatQuickActions)
        #expect(copy.chatQuickActionsHidden == true)
    }
}
