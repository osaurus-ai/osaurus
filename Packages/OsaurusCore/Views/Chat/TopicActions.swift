//
//  TopicActions.swift
//  osaurus
//
//  What the user can do with one topic of the Orchestrator's conversation,
//  from its row in the transcript and in the sidebar.
//

import AppKit
import SwiftUI

@MainActor
struct TopicActions {
    let session: ChatSession
    let scope: ThemedAlertScope

    /// The chat whose window lists the topics, while its conversation is open
    /// in one of the window's tabs.
    init?(_ window: ChatWindowState) {
        guard let home = ChatWindowState.homeConversationId,
            let session = window.tabs.first(where: { $0.session.sessionId == home })?.session, session.homeThread != nil
        else { return nil }
        self.session = session
        scope = .chat(window.windowId)
    }

    func requestRename(_ topic: TopicFold) {
        let id = UUID()
        let dismiss = { [scope] in ThemedAlertCenter.shared.dismiss(scope: scope, id: id) }
        let sheet = ProjectNamePromptSheet(initialName: topic.title, submitLabel: "Save", placeholder: "Topic name") {
            dismiss()
            session.homeThread?.rename(topic, to: $0)
        }
        ThemedAlertCenter.shared.present(
            ThemedAlertRequest(
                id: id, title: L("Rename Topic"), message: nil, buttons: [.cancel(L("Cancel"))], showsCloseButton: true,
                customContent: AnyView(sheet), width: 360, onDismiss: dismiss),
            scope: scope)
    }

    /// For the topic's row in the transcript.
    func menu(blockId: String) -> NSMenu? {
        guard let topic = session.homeThread?.folds.first(where: { FoldedTopicRows.blockId($0) == blockId }) else { return nil }
        let menu = NSMenu()
        menu.addItem(TopicMenuItem(L("Rename"), icon: "pencil") { requestRename(topic) })
        return menu
    }

    /// The same, for its row in the sidebar.
    @ViewBuilder func menuItems(_ topic: TopicFold) -> some View {
        Button { requestRename(topic) } label: { Label(L("Rename"), systemImage: "pencil") }
    }
}

private final class TopicMenuItem: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, icon: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(choose), keyEquivalent: "")
        target = self
        image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func choose() { run() }
}
