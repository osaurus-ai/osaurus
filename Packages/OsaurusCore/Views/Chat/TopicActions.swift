//
//  TopicActions.swift
//  osaurus
//
//  What the user can do with one topic of the Orchestrator's conversation,
//  from its row in the transcript and in the sidebar.
//

import AppKit
import SwiftUI

/// What the user is told before messages go for good.
enum RemovalNotice {
    /// Copies that are out of reach.
    static func kept(hasUnrecorded: Bool) -> String {
        var lines = [
            L("What an external memory provider has stored"),
            L("Chats that helper agents had on their own"),
            L("Copies on your other devices, until they next sync. A device you removed from your account keeps its copy."),
            L("What memory on another Mac has learned, and notifications already on a phone"),
        ]
        if hasUnrecorded { lines.append(L("What memory learned from messages older than this feature")) }
        return L("This does not remove:") + "\n" + lines.map { "• " + $0 }.joined(separator: "\n")
    }

    static func discard(hasUnrecorded: Bool) -> String {
        [
            L("Every message since your last fresh start goes, with the topics made from them and what memory and the notes learned from them. This cannot be undone."),
            L("Configuration created in these messages stays."),
            kept(hasUnrecorded: hasUnrecorded),
        ].joined(separator: "\n\n")
    }
}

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

    /// Asks, then takes out everything since the last fresh start.
    func requestDiscard() {
        guard session.canStartFresh, let conversation = session.homeThread?.conversation else { return }
        let until = conversation.state.unrecordedUntil ?? .distantPast
        let filed = conversation.filed
        let hasUnrecorded = session.turns.contains { !filed.contains($0.id) && $0.createdAt <= until }
        let id = UUID()
        ThemedAlertCenter.shared.present(
            ThemedAlertRequest(
                id: id, title: L("Discard these messages?"), message: RemovalNotice.discard(hasUnrecorded: hasUnrecorded),
                buttons: [.cancel(L("Cancel")), .destructive(L("Discard")) { [session] in session.discardUnfiled() }],
                width: 460, onDismiss: { [scope] in ThemedAlertCenter.shared.dismiss(scope: scope, id: id) }),
            scope: scope)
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
