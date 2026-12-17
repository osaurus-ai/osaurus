//
//  ActionBarSuggestions.swift
//  osaurus
//
//  Suggest Prompts: opens an Osaurus chat with an editable, unsent request
//  for new Action Bar starters. The request lists the agent's current
//  starters itself, so no tool result has to carry them. Sent, it becomes
//  an add-only `quick_actions` plan the user approves.
//

import Foundation

@MainActor
enum ActionBarSuggestions {
    static var count: Int { ConfigQuickActions.maxAddedPerApply }

    /// The agent already holds the most starters a chat apply allows.
    static func isFull(_ agent: Agent) -> Bool {
        (agent.ownQuickActions?.count ?? 0) >= ConfigQuickActions.maxStarters
    }

    static func request(for agent: Agent) -> String {
        let own = agent.ownQuickActions ?? []
        var text = L(
            "Add \(count) new starter prompts to the Action Bar of my agent \"\(agent.name)\". Base them on what the agent does, keep every starter it already has, don't repeat one, and pick a fitting icon for each."
        )
        if own.isEmpty {
            text += "\n\n" + L("It has no starters of its own yet.")
        } else {
            text += "\n\n" + L("Its current starters:")
            for action in own {
                text += "\n- \(action.text): \(action.prompt)"
            }
        }
        return text
    }

    /// Opens a fresh Osaurus chat in the current window with the request in
    /// the composer, unsent.
    static func open(for agent: Agent) {
        ChatWindowManager.shared.openDraftChat(agentId: Agent.defaultId, input: request(for: agent))
        ToastManager.shared.success(L("Opened Osaurus with a request for new starters. Edit it if you like, then send."))
    }
}
