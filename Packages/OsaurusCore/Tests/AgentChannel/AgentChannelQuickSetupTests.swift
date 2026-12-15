//
//  AgentChannelQuickSetupTests.swift
//  osaurusTests
//
//  Quick setup (Connect, Say hi, Who answers) and the first-run page's
//  easiest-first order.
//

import Foundation
import Testing

@testable import OsaurusCore

struct AgentChannelQuickSetupTests {

    @Test func quickSetupIsOfferedOnlyForFirstTimeTelegramAndSlack() {
        #expect(AgentChannelQuickSetupStep.offers(.telegram, isEditing: false))
        #expect(AgentChannelQuickSetupStep.offers(.slack, isEditing: false))
        #expect(!AgentChannelQuickSetupStep.offers(.telegram, isEditing: true))
        for kind in [AgentChannelKind.discord, .imessage, .whatsapp, .email, .n8n, .customHTTP] {
            #expect(!AgentChannelQuickSetupStep.offers(kind, isEditing: false))
        }
    }

    @Test func quickSetupHasThreeStepsAndGatesTheFirstTwo() {
        #expect(AgentChannelQuickSetupStep.sections.map(\.title) == ["Connect", "Say hi", "Who answers"])
        #expect(AgentChannelQuickSetupStep.sections.first?.id == AgentChannelProviderSetupSection.connect.rawValue)
        #expect(AgentChannelQuickSetupStep.continueRequirement(stepId: "connect", isComplete: false) != nil)
        #expect(AgentChannelQuickSetupStep.continueRequirement(stepId: "say_hi", isComplete: false) != nil)
        #expect(AgentChannelQuickSetupStep.continueRequirement(stepId: "say_hi", isComplete: true) == nil)
        #expect(AgentChannelQuickSetupStep.continueRequirement(stepId: "who_answers", isComplete: false) == nil)
    }

    @MainActor @Test func liveCheckPassesOnlyWhenAReplyWasPosted() {
        func outcome(_ stage: AgentChannelInboundActivityStage?, reason: String? = nil) -> AgentChannelInboundVerificationOutcome {
            AgentChannelInboundVerificationOutcome(
                event: stage.map {
                    AgentChannelInboundActivityEvent(connectionId: "telegram", providerEventId: "e1", stage: $0, reason: reason)
                },
                timedOutWaitingForMore: false)
        }
        if case .passed = AgentChannelQuickWhoAnswersStep.checkState(for: outcome(.replySent)) {} else {
            Issue.record("a posted reply passes")
        }
        if case .failed(let text) = AgentChannelQuickWhoAnswersStep.checkState(for: outcome(nil)) {
            #expect(text.contains("Check Again"))
        } else {
            Issue.record("no message fails")
        }
        if case .failed(let text) = AgentChannelQuickWhoAnswersStep.checkState(
            for: outcome(.rejected, reason: "sender_not_allowlisted"))
        {
            #expect(!text.isEmpty)
        } else {
            Issue.record("a refused message fails")
        }
    }

    @Test func firstRunListsEveryNativeChannelEasiestFirstInPlainWords() {
        #expect(AgentChannelSetupEffort.order.first == .telegram)
        #expect(
            Set(AgentChannelSetupEffort.order)
                == Set([AgentChannelKind.discord, .slack, .telegram, .imessage, .whatsapp, .email]))
        for kind in AgentChannelSetupEffort.order {
            let hint = AgentChannelSetupEffort.hint(for: kind)
            #expect(!hint.lowercased().contains("allowlist"))
            #expect(AgentChannelAddCatalog.tagline(for: kind) == hint)
        }
    }
}
