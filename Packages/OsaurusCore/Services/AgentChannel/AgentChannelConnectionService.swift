//
//  AgentChannelConnectionService.swift
//  osaurus
//
//  Standard action dispatcher for agent communication channels.
//

import Foundation

enum AgentChannelConnectionServiceError: LocalizedError, Equatable, Sendable {
    case connectionNotFound(String)
    case connectionDisabled(String)
    case globalWritesDisabled(generation: Int)
    case unsupportedKind(AgentChannelKind)
    case unsupportedAction(action: AgentChannelAction, connectionId: String)
    case customExecutionNotImplemented(String)

    var errorDescription: String? {
        switch self {
        case .connectionNotFound(let connectionId):
            return L("Agent channel connection `\(connectionId)` is not configured.")
        case .connectionDisabled(let connectionId):
            return L("Agent channel connection `\(connectionId)` is disabled.")
        case .globalWritesDisabled(let generation):
            return L("Global Agent Channel writes are disabled by the write kill switch (generation \(generation)).")
        case .unsupportedKind(let kind):
            return L("Agent channel kind `\(kind.rawValue)` is not executable yet.")
        case .unsupportedAction(let action, let connectionId):
            return L("Agent channel connection `\(connectionId)` does not support `\(action.rawValue)`.")
        case .customExecutionNotImplemented(let connectionId):
            return L("Custom JSON channel `\(connectionId)` is configured, but custom HTTP execution is not enabled yet.")
        }
    }
}

final class AgentChannelConnectionService: @unchecked Sendable {
    static let shared = AgentChannelConnectionService(
        discordService: .shared,
        slackService: .shared,
        telegramService: .shared,
        imessageService: .shared,
        whatsappService: .shared
    )

    private static let discordConnectionId = AgentChannelConnection.nativeDiscordConnectionId
    private static let slackConnectionId = AgentChannelConnection.nativeSlackConnectionId
    private static let telegramConnectionId = AgentChannelConnection.nativeTelegramConnectionId
    private static let imessageConnectionId = AgentChannelConnection.nativeIMessageConnectionId
    private static let whatsappConnectionId = AgentChannelConnection.nativeWhatsAppConnectionId
    private static let emailConnectionId = AgentChannelConnection.nativeEmailConnectionId
    private let discordService: DiscordConnectionService
    private let slackService: SlackConnectionService
    private let telegramService: TelegramConnectionService
    private let imessageService: IMessageConnectionService
    private let whatsappService: WhatsAppConnectionService
    private let emailService: EmailChannelService
    private let customJSONRunner: any AgentChannelCustomJSONRunning
    private let writeKillSwitch: ChannelWriteKillSwitch

    init(
        discordService: DiscordConnectionService,
        slackService: SlackConnectionService = .shared,
        telegramService: TelegramConnectionService = .shared,
        imessageService: IMessageConnectionService = .shared,
        whatsappService: WhatsAppConnectionService = .shared,
        emailService: EmailChannelService = .shared,
        customJSONRunner: any AgentChannelCustomJSONRunning = AgentChannelCustomJSONRunner(),
        writeKillSwitch: ChannelWriteKillSwitch = .shared
    ) {
        self.discordService = discordService
        self.slackService = slackService
        self.telegramService = telegramService
        self.imessageService = imessageService
        self.whatsappService = whatsappService
        self.emailService = emailService
        self.customJSONRunner = customJSONRunner
        self.writeKillSwitch = writeKillSwitch
    }

    /// One row per channel account (every bot, workspace and mail account),
    /// then the custom connections.
    func listConnections() -> [[String: Any]] {
        var rows: [[String: Any]] = []
        for kind in [AgentChannelKind.discord, .slack, .telegram] {
            for account in ChannelAccounts.accounts(kind: kind) {
                switch kind {
                case .discord: rows.append(discordConnectionDictionary(discordService(account.connectionId)))
                case .slack: rows.append(slackConnectionDictionary(slackService(account.connectionId)))
                default: rows.append(telegramConnectionDictionary(telegramService(account.connectionId)))
                }
            }
        }
        rows.append(imessageConnectionDictionary())
        rows.append(whatsappConnectionDictionary())
        let email = emailService.configuration()
        let emailIds = email.accounts.isEmpty ? [Self.emailConnectionId] : email.accounts.map(\.channelConnectionId)
        for id in emailIds { rows.append(emailConnectionDictionary(id)) }
        let customRows = AgentChannelConfigurationStore.load().connections
            .filter { !ChannelAccounts.isReserved($0.id) }
            .map(connectionDictionary)
        rows.append(contentsOf: customRows)
        return rows
    }

    func diagnostics(connectionId: String?) async -> [String: Any] {
        do {
            let connection = try resolveConnection(connectionId)
            switch connection.kind {
            case .discord:
                let diagnostics = await discord(connection).diagnostics()
                var payload = diagnostics.dictionary
                payload["connection_id"] = connection.id
                payload["kind"] = connection.kind.rawValue
                payload["standard_actions"] = connection.supportedActions.map(\.rawValue)
                payload["action_policies"] = actionPolicies(for: connection).map(\.dictionary)
                payload["relay_receive_policy"] = relayReceivePolicy(for: connection).dictionary
                payload["message_store"] = discord(connection).messageStoreDiagnostics()
                payload["transport_health"] = await AgentChannelTransportHealthCenter.shared
                    .allStates(connectionId: connection.id)
                    .map(\.dictionary)
                // A token alone is not receive capability: polling only runs
                // once readable channels and authorized senders exist too.
                payload["receive_transport"] = [
                    "status": diagnostics.receiveReady ? "configured" : "not_configured",
                    "transport_id": DiscordPollingTransportRuntime.transportId,
                    "summary": "Discord receive polling starts when a bot token, readable channels, and authorized sender IDs are configured.",
                ]
                return payload
            case .slack:
                var payload = await slack(connection).diagnostics().dictionary
                payload["connection_id"] = connection.id
                payload["kind"] = connection.kind.rawValue
                payload["standard_actions"] = connection.supportedActions.map(\.rawValue)
                payload["action_policies"] = actionPolicies(for: connection).map(\.dictionary)
                payload["relay_receive_policy"] = relayReceivePolicy(for: connection).dictionary
                payload["message_store"] = slack(connection).messageStoreDiagnostics()
                payload["transport_health"] = await AgentChannelTransportHealthCenter.shared
                    .allStates(connectionId: connection.id)
                    .map(\.dictionary)
                payload["receive_transport"] = [
                    "status": slack(connection).hasAppToken() ? "configured" : "not_configured",
                    "transport_id": SlackSocketModeTransportRuntime.transportId,
                    "summary": "Slack Socket Mode receive starts when an app token, readable channels, and authorized sender IDs are configured.",
                    "app_token_saved": slack(connection).hasAppToken(),
                ]
                return payload
            case .telegram:
                var payload = await telegram(connection).diagnostics().dictionary
                payload["connection_id"] = connection.id
                payload["kind"] = connection.kind.rawValue
                payload["standard_actions"] = connection.supportedActions.map(\.rawValue)
                payload["action_policies"] = actionPolicies(for: connection).map(\.dictionary)
                payload["relay_receive_policy"] = relayReceivePolicy(for: connection).dictionary
                payload["message_store"] = telegram(connection).messageStoreDiagnostics()
                payload["transport_health"] = await AgentChannelTransportHealthCenter.shared
                    .allStates(connectionId: connection.id)
                    .map(\.dictionary)
                return payload
            case .imessage:
                let diagnostics = await imessageService.diagnostics()
                var payload = diagnostics.dictionary
                payload["connection_id"] = connection.id
                payload["kind"] = connection.kind.rawValue
                payload["standard_actions"] = connection.supportedActions.map(\.rawValue)
                payload["action_policies"] = actionPolicies(for: connection).map(\.dictionary)
                payload["relay_receive_policy"] = relayReceivePolicy(for: connection).dictionary
                payload["message_store"] = imessageService.messageStoreDiagnostics()
                payload["transport_health"] = await AgentChannelTransportHealthCenter.shared
                    .allStates(connectionId: connection.id)
                    .map(\.dictionary)
                payload["receive_transport"] = [
                    "status": diagnostics.receiveReady ? "configured" : "not_configured",
                    "transport_id": IMessageWatchTransportRuntime.transportId,
                    "summary": "The iMessage receive stream starts when the imsg helper is verified, Full Disk Access is granted, and readable chats plus authorized senders are configured.",
                ]
                return payload
            case .whatsapp:
                let diagnostics = await whatsappService.diagnostics()
                var payload = diagnostics.dictionary
                payload["connection_id"] = connection.id
                payload["kind"] = connection.kind.rawValue
                payload["standard_actions"] = connection.supportedActions.map(\.rawValue)
                payload["action_policies"] = actionPolicies(for: connection).map(\.dictionary)
                payload["relay_receive_policy"] = relayReceivePolicy(for: connection).dictionary
                payload["message_store"] = whatsappService.messageStoreDiagnostics()
                payload["transport_health"] = await AgentChannelTransportHealthCenter.shared
                    .allStates(connectionId: connection.id)
                    .map(\.dictionary)
                payload["receive_transport"] = [
                    "status": diagnostics.receiveReady ? "configured" : "not_configured",
                    "transport_id": WhatsAppWatchTransportRuntime.transportId,
                    "summary": "The WhatsApp receive stream starts when the osaurus-wa helper is verified, an account is linked via QR, and readable chats plus authorized senders are configured.",
                ]
                return payload
            case .email:
                let diagnostics = await emailService.diagnostics(channelConnectionId: connection.id)
                var payload = diagnostics.dictionary
                payload["connection_id"] = connection.id
                payload["kind"] = connection.kind.rawValue
                payload["standard_actions"] = connection.supportedActions.map(\.rawValue)
                payload["action_policies"] = actionPolicies(for: connection).map(\.dictionary)
                payload["relay_receive_policy"] = relayReceivePolicy(for: connection).dictionary
                payload["message_store"] = emailService.messageStoreDiagnostics()
                payload["transport_health"] = await AgentChannelTransportHealthCenter.shared
                    .allStates(connectionId: connection.id)
                    .map(\.dictionary)
                payload["receive_transport"] = [
                    "status": diagnostics.receiveReady ? "configured" : "not_configured",
                    "transport_id": EmailChannelTransportRuntime.transportId,
                    "summary": "Watched mailboxes are checked when Receive Mail is on, at least one account is watched, and allowed senders are configured.",
                ]
                return payload
            case .customHTTP:
                var payload = await customJSONRunner.diagnostics(connection: connection)
                payload["standard_actions"] = connection.supportedActions.map(\.rawValue)
                payload["custom_actions"] = connection.customHTTP?.actions.keys.sorted() ?? []
                payload["action_policies"] = actionPolicies(for: connection).map(\.dictionary)
                payload["relay_receive_policy"] = relayReceivePolicy(for: connection).dictionary
                return payload
            case .n8n:
                // Outbound (optional push) rides the custom JSON runner; the
                // inbound webhook ingress owns receive health.
                var payload: [String: Any]
                if connection.customHTTP != nil {
                    payload = await customJSONRunner.diagnostics(connection: connection)
                } else {
                    payload = [
                        "connection_id": connection.id,
                        "kind": connection.kind.rawValue,
                        "status": connection.enabled ? "configured" : "disabled",
                        "outbound": "not_configured",
                    ]
                }
                payload["standard_actions"] = connection.supportedActions.map(\.rawValue)
                payload["action_policies"] = actionPolicies(for: connection).map(\.dictionary)
                payload["relay_receive_policy"] = relayReceivePolicy(for: connection).dictionary
                payload["inbound_ingress"] = await AgentChannelWebhookIngress.shared
                    .healthSnapshot(connectionId: connection.id)
                    .dictionary
                payload["receive_transport"] = [
                    "status": EventManager.channelListeners(kind: connection.kind, connectionId: connection.id)
                        .isEmpty ? "not_configured" : "configured",
                    "transport_id": AgentChannelWebhookIngress.transportId,
                    "summary":
                        "n8n posts verified envelopes to /channels/n8n/\(connection.id)/inbound and polls /channels/n8n/\(connection.id)/tasks/{task_id} for replies.",
                ]
                return payload
            }
        } catch {
            return [
                "status": "unavailable",
                "failure": error.localizedDescription,
            ]
        }
    }

