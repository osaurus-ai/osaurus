//
//  AgentChannelPendingApprovalList.swift
//  osaurus
//
//  "Waiting for approval" in a native channel's Receiving step: people and
//  chats whose first message was refused because nobody allowed them yet.
//  Allow writes their ids into the channel's own allowlists; the sheet adopts
//  the same ids into its draft through `onAllowed` so a later Save keeps them.
//

import SwiftUI

struct AgentChannelPendingApprovalList: View {
    @Environment(\.theme) private var theme

    let connectionId: String
    /// A readable name for a chat or room id, when the sheet knows one.
    var roomName: (String) -> String? = { _ in nil }
    /// Quick setup: Allow also lets agents reply in that chat.
    var allowsSending = false
    /// Shows a waiting line while nobody has written yet.
    var showsWaiting = false
    let onAllowed: (AgentChannelPendingContact) -> Void

    @State private var contacts: [AgentChannelPendingContact] = []
    @State private var busyId: String?
    @State private var errorText: String?

    var body: some View {
        Group {
            if contacts.isEmpty && showsWaiting {
                HStack(spacing: theme.space.s8) {
                    SettingsSpinner(size: .mini)
                    Text("Waiting for a message…", bundle: .module)
                        .font(SettingsFont.caption)
                        .foregroundColor(theme.text.secondary)
                }
            } else if !contacts.isEmpty {
                VStack(alignment: .leading, spacing: theme.space.s8) {
                    Text("Waiting for approval", bundle: .module)
                        .font(SettingsFont.compactLabel)
                        .foregroundColor(theme.text.secondary)
                    ForEach(contacts) { contact in
                        row(contact)
                    }
                    if let errorText {
                        Text(errorText)
                            .textStyle(.footnote)
                            .foregroundColor(theme.status.error.foreground)
                    }
                }
                .settingsLandingAnchor("agentChannels.pendingApprovals")
            }
        }
        .task(id: connectionId) { await reload() }
        .onReceive(
            NotificationCenter.default
                .publisher(for: .agentChannelPendingContactsChanged)
                .receive(on: DispatchQueue.main)
        ) { _ in
            Task { await reload() }
        }
    }

    private func row(_ contact: AgentChannelPendingContact) -> some View {
        HStack(alignment: .top, spacing: theme.space.s12) {
            Image(systemName: "person.badge.clock")
                .glyphSize(.label, weight: .semibold)
                .foregroundColor(theme.status.warning.foreground)
                .padding(.top, theme.space.s2)
            VStack(alignment: .leading, spacing: theme.space.s4) {
                Text(Self.title(for: contact))
                    .font(SettingsFont.compactLabel)
                    .foregroundColor(theme.text.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(Self.detail(for: contact, roomName: roomName(contact.conversationId)))
                    .textStyle(.footnote)
                    .foregroundColor(theme.text.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: theme.space.s8)
            HStack(spacing: theme.space.s8) {
                AgentChannelSheetActionButton(
                    title: L("Deny"),
                    busyTitle: L("Deny"),
                    isBusy: false,
                    action: { deny(contact) }
                )
                .disabled(busyId != nil)
                AgentChannelSheetActionButton(
                    title: L("Allow"),
                    busyTitle: L("Allowing…"),
                    isBusy: busyId == contact.id,
                    isPrimary: true,
                    action: { allow(contact) }
                )
                .disabled(busyId != nil)
            }
        }
        .padding(theme.space.s12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsChrome(.status(.warning))
    }

    static func who(_ contact: AgentChannelPendingContact) -> String {
        contact.senderDisplay.flatMap { $0.isEmpty ? nil : $0 } ?? contact.senderId
    }

    static func title(for contact: AgentChannelPendingContact) -> String {
        let who = who(contact)
        return contact.eventCount == 1
            ? L("\(who) sent a message")
            : L("\(who) sent \(contact.eventCount) messages")
    }

    static func detail(for contact: AgentChannelPendingContact, roomName: String?) -> String {
        let room = roomName.flatMap { $0.isEmpty ? nil : $0 } ?? contact.conversationId
        let id = L("ID \(contact.senderId)")
        return contact.roomAllowed
            ? L("In \(room). \(id). Allow lets this person reach the agent.")
            : L("In \(room), which isn't picked yet. \(id). Allow adds the chat and this person.")
    }

    private func reload() async {
        let rows = await AgentChannelPendingContactCenter.shared.pending(connectionId: connectionId)
        guard !Task.isCancelled else { return }
        contacts = rows
    }

    private func allow(_ contact: AgentChannelPendingContact) {
        busyId = contact.id
        errorText = nil
        Task {
            do {
                try await AgentChannelPendingContactApproval.allow(contact, allowsSending: allowsSending)
                onAllowed(contact)
            } catch {
                errorText = error.localizedDescription
            }
            busyId = nil
            await reload()
        }
    }

    private func deny(_ contact: AgentChannelPendingContact) {
        errorText = nil
        Task {
            await AgentChannelPendingContactApproval.deny(contact)
            await reload()
        }
    }
}

extension AgentChannelPendingContact {
    /// Adds the contact's ids to newline-separated draft fields, skipping
    /// ids that are already there.
    static func appendingLine(_ id: String?, to text: String) -> String {
        guard let id, !id.isEmpty else { return text }
        let lines = text.split(whereSeparator: { $0.isNewline || $0 == "," }).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard !lines.contains(id) else { return text }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? id : trimmed + "\n" + id
    }
}
