//
//  AgentTurnWorkerFailureTests.swift
//  OsaurusCoreTests
//
//  A failed automation agent turn names how it ended, so the run row and
//  `automation_run_finished` say more than `turn_failed`.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct AgentTurnWorkerFailureTests {
    private static let disconnected = NodeRunFailure(
        kind: "provider_disconnected", retryable: true, errorType: "RemoteProviderServiceError.notConnected",
        fixIn: .retry)

    @Test func theRunOutcomeWinsThenTheTypedCause() {
        let outcome = AgentTurnWorker.turnFailure(
            outcome: ChatRunOutcome(kind: .stepLimit), toolFailure: nil, cause: Self.disconnected)
        #expect(outcome?.kind == "step_limit")
        let cause = AgentTurnWorker.turnFailure(outcome: nil, toolFailure: nil, cause: Self.disconnected)
        #expect(cause == Self.disconnected)
        #expect(AgentTurnWorker.failureReason(cause) == "provider_disconnected")
    }

    @Test func aTerminalToolFailureNamesTheToolAndItsKind() {
        let tool = DelegatedToolFailure(
            runID: UUID(), kind: .rejected, message: "not allowed", retryable: false, tool: "file_write")
        let generic = NodeRunFailure(kind: "error", retryable: true, errorType: "Plain", fixIn: .retry)
        let failure = AgentTurnWorker.turnFailure(outcome: nil, toolFailure: tool, cause: generic)
        #expect(failure?.kind == "tool_failed")
        #expect(failure?.errorType == "ToolEnvelope.rejected")
        #expect(failure?.tool == "file_write")
        let summary = AgentTurnWorker.failureSummary(failure)
        #expect(summary[AgentTurnWorker.failureKindKey] == "tool_failed")
        #expect(summary[AgentTurnWorker.failureToolKey] == "file_write")
    }

    @Test func aGenericErrorKeepsItsTypeButStaysTurnFailed() {
        let generic = NodeRunFailure(kind: "error", retryable: true, errorType: "URLError", fixIn: .retry)
        let failure = AgentTurnWorker.turnFailure(outcome: nil, toolFailure: nil, cause: generic)
        #expect(AgentTurnWorker.failureReason(failure) == "turn_failed")
        #expect(AgentTurnWorker.failureSummary(failure)[AgentTurnWorker.errorTypeKey] == "URLError")
        #expect(AgentTurnWorker.failureReason(nil) == "turn_failed")
        #expect(AgentTurnWorker.failureSummary(nil).isEmpty)
    }

    @Test func theRecordedFailureReachesTelemetry() {
        var run = EventRun(
            eventId: UUID(), eventName: "Morning brief", sourceKind: .schedule, actionKind: .agent, status: .failed,
            reason: "provider_disconnected")
        #expect(EventManager.recordedFailure(run) == nil)
        run.summary = AgentTurnWorker.failureSummary(Self.disconnected)
        let failure = EventManager.recordedFailure(run)
        #expect(failure?.kind == "provider_disconnected")
        #expect(failure?.errorType == "RemoteProviderServiceError.notConnected")
    }
}