    func listSpaces(connectionId: String?) async throws -> [[String: Any]] {
        let connection = try requireAction(.listSpaces, connectionId: connectionId)
        switch connection.kind {
        case .discord:
            return try await discord(connection).listServers().map { row in
                [
                    "id": row["id"] ?? "",
                    "name": row["name"] ?? "",
                    "kind": "server",
                    "connection_id": connection.id,
                    "raw": row,
                ]
            }
        case .slack:
            return try await slack(connection).listWorkspaces().map { row in
                [
                    "id": row["id"] ?? "",
                    "name": row["name"] ?? "",
                    "kind": "workspace",
                    "connection_id": connection.id,
                    "raw": row,
                ]
            }
        case .telegram:
            return telegram(connection).listSpaces().map { row in
                [
                    "id": row["id"] ?? "",
                    "name": row["name"] ?? "",
                    "kind": row["kind"] ?? "messaging_network",
                    "connection_id": connection.id,
                    "raw": row,
                ]
            }
        case .imessage:
            return imessageService.listSpaces().map { row in
                [
                    "id": row["id"] ?? "",
                    "name": row["name"] ?? "",
                    "kind": row["kind"] ?? "messaging_network",
                    "connection_id": connection.id,
                    "raw": row,
                ]
            }
        case .whatsapp:
            return whatsappService.listSpaces().map { row in
                [
                    "id": row["id"] ?? "",
                    "name": row["name"] ?? "",
                    "kind": row["kind"] ?? "messaging_network",
                    "connection_id": connection.id,
                    "raw": row,
                ]
            }
        case .email:
            return await emailService.listSpaces(channelConnectionId: connection.id).map { row in
                var out = row
                out["connection_id"] = connection.id
                return out
            }
        case .customHTTP, .n8n:
            return try await customJSONRunner.listSpaces(connection: connection)
        }
    }

    func listRooms(connectionId: String?, spaceId: String) async throws -> [[String: Any]] {
        let connection = try requireAction(.listRooms, connectionId: connectionId)
        switch connection.kind {
        case .discord:
            return try await discord(connection).listChannels(guildId: spaceId).map { row in
                [
                    "id": row["id"] ?? "",
                    "name": row["name"] ?? "",
                    "kind": "room",
                    "space_id": spaceId,
                    "connection_id": connection.id,
                    "read_allowed": row["read_allowed"] ?? false,
                    "write_allowed": row["write_allowed"] ?? false,
                    "raw": row,
                ]
            }
        case .slack:
            return try await slack(connection).listChannels(teamId: spaceId).map { row in
                [
                    "id": row["id"] ?? "",
                    "name": row["name"] ?? "",
                    // Slack's real conversation type (channel / private_channel /
                    // im / mpim) so pickers and rows can label DMs as DMs.
                    "kind": row["type"] ?? "room",
                    "space_id": spaceId,
                    "connection_id": connection.id,
                    "read_allowed": row["read_allowed"] ?? false,
                    "write_allowed": row["write_allowed"] ?? false,
                    "raw": row,
                ]
            }
        case .telegram:
            return try await telegram(connection).listChats().map { row in
                [
                    "id": row["id"] ?? "",
                    "name": row["name"] ?? "",
                    // Telegram's chat type (private / group / supergroup /
                    // channel) when known, else the generic kind.
                    "kind": row["type"] ?? row["kind"] ?? "chat",
                    "space_id": spaceId,
                    "connection_id": connection.id,
                    "read_allowed": row["read_allowed"] ?? false,
                    "write_allowed": row["write_allowed"] ?? false,
                    "raw": row,
                ]
            }
        case .imessage:
            return try await imessageService.listChats().map { row in
                [
                    "id": row["id"] ?? "",
                    "name": row["name"] ?? "",
                    "kind": row["kind"] ?? "chat",
                    "space_id": spaceId,
                    "connection_id": connection.id,
                    "read_allowed": row["read_allowed"] ?? false,
                    "write_allowed": row["write_allowed"] ?? false,
                    "raw": row,
                ]
            }
        case .whatsapp:
            return try await whatsappService.listChats().map { row in
                [
                    "id": row["id"] ?? "",
                    "name": row["name"] ?? "",
                    "kind": row["kind"] ?? "chat",
                    "space_id": spaceId,
                    "connection_id": connection.id,
                    "read_allowed": row["read_allowed"] ?? false,
                    "write_allowed": row["write_allowed"] ?? false,
                    "raw": row,
                ]
            }
        case .email:
            return await emailService.listRooms(spaceId: spaceId, channelConnectionId: connection.id).map { row in
                var out = row
                out["space_id"] = spaceId
                out["connection_id"] = connection.id
                return out
            }
        case .customHTTP, .n8n:
            return try await customJSONRunner.listRooms(connection: connection, spaceId: spaceId)
        }
    }

    func readMessages(connectionId: String?, roomId: String, limit: Int?) async throws -> [String: Any] {
        let connection = try requireAction(.readMessages, connectionId: connectionId)
        switch connection.kind {
        case .discord:
            var payload = try await discord(connection).readChannel(channelId: roomId, limit: limit)
            payload["connection_id"] = connection.id
            payload["room_id"] = roomId
            payload["standard_kind"] = "channel_messages"
            return payload
        case .slack:
            var payload = try await slack(connection).readChannel(channelId: roomId, limit: limit)
            payload["connection_id"] = connection.id
            payload["room_id"] = roomId
            payload["standard_kind"] = "channel_messages"
            return payload
        case .telegram:
            var payload = try telegram(connection).readChat(TelegramReadRequest(chatId: roomId, limit: limit))
            payload["connection_id"] = connection.id
            payload["room_id"] = roomId
            payload["standard_kind"] = "chat_messages"
            return payload
        case .imessage:
            var payload = try imessageService.readChat(chatId: roomId, limit: limit)
            payload["connection_id"] = connection.id
            payload["room_id"] = roomId
            payload["standard_kind"] = "chat_messages"
            return payload
        case .whatsapp:
            var payload = try whatsappService.readChat(chatId: roomId, limit: limit)
            payload["connection_id"] = connection.id
            payload["room_id"] = roomId
            payload["standard_kind"] = "chat_messages"
            return payload
        case .email:
            var payload = try emailService.readMailbox(roomId: roomId, limit: limit, channelConnectionId: connection.id)
            payload["connection_id"] = connection.id
            payload["standard_kind"] = "mailbox_messages"
            return payload
        case .customHTTP, .n8n:
            return try await customJSONRunner.readMessages(connection: connection, roomId: roomId, limit: limit)
        }
    }

