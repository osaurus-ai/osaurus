//
//  AgentChannelFirstContactNotifier.swift
//  osaurus
//
//  The pending-contact center is UI-free and session-scoped; the channel
//  sheets and the Connection Center only show its rows while Settings is
//  open. A first message usually arrives with Settings closed, so this small
//  app-level observer turns each *new* pending identity into one toast with
//  an "Open Channels" action. Repeats of the same identity do not re-toast;
//  the center only announces new keys.
//

import Foundation

@MainActor
final class AgentChannelFirstContactNotifier {
    static let shared = AgentChannelFirstContactNotifier()

    private var observer: NSObjectProtocol?
    private let connectionName: (String) -> String?

    init(connectionName: @escaping (String) -> String? = { id in
        AgentChannelConnectionManager.shared.connection(id: id)?.name
    }) {
        self.connectionName = connectionName
    }

    /// Starts listening. Idempotent.
    func install() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: .agentChannelPendingContactRecorded,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let contact = notification.object as? AgentChannelPendingContact else { return }
            MainActor.assumeIsolated {
                self?.show(contact)
            }
        }
    }

    func uninstall() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    /// The toast copy for one new identity, exposed for tests.
    func message(for contact: AgentChannelPendingContact) -> (title: String, body: String) {
        let channel =
            connectionName(contact.connectionId).flatMap { $0.isEmpty ? nil : $0 }
            ?? ChannelAccounts.displayName(connectionId: contact.connectionId)
            ?? contact.connectionId
        if contact.kind == .n8n {
            return (
                title: L("n8n workflow '\(contact.conversationId)' wants to use \(channel)"),
                body: L(
                    "Sender '\(contact.senderId)'. Nothing reached the agent yet. Allow or deny it under Channels → \(channel) → Prove it, then run the workflow again."
                )
            )
        }
        let who = contact.senderDisplay.flatMap { $0.isEmpty ? nil : $0 } ?? contact.senderId
        return (
            title: L("\(who) wants to talk on \(channel)"),
            body: L(
                "Their message was not answered. Allow or deny it under Channels → \(channel) → Receiving, then ask them to write again."
            )
        )
    }

    private func show(_ contact: AgentChannelPendingContact) {
        let text = message(for: contact)
        _ = ToastManager.shared.action(
            text.title,
            message: text.body,
            action: .openSettings(tab: "channels"),
            buttonTitle: L("Open Channels"),
            timeout: 12
        )
    }
}
