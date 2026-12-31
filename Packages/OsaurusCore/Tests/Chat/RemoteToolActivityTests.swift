//
//  RemoteToolActivityTests.swift
//  osaurusTests
//
//  Pins the display-only contract for remote-agent (Mode 2) tool activity on
//  `ChatTurn`. The remote peer executes tools server-side and streams back only
//  a sanitized `osaurus_agent_tool` trace (name + phase + error state — never
//  raw args/results). These helpers reconstruct a per-turn tool-call group so
//  the observer watches each remote tool transition running → done/failed,
//  while guaranteeing the activity:
//    • is never written into `toolCalls` (the field `turnToMessage` serializes),
//      so a Mode 2 multi-turn history can't carry synthetic, unpaired tool_calls;
//    • renders running (no result) until a terminal trace lands;
//    • marks failures with a `ToolEnvelope` error so the chip renders red;
//    • advances `remoteToolActivityTick` on every mutation so `BlockMemoizer`'s
//      streaming fast-path re-renders the chips.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
@Suite("Remote-agent (Mode 2) tool activity — display only")
struct RemoteToolActivityTests {

    private func makeTurn() -> ChatTurn {
        ChatTurn(role: .assistant, content: "")
    }

    @Test func startedThenFinished_recordsRunningThenResult() {
        let turn = makeTurn()
        turn.noteRemoteToolStarted(callId: "c1", name: "get_weather")

        // Started but not finished → no result yet, so the chip renders as the
        // live "running" shimmer.
        #expect(turn.remoteToolActivity.count == 1)
        #expect(turn.remoteToolActivity.first?.function.name == "get_weather")
        #expect(turn.remoteToolResults["c1"] == nil)
        #expect(turn.hasRemoteToolActivity)

        turn.noteRemoteToolFinished(callId: "c1", name: "get_weather", isError: false)
        let result = turn.remoteToolResults["c1"]
        #expect(result != nil)
        // Success result is a plain, non-error string → green/done node.
        #expect(ToolEnvelope.isError(result ?? "") == false)
    }

    @Test func failure_recordsErrorEnvelope_soChipRendersRed() {
        let turn = makeTurn()
        turn.noteRemoteToolStarted(callId: "c1", name: "shell")
        turn.noteRemoteToolFinished(callId: "c1", name: "shell", isError: true)
        // The row carries a ToolEnvelope error so `NativeToolCallRowView`'s
        // `isErrorResult` paints it red — without ever exposing the remote's
        // raw tool output.
        #expect(ToolEnvelope.isError(turn.remoteToolResults["c1"] ?? ""))
    }

    @Test func refusal_carriesTheCallersMessage() {
        let turn = makeTurn()
        turn.noteRemoteToolFinished(callId: "c1", name: "Bash", isError: true, failureMessage: "Shell is off.")
        let result = turn.remoteToolResults["c1"] ?? ""
        #expect(ToolEnvelope.isError(result))
        #expect(ToolEnvelope.failureMessage(result) == "Shell is off.")
        #expect(result.contains(ToolEnvelope.Kind.rejected.rawValue))
    }

    @Test func startedThenFinished_recordsDuration_forTheWorkedForRow() {
        let turn = makeTurn()
        turn.noteRemoteToolStarted(callId: "c1", name: "workflow_test")
        usleep(80_000)
        turn.noteRemoteToolFinished(callId: "c1", name: "workflow_test", isError: false)
        let duration = turn.toolCallDurations["c1"] ?? 0
        #expect(duration >= 0.05)

        turn.noteRemoteToolFinished(callId: "c2", name: "Read", isError: false)
        #expect(turn.toolCallDurations["c2"] == nil, "no start seen, so no duration")
    }

    @Test func writingACallsArguments_isNotAlsoCountedAsThinking() {
        let turn = makeTurn()
        let start = Date()
        turn.appendThinking("Plan the page.", at: start.addingTimeInterval(-2))
        turn.pendingToolName = "file_write"
        #expect(!turn.isReasoningActive)
        usleep(200_000)
        turn.markToolCallStarted("c1")
        turn.setToolResult("ok", for: "c1")
        let elapsed = Date().timeIntervalSince(start) + 2
        let counted = (turn.thinkingDuration ?? 0) + (turn.toolCallDurations["c1"] ?? 0)
        #expect((turn.toolCallDurations["c1"] ?? 0) >= 0.2)
        #expect(counted <= elapsed + 0.01)
    }