    func readThread(connectionId: String?, threadId: String, limit: Int?) async throws -> [String: Any] {
        let connection = try requireAction(.readThread, connectionId: connectionId)
        switch connection.kind {
        case .discord:
            var payload = try await discord(connection).readThread(threadId: threadId, limit: limit)
            payload["connection_id"] = connection.id
            payload["thread_id"] = threadId
            payload["standard_kind"] = "thread_messages"
            return payload
        case .slack:
            var payload = try await slack(connection).readThread(threadId: threadId, limit: limit)
            payload["connection_id"] = connection.id
            payload["standard_kind"] = "thread_messages"
            return payload
        case .email:
            var payload = try emailService.readThread(threadId: threadId, limit: limit, channelConnectionId: connection.id)
            payload["connection_id"] = connection.id
            payload["standard_kind"] = "thread_messages"
            return payload
        case .customHTTP, .n8n:
            return try await customJSONRunner.readThread(connection: connection, threadId: threadId, limit: limit)
        case .telegram, .imessage, .whatsapp:
            throw AgentChannelConnectionServiceError.unsupportedKind(connection.kind)
        }
    }

    func searchMessages(
        connectionId: String?,
        query: String,
        roomIds: [String]?,
        limitPerRoom: Int?,
        maxMatches: Int?
    ) async throws -> [String: Any] {
        let connection = try requireAction(.searchMessages, connectionId: connectionId)
        switch connection.kind {
        case .discord:
            var payload = try await discord(connection).findRecentMessages(
                query: query,
                channelIds: roomIds,
                limitPerChannel: limitPerRoom,
                maxMatches: maxMatches
            )
            payload["connection_id"] = connection.id
            payload["room_ids"] = roomIds ?? []
            payload["standard_kind"] = "message_search"
            return payload
        case .slack:
            var payload = try await slack(connection).findRecentMessages(
                query: query,
                channelIds: roomIds,
                limitPerChannel: limitPerRoom,
                maxMatches: maxMatches
            )
            payload["connection_id"] = connection.id
            payload["room_ids"] = roomIds ?? []
            payload["standard_kind"] = "message_search"
            return payload
        case .telegram:
            var payload = try telegram(connection).searchMessages(
                query: query,
                chatIds: roomIds,
                limitPerChat: limitPerRoom,
                maxMatches: maxMatches
            )
            payload["connection_id"] = connection.id
            payload["room_ids"] = roomIds ?? []
            payload["standard_kind"] = "message_search"
            return payload
        case .imessage:
            var payload = try imessageService.searchMessages(
                query: query,
                chatIds: roomIds,
                limitPerChat: limitPerRoom,
                maxMatches: maxMatches
            )
            payload["connection_id"] = connection.id
            payload["room_ids"] = roomIds ?? []
            payload["standard_kind"] = "message_search"
            return payload
        case .whatsapp:
            var payload = try whatsappService.searchMessages(
                query: query,
                chatIds: roomIds,
                limitPerChat: limitPerRoom,
                maxMatches: maxMatches
            )
            payload["connection_id"] = connection.id
            payload["room_ids"] = roomIds ?? []
            payload["standard_kind"] = "message_search"
            return payload
        case .email:
            var payload = try emailService.searchMessages(
                query: query, roomIds: roomIds, limitPerRoom: limitPerRoom, maxMatches: maxMatches,
                channelConnectionId: connection.id)
            payload["connection_id"] = connection.id
            payload["room_ids"] = roomIds ?? []
            payload["standard_kind"] = "message_search"
            return payload
        case .customHTTP, .n8n:
            return try await customJSONRunner.searchMessages(
                connection: connection,
                query: query,
                roomIds: roomIds,
                limitPerRoom: limitPerRoom,
                maxMatches: maxMatches
            )
        }
    }

    func draftMessage(connectionId: String?, roomId: String, content: String) throws -> [String: Any] {
        let connection = try requireAction(.draftMessage, connectionId: connectionId)
        switch connection.kind {
        case .discord:
            var payload = try discord(connection).draftMessage(channelId: roomId, content: content)
            payload["connection_id"] = connection.id
            payload["room_id"] = roomId
            payload["standard_kind"] = "message_draft"
            return payload
        case .slack:
            var payload = try slack(connection).draftMessage(channelId: roomId, content: content)
            payload["connection_id"] = connection.id
            payload["room_id"] = roomId
            payload["standard_kind"] = "message_draft"
            return payload
        case .telegram:
            var payload = try telegram(connection).draftMessage(chatId: roomId, content: content)
            payload["connection_id"] = connection.id
            payload["room_id"] = roomId
            payload["standard_kind"] = "message_draft"
            return payload
        case .imessage:
            var payload = try imessageService.draftMessage(chatId: roomId, content: content)
            payload["connection_id"] = connection.id
            payload["room_id"] = roomId
            payload["standard_kind"] = "message_draft"
            return payload
        case .whatsapp:
            var payload = try whatsappService.draftMessage(chatId: roomId, content: content)
            payload["connection_id"] = connection.id
            payload["room_id"] = roomId
            payload["standard_kind"] = "message_draft"
            return payload
        case .customHTTP, .n8n:
            return try customJSONRunner.draftMessage(connection: connection, roomId: roomId, content: content)
        case .email:
            throw AgentChannelConnectionServiceError.unsupportedKind(connection.kind)
        }
    }

    /// `telegramReplyToMessageId` threads a Telegram send under that
    /// message; other platforms ignore it.
    func sendMessage(
        connectionId: String?,
        roomId: String,
        content: String,
        confirmSend: Bool,
        telegramReplyToMessageId: Int? = nil
    ) async throws -> [String: Any] {
        let connection = try requireAction(.sendMessage, connectionId: connectionId)
        try requireGlobalWritesEnabled()
        switch connection.kind {
        case .discord:
            var payload = try await discord(connection).sendMessage(
                channelId: roomId,
                content: content,
                confirmSend: confirmSend
            )
            payload["connection_id"] = connection.id
            payload["room_id"] = roomId
            payload["standard_kind"] = "message_sent"
            return payload
        case .slack:
            var payload = try await slack(connection).sendMessage(
                channelId: roomId,
                content: content,
                confirmSend: confirmSend
            )
            payload["connection_id"] = connection.id
            payload["room_id"] = roomId
            payload["standard_kind"] = "message_sent"
            return payload
        case .telegram:
            var payload = try await telegram(connection).sendMessage(
                TelegramWriteRequest(
                    chatId: roomId,
                    text: content,
                    replyToMessageId: telegramReplyToMessageId,
                    confirmSend: confirmSend
                )
            )
            payload["connection_id"] = connection.id
            payload["room_id"] = roomId
            payload["standard_kind"] = "message_sent"
            return payload
        case .imessage:
            var payload = try await imessageService.sendMessage(
                chatId: roomId,
                content: content,
                confirmSend: confirmSend
            )
            payload["connection_id"] = connection.id
            payload["room_id"] = roomId
            payload["standard_kind"] = "message_sent"
            return payload
        case .whatsapp:
            var payload = try await whatsappService.sendMessage(
                chatId: roomId,
                content: content,
                confirmSend: confirmSend
            )
            payload["connection_id"] = connection.id
            payload["room_id"] = roomId
            payload["standard_kind"] = "message_sent"
            return payload
        case .customHTTP, .n8n:
            return try await customJSONRunner.sendMessage(
                connection: connection,
                roomId: roomId,
                content: content,
                confirmSend: confirmSend
            )
        case .email:
            throw AgentChannelConnectionServiceError.unsupportedKind(connection.kind)
        }
    }

