//
//  PromptHostRouting.swift
//  osaurus
//
//  Picks the one chat window that may show a blocking prompt (a config
//  approval, a Computer Use confirm). The queues behind those prompts are
//  app-wide, so without this every window rendered the same card and
//  blocked work in chats that never asked. Other windows learn about the
//  prompt from its attention toast instead.
//

import Foundation

enum PromptHostRouting {
    struct Window: Equatable {
        let id: UUID
        let activeSessionId: UUID?
        let heldSessionIds: Set<UUID>
    }

    /// The window that shows a prompt raised by chat `owner`, or nil when
    /// none should show it right now.
    ///
    /// - The window holding the owning chat shows it, but only while that
    ///   chat is its active tab; a background tab waits for the switch.
    /// - A prompt with no owning chat, or whose chat isn't open anywhere,
    ///   goes to the last focused window so it is still answered in one place.
    static func hostWindowId(owner: UUID?, windows: [Window], lastFocusedWindowId: UUID?) -> UUID? {
        if let owner,
            let holder = windows.first(where: { $0.activeSessionId == owner || $0.heldSessionIds.contains(owner) })
        {
            return holder.activeSessionId == owner ? holder.id : nil
        }
        if let lastFocusedWindowId, windows.contains(where: { $0.id == lastFocusedWindowId }) {
            return lastFocusedWindowId
        }
        return windows.map(\.id).min { $0.uuidString < $1.uuidString }
    }

    /// The chat a tool call running now belongs to. A hidden handoff (the
    /// Configurator) runs under a non-chat session id, so it falls back to
    /// the chat that launched the turn, the same way attention items do.
    @MainActor
    static var currentChatSessionId: UUID? {
        ChatExecutionContext.currentSessionId.flatMap(UUID.init(uuidString:))
            ?? ChatExecutionContext.currentChatSessionBox?.session?.sessionId
    }
}

extension ChatWindowManager {
    /// `PromptHostRouting.hostWindowId` over the open windows.
    func promptHostWindowId(forSessionId owner: UUID?) -> UUID? {
        PromptHostRouting.hostWindowId(
            owner: owner,
            windows: promptRoutingWindows,
            lastFocusedWindowId: lastFocusedWindowId
        )
    }
}
