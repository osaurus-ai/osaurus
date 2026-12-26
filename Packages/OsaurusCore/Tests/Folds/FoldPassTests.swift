//
//  FoldPassTests.swift
//
//  What a fold pass chooses, leaves alone, and records. No model runs.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite @MainActor
struct FoldPassTests {
    private func pass(_ writer: ScriptedFoldWriter = ScriptedFoldWriter(), _ episodes: SeenEpisodes? = nil) -> FoldPass {
        FoldPass(writer: writer, episodes: episodes)
    }

    @Test
    func aPassStartsAtTheHighMarkAndFoldsToTheLowOne() async throws {
        let conversation = HomeConversation(budget: FoldFixture.budget(4000))
        let writer = ScriptedFoldWriter()
        let episodes = SeenEpisodes()
        while !conversation.foldIsDue {
            #expect(await pass(writer).runIfDue(conversation, trigger: .idle) == nil)
            FoldFixture.exchange(conversation, "\(conversation.exchanges.count)")
        }
        let before = conversation.messages()
        let stored = conversation.turns.map(\.message.content)
        let record = try #require(await pass(writer, episodes).runIfDue(conversation, trigger: .idle))

        #expect(record.problem == nil)
        #expect(record.tokensBefore >= conversation.budget.highWaterTokens)
        #expect(record.tokensAfter <= conversation.budget.lowWaterTokens)
        #expect(conversation.historyTokens == record.tokensAfter)
        #expect(await writer.requests.count == 1)
        #expect(await episodes.folds == record.folds)
        // Oldest first, and no more than needed.
        #expect(conversation.state.folds.first?.coveredTurnIDs == conversation.exchanges[0].ids)
        #expect(conversation.state.folds.count < conversation.exchanges.count - 2)
        #expect(conversation.turns.map(\.message.content) == stored)
        // The newest exchanges are the same bytes.
        let tail = conversation.messages().suffix(4)
        #expect(FoldFixture.bytes(Array(tail)) == FoldFixture.bytes(Array(before.suffix(4))))
        #expect(record.earliestChangedMessage == 0)
        #expect(record.tokensReevaluated == record.tokensAfter)
    }

    @Test
    func everyFoldLeavesOneEpisodeInMemory() async throws {
        let database = MemoryDatabase()
        try database.openInMemory()
        let conversation = HomeConversation(budget: FoldFixture.budget(4000))
        while !conversation.foldIsDue { FoldFixture.exchange(conversation, "\(conversation.exchanges.count)") }
        let sink = MemoryFoldEpisodes(agentId: "fold-test", model: "m", database: database)
        _ = await FoldPass(writer: ScriptedFoldWriter(), episodes: sink).runIfDue(conversation, trigger: .idle)

        let stored = try database.loadEpisodes(agentId: "fold-test", days: 3650, limit: 100)
        let folds = conversation.state.folds
        #expect(!folds.isEmpty)
        #expect(Set(stored.map(\.summary)) == Set(folds.map(\.summary)))
        #expect(stored.count == folds.count)
        #expect(stored.allSatisfy { $0.conversationId == conversation.id.uuidString })
        #expect(Set(stored.map(\.decisions)) == Set(folds.map { $0.decisions.joined(separator: "\n") }))
    }

    @Test
    func longResultsFoldBeforeTheTurnsAroundThem() async throws {
        let conversation = HomeConversation(budget: FoldFixture.budget(4000))
        FoldFixture.exchange(conversation, "a")
        FoldFixture.exchange(conversation, "b", result: 2000)
        for label in ["c", "d", "e", "f"] { FoldFixture.exchange(conversation, label) }
        let before = conversation.messages()
        let writer = ScriptedFoldWriter()
        let record = await pass(writer).run(conversation, trigger: .pressure)
        #expect(record.resultFolds == [1])
        #expect(record.folds.isEmpty)
        #expect(await writer.requests.isEmpty)
        let after = conversation.messages()
        #expect(after.count == before.count)
        #expect(after[4].content?.hasPrefix("[Folded result R1 · web_search · ") == true)
        #expect(after[4].tool_call_id == "call_b")
        // Nothing before the result changed.
        #expect(record.earliestChangedMessage == 4)
        #expect(FoldFixture.bytes(Array(after[..<4])) == FoldFixture.bytes(Array(before[..<4])))
    }