    func replyThread(
        connectionId: String?,
        threadId: String,
        content: String,
        confirmSend: Bool
    ) async throws -> [String: Any] {
        let connection = try requireAction(.replyThread, connectionId: connectionId)
        try requireGlobalWritesEnabled()
        switch connection.kind {
        case .discord:
            var payload = try await discord(connection).replyToThread(
                threadId: threadId,
                content: content,
                confirmSend: confirmSend
            )
            payload["connection_id"] = connection.id
            payload["standard_kind"] = "thread_reply_sent"
            return payload
        case .slack:
            var payload = try await slack(connection).replyToThread(
                threadId: threadId,
                content: content,
                confirmSend: confirmSend
            )
            payload["connection_id"] = connection.id
            payload["standard_kind"] = "thread_reply_sent"
            return payload
        case .whatsapp:
            // WhatsApp "threads" are quoted replies; the thread id is
            // `<chat_id>:<message_id>` of the message being quoted (each
            // stored message row advertises its own as `reply_thread_id`).
            var payload = try await whatsappService.replyToThread(
                threadId: threadId,
                content: content,
                confirmSend: confirmSend
            )
            payload["connection_id"] = connection.id
            payload["standard_kind"] = "thread_reply_sent"
            return payload
        case .email:
            var payload = try await emailService.replyToThread(
                threadId: threadId,
                content: content,
                confirmSend: confirmSend,
                channelConnectionId: connection.id
            )
            payload["connection_id"] = connection.id
            payload["standard_kind"] = "thread_reply_sent"
            return payload
        case .customHTTP, .n8n:
            return try await customJSONRunner.replyThread(
                connection: connection,
                threadId: threadId,
                content: content,
                confirmSend: confirmSend
            )
        case .telegram, .imessage:
            throw AgentChannelConnectionServiceError.unsupportedKind(connection.kind)
        }
    }

    func editMessage(
        connectionId: String?,
        roomId: String,
        messageId: String,
        content: String,
        confirmSend: Bool
    ) async throws -> [String: Any] {
        let connection = try requireAction(.editMessage, connectionId: connectionId)
        try requireGlobalWritesEnabled()
        var payload: [String: Any]
        switch connection.kind {
        case .discord:
            payload = try await discord(connection).editMessage(
                channelId: roomId,
                messageId: messageId,
                content: content,
                confirmSend: confirmSend
            )
        case .slack:
            payload = try await slack(connection).editMessage(
                channelId: roomId,
                messageId: messageId,
                content: content,
                confirmSend: confirmSend
            )
        case .telegram:
            payload = try await telegram(connection).editMessage(
                chatId: roomId,
                messageId: messageId,
                content: content,
                confirmSend: confirmSend
            )
        case .imessage:
            // Advanced private-API action: gated inside the service on the
            // per-action enablement AND a live bridge capability probe.
            payload = try await imessageService.editMessage(
                chatId: roomId,
                messageId: messageId,
                content: content,
                confirmSend: confirmSend
            )
        case .whatsapp:
            payload = try await whatsappService.editMessage(
                chatId: roomId,
                messageId: messageId,
                content: content,
                confirmSend: confirmSend
            )
        case .customHTTP, .n8n:
            payload = try await customJSONRunner.editMessage(
                connection: connection,
                roomId: roomId,
                messageId: messageId,
                content: content,
                confirmSend: confirmSend
            )
        case .email:
            throw AgentChannelConnectionServiceError.unsupportedKind(connection.kind)
        }
        payload["connection_id"] = connection.id
        payload["room_id"] = roomId
        payload["standard_kind"] = "message_edited"
        return payload
    }

    func deleteMessage(
        connectionId: String?,
        roomId: String,
        messageId: String,
        confirmSend: Bool
    ) async throws -> [String: Any] {
        let connection = try requireAction(.deleteMessage, connectionId: connectionId)
        try requireGlobalWritesEnabled()
        var payload: [String: Any]
        switch connection.kind {
        case .discord:
            payload = try await discord(connection).deleteMessage(
                channelId: roomId,
                messageId: messageId,
                confirmSend: confirmSend
            )
        case .slack:
            payload = try await slack(connection).deleteMessage(
                channelId: roomId,
                messageId: messageId,
                confirmSend: confirmSend
            )
        case .telegram:
            payload = try await telegram(connection).deleteMessage(
                chatId: roomId,
                messageId: messageId,
                confirmSend: confirmSend
            )
        case .imessage:
            // iMessage "delete" is unsend — an advanced private-API action.
            payload = try await imessageService.unsendMessage(
                chatId: roomId,
                messageId: messageId,
                confirmSend: confirmSend
            )
        case .whatsapp:
            // WhatsApp "delete" is revoke — "delete for everyone".
            payload = try await whatsappService.deleteMessage(
                chatId: roomId,
                messageId: messageId,
                confirmSend: confirmSend
            )
        case .customHTTP, .n8n:
            payload = try await customJSONRunner.deleteMessage(
                connection: connection,
                roomId: roomId,
                messageId: messageId,
                confirmSend: confirmSend
            )
        case .email:
            throw AgentChannelConnectionServiceError.unsupportedKind(connection.kind)
        }
        payload["connection_id"] = connection.id
        payload["room_id"] = roomId
        payload["standard_kind"] = "message_deleted"
        return payload
    }

    func setReaction(
        connectionId: String?,
        roomId: String,
        messageId: String,
        reaction: String,
        adding: Bool,
        confirmSend: Bool
    ) async throws -> [String: Any] {
        let action: AgentChannelAction = adding ? .addReaction : .removeReaction
        let connection = try requireAction(action, connectionId: connectionId)
        try requireGlobalWritesEnabled()
        var payload: [String: Any]
        switch connection.kind {
        case .discord:
            payload = try await discord(connection).setReaction(
                channelId: roomId,
                messageId: messageId,
                reaction: reaction,
                adding: adding,
                confirmSend: confirmSend
            )
        case .slack:
            payload = try await slack(connection).setReaction(
                channelId: roomId,
                messageId: messageId,
                reaction: reaction,
                adding: adding,
                confirmSend: confirmSend
            )
        case .telegram:
            payload = try await telegram(connection).setReaction(
                chatId: roomId,
                messageId: messageId,
                reaction: reaction,
                adding: adding,
                confirmSend: confirmSend
            )
        case .imessage:
            // iMessage reactions are tapbacks — an advanced private-API action.
            payload = try await imessageService.setTapback(
                chatId: roomId,
                messageId: messageId,
                reaction: reaction,
                adding: adding,
                confirmSend: confirmSend
            )
        case .whatsapp:
            payload = try await whatsappService.setReaction(
                chatId: roomId,
                messageId: messageId,
                reaction: reaction,
                adding: adding,
                confirmSend: confirmSend
            )
        case .customHTTP, .n8n:
            payload = try await customJSONRunner.setReaction(
                connection: connection,
                roomId: roomId,
                messageId: messageId,
                reaction: reaction,
                adding: adding,
                confirmSend: confirmSend
            )
        case .email:
            throw AgentChannelConnectionServiceError.unsupportedKind(connection.kind)
        }
        payload["connection_id"] = connection.id
        payload["room_id"] = roomId
        payload["standard_kind"] = adding ? "reaction_added" : "reaction_removed"
        return payload
    }

    func sendTyping(
        connectionId: String?,
        roomId: String,
        confirmSend: Bool
    ) async throws -> [String: Any] {
        let connection = try requireAction(.sendTyping, connectionId: connectionId)
        try requireGlobalWritesEnabled()
        var payload: [String: Any]
        switch connection.kind {
        case .discord:
            payload = try await discord(connection).sendTyping(
                channelId: roomId,
                confirmSend: confirmSend
            )
        case .telegram:
            payload = try await telegram(connection).sendTyping(
                chatId: roomId,
                confirmSend: confirmSend
            )
        case .imessage:
            payload = try await imessageService.sendTyping(
                chatId: roomId,
                confirmSend: confirmSend
            )
        case .whatsapp:
            payload = try await whatsappService.sendTyping(
                chatId: roomId,
                confirmSend: confirmSend
            )
        case .customHTTP, .n8n:
            payload = try await customJSONRunner.sendTyping(
                connection: connection,
                roomId: roomId,
                confirmSend: confirmSend
            )
        case .slack, .email:
            throw AgentChannelConnectionServiceError.unsupportedKind(connection.kind)
        }
        payload["connection_id"] = connection.id
        payload["room_id"] = roomId
        payload["standard_kind"] = "typing_sent"
        return payload
    }

    // MARK: - iMessage-only advanced actions (private API)
    //
    // These have no provider-neutral standard action; they exist only for the
    // native iMessage connection. Routing them through this dispatcher keeps
    // the global write kill switch and connection resolution in one place;
    // per-action enablement, confirmation, allowlists, and the live bridge
    // capability probe are enforced inside IMessageConnectionService.

    func imessageSendAttachment(
        connectionId: String?,
        roomId: String,
        path: String,
        confirmSend: Bool
    ) async throws -> [String: Any] {
        let connection = try requireIMessageConnection(connectionId)
        try requireGlobalWritesEnabled()
        var payload = try await imessageService.sendAttachment(
            chatId: roomId,
            path: path,
            confirmSend: confirmSend
        )
        payload["connection_id"] = connection.id
        payload["room_id"] = roomId
        return payload
    }

    func imessageSendEffect(
        connectionId: String?,
        roomId: String,
        content: String,
        effect: String,
        confirmSend: Bool
    ) async throws -> [String: Any] {
        let connection = try requireIMessageConnection(connectionId)
        try requireGlobalWritesEnabled()
        var payload = try await imessageService.sendEffect(
            chatId: roomId,
            content: content,
            effect: effect,
            confirmSend: confirmSend
        )
        payload["connection_id"] = connection.id
        payload["room_id"] = roomId
        return payload
    }

