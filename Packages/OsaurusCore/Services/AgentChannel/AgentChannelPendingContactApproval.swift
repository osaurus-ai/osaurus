//
//  AgentChannelPendingContactApproval.swift
//  osaurus
//
//  Allow / Deny for a native channel's pending contact. Allowing writes the
//  real room and sender ids into that channel's own allowlists, the same
//  fields its Receiving step edits, so there is no second list to keep in
//  sync. n8n approvals stay in its sheet, which owns that configuration.
//

import Foundation

enum AgentChannelPendingContactApprovalError: LocalizedError, Equatable {
    case channelUnavailable
    case unsupportedKind(AgentChannelKind)

    var errorDescription: String? {
        switch self {
        case .channelUnavailable:
            return L("This channel is no longer set up.")
        case .unsupportedKind(let kind):
            return L("\(kind.displayName) approvals are handled in its own settings.")
        }
    }
}

enum AgentChannelPendingContactApproval {
    /// Adds the sender, and the room when it was refused too, to the
    /// channel's allowlists, then refreshes its listener and clears the
    /// request. `allowsSending` also lets agents post in that room, as
    /// quick setup does; the global Sending switch still applies.
    static func allow(_ contact: AgentChannelPendingContact, allowsSending: Bool = false) async throws {
        let room = contact.roomAllowed ? nil : contact.conversationId
        let writable = allowsSending ? contact.conversationId : nil
        let supervisor = AgentChannelTransportSupervisor.shared
        switch contact.kind {
        case .telegram:
            guard let service = ChannelAccountServices.telegram(contact.connectionId) else {
                throw AgentChannelPendingContactApprovalError.channelUnavailable
            }
            var configuration = service.configuration()
            configuration.readableChatIds = appending(room, to: configuration.readableChatIds)
            configuration.writableChatIds = appending(writable, to: configuration.writableChatIds)
            if allowsSending { configuration.writeEnabled = true }
            configuration.senderAllowlist = appending(contact.senderId, to: configuration.senderAllowlist)
            try service.saveConfiguration(configuration)
            await supervisor.refreshTelegramRuntime()
        case .slack:
            guard let service = ChannelAccountServices.slack(contact.connectionId) else {
                throw AgentChannelPendingContactApprovalError.channelUnavailable
            }
            var configuration = service.configuration()
            configuration.readableChannelIds = appending(room, to: configuration.readableChannelIds)
            configuration.writableChannelIds = appending(writable, to: configuration.writableChannelIds)
            if allowsSending { configuration.writeEnabled = true }
            configuration.senderAllowlist = appending(contact.senderId, to: configuration.senderAllowlist)
            try service.saveConfiguration(configuration)
            await supervisor.refreshSlackRuntime()
        case .discord:
            guard let service = ChannelAccountServices.discord(contact.connectionId) else {
                throw AgentChannelPendingContactApprovalError.channelUnavailable
            }
            var configuration = service.configuration()
            configuration.readableChannelIds = appending(room, to: configuration.readableChannelIds)
            configuration.writableChannelIds = appending(writable, to: configuration.writableChannelIds)
            if allowsSending { configuration.writeEnabled = true }
            configuration.senderAllowlist = appending(contact.senderId, to: configuration.senderAllowlist)
            try service.saveConfiguration(configuration)
            await supervisor.refreshDiscordRuntime()
        case .imessage:
            let service = IMessageConnectionService.shared
            var configuration = service.configuration()
            configuration.readableChatIds = appending(room, to: configuration.readableChatIds)
            configuration.writableChatIds = appending(writable, to: configuration.writableChatIds)
            if allowsSending { configuration.writeEnabled = true }
            configuration.senderAllowlist = appending(contact.senderId, to: configuration.senderAllowlist)
            try service.saveConfiguration(configuration)
            await supervisor.refreshIMessageRuntime()
        case .whatsapp:
            let service = WhatsAppConnectionService.shared
            var configuration = service.configuration()
            configuration.readableChatIds = appending(room, to: configuration.readableChatIds)
            configuration.writableChatIds = appending(writable, to: configuration.writableChatIds)
            if allowsSending { configuration.writeEnabled = true }
            configuration.senderAllowlist = appending(contact.senderId, to: configuration.senderAllowlist)
            try service.saveConfiguration(configuration)
            await supervisor.refreshWhatsAppRuntime()
        case .email:
            let service = EmailChannelService.shared
            var configuration = service.configuration()
            guard
                let index = configuration.accounts.firstIndex(where: {
                    $0.channelConnectionId == contact.connectionId
                })
            else { throw AgentChannelPendingContactApprovalError.channelUnavailable }
            configuration.accounts[index].senderAllowlist = appending(
                contact.senderId, to: configuration.accounts[index].senderAllowlist)
            if allowsSending { configuration.accounts[index].writeEnabled = true }
            try service.saveConfiguration(configuration)
            await supervisor.refreshEmailRuntime()
        case .n8n, .customHTTP:
            throw AgentChannelPendingContactApprovalError.unsupportedKind(contact.kind)
        }
        await AgentChannelPendingContactCenter.shared.resolve(contact)
    }

    /// Clears the request and stops asking about this sender for the rest
    /// of the session. Nothing is written to the allowlists.
    static func deny(_ contact: AgentChannelPendingContact) async {
        await AgentChannelPendingContactCenter.shared.deny(contact)
    }

    static func appending(_ id: String?, to list: [String]) -> [String] {
        guard let id = id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty, !list.contains(id) else {
            return list
        }
        return list + [id]
    }
}