    @Test func doesNotPopulateToolCalls_soHistoryStaysClean() {
        let turn = makeTurn()
        turn.noteRemoteToolStarted(callId: "c1", name: "get_weather")
        turn.noteRemoteToolFinished(callId: "c1", name: "get_weather", isError: false)
        // The serialized history field (`toolCalls`) is never touched: a Mode 2
        // turn must not re-send synthetic, unpaired tool_calls on the next turn.
        #expect(turn.toolCalls == nil)
        #expect(turn.toolResults.isEmpty)
        #expect(turn.remoteToolActivity.count == 1)
    }

    @Test func finishedWithoutStarted_materializesRow() {
        // Some peers may only emit a terminal trace — the row is still created.
        let turn = makeTurn()
        turn.noteRemoteToolFinished(callId: "c9", name: "search", isError: false)
        #expect(turn.remoteToolActivity.count == 1)
        #expect(turn.remoteToolActivity.first?.id == "c9")
        #expect(turn.remoteToolResults["c9"] != nil)
    }

    @Test func started_isIdempotentPerCallId() {
        let turn = makeTurn()
        turn.noteRemoteToolStarted(callId: "c1", name: "get_weather")
        turn.noteRemoteToolStarted(callId: "c1", name: "get_weather")
        #expect(turn.remoteToolActivity.count == 1)
    }

    @Test func started_ignoresBlankName() {
        let turn = makeTurn()
        turn.noteRemoteToolStarted(callId: "c1", name: "   ")
        #expect(turn.remoteToolActivity.isEmpty)
        #expect(turn.hasRemoteToolActivity == false)
    }

    @Test func finalize_settlesRunningRows() {
        let turn = makeTurn()
        turn.noteRemoteToolStarted(callId: "c1", name: "search")
        #expect(turn.remoteToolResults["c1"] == nil)  // shimmering

        turn.finalizeRemoteToolActivity()
        // Settled observation is not an invented execution verdict.
        #expect(turn.remoteToolResults["c1"] == nil)
        #expect(turn.remoteToolUnobservedResults["c1"] == .completed)
    }

    @Test func tick_advancesOnEveryMutation() {
        let turn = makeTurn()
        let t0 = turn.remoteToolActivityTick
        turn.noteRemoteToolStarted(callId: "c1", name: "search")
        let t1 = turn.remoteToolActivityTick
        turn.noteRemoteToolFinished(callId: "c1", name: "search", isError: false)
        let t2 = turn.remoteToolActivityTick
        // The memoizer folds this counter into its streaming fast-path signature,
        // so a trace that changes neither content nor thinking still re-renders.
        #expect(t1 > t0)
        #expect(t2 > t1)
    }

    @Test func finalize_isNoOpWhenNoActivity() {
        let turn = makeTurn()
        let before = turn.remoteToolActivityTick
        turn.finalizeRemoteToolActivity()
        #expect(turn.remoteToolActivityTick == before)
        #expect(turn.hasRemoteToolActivity == false)
    }

    @Test(arguments: [RemoteToolStreamEnd.completed, .failed, .cancelled])
    func missingResultSettlesAsUnknownWithoutChangingKnownVerdicts(_ reason: RemoteToolStreamEnd) throws {
        let turn = makeTurn()
        for id in ["unknown", "good", "bad"] {
            turn.noteRemoteToolStarted(callId: id, name: "lookup")
        }
        turn.noteRemoteToolFinished(callId: "good", name: "lookup", isError: false)
        turn.noteRemoteToolFinished(callId: "bad", name: "lookup", isError: true)
        let known = turn.remoteToolResults
        turn.finalizeRemoteToolActivity(endedBy: reason)
        #expect(turn.remoteToolResults == known)
        #expect(turn.remoteToolResults["unknown"] == nil)
        #expect(turn.remoteToolUnobservedResults == ["unknown": reason])
        let blocks = ContentBlock.generateBlocks(from: [turn], streamingTurnId: nil, agentName: "Assistant")
        let items = blocks.flatMap { block -> [ToolCallItem] in
            if case .toolCallGroup(let items) = block.kind { return items }
            if case .activityGroup(let children) = block.kind {
                return children.flatMap { child -> [ToolCallItem] in
                    if case .toolCallGroup(let items) = child.kind { return items }
                    return []
                }
            }
            return []
        }
        // The display-only group uses the same item model as local tools.
        #expect(!items.isEmpty)
        #expect(items.first { $0.call.id == "unknown" }?.unobservedResult == reason)
        turn.noteRemoteToolFinished(callId: "unknown", name: "lookup", isError: false)
        #expect(turn.remoteToolUnobservedResults["unknown"] == nil)
        #expect(turn.remoteToolResults["unknown"] != nil)
    }

}
