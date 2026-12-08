//
//  ActionBarSuggestions.swift
//  osaurus
//
//  Suggest Prompts on an agent's Action Bar: opens an Osaurus chat with an
//  editable request for new starters. The user can change the request or
//  the model before sending; the change arrives as an append-only
//  `quick_actions` plan they approve, so existing starters are kept.
//

import Foundation

@MainActor
enum ActionBarSuggestions {
    static let count = 4

    static func request(agentName: String) -> String {
        L(
            "Add \(count) new starter prompts to the Action Bar of my agent \"\(agentName)\". Keep the ones it already has. Base the new ones on what the agent does, don't repeat existing ones, and pick a fitting icon for each."
        )
    }

    /// Opens a new Osaurus chat with the request in the composer, unsent.
    static func open(agentName: String) {
        let manager = ChatWindowManager.shared
        let windowId = manager.createWindow(agentId: Agent.defaultId)
        manager.windowState(id: windowId)?.session.input = request(agentName: agentName)
        ToastManager.shared.success(
            L("Opened Osaurus with a request for new starters. Edit it or pick a model, then send."))
    }
}