    func imessageCreatePoll(
        connectionId: String?,
        roomId: String,
        question: String,
        options: [String],
        confirmSend: Bool
    ) async throws -> [String: Any] {
        let connection = try requireIMessageConnection(connectionId)
        try requireGlobalWritesEnabled()
        var payload = try await imessageService.createPoll(
            chatId: roomId,
            question: question,
            options: options,
            confirmSend: confirmSend
        )
        payload["connection_id"] = connection.id
        payload["room_id"] = roomId
        return payload
    }

    func imessageManageGroup(
        connectionId: String?,
        roomId: String,
        operation: IMessageConnectionService.GroupOperation,
        value: String,
        confirmSend: Bool
    ) async throws -> [String: Any] {
        let connection = try requireIMessageConnection(connectionId)
        try requireGlobalWritesEnabled()
        var payload = try await imessageService.manageGroup(
            chatId: roomId,
            operation: operation,
            value: value,
            confirmSend: confirmSend
        )
        payload["connection_id"] = connection.id
        payload["room_id"] = roomId
        return payload
    }

    /// Resolve the connection and require it to be the native iMessage one.
    /// A nil/empty connection id defaults to iMessage here (unlike standard
    /// actions, which default to Discord) because these tools are
    /// iMessage-specific by name.
    private func requireIMessageConnection(_ connectionId: String?) throws -> AgentChannelConnection {
        let normalized = Self.normalizedId(connectionId ?? "")
        let resolved = normalized.isEmpty ? Self.imessageConnectionId : normalized
        let connection = try resolveConnection(resolved)
        guard connection.kind == .imessage else {
            throw AgentChannelConnectionServiceError.unsupportedKind(connection.kind)
        }
        return connection
    }

    // MARK: - WhatsApp-only actions

    /// Send a file to a WhatsApp chat. No provider-neutral standard action
    /// covers media sends; routing through the dispatcher keeps the global
    /// write kill switch and connection resolution in one place. Path
    /// fencing, size caps, confirmation, and allowlists are enforced inside
    /// WhatsAppConnectionService.
    func whatsappSendAttachment(
        connectionId: String?,
        roomId: String,
        path: String,
        caption: String?,
        confirmSend: Bool
    ) async throws -> [String: Any] {
        let connection = try requireWhatsAppConnection(connectionId)
        try requireGlobalWritesEnabled()
        var payload = try await whatsappService.sendAttachment(
            chatId: roomId,
            path: path,
            caption: caption,
            confirmSend: confirmSend
        )
        payload["connection_id"] = connection.id
        payload["room_id"] = roomId
        return payload
    }

    private func requireWhatsAppConnection(_ connectionId: String?) throws -> AgentChannelConnection {
        let normalized = Self.normalizedId(connectionId ?? "")
        let resolved = normalized.isEmpty ? Self.whatsappConnectionId : normalized
        let connection = try resolveConnection(resolved)
        guard connection.kind == .whatsapp else {
            throw AgentChannelConnectionServiceError.unsupportedKind(connection.kind)
        }
        return connection
    }

    func authorizeInboundMessage(
        _ request: AgentChannelInboundMessageAuthorizationRequest,
        messageStore: AgentChannelMessageStore? = nil
    ) throws -> AgentChannelInboundAuthorizationDecision {
        let requestedConnectionId = request.connectionId.flatMap(Self.normalizedOptionalId)
        let providerEventId = request.providerEventId.flatMap(Self.normalizedOptionalId)
        let providerMessageId = request.providerMessageId.flatMap(Self.normalizedOptionalId)
        let spaceId = request.spaceId.flatMap(Self.normalizedOptionalId)
        let roomId = Self.normalizedId(request.roomId)
        let senderId = request.senderId.flatMap(Self.normalizedOptionalId)
        guard let requestedConnectionId else {
            return Self.inboundAuthorizationDeny(
                reason: "connection_id_required",
                connectionId: "",
                providerEventId: providerEventId,
                providerMessageId: providerMessageId,
                spaceId: spaceId,
                roomId: roomId,
                senderId: senderId
            )
        }

        let connection: AgentChannelConnection
        do {
            connection = try resolveConnection(requestedConnectionId)
        } catch AgentChannelConnectionServiceError.connectionNotFound(_) {
            return Self.inboundAuthorizationDeny(
                reason: "connection_not_found",
                connectionId: requestedConnectionId,
                providerEventId: providerEventId,
                providerMessageId: providerMessageId,
                spaceId: spaceId,
                roomId: roomId,
                senderId: senderId
            )
        }

        let policy = connection.inboundAuthorization

        func deny(
            _ reason: String,
            decision: AgentChannelInboundAuthorizationDecisionValue = .deny,
            details: [String: String] = [:]
        ) -> AgentChannelInboundAuthorizationDecision {
            AgentChannelInboundAuthorizationDecision(
                decision: decision,
                shouldDispatch: false,
                reason: reason,
                auditDecisionReason: policy.auditDecisionReason,
                connectionId: connection.id,
                providerEventId: providerEventId,
                providerMessageId: providerMessageId,
                spaceId: spaceId,
                roomId: roomId,
                senderId: senderId,
                details: details
            )
        }

        guard connection.enabled else {
            return deny("connection_disabled")
        }
        guard !policy.requireProviderEventId || providerEventId != nil else {
            return deny("provider_event_id_required")
        }
        guard policy.requireProviderEventId || providerMessageId != nil else {
            return deny("provider_message_id_required_for_receive_recording")
        }
        if !connection.spaceAllowlist.isEmpty {
            guard let spaceId, connection.spaceAllowlist.contains(spaceId) else {
                return deny("space_not_allowlisted")
            }
        } else if spaceId != nil, !policy.allowUnscopedSpaces {
            return deny("space_allowlist_required")
        }
        guard !policy.roomAllowlist.isEmpty, policy.roomAllowlist.contains(roomId) else {
            Self.recordPendingContact(request, connection: connection, roomAllowed: false)
            return deny("room_not_allowlisted")
        }
        if request.isSelfMessage, !policy.allowSelfMessages {
            return deny("self_message_denied")
        }
        if request.isBotMessage, !policy.allowBotMessages {
            return deny("bot_message_denied")
        }
        guard let senderId,
            !policy.senderAllowlist.isEmpty,
            connection.kind == .email
                ? EmailChannelConfiguration.allowlist(policy.senderAllowlist, contains: senderId)
                : policy.senderAllowlist.contains(senderId)
        else {
            Self.recordPendingContact(request, connection: connection, roomAllowed: true)
            return deny("sender_not_allowlisted")
        }
        if policy.requireProviderEventId {
            guard let messageStore else {
                return deny("message_store_required_for_replay_check")
            }
            do {
                if let providerEventId,
                    try messageStore.isEventSeen(connectionId: connection.id, providerEventId: providerEventId) {
                    return deny("duplicate_event_\(policy.duplicateBehavior)", decision: .duplicate)
                }
            } catch {
                return deny(
                    "authorization_store_error",
                    details: ["store_error": error.localizedDescription]
                )
            }
        }

        return AgentChannelInboundAuthorizationDecision(
            decision: .allow,
            shouldDispatch: true,
            reason: "allowed",
            auditDecisionReason: policy.auditDecisionReason,
            connectionId: connection.id,
            providerEventId: providerEventId,
            providerMessageId: providerMessageId,
            spaceId: spaceId,
            roomId: roomId,
            senderId: senderId,
            senderTrusted: policy.trustAllowlistedSenders
                && AgentChannelInboundAuthorizationPolicy.senderTrustKinds.contains(connection.kind)
        )
    }

    /// Channels whose first message from an unknown chat waits for
    /// approval. The others need their rooms picked in setup, so only
    /// unknown people inside picked rooms wait.
    static let pairsFromFirstMessage: Set<AgentChannelKind> = [.telegram, .slack]
    static let approvesSendersFromFirstMessage: Set<AgentChannelKind> = [
        .telegram, .slack, .discord, .imessage, .whatsapp, .email,
    ]

    /// Turns a refused first message into an Allow / Deny request. n8n
    /// records its own from the verified ingress.
    /// Unknown rooms wait for approval only where the user does not pick
    /// rooms up front; unknown people in allowed rooms wait everywhere.
    static func shouldRecordPendingContact(
        _ request: AgentChannelInboundMessageAuthorizationRequest,
        kind: AgentChannelKind,
        roomAllowed: Bool
    ) -> Bool {
        let kinds = roomAllowed ? approvesSendersFromFirstMessage : pairsFromFirstMessage
        guard kinds.contains(kind), !request.isBotMessage, !request.isSelfMessage,
            let senderId = request.senderId, !senderId.isEmpty
        else { return false }
        return true
    }

