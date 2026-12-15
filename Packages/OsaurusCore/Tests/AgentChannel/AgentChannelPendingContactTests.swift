//
//  AgentChannelPendingContactTests.swift
//  osaurusTests
//
//  Approve by first message: which refusals wait for approval, what Allow
//  writes, and the words people see.
//

import Foundation
import Testing

@testable import OsaurusCore

struct AgentChannelPendingContactTests {

    private static func request(
        sender: String? = "42",
        bot: Bool = false,
        selfMessage: Bool = false
    ) -> AgentChannelInboundMessageAuthorizationRequest {
        AgentChannelInboundMessageAuthorizationRequest(
            connectionId: "telegram",
            providerEventId: "e1",
            roomId: "-100",
            senderId: sender,
            senderName: "Mike",
            isBotMessage: bot,
            isSelfMessage: selfMessage
        )
    }

    @Test func unknownRoomsWaitOnlyWhereRoomsAreNotPickedFirst() {
        for kind in [AgentChannelKind.telegram, .slack] {
            #expect(AgentChannelConnectionService.shouldRecordPendingContact(Self.request(), kind: kind, roomAllowed: false))
        }
        for kind in [AgentChannelKind.discord, .imessage, .whatsapp, .email, .n8n, .customHTTP] {
            #expect(!AgentChannelConnectionService.shouldRecordPendingContact(Self.request(), kind: kind, roomAllowed: false))
        }
    }

    @Test func unknownPeopleInAllowedRoomsWaitOnEveryNativeChannel() {
        for kind in [AgentChannelKind.telegram, .slack, .discord, .imessage, .whatsapp, .email] {
            #expect(AgentChannelConnectionService.shouldRecordPendingContact(Self.request(), kind: kind, roomAllowed: true))
        }
        #expect(!AgentChannelConnectionService.shouldRecordPendingContact(Self.request(), kind: .customHTTP, roomAllowed: true))
    }

    @Test func botsSelfAndAnonymousMessagesNeverWait() {
        let cases = [Self.request(bot: true), Self.request(selfMessage: true), Self.request(sender: nil), Self.request(sender: "")]
        for request in cases {
            #expect(!AgentChannelConnectionService.shouldRecordPendingContact(request, kind: .telegram, roomAllowed: true))
        }
    }

    @Test func refusedRoomIsRecordedWithNameButNoMessageText() async {
        let center = AgentChannelPendingContactCenter(notify: {}, announce: { _ in })
        await center.record(
            connectionId: "telegram", conversationId: "-100", senderId: "42",
            senderDisplay: "Mike", eventId: "e1", kind: .telegram)
        await center.record(
            connectionId: "telegram", conversationId: "-100", senderId: "42",
            senderDisplay: nil, eventId: "e2", kind: .telegram)

        let rows = await center.pending(connectionId: "telegram")
        #expect(rows.count == 1)
        #expect(rows.first?.kind == .telegram)
        #expect(rows.first?.senderDisplay == "Mike")
        #expect(rows.first?.eventCount == 2)
        #expect(rows.first?.roomAllowed == false)
    }

    @Test func allowAppendsIdsOnceAndKeepsDraftsInStep() {
        #expect(AgentChannelPendingContactApproval.appending("42", to: ["7"]) == ["7", "42"])
        #expect(AgentChannelPendingContactApproval.appending("42", to: ["42"]) == ["42"])
        #expect(AgentChannelPendingContactApproval.appending(nil, to: ["7"]) == ["7"])
        #expect(AgentChannelPendingContactApproval.appending("  ", to: []) == [])

        #expect(AgentChannelPendingContact.appendingLine("42", to: "") == "42")
        #expect(AgentChannelPendingContact.appendingLine("42", to: "7\n") == "7\n42")
        #expect(AgentChannelPendingContact.appendingLine("42", to: "7, 42") == "7, 42")
        #expect(AgentChannelPendingContact.appendingLine(nil, to: "7") == "7")
    }

    @MainActor @Test func approvalRowAndToastUsePlainWords() {
        let room = AgentChannelPendingContact(
            kind: .telegram, connectionId: "telegram", conversationId: "-100", senderId: "42",
            senderDisplay: "Mike", roomAllowed: false, firstSeenAt: Date(), lastSeenAt: Date(),
            eventCount: 1, lastEventId: "e1")
        #expect(AgentChannelPendingApprovalList.title(for: room) == "Mike sent a message")
        #expect(AgentChannelPendingApprovalList.detail(for: room, roomName: "Team").contains("isn't picked yet"))

        var person = room
        person.roomAllowed = true
        person.eventCount = 3
        #expect(AgentChannelPendingApprovalList.title(for: person) == "Mike sent 3 messages")
        #expect(AgentChannelPendingApprovalList.detail(for: person, roomName: nil).contains("In -100."))

        let toast = AgentChannelFirstContactNotifier(connectionName: { _ in "Telegram" }).message(for: room)
        #expect(toast.title == "Mike wants to talk on Telegram")
        #expect(toast.body.contains("Receiving"))
        #expect(!toast.body.contains("workflow"))

        var workflow = room
        workflow.kind = .n8n
        let n8nToast = AgentChannelFirstContactNotifier(connectionName: { _ in "n8n" }).message(for: workflow)
        #expect(n8nToast.title.contains("n8n workflow"))
    }

    @Test func emailReceivesBeforeAnySenderIsAllowed() {
        #expect(EmailChannelAccount(connectionId: "c1", receiveEnabled: true).canStartReceive())
        #expect(!EmailChannelAccount(connectionId: "c1").canStartReceive())
    }
}
