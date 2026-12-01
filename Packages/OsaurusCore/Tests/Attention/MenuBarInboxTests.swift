//
//  MenuBarInboxTests.swift
//  osaurusTests
//
//  The menu-bar inbox: the count beside the icon, which items are requests
//  and which are updates, the answers a card offers, and a question's
//  suggested answers reaching its item.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Menu-bar inbox")
@MainActor
struct MenuBarInboxTests {
    private func makeCenter() -> AttentionCenter {
        let center = AttentionCenter(channels: [])
        center.preferences = { .default }
        return center
    }

    @Test func countTextHidesZeroAndCapsAtNinetyNine() {
        #expect(ApprovalPresentation.countText(0) == nil)
        #expect(ApprovalPresentation.countText(1) == "1")
        #expect(ApprovalPresentation.countText(99) == "99")
        #expect(ApprovalPresentation.countText(100) == "99+")
    }

    @Test func requestsAreOldestFirstAndUpdatesNewestFirst() {
        let center = makeCenter()
        let base = Date()
        let approval = center.raise(AttentionItem(kind: .toolApproval, title: "a", createdAt: base))
        let notice = center.raise(AttentionItem(kind: .agentNotice, title: "n", createdAt: base.addingTimeInterval(1)))
        let question = center.raise(AttentionItem(kind: .clarification, title: "q", createdAt: base.addingTimeInterval(2)))
        let message = center.raise(
            AttentionItem(kind: .inboundMessage, title: "m", createdAt: base.addingTimeInterval(3)))

        #expect(ApprovalPresentation.waiting(in: center).map(\.id) == [approval, question])
        #expect(ApprovalPresentation.updates(in: center).map(\.id) == [message, notice])
    }

    @Test func answerModelOffersTheSameChoicesAsTheInbox() {
        let tool = AttentionAnswerModel(item: AttentionItem(kind: .toolApproval, title: "t"))
        #expect(tool.offersApproval && tool.showsDenyButton && !tool.offersReply && !tool.primaryOpens)
        #expect(tool.menuOpens && !tool.menuAllowsForConversation)

        let owner = AttentionAnswerModel(item: AttentionItem(kind: .ownerApproval, title: "o"))
        #expect(owner.menuAllowsForConversation && owner.hasMenu)

        let question = AttentionAnswerModel(item: AttentionItem(kind: .clarification, title: "q"))
        #expect(question.offersReply && !question.offersApproval && !question.primaryOpens && question.menuOpens)

        let form = AttentionAnswerModel(item: AttentionItem(kind: .workflowDialog, title: "f"))
        #expect(form.primaryOpens && form.menuDismisses && !form.menuOpens)
    }

    @Test func replySendsTrimmedTextOnce() {
        let center = makeCenter()
        var replies: [String?] = []
        center.raise(AttentionItem(kind: .clarification, title: "q")) { replies.append($0.replyText) }
        let model = AttentionAnswerModel(item: center.pending[0], center: center)

        #expect(!model.reply("   "))
        #expect(model.reply("  A blog site \n"))
        #expect(!model.reply("Something else"))
        #expect(replies == ["A blog site"])
        #expect(center.pending.isEmpty)
    }

    @Test func clarifyQuestionCarriesItsSuggestedAnswers() {
        let session = ExecutionContext(agentId: Agent.defaultId).chatSession
        session.awaitingClarify = ClarifyPayload(
            question: "What kind of website?", options: ["Landing page", "Blog"], allowMultiple: true)
        defer { session.awaitingClarify = nil }

        let item = AttentionCenter.shared.pending.first { $0.id == session.clarifyAttentionId }
        #expect(item?.replyOptions == ["Landing page", "Blog"])
        #expect(item?.allowsMultipleReplies == true)
    }
}