    private static func recordPendingContact(
        _ request: AgentChannelInboundMessageAuthorizationRequest,
        connection: AgentChannelConnection,
        roomAllowed: Bool
    ) {
        guard shouldRecordPendingContact(request, kind: connection.kind, roomAllowed: roomAllowed),
            let senderId = request.senderId
        else { return }
        let kind = connection.kind
        let connectionId = connection.id
        let roomId = request.roomId
        let senderName = request.senderName
        let eventId = request.providerEventId ?? request.providerMessageId ?? ""
        Task {
            await AgentChannelPendingContactCenter.shared.record(
                connectionId: connectionId,
                conversationId: roomId,
                senderId: senderId,
                senderDisplay: senderName,
                eventId: eventId,
                kind: kind,
                roomAllowed: roomAllowed
            )
        }
    }

    /// Resolved read-only view of a connection id (native projection or
    /// custom JSON row). Used by the proactive publish path to re-validate
    /// a binding's destination without duplicating the projection logic.
    func resolvedConnectionView(id: String) throws -> AgentChannelConnection {
        try resolveConnection(id)
    }

    private func requireAction(
        _ action: AgentChannelAction,
        connectionId: String?
    ) throws -> AgentChannelConnection {
        let connection = try resolveConnection(connectionId)
        guard connection.enabled else {
            throw AgentChannelConnectionServiceError.connectionDisabled(connection.id)
        }
        guard connection.supportedActions.contains(action) else {
            throw AgentChannelConnectionServiceError.unsupportedAction(
                action: action,
                connectionId: connection.id
            )
        }
        return connection
    }

    private func requireGlobalWritesEnabled() throws {
        let snapshot = writeKillSwitch.snapshot()
        guard snapshot.writeEnabled else {
            throw AgentChannelConnectionServiceError.globalWritesDisabled(generation: snapshot.generation)
        }
    }

    private func resolveConnection(_ connectionId: String?) throws -> AgentChannelConnection {
        let id = AgentChannelConnection.normalizedId(connectionId ?? "")
        let resolvedId = id.isEmpty ? Self.discordConnectionId : id
        let lowered = resolvedId.lowercased()
        if lowered == Self.discordConnectionId || isAccount(lowered, of: .discord) {
            return discordConnection(discordService(lowered))
        }
        if lowered == Self.slackConnectionId || isAccount(lowered, of: .slack) {
            return slackConnection(slackService(lowered))
        }
        if lowered == Self.telegramConnectionId || isAccount(lowered, of: .telegram) {
            return telegramConnection(telegramService(lowered))
        }
        if lowered.hasPrefix(ChannelAccounts.extraPrefix(.email)),
            emailService.configuration().account(channelConnectionId: lowered) != nil
        {
            return emailConnection(lowered)
        }
        if resolvedId.lowercased() == Self.imessageConnectionId {
            return imessageConnection()
        }
        if resolvedId.lowercased() == Self.whatsappConnectionId {
            return whatsappConnection()
        }
        if resolvedId.lowercased() == Self.emailConnectionId {
            return emailConnection(Self.emailConnectionId)
        }
        guard let connection = AgentChannelConfigurationStore.load().connection(id: resolvedId) else {
            throw AgentChannelConnectionServiceError.connectionNotFound(resolvedId)
        }
        return connection
    }

    // MARK: - Accounts

    /// Whether `id` is an extra account of the kind: the injected instance
    /// (inbound authorization builds this service around it) or one in
    /// `ChannelAccounts`.
    private func isAccount(_ id: String, of kind: AgentChannelKind) -> Bool {
        guard id.hasPrefix(ChannelAccounts.extraPrefix(kind)) else { return false }
        switch kind {
        case .discord where discordService.connectionId == id: return true
        case .slack where slackService.connectionId == id: return true
        case .telegram where telegramService.connectionId == id: return true
        default: return ChannelAccounts.account(connectionId: id) != nil
        }
    }

    private func discordService(_ id: String) -> DiscordConnectionService {
        if discordService.connectionId == id { return discordService }
        if id == Self.discordConnectionId { return discordService }
        return ChannelAccountServices.discord(id) ?? discordService
    }

    private func slackService(_ id: String) -> SlackConnectionService {
        if slackService.connectionId == id { return slackService }
        if id == Self.slackConnectionId { return slackService }
        return ChannelAccountServices.slack(id) ?? slackService
    }

    private func telegramService(_ id: String) -> TelegramConnectionService {
        if telegramService.connectionId == id { return telegramService }
        if id == Self.telegramConnectionId { return telegramService }
        return ChannelAccountServices.telegram(id) ?? telegramService
    }

    private func discord(_ connection: AgentChannelConnection) -> DiscordConnectionService {
        discordService(connection.id.lowercased())
    }

    private func slack(_ connection: AgentChannelConnection) -> SlackConnectionService {
        slackService(connection.id.lowercased())
    }

    private func telegram(_ connection: AgentChannelConnection) -> TelegramConnectionService {
        telegramService(connection.id.lowercased())
    }

    private static func accountName(_ connectionId: String, kind: AgentChannelKind) -> String {
        ChannelAccounts.displayName(connectionId: connectionId) ?? kind.displayName
    }

    private func discordConnection(_ service: DiscordConnectionService) -> AgentChannelConnection {
        let config = service.configuration()
        return AgentChannelConnection(
            id: service.connectionId,
            name: Self.accountName(service.connectionId, kind: .discord),
            kind: .discord,
            enabled: true,
            supportedActions: [
                .diagnostics,
                .listSpaces,
                .listRooms,
                .readMessages,
                .readThread,
                .searchMessages,
                .draftMessage,
                .sendMessage,
                .replyThread,
                .editMessage,
                .deleteMessage,
                .addReaction,
                .removeReaction,
                .sendTyping,
            ],
            spaceAllowlist: config.configuredGuildIds,
            readRoomAllowlist: config.readableChannelIds,
            writeRoomAllowlist: config.writableChannelIds,
            writeEnabled: config.writeEnabled,
            defaultReadLimit: config.defaultReadLimit,
            secrets: [
                AgentChannelSecretReference(
                    name: "bot_token",
                    keychainId: DiscordCredentialStore.botTokenKey
                )
            ],
            inboundAuthorization: AgentChannelInboundAuthorizationPolicy(
                senderAllowlist: config.senderAllowlist,
                roomAllowlist: config.readableChannelIds,
                allowUnscopedSpaces: false,
                allowBotMessages: false,
                allowSelfMessages: false,
                requireProviderEventId: true,
                auditDecisionReason: "discord_receive_authorization",
                trustAllowlistedSenders: config.trustAllowlistedSenders
            )
        )
    }

    private func slackConnection(_ service: SlackConnectionService) -> AgentChannelConnection {
        let config = service.configuration()
        return AgentChannelConnection(
            id: service.connectionId,
            name: Self.accountName(service.connectionId, kind: .slack),
            kind: .slack,
            enabled: true,
            supportedActions: [
                .diagnostics,
                .listSpaces,
                .listRooms,
                .readMessages,
                .readThread,
                .searchMessages,
                .draftMessage,
                .sendMessage,
                .replyThread,
                .editMessage,
                .deleteMessage,
                .addReaction,
                .removeReaction,
            ],
            spaceAllowlist: config.configuredTeamIds,
            readRoomAllowlist: config.readableChannelIds,
            writeRoomAllowlist: config.writableChannelIds,
            writeEnabled: config.writeEnabled,
            defaultReadLimit: config.defaultReadLimit,
            secrets: [
                AgentChannelSecretReference(
                    name: "bot_token",
                    keychainId: SlackCredentialStore.botTokenKey
                ),
                AgentChannelSecretReference(
                    name: "signing_secret",
                    keychainId: SlackCredentialStore.signingSecretKey
                ),
                AgentChannelSecretReference(
                    name: "app_token",
                    keychainId: SlackCredentialStore.appTokenKey
                ),
            ],
            inboundAuthorization: AgentChannelInboundAuthorizationPolicy(
                senderAllowlist: config.senderAllowlist,
                roomAllowlist: config.readableChannelIds,
                allowUnscopedSpaces: config.configuredTeamIds.isEmpty,
                allowBotMessages: false,
                allowSelfMessages: false,
                requireProviderEventId: true,
                auditDecisionReason: "slack_receive_authorization",
                trustAllowlistedSenders: config.trustAllowlistedSenders
            )
        )
    }

    private func discordConnectionDictionary(_ service: DiscordConnectionService) -> [String: Any] {
        var row = connectionDictionary(discordConnection(service))
        row["credential_saved"] = service.hasBotToken()
        let readRooms = row["read_room_allowlist"] as? [String] ?? []
        let writeRooms = row["write_room_allowlist"] as? [String] ?? []
        row["configured"] =
            service.hasBotToken()
            && (!readRooms.isEmpty || !writeRooms.isEmpty)
        return row
    }

    private func slackConnectionDictionary(_ service: SlackConnectionService) -> [String: Any] {
        var row = connectionDictionary(slackConnection(service))
        row["credential_saved"] = service.hasBotToken()
        row["bot_token_saved"] = service.hasBotToken()
        row["signing_secret_saved"] = service.hasSigningSecret()
        row["app_token_saved"] = service.hasAppToken()
        row["sender_allowlist"] = service.configuration().senderAllowlist
        let readRooms = row["read_room_allowlist"] as? [String] ?? []
        let writeRooms = row["write_room_allowlist"] as? [String] ?? []
        row["configured"] = service.hasBotToken()
            && (!readRooms.isEmpty || !writeRooms.isEmpty)
        return row
    }

