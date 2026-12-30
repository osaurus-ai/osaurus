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
            L("What Insights has recorded. You can clear the activity log there."),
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

    static func delete(_ title: String, hasUnrecorded: Bool) -> String {
        var parts = [
            L("“\(title)” goes with its messages and its summary. It can no longer be opened, searched, or read by the Orchestrator. This cannot be undone."),
            L("Configuration created in this topic stays."),
            kept(hasUnrecorded: false),
        ]
        if hasUnrecorded {
            parts.append(
                L("This topic has messages from before Osaurus recorded what memory learned from each one. For those, the option below removes only the topic's own memory entry, not single facts."))
        }
        return parts.joined(separator: "\n\n")
    }
}

/// What the context popover and /compact offer in agent mode, in place of
/// compaction. Nil on every other chat.
@MainActor
struct StartFresh {
    /// Something came after the last fresh start, and no reply is running.
    let isAvailable: Bool
    /// Tokens of the messages that are in topics.
    let filedTokens: Int
    let save: () -> Void
    /// Asks first.
    let discard: () -> Void
}

extension StartFresh {
    init?(_ window: ChatWindowState) {
        let session = window.session
        guard window.isOnHomeConversation else { return nil }
        isAvailable = session.canStartFresh
        filedTokens = session.filedTokens
        save = { session.saveAsTopic() }
        discard = { TopicActions(window)?.requestDiscard() }
    }
}

@MainActor
private final class DeleteTopicOptions: ObservableObject {
    @Published var forgets = false
}

private struct DeleteTopicToggle: View {
    @Environment(\.theme) private var theme
    @ObservedObject var options: DeleteTopicOptions

    var body: some View {
        Toggle(isOn: $options.forgets) {
            Text("Also remove what memory learned from this topic", bundle: .module)
                .textStyle(.caption)
                .foregroundColor(theme.text.secondary)
        }
        .toggleStyle(.checkbox)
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

    /// Asks, then removes the topic.
    func requestDelete(_ topic: TopicFold) {
        guard session.canDeleteTopics, let conversation = session.homeThread?.conversation else { return }
        let until = conversation.state.unrecordedUntil ?? .distantPast
        let covered = Set(conversation.state.folds.filter { $0.topicID == topic.topicID }.flatMap(\.coveredTurnIDs))
        let hasUnrecorded = session.turns.contains { covered.contains($0.id) && $0.createdAt <= until }
        let options = DeleteTopicOptions()
        let id = UUID()
        ThemedAlertCenter.shared.present(
            ThemedAlertRequest(
                id: id, title: L("Delete this topic?"),
                message: RemovalNotice.delete(topic.title, hasUnrecorded: hasUnrecorded),
                accessory: AnyView(DeleteTopicToggle(options: options)),
                buttons: [
                    .cancel(L("Cancel")),
                    .destructive(L("Delete")) { [session] in session.delete(topic, forgets: options.forgets) },
                ],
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
        menu.addItem(
            TopicMenuItem(L("Delete Topic…"), icon: "trash", isEnabled: { [session] in session.canDeleteTopics }) {
                requestDelete(topic)
            })
        return menu
    }

    /// The same, for its row in the sidebar.
    @ViewBuilder func menuItems(_ topic: TopicFold) -> some View {
        Button { requestRename(topic) } label: { Label(L("Rename"), systemImage: "pencil") }
        Button(role: .destructive) { requestDelete(topic) } label: { Label(L("Delete Topic…"), systemImage: "trash") }
            .disabled(!session.canDeleteTopics)
    }
}

private final class TopicMenuItem: NSMenuItem, NSMenuItemValidation {
    private let run: () -> Void
    private let isAllowed: () -> Bool

    init(_ title: String, icon: String, isEnabled: @escaping () -> Bool = { true }, run: @escaping () -> Void) {
        self.run = run
        isAllowed = isEnabled
        super.init(title: title, action: #selector(choose), keyEquivalent: "")
        target = self
        image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
    }

    required init(coder: NSCoder) { fatalError() }

    /// Asked each time the menu opens.
    func validateMenuItem(_: NSMenuItem) -> Bool { isAllowed() }

    @objc private func choose() { run() }
}
