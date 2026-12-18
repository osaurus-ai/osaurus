//
//  DelegationBudgetAndPartialWorkTests.swift
//  OsaurusCoreTests
//
//  A delegated child's time budget stands still while its model loads (up
//  to one budget's worth), and a child that stops partway hands its last
//  message and session back to the requester.
//

import Foundation
import Testing

@testable import OsaurusCore

struct DelegationBudgetAndPartialWorkTests {
    @Test func loadTimeIsCreditedUpToOneBudget() {
        #expect(AgentDelegationDispatcher.shouldPauseForLoad(loading: true, loadPausedSoFar: 0, runBudget: 900))
        #expect(AgentDelegationDispatcher.shouldPauseForLoad(loading: true, loadPausedSoFar: 899, runBudget: 900))
        #expect(
            !AgentDelegationDispatcher.shouldPauseForLoad(loading: true, loadPausedSoFar: 900, runBudget: 900),
            "a load that never finishes still ends in a timeout")
        #expect(!AgentDelegationDispatcher.shouldPauseForLoad(loading: false, loadPausedSoFar: 0, runBudget: 900))
    }

    @Test func partialTextSkipsTheOutcomeSentence() {
        let stepLimit = ChatRunOutcome(kind: .stepLimit)
        let turns = [
            ChatTurnData(role: .user, content: "Write the report"),
            ChatTurnData(role: .assistant, content: "Draft: revenue grew 12%."),
            ChatTurnData(
                role: .assistant, content: stepLimit.contentAppendingTitle(""),
                terminalStopReason: stepLimit.stopReason),
        ]
        #expect(AgentDelegationDispatcher.partialText(from: turns) == "Draft: revenue grew 12%.")
        let withPartial = [
            ChatTurnData(
                role: .assistant, content: stepLimit.contentAppendingTitle("Half done"),
                terminalStopReason: stepLimit.stopReason)
        ]
        #expect(AgentDelegationDispatcher.partialText(from: withPartial) == "Half done")
        #expect(AgentDelegationDispatcher.partialText(from: [ChatTurnData(role: .user, content: "hi")]) == nil)
    }

    @Test func partialWorkNoteNamesTheSessionAndCapsTheText() {
        let id = UUID()
        #expect(AgentDelegationDispatcher.partialWorkNote(nil, sessionId: id).isEmpty)
        #expect(AgentDelegationDispatcher.partialWorkNote("  ", sessionId: id).isEmpty)
        let note = AgentDelegationDispatcher.partialWorkNote("Found 3 files", sessionId: id)
        #expect(note.contains("Found 3 files"))
        #expect(note.contains("continue: \(id.uuidString)"))
        let long = String(repeating: "x", count: AgentDelegationDispatcher.partialWorkMaxChars + 50)
        let capped = AgentDelegationDispatcher.partialWorkNote(long, sessionId: id)
        #expect(!capped.contains(long))
    }

    @Test func onlyAChildThatStoppedPartwayHandsBackWork() {
        let tool = DelegatedToolFailure(runID: UUID(), kind: .rejected, message: "no", retryable: false)
        #expect(AgentDelegationDispatcher.stoppedBeforeFinishing(terminalFailure: tool, terminalCause: nil))
        #expect(
            AgentDelegationDispatcher.stoppedBeforeFinishing(
                terminalFailure: nil, terminalCause: ChatRunOutcome(kind: .outputLimit).nodeFailure))
        #expect(
            !AgentDelegationDispatcher.stoppedBeforeFinishing(
                terminalFailure: nil, terminalCause: ChatRunOutcome(kind: .memoryRefused).nodeFailure),
            "a child that never ran has nothing to hand back")
        let provider = NodeRunFailure(
            kind: "provider_disconnected", retryable: true, errorType: "RemoteProviderServiceError.notConnected",
            fixIn: .retry)
        #expect(!AgentDelegationDispatcher.stoppedBeforeFinishing(terminalFailure: nil, terminalCause: provider))
        #expect(!AgentDelegationDispatcher.stoppedBeforeFinishing(terminalFailure: nil, terminalCause: nil))
    }

    @Test func aBudgetExitCarriesItsPartialWorkInTheFailure() {
        let id = UUID()
        let error = AgentDelegationDispatcher.failureForChild(
            message: "The reply reached its output limit.", targetAgentName: "Writer", terminalFailure: nil,
            terminalCause: ChatRunOutcome(kind: .outputLimit).nodeFailure,
            partialWork: AgentDelegationDispatcher.partialWorkNote("Chapter 1 drafted", sessionId: id))
        #expect(error.message.contains("Chapter 1 drafted"))
        #expect(error.cause?.kind == "output_limit")
    }
}