    private func telegramConnection(_ service: TelegramConnectionService) -> AgentChannelConnection {
        let config = service.configuration()
        return AgentChannelConnection(
            id: service.connectionId,
            name: Self.accountName(service.connectionId, kind: .telegram),
            kind: .telegram,
            enabled: true,
            supportedActions: [
                .diagnostics,
                .listSpaces,
                .listRooms,
                .readMessages,
                .searchMessages,
                .draftMessage,
                .sendMessage,
                .editMessage,
                .deleteMessage,
                .addReaction,
                .removeReaction,
                .sendTyping,
            ],
            spaceAllowlist: ["telegram"],
            readRoomAllowlist: config.readableChatIds,
            writeRoomAllowlist: config.writableChatIds,
            writeEnabled: config.writeEnabled,
            defaultReadLimit: config.defaultReadLimit,
            secrets: [
                AgentChannelSecretReference(
                    name: "bot_token",
                    keychainId: TelegramCredentialStore.botTokenKey
                )
            ],
            inboundAuthorization: AgentChannelInboundAuthorizationPolicy(
                senderAllowlist: config.senderAllowlist,
                roomAllowlist: config.readableChatIds,
                allowUnscopedSpaces: false,
                allowBotMessages: !config.ignoreBotMessages,
                allowSelfMessages: !config.ignoreSelfMessages,
                requireProviderEventId: true,
                auditDecisionReason: "telegram_receive_authorization",
                trustAllowlistedSenders: config.trustAllowlistedSenders
            )
        )
    }

    private func telegramConnectionDictionary(_ service: TelegramConnectionService) -> [String: Any] {
        var row = connectionDictionary(telegramConnection(service))
        row["credential_saved"] = service.hasBotToken()
        let readRooms = row["read_room_allowlist"] as? [String] ?? []
        let writeRooms = row["write_room_allowlist"] as? [String] ?? []
        row["configured"] =
            service.hasBotToken()
            && (!readRooms.isEmpty || !writeRooms.isEmpty)
        return row
    }

    private func imessageConnection() -> AgentChannelConnection {
        let config = imessageService.configuration()
        return AgentChannelConnection(
            id: Self.imessageConnectionId,
            name: "iMessage",
            kind: .imessage,
            enabled: true,
            supportedActions: [
                .diagnostics,
                .listSpaces,
                .listRooms,
                .readMessages,
                .searchMessages,
                .draftMessage,
                .sendMessage,
                // Standard mutations map onto the advanced private-API
                // actions (edit, unsend, tapback, typing); each is further
                // gated inside IMessageConnectionService on per-action
                // enablement and a live bridge capability probe.
                .editMessage,
                .deleteMessage,
                .addReaction,
                .removeReaction,
                .sendTyping,
            ],
            spaceAllowlist: [IMessageConnectionService.spaceId],
            readRoomAllowlist: config.readableChatIds,
            writeRoomAllowlist: config.writableChatIds,
            writeEnabled: config.writeEnabled,
            defaultReadLimit: config.defaultReadLimit,
            // The local helper needs no remote credential; trust is anchored
            // in the pinned, digest-verified bundled executable instead.
            secrets: [],
            inboundAuthorization: AgentChannelInboundAuthorizationPolicy(
                senderAllowlist: config.senderAllowlist,
                roomAllowlist: config.readableChatIds,
                allowUnscopedSpaces: false,
                allowBotMessages: false,
                // Operator-controlled: turning Ignore Self Messages off lets
                // messages sent from this Mac's own account dispatch, which
                // is the only way to test the loop from a single machine.
                allowSelfMessages: !config.ignoreSelfMessages,
                requireProviderEventId: true,
                auditDecisionReason: "imessage_receive_authorization",
                trustAllowlistedSenders: config.trustAllowlistedSenders
            )
        )
    }

    private func imessageConnectionDictionary() -> [String: Any] {
        var row = connectionDictionary(imessageConnection())
        // No remote credential: the "credential" is the verified local helper.
        row["credential_saved"] = imessageService.helperAvailable()
        row["helper_available"] = imessageService.helperAvailable()
        let readRooms = row["read_room_allowlist"] as? [String] ?? []
        let writeRooms = row["write_room_allowlist"] as? [String] ?? []
        row["configured"] =
            imessageService.helperAvailable()
            && (!readRooms.isEmpty || !writeRooms.isEmpty)
        return row
    }

    private func whatsappConnection() -> AgentChannelConnection {
        let config = whatsappService.configuration()
        return AgentChannelConnection(
            id: Self.whatsappConnectionId,
            name: "WhatsApp",
            kind: .whatsapp,
            enabled: true,
            supportedActions: [
                .diagnostics,
                .listSpaces,
                .listRooms,
                .readMessages,
                .replyThread,
                .editMessage,
                .deleteMessage,
                .searchMessages,
                .draftMessage,
                .sendMessage,
                .addReaction,
                .removeReaction,
                .sendTyping,
            ],
            spaceAllowlist: [WhatsAppConnectionService.spaceId],
            readRoomAllowlist: config.readableChatIds,
            writeRoomAllowlist: config.writableChatIds,
            writeEnabled: config.writeEnabled,
            defaultReadLimit: config.defaultReadLimit,
            // The credential is the helper's linked WhatsApp Web session;
            // no Keychain secret exists.
            secrets: [],
            inboundAuthorization: AgentChannelInboundAuthorizationPolicy(
                senderAllowlist: config.senderAllowlist,
                roomAllowlist: config.readableChatIds,
                allowUnscopedSpaces: false,
                allowBotMessages: false,
                // Operator-controlled: turning Ignore Self Messages off lets
                // messages sent from the linked account itself dispatch —
                // the single-number test loop.
                allowSelfMessages: !config.ignoreSelfMessages,
                requireProviderEventId: true,
                auditDecisionReason: "whatsapp_receive_authorization",
                trustAllowlistedSenders: config.trustAllowlistedSenders
            )
        )
    }

    private func whatsappConnectionDictionary() -> [String: Any] {
        var row = connectionDictionary(whatsappConnection())
        // No remote credential: the "credential" is the linked session.
        row["credential_saved"] = whatsappService.lastKnownLinkStatus().linked
        row["helper_available"] = whatsappService.helperAvailable()
        row["linked"] = whatsappService.lastKnownLinkStatus().linked
        let readRooms = row["read_room_allowlist"] as? [String] ?? []
        let writeRooms = row["write_room_allowlist"] as? [String] ?? []
        row["configured"] =
            whatsappService.helperAvailable()
            && (!readRooms.isEmpty || !writeRooms.isEmpty)
        return row
    }

    /// Reading is local (mail stored as it arrived) and the only write is a
    /// reply to received mail: email has no edits, deletes, reactions or
    /// typing, and agents can't start new mail to arbitrary addresses.
    private func emailConnection(_ channelConnectionId: String) -> AgentChannelConnection {
        let account = emailService.configuration().account(channelConnectionId: channelConnectionId)
        let rooms = account?.roomIds ?? []
        let writeEnabled = account?.writeEnabled ?? false
        return AgentChannelConnection(
            id: channelConnectionId,
            name: Self.accountName(channelConnectionId, kind: .email),
            kind: .email,
            enabled: true,
            supportedActions: [
                .diagnostics,
                .listSpaces,
                .listRooms,
                .readMessages,
                .readThread,
                .searchMessages,
                .replyThread,
            ],
            spaceAllowlist: account.map { [$0.connectionId] } ?? [],
            readRoomAllowlist: rooms,
            writeRoomAllowlist: writeEnabled ? rooms : [],
            writeEnabled: writeEnabled,
            defaultReadLimit: account?.defaultReadLimit ?? 25,
            // Credentials belong to the mail accounts (Mail, or the IMAP
            // password in the Keychain), not to the channel.
            secrets: [],
            inboundAuthorization: AgentChannelInboundAuthorizationPolicy(
                senderAllowlist: account?.senderAllowlist ?? [],
                roomAllowlist: rooms,
                allowUnscopedSpaces: false,
                allowBotMessages: false,
                allowSelfMessages: false,
                requireProviderEventId: true,
                auditDecisionReason: "email_receive_authorization"
            )
        )
    }

    private func emailConnectionDictionary(_ channelConnectionId: String) -> [String: Any] {
        let connection = emailConnection(channelConnectionId)
        var row = connectionDictionary(connection)
        let watched = !connection.spaceAllowlist.isEmpty
        row["credential_saved"] = watched
        row["configured"] = watched && !connection.readRoomAllowlist.isEmpty
        return row
    }

