//
//  BackgroundFoldTests.swift
//
//  Folds are written while the conversation goes on, and applied only at a
//  turn boundary.
//

import Foundation
import Testing

@testable import OsaurusCore

/// Holds each call until opened, and ends when cancelled.
private actor HeldFoldWriter: FoldWriter {
    private(set) var started = 0
    private(set) var cancelled = 0
    private var isOpen = false

    func open() { isOpen = true }

    func write(_ request: FoldRequest, config: FoldConfig) async throws -> String {
        started += 1
        while !isOpen {
            do { try await Task.sleep(for: .milliseconds(2)) } catch {
                cancelled += 1
                throw error
            }
        }
        return ScriptedFoldWriter.onePerExchange(request)
    }
}

@MainActor
struct BackgroundFoldTests {
    private func grown(to tokens: (FoldBudget) -> Int, budget: Int = 8000) -> HomeConversation {
        let conversation = HomeConversation(budget: FoldFixture.budget(budget))
        grow(conversation, to: tokens(conversation.budget))
        return conversation
    }

    private func grow(_ conversation: HomeConversation, to tokens: Int) {
        while conversation.historyTokens < tokens {
            FoldFixture.exchange(conversation, "\(conversation.exchanges.count)")
        }
    }

    private func background(_ conversation: HomeConversation, _ writer: any FoldWriter) -> BackgroundFold {
        BackgroundFold(conversation: conversation, pass: FoldPass(writer: writer, episodes: nil))
    }

    private func started(_ writer: HeldFoldWriter, _ count: Int) async throws {
        for _ in 0..<2000 where await writer.started < count { try await Task.sleep(for: .milliseconds(2)) }
        try #require(await writer.started == count)
    }

    @Test
    func preparingStartsAtItsMarkAndChangesNothingThatIsSent() async throws {
        let writer = ScriptedFoldWriter()
        let conversation = grown(to: { $0.prepareWaterTokens - 300 })
        let folds = background(conversation, writer)
        folds.turnEnded()
        #expect(!folds.isPreparing)

        grow(conversation, to: conversation.budget.prepareWaterTokens)
        let sent = FoldFixture.bytes(conversation.messages())
        folds.turnEnded()
        await folds.settled()
        #expect(await !writer.requests.isEmpty)
        #expect(FoldFixture.bytes(conversation.messages()) == sent)

        // Ready, but not due: the next request extends the one before.
        #expect(await folds.messageArrived().isEmpty)
        FoldFixture.exchange(conversation, "next")
        #expect(FoldFixture.bytes(conversation.messages()).starts(with: sent))
    }

    @Test
    func aReadyPassIsAppliedWhenAMessageArrivesAtTheHighMark() async throws {
        let writer = ScriptedFoldWriter()
        let conversation = grown(to: \.prepareWaterTokens)
        let folds = background(conversation, writer)
        folds.turnEnded()
        await folds.settled()
        let calls = await writer.requests.count
        _ = await folds.messageArrived()
        grow(conversation, to: conversation.budget.highWaterTokens)
        let sent = FoldFixture.bytes(conversation.messages())
        folds.turnEnded()
        await folds.settled()
        #expect(FoldFixture.bytes(conversation.messages()) == sent)

        let record = try #require(await folds.messageArrived().first)
        #expect(record.trigger == .pressure && record.isPrepared == true && record.problem == nil)
        #expect(record.tokensAfter <= conversation.budget.lowWaterTokens)
        #expect((record.waitedSeconds ?? .infinity) < 1)
        #expect(await writer.requests.count == calls)
        #expect(conversation.state.passes == [record])
        #expect(await folds.messageArrived().isEmpty)
    }

    @Test
    func aMessageStopsTheCallAndNoneStartsUntilTheTurnEnds() async throws {
        let writer = HeldFoldWriter()
        let conversation = grown(to: \.highWaterTokens)
        let sent = FoldFixture.bytes(conversation.messages())
        let folds = background(conversation, writer)
        folds.turnEnded()
        try await started(writer, 1)

        // Due but not ready: the turn goes out with the history as it is.
        #expect(await folds.messageArrived().isEmpty)
        await folds.settled()
        #expect(await writer.cancelled == 1)
        #expect(!folds.isPreparing)
        #expect(FoldFixture.bytes(conversation.messages()) == sent)
        #expect(await !folds.userAway())
        #expect(await writer.started == 1)

        await writer.open()
        folds.turnEnded()
        await folds.settled()
        let record = try #require(await folds.messageArrived().first)
        #expect(record.cancelledCalls == 1 && record.isPrepared == true)
    }

    @Test
    func whatWasWrittenBeforeAMessageIsKept() async throws {
        let conversation = grown(to: \.highWaterTokens)
        let gate = HeldFoldWriter()
        // The first piece comes back at once; the second is held.
        struct FirstThenHeld: FoldWriter {
            let first: ScriptedFoldWriter
            let held: HeldFoldWriter
            func write(_ request: FoldRequest, config: FoldConfig) async throws -> String {
                if await first.requests.isEmpty { return try await first.write(request, config: config) }
                return try await held.write(request, config: config)
            }
        }
        let first = ScriptedFoldWriter()
        let folds = background(conversation, FirstThenHeld(first: first, held: gate))
        folds.turnEnded()
        try await started(gate, 1)
        _ = await folds.messageArrived()
        await folds.settled()
        await gate.open()
        folds.turnEnded()
        await folds.settled()
        let record = try #require(await folds.messageArrived().first)
        let offered = try #require(await first.requests.first?.exchanges.map(\.index))
        #expect(await first.requests.count == 1)
        // The first piece's exchanges are folded once, first.
        let covered = conversation.state.folds.prefix(offered.count).flatMap(\.coveredTurnIDs)
        #expect(covered == offered.flatMap { conversation.exchanges[$0].ids })
        #expect(record.folds.count == Set(conversation.state.folds.flatMap(\.coveredTurnIDs)).count / 2)
    }