    @Test
    func heldExchangesAndTheLiveTailNeverFold() async {
        let conversation = HomeConversation(budget: FoldFixture.budget(2000))
        for index in 0..<10 { FoldFixture.exchange(conversation, "\(index)") }
        let held: [(Int, FoldHold)] = [(0, .pendingApproval), (2, .unansweredQuestion), (3, .inFlightRun)]
        for (index, reason) in held { conversation.hold(conversation.exchanges[index].ids[1], for: reason) }
        let tail = FoldPlanner.liveTailStart(conversation.exchanges, budget: conversation.budget)
        #expect(tail <= 8)
        _ = await pass().run(conversation, trigger: .pressure)
        let covered = Set(conversation.state.folds.flatMap(\.coveredTurnIDs))
        #expect(!covered.isEmpty)
        for index in held.map(\.0) + Array(tail..<10) {
            #expect(covered.isDisjoint(with: conversation.exchanges[index].ids), "exchange \(index)")
        }
        // Once released, it may fold.
        conversation.release(conversation.exchanges[0].ids[1])
        #expect(
            FoldPlanner.foldable(
                conversation.exchanges, state: conversation.state, holds: conversation.holds, budget: conversation.budget
            ).contains(0))
    }

    @Test
    func settledTopicsFoldBeforeOlderOpenOnes() async {
        let conversation = HomeConversation(budget: FoldFixture.budget(3000))
        for index in 0..<12 { FoldFixture.exchange(conversation, "\(index)") }
        let writer = ScriptedFoldWriter { request, _ in
            let topics = request.exchanges.map { exchange in
                let open = exchange.index < 3 ? #"["still to do"]"# : "[]"
                return #"{"exchanges":[\#(exchange.index)],"title":"T\#(exchange.index)","summary":"S.","open_items":\#(open)}"#
            }
            return #"{"topics":[\#(topics.joined(separator: ","))]}"#
        }
        _ = await pass(writer).run(conversation, trigger: .idle)
        #expect(conversation.state.folds.first?.title == "T3")
        #expect(!conversation.state.folds.contains { $0.title == "T0" })
    }

    @Test
    func aReplyThatLosesAnExchangeIsRefusedAndNothingFolds() async {
        let conversation = HomeConversation(budget: FoldFixture.budget(2000))
        for index in 0..<10 { FoldFixture.exchange(conversation, "\(index)") }
        let before = FoldFixture.bytes(conversation.messages())
        let writer = ScriptedFoldWriter { request, _ in
            #"{"topics":[{"exchanges":[\#(request.exchanges[0].index)],"title":"T","summary":"S."}]}"#
        }
        let record = await pass(writer).run(conversation, trigger: .pressure)
        #expect(record.problem?.contains("no usable fold") == true)
        #expect(await writer.requests.count == 2)
        #expect(conversation.state.folds.isEmpty)
        #expect(record.earliestChangedByte == nil)
        #expect(FoldFixture.bytes(conversation.messages()) == before)

        // A first bad reply is asked for once more.
        let second = ScriptedFoldWriter { request, call in
            call == 1 ? "I can't do that." : ScriptedFoldWriter.onePerExchange(request)
        }
        #expect(await pass(second).run(conversation, trigger: .pressure).folds.isEmpty == false)
    }

    /// The whole history of a large budget in one call never finished.
    @Test
    func aPassAsksInPiecesAndAppliesThemTogether() async throws {
        let conversation = HomeConversation(budget: FoldFixture.budget(32000))
        while !conversation.foldIsDue { FoldFixture.exchange(conversation, "\(conversation.exchanges.count)") }
        let writer = ScriptedFoldWriter()
        let record = try #require(await pass(writer).runIfDue(conversation, trigger: .pressure))
        let requests = await writer.requests
        #expect(requests.count > 1)
        for request in requests {
            let offered = request.exchanges.flatMap(\.lines).reduce(0) { $0 + ContextBudgetManager.estimateTokens(for: $1) }
            #expect(offered <= conversation.budget.config.foldRequestTokens)
        }
        #expect(requests.flatMap { $0.exchanges.map(\.index) } == Array(0..<requests.reduce(0) { $0 + $1.exchanges.count }))
        // A later piece can continue a topic an earlier one began.
        #expect(requests[1].topics.count == requests[0].exchanges.count)
        #expect(record.problem == nil)
        #expect(record.tokensAfter <= conversation.budget.lowWaterTokens)
        #expect(conversation.state.passes.count == 1)
    }

    @Test
    func settledTopicsOfALaterPieceFoldBeforeOpenOnesOfAnEarlierOne() async {
        let conversation = HomeConversation(budget: FoldFixture.budget(3000) { $0.foldRequestTokens = 500 })
        for index in 0..<12 { FoldFixture.exchange(conversation, "\(index)") }
        let writer = ScriptedFoldWriter { request, _ in
            let topics = request.exchanges.map { exchange in
                let open = exchange.index < 2 ? #"["still to do"]"# : "[]"
                return #"{"exchanges":[\#(exchange.index)],"title":"T\#(exchange.index)","summary":"S.","open_items":\#(open)}"#
            }
            return #"{"topics":[\#(topics.joined(separator: ","))]}"#
        }
        _ = await pass(writer).run(conversation, trigger: .idle)
        #expect(await writer.requests.count > 1)
        #expect(conversation.state.folds.first?.title == "T2")
        #expect(!conversation.state.folds.contains { $0.title == "T0" })
    }

    @Test
    func aPieceThatFailsKeepsTheFoldsBeforeIt() async {
        let conversation = HomeConversation(budget: FoldFixture.budget(4000) { $0.foldRequestTokens = 500 })
        while !conversation.foldIsDue { FoldFixture.exchange(conversation, "\(conversation.exchanges.count)") }
        let writer = ScriptedFoldWriter { request, call in
            if call > 1 { throw CoreModelError.timedOut }
            return ScriptedFoldWriter.onePerExchange(request)
        }
        let record = await pass(writer).run(conversation, trigger: .pressure)
        #expect(await writer.requests.count == 2)
        #expect(record.problem?.contains("timedOut") == true)
        #expect(!record.folds.isEmpty)
        #expect(record.tokensAfter < record.tokensBefore)
    }

    @Test
    func aFailedPassIsNotRetriedUntilTheHistoryGrowsOrTheUserIsAway() async {
        let conversation = HomeConversation(budget: FoldFixture.budget(8000))
        while !conversation.foldIsDue { FoldFixture.exchange(conversation, "\(conversation.exchanges.count)") }
        let writer = ScriptedFoldWriter { _, _ in throw CoreModelError.timedOut }
        #expect(await pass(writer).runIfDue(conversation, trigger: .pressure)?.problem != nil)
        #expect(await pass(writer).runIfDue(conversation, trigger: .pressure) == nil)
        #expect(await writer.requests.count == 1)
        #expect(await pass(writer).runIfDue(conversation, trigger: .idle) != nil)

        let failedAt = conversation.historyTokens
        while conversation.historyTokens < failedAt + conversation.budget.retryGrowthTokens {
            #expect(await pass(writer).runIfDue(conversation, trigger: .pressure) == nil)
            FoldFixture.exchange(conversation, "\(conversation.exchanges.count)")
        }
        #expect(await pass().runIfDue(conversation, trigger: .pressure)?.problem == nil)
        #expect(!conversation.foldIsDue)
    }

    @Test
    func aLaterFoldJoinsItsTopicAndTheOlderStubShrinksOnlyWhenIdle() async throws {
        let conversation = HomeConversation(budget: FoldFixture.budget(2000))
        let writer = ScriptedFoldWriter { request, call in
            let all = request.exchanges.map { String($0.index) }.joined(separator: ",")
            return #"{"topics":[{"exchanges":[\#(all)],"continues":\#(call == 1 ? "null" : "1"),"title":"Trip","line":"Lisbon.","summary":"S\#(call)."}]}"#
        }
        for index in 0..<9 { FoldFixture.exchange(conversation, "\(index)") }
        _ = await pass(writer).run(conversation, trigger: .idle)
        for index in 9..<18 { FoldFixture.exchange(conversation, "\(index)") }
        _ = await pass(writer).run(conversation, trigger: .idle)
        try #require(conversation.state.folds.count == 2)
        #expect(conversation.state.folds[0].topicID == conversation.state.folds[1].topicID)
        #expect(conversation.state.topics.map(\.number) == [2])
        #expect(await writer.requests[1].topics.map(\.number) == [1])
        #expect(conversation.messages()[0].content?.contains("S1.") == true)

        #expect(FoldPass.idleRebuild(conversation))
        #expect(conversation.messages()[0].content == "[Folded topic F1 · Trip · \(conversation.state.folds[0].coveredTurnIDs.count) messages] Lisbon.")
        #expect(conversation.messages()[1].content?.contains("S2.") == true)
        #expect(!FoldPass.idleRebuild(conversation), "nothing is left to change")
    }

    @Test
    func settledFoldsShrinkWithAgeAndOpenOnesStay() {
        let conversation = HomeConversation(budget: FoldFixture.budget(2000))
        for index in 0..<3 { FoldFixture.exchange(conversation, "\(index)") }
        func fold(_ number: Int, open: [String]) -> TopicFold {
            TopicFold(
                id: UUID(), number: number, topicID: UUID(), title: "T\(number)", line: "L.", summary: "S.", decisions: [],
                openItems: open, references: [], coveredTurnIDs: conversation.exchanges[number - 1].ids, createdInPass: 1)
        }
        func after(passes: Int) -> [FoldDepth] {
            var state = FoldState()
            state.folds = [fold(1, open: []), fold(2, open: ["call back"])]
            state.passes = (1...passes).map {
                FoldPassRecord(number: $0, trigger: .idle, at: Date(), tokensBefore: 0, tokensAfter: 0)
            }
            _ = conversation.apply(state)
            FoldPass.idleRebuild(conversation)
            return conversation.state.folds.map(\.depth)
        }
        let config = conversation.budget.config
        #expect(after(passes: 1) == [.summary, .summary])
        #expect(after(passes: 1 + config.titleAfterPasses) == [.title, .summary])
        #expect(after(passes: 1 + config.outOfContextAfterPasses) == [.outOfContext, .summary])
        // Gone from the prompt, still readable.
        #expect(conversation.messages().first?.content?.contains("T2") == true)
        #expect(conversation.state.fold(number: 1) != nil)
    }

    @Test
    func foldsPersistAndRenderTheSameBytesAfterAReload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("folds-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FoldStore(directory: directory)
        let conversation = HomeConversation(budget: FoldFixture.budget(2000), store: store)
        FoldFixture.exchange(conversation, "long", result: 900)
        for index in 0..<9 { FoldFixture.exchange(conversation, "\(index)") }
        _ = await pass().run(conversation, trigger: .idle)
        let reloaded = HomeConversation(
            id: conversation.id, budget: conversation.budget, turns: conversation.turns, store: store)
        #expect(reloaded.state == conversation.state)
        #expect(FoldFixture.bytes(reloaded.messages()) == FoldFixture.bytes(conversation.messages()))
        // Pointers only: no message text is stored.
        let file = try String(
            contentsOf: directory.appendingPathComponent("\(conversation.id.uuidString).json"), encoding: .utf8)
        #expect(!file.contains("word word"))
    }

    @Test
    func aFoldAndItsEpisodeCarryTheSameContent() {
        let fold = TopicFold(
            id: UUID(), number: 1, topicID: UUID(), title: "Trip", line: "L.", summary: "Going to Lisbon.",
            decisions: ["Fly on 3 May"], openItems: ["Book the hotel"], references: [], coveredTurnIDs: [], createdInPass: 1)
        let id = UUID()
        let episode = MemoryFoldEpisodes.episode(fold, conversation: id, agentId: "a", model: "m", at: Date())
        #expect(episode.summary == fold.summary)
        #expect(episode.topicsCSV == "Trip")
        #expect(episode.decisions == "Fly on 3 May")
        #expect(episode.actionItems == "Book the hotel")
        #expect(episode.conversationId == id.uuidString)
    }

    @Test
    func stubsAreShortenedInAPassOnlyWhenNothingElseIsLeft() {
        func fold(_ number: Int, topic: UUID = UUID(), open: [String] = [], depth: FoldDepth = .summary) -> TopicFold {
            TopicFold(
                id: UUID(), number: number, topicID: topic, title: "T", line: "L.", summary: "S.", decisions: [],
                openItems: open, references: [], coveredTurnIDs: [], createdInPass: 1, depth: depth)
        }
        let topic = UUID()
        var state = FoldState()
        state.folds = [fold(1, open: ["x"]), fold(2), fold(3, topic: topic, open: ["y"]), fold(4, topic: topic)]
        var order: [String] = []
        while let (index, depth) = FoldPlanner.nextToShorten(state) {
            state.folds[index].depth = depth
            order.append("\(state.folds[index].handle) \(depth)")
        }
        #expect(
            order == [
                "F3 title", "F2 title", "F4 title", "F2 outOfContext", "F3 outOfContext", "F4 outOfContext", "F1 title",
            ])
    }

    /// Stubs pile up over a long conversation. The history must stay inside
    /// its budget, and a pass must buy enough room that the next is not due
    /// a turn later.
    @Test(arguments: [25, 0])
    func aThousandExchangesStayInBudgetWithoutConstantPasses(idleEvery: Int) async {
        let conversation = HomeConversation(budget: FoldFixture.budget(32000))
        let writer = ScriptedFoldWriter { request, _ in
            // Eight topics that keep coming back, each fold as long as a real one.
            let known = Dictionary(request.topics.map { ($0.title, $0.number) }, uniquingKeysWith: { _, b in b })
            let topics = Dictionary(grouping: request.exchanges.map(\.index)) { $0 / 3 % 8 }.sorted { $0.key < $1.key }
            let entries = topics.map { topic, exchanges in
                let words = String(repeating: "word ", count: 60)
                let earlier = known["T\(topic)"].map(String.init) ?? "null"
                return #"{"exchanges":\#(exchanges),"continues":\#(earlier),"title":"T\#(topic)","line":"Line.","summary":"\#(words)","decisions":["\#(words)"],"open_items":[]}"#
            }
            return #"{"topics":[\#(entries.joined(separator: ","))]}"#
        }
        let pass = FoldPass(writer: writer, episodes: nil)
        var highest = 0
        for index in 1...1000 {
            FoldFixture.exchange(conversation, "\(index)", tokens: 200)
            highest = max(highest, conversation.historyTokens)
            let isIdle = idleEvery > 0 && index % idleEvery == 0
            await pass.runIfDue(conversation, trigger: isIdle ? .idle : .pressure)
            if isIdle { FoldPass.idleRebuild(conversation) }
        }
        let passes = conversation.state.passes
        #expect(highest <= conversation.budget.historyTokens)
        #expect(passes.count <= 40)
    }
}