    private func connectionDictionary(_ connection: AgentChannelConnection) -> [String: Any] {
        [
            "id": connection.id,
            "name": connection.name,
            "kind": connection.kind.rawValue,
            "enabled": connection.enabled,
            "standard_actions": connection.supportedActions.map(\.rawValue),
            "space_allowlist": connection.spaceAllowlist,
            "read_room_allowlist": connection.readRoomAllowlist,
            "write_room_allowlist": connection.writeRoomAllowlist,
            "write_enabled": connection.writeEnabled,
            "default_read_limit": connection.defaultReadLimit,
            "secret_names": connection.secrets.map(\.name),
            "custom_http_configured": connection.customHTTP != nil,
            "inbound_authorization": connection.inboundAuthorization.dictionary,
            "action_policies": actionPolicies(for: connection).map(\.dictionary),
            "relay_receive_policy": relayReceivePolicy(for: connection).dictionary,
        ]
    }

    private func actionPolicies(for connection: AgentChannelConnection) -> [AgentChannelActionPolicy] {
        AgentChannelAction.allCases.map { action in
            actionPolicy(for: action, connection: connection)
        }
    }

    private func actionPolicy(
        for action: AgentChannelAction,
        connection: AgentChannelConnection
    ) -> AgentChannelActionPolicy {
        let statusAndReason = actionStatus(for: action, connection: connection)
        return AgentChannelActionPolicy(
            action: action,
            effect: statusAndReason.status == .unsupported ? .unsupportedConfiguredOnly : action.baseEffect,
            status: statusAndReason.status,
            reason: statusAndReason.reason,
            requiresConfirmation: action.requiresSendConfirmation,
            dedupeKey: dedupeKey(for: action),
            idempotencyRequired: action.requiresSendConfirmation,
            constraints: action.providerNeutralConstraints
        )
    }

    private func actionStatus(
        for action: AgentChannelAction,
        connection: AgentChannelConnection
    ) -> (status: AgentChannelActionStatus, reason: String?) {
        guard connection.enabled else {
            return (.disabled, "Connection is disabled.")
        }
        guard connection.supportedActions.contains(action) else {
            return (.unsupported, "Connection does not advertise this standard action.")
        }

        switch connection.kind {
        case .customHTTP, .n8n:
            guard let customHTTP = connection.customHTTP else {
                if connection.kind == .n8n {
                    return action == .diagnostics
                        ? (.available, nil)
                        : (.configuredOnly, "No outbound webhook is configured; replies are delivered by polling.")
                }
                return (.unavailable, "Custom HTTP configuration is missing.")
            }
            guard action == .diagnostics || customHTTP.actions[action.rawValue] != nil else {
                return (.unavailable, "No custom HTTP mapping is configured for this action.")
            }
            switch action {
            case .diagnostics:
                return (.available, nil)
            case .listSpaces:
                return (.available, nil)
            case .listRooms:
                guard !connection.spaceAllowlist.isEmpty else {
                    return (.unavailable, "No spaces are allowlisted for this connection.")
                }
                return (.available, nil)
            case .readMessages, .readThread, .searchMessages:
                guard !connection.readRoomAllowlist.isEmpty else {
                    return (.unavailable, "No rooms are allowlisted for read access.")
                }
                return (.available, nil)
            case .draftMessage, .sendMessage, .replyThread, .editMessage, .deleteMessage,
                .addReaction, .removeReaction, .sendTyping:
                guard connection.writeEnabled else {
                    return (.unavailable, "Write access is disabled for this connection.")
                }
                guard !connection.writeRoomAllowlist.isEmpty else {
                    return (.unavailable, "No rooms are allowlisted for write access.")
                }
                guard action == .draftMessage || writeKillSwitch.snapshot().writeEnabled else {
                    return (.unavailable, "Global Agent Channel writes are disabled.")
                }
                return (.available, nil)
            }
        case .discord, .slack, .telegram, .imessage, .whatsapp, .email:
            switch action {
            case .diagnostics, .listSpaces:
                return (.available, nil)
            case .listRooms:
                guard !connection.spaceAllowlist.isEmpty else {
                    return (.unavailable, "No spaces are allowlisted for this connection.")
                }
                return (.available, nil)
            case .readMessages, .readThread, .searchMessages:
                guard !connection.readRoomAllowlist.isEmpty else {
                    return (.unavailable, "No rooms are allowlisted for read access.")
                }
                return (.available, nil)
            case .draftMessage, .sendMessage, .replyThread, .editMessage, .deleteMessage,
                .addReaction, .removeReaction, .sendTyping:
                guard connection.writeEnabled else {
                    return (.unavailable, "Write access is disabled for this connection.")
                }
                guard !connection.writeRoomAllowlist.isEmpty else {
                    return (.unavailable, "No rooms are allowlisted for write access.")
                }
                guard action == .draftMessage || writeKillSwitch.snapshot().writeEnabled else {
                    return (.unavailable, "Global Agent Channel writes are disabled.")
                }
                if connection.kind == .imessage,
                    let gate = imessageAdvancedActionGate(for: action)
                {
                    return gate
                }
                return (.available, nil)
            }
        }
    }

    /// iMessage maps several standard mutations onto private-API bridge
    /// actions. Advertise them as available only when the operator's master
    /// toggle is on, the specific action is individually enabled, AND the
    /// last capability probe saw an active bridge — otherwise agents would
    /// plan around actions that are guaranteed to fail at execution time.
    /// Returns nil for basic actions that need no advanced gate.
    private func imessageAdvancedActionGate(
        for action: AgentChannelAction
    ) -> (status: AgentChannelActionStatus, reason: String?)? {
        let advanced: IMessageConnectionConfiguration.AdvancedAction
        switch action {
        case .editMessage: advanced = .edit
        case .deleteMessage: advanced = .unsend
        case .addReaction, .removeReaction: advanced = .tapback
        case .sendTyping: advanced = .typing
        case .replyThread: advanced = .reply
        default: return nil
        }
        let config = imessageService.configuration()
        guard config.advancedActionsEnabled else {
            return (.unavailable, "Advanced iMessage actions are disabled (master toggle in iMessage settings).")
        }
        guard config.enabledAdvancedActions.contains(advanced) else {
            return (.unavailable, "The \(advanced.rawValue) advanced action is not enabled in iMessage settings.")
        }
        guard imessageService.lastKnownBridgeAvailable() else {
            return (
                .unavailable,
                "The iMessage private-API bridge is not active (requires SIP and Library Validation disabled by the operator)."
            )
        }
        return nil
    }

    private func relayReceivePolicy(for connection: AgentChannelConnection) -> AgentChannelRelayReceivePolicy {
        guard connection.enabled else {
            return AgentChannelRelayReceivePolicy(
                status: .disabled,
                reason: "Connection is disabled.",
                providerEventIdRequired: connection.inboundAuthorization.requireProviderEventId,
                inboundAuthorization: connection.inboundAuthorization
            )
        }
        let listeners = EventManager.channelListeners(kind: connection.kind, connectionId: connection.id)
        if connection.kind != .customHTTP, !listeners.isEmpty {
            return AgentChannelRelayReceivePolicy(
                status: .available,
                reason: listeners.repliesAutomatically
                    ? "Verified inbound messages fire this channel's events and replies use existing write allowlists."
                    : "Verified inbound messages fire this channel's events; automatic provider replies are disabled.",
                providerEventIdRequired: connection.inboundAuthorization.requireProviderEventId,
                inboundAuthorization: connection.inboundAuthorization
            )
        }
        return AgentChannelRelayReceivePolicy(
            status: .unsupported,
            reason: "No live receive relay is registered for this connection.",
            providerEventIdRequired: connection.inboundAuthorization.requireProviderEventId,
            inboundAuthorization: connection.inboundAuthorization
        )
    }

    private func dedupeKey(for action: AgentChannelAction) -> String? {
        switch action {
        case .readMessages, .readThread, .searchMessages:
            return "connection_id + room_id + provider_message_id"
        case .sendMessage, .replyThread, .editMessage, .deleteMessage, .addReaction, .removeReaction:
            return "provider_send_id + confirm_send_true"
        case .sendTyping:
            return "connection_id + room_id + short_time_window"
        case .diagnostics, .listSpaces, .listRooms, .draftMessage:
            return nil
        }
    }

    private static func normalizedId(_ id: String) -> String {
        AgentChannelConnection.normalizedId(id)
    }

    private static func normalizedOptionalId(_ id: String?) -> String? {
        let normalized = AgentChannelConnection.normalizedId(id ?? "")
        return normalized.isEmpty ? nil : normalized
    }

    private static func inboundAuthorizationDeny(
        reason: String,
        connectionId: String,
        providerEventId: String?,
        providerMessageId: String?,
        spaceId: String?,
        roomId: String,
        senderId: String?
    ) -> AgentChannelInboundAuthorizationDecision {
        AgentChannelInboundAuthorizationDecision(
            decision: .deny,
            shouldDispatch: false,
            reason: reason,
            auditDecisionReason: AgentChannelInboundAuthorizationPolicy.defaultAuditDecisionReason,
            connectionId: connectionId,
            providerEventId: providerEventId,
            providerMessageId: providerMessageId,
            spaceId: spaceId,
            roomId: roomId,
            senderId: senderId
        )
    }
}