    @Test
    func aPassForAnEarlierStateIsNeverApplied() async throws {
        let writer = ScriptedFoldWriter()
        let conversation = grown(to: \.highWaterTokens)
        let folds = background(conversation, writer)
        folds.turnEnded()
        await folds.settled()
        var state = conversation.state
        state.droppedUnpackTurnIDs.insert(UUID())
        _ = conversation.apply(state)
        #expect(await folds.messageArrived().isEmpty)
        #expect(conversation.state == state)

        folds.turnEnded()
        await folds.settled()
        #expect(await folds.messageArrived().count == 1)
    }

    @Test
    func aPassThatFoldsAHeldExchangeIsDropped() async throws {
        let conversation = grown(to: \.highWaterTokens)
        let folds = background(conversation, ScriptedFoldWriter())
        folds.turnEnded()
        await folds.settled()
        let held = conversation.exchanges[0].ids
        conversation.hold(held[0], for: .pendingApproval)
        #expect(await folds.messageArrived().isEmpty)

        folds.turnEnded()
        await folds.settled()
        #expect(await folds.messageArrived().count == 1)
        #expect(conversation.state.folds.allSatisfy { Set($0.coveredTurnIDs).isDisjoint(with: held) })
    }

    @Test
    func onlyAtTheFullBudgetDoesTheUserWait() async throws {
        let writer = ScriptedFoldWriter()
        let conversation = grown(to: { $0.historyTokens - 300 })
        let folds = background(conversation, writer)
        #expect(await folds.messageArrived().isEmpty)
        #expect(await writer.requests.isEmpty)
        grow(conversation, to: conversation.budget.historyTokens)
        let record = try #require(await folds.messageArrived().first)
        #expect(record.isPrepared == nil && record.waitedSeconds != nil)
        #expect(record.tokensAfter <= conversation.budget.lowWaterTokens)
    }

    @Test
    func whileTheUserIsAwayThePassIsFinishedAndApplied() async throws {
        let conversation = grown(to: \.idleWaterTokens)
        let folds = background(conversation, ScriptedFoldWriter())
        folds.turnEnded()
        #expect(!folds.isPreparing)
        #expect(await folds.userAway())
        let record = try #require(conversation.state.passes.first)
        #expect(record.trigger == .idle && record.waitedSeconds == 0)
        #expect(record.tokensAfter <= conversation.budget.lowWaterTokens)
        #expect(await !folds.userAway())
    }

    @Test
    func aFailedCallIsNotRepeatedUntilTheHistoryGrows() async throws {
        let writer = ScriptedFoldWriter { _, _ in throw CoreModelError.timedOut }
        let conversation = grown(to: \.prepareWaterTokens)
        let folds = background(conversation, writer)
        folds.turnEnded()
        await folds.settled()
        #expect(await writer.requests.count == 1)
        folds.turnEnded()
        await folds.settled()
        #expect(await writer.requests.count == 1)
        grow(conversation, to: conversation.historyTokens + conversation.budget.retryGrowthTokens)
        folds.turnEnded()
        await folds.settled()
        #expect(await writer.requests.count == 2)
    }

    @Test
    func inALongConversationOnlyAnAppliedPassChangesWhatWasSent() async {
        let conversation = HomeConversation(budget: FoldFixture.budget(8000))
        let home = OrchestratorEvalHome(
            conversation: conversation, pass: FoldPass(writer: ScriptedFoldWriter(), episodes: nil),
            recall: FixedRecall(scores: [:]), inBackground: true)
        for turn in 0..<120 {
            let before = FoldFixture.bytes(conversation.messages())
            let generation = home.generation
            if turn % 25 == 24 { await home.idle() }
            await home.play(
                [
                    .init(role: "user", content: FoldFixture.text("question \(turn)", tokens: 100)),
                    .init(role: "assistant", content: FoldFixture.text("answer \(turn)", tokens: 100)),
                ], pause: 5)
            if home.generation == generation {
                #expect(FoldFixture.bytes(conversation.messages()).starts(with: before), "turn \(turn)")
            }
        }
        let used = home.passes.filter { $0.trigger == "pressure" }
        #expect(used.count >= 2 && home.passes.contains { $0.trigger == "idle" })
        #expect(used.allSatisfy { $0.isPrepared == true && ($0.waitedSeconds ?? .infinity) < 1 })
        #expect(conversation.historyTokens < conversation.budget.historyTokens)
    }

    @Test
    func passesSavedBeforeThisStillLoad() throws {
        let saved = #"{"number":1,"trigger":"idle","at":0,"tokensBefore":9,"tokensAfter":4,"folds":[1],"resultFolds":[],"droppedUnpacks":0,"shortenedStubs":0,"tokensReevaluated":0,"seconds":2}"#
        let record = try JSONDecoder().decode(FoldPassRecord.self, from: Data(saved.utf8))
        #expect(record.waitedSeconds == nil && record.isPrepared == nil && record.cancelledCalls == nil)
    }
}
