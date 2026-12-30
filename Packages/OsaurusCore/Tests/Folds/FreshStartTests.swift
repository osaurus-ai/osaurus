//
//  FreshStartTests.swift
//
//  Saving as a topic: the context clears at once, and the summary follows
//  without changing anything already sent.
//

import Foundation
import Testing

@testable import OsaurusCore

/// Names every topic "Saved N", and waits before each reply until opened.
actor GatedTopicWriter: FoldWriter {
    private(set) var requests: [FoldRequest] = []
    private var isOpen: Bool
    private var fails: Bool

    init(isOpen: Bool = true, fails: Bool = false) {
        self.isOpen = isOpen
        self.fails = fails
    }

    func open() { isOpen = true }
    func recover() { fails = false }

    func write(_ request: FoldRequest, config: FoldConfig) async throws -> String {
        requests.append(request)
        let number = requests.count
        while !isOpen { try await Task.sleep(for: .milliseconds(2)) }
        if fails { throw CoreModelError.timedOut }
        guard request.isOneTopic else { return ScriptedFoldWriter.onePerExchange(request) }
        let indices = request.exchanges.map { String($0.index) }.joined(separator: ",")
        return """
            {"topics": [{"exchanges": [\(indices)], "continues": \(request.topics.first.map { String($0.number) } ?? "null"),
             "title": "Saved \(number)", "line": "Line \(number).", "summary": "Summary \(number).",
             "decisions": ["Decision \(number)"], "open_items": [], "references": [], "still_active": false}]}
            """
    }
}

/// A chat's turns on a `HomeThread`, sent as `ChatSession` sends them.
@MainActor
final class ThreadFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fresh-start-\(UUID().uuidString)")
    let id: UUID
    let budget: FoldBudget
    let writer: any FoldWriter
    let episodes = SeenEpisodes()
    private(set) var thread: HomeThread
    var turns: [ChatTurn] = []
    /// What each message was sent with.
    private(set) var requests: [[Data]] = []

    init(writer: any FoldWriter, budget: Int = 8000, id: UUID = UUID(), state: FoldState? = nil) throws {
        self.id = id
        self.budget = FoldFixture.budget(budget)
        self.writer = writer
        if let state { try FoldStore(directory: directory).save(state, for: id) }
        thread = Self.thread(id, self.budget, directory, writer, episodes)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private static func thread(
        _ id: UUID, _ budget: FoldBudget, _ directory: URL, _ writer: any FoldWriter, _ episodes: SeenEpisodes
    ) -> HomeThread {
        let thread = HomeThread(
            conversation: HomeConversation(id: id, budget: budget, store: FoldStore(directory: directory)), model: "fixture",
            contextWindow: 0, pass: FoldPass(writer: writer, episodes: episodes), recall: FixedRecall(scores: [:]),
            attachments: FoldAttachmentStore(directory: directory))
        thread.checksForIdle = false
        return thread
    }

    var state: FoldState { thread.conversation.state }
    var stubs: [String] { thread.conversation.messages().compactMap(\.content).filter { $0.hasPrefix("[Folded topic") } }

    /// As after a relaunch.
    func reopen() {
        thread.stop()
        thread = Self.thread(id, budget, directory, writer, episodes)
        sync()
    }

    func sync(before turn: ChatTurn? = nil) {
        let sent = turn.flatMap { turn in turns.firstIndex { $0.id == turn.id } }.map { Array(turns[..<$0]) } ?? turns
        thread.sync(sent, existing: Set(turns.map(\.id))) { ChatMessage(role: $0.role.rawValue, content: $0.content) }
    }

    func begin(_ text: String) async {
        let user = ChatTurn(role: .user, content: text)
        turns.append(user)
        sync(before: user)
        await thread.messageArrived(text, turnID: user.id)
        sync()
        requests.append(thread.conversation.messages().map(HomeConversation.rendered))
    }

    func end(_ reply: String = "Fine.") {
        turns.append(ChatTurn(role: .assistant, content: reply))
        sync()
        thread.turnEnded()
    }

    func exchange(_ text: String, _ reply: String = "Fine.") async {
        await begin(text)
        end(reply)
    }

    func save() { thread.saveAsTopic(turns) }

    @discardableResult
    func discard() -> Set<UUID> { drop(thread.discard(turns)) }

    @discardableResult
    func delete(_ topic: TopicFold) -> Set<UUID> { drop(thread.delete(topic)) }

    private func drop(_ gone: Set<UUID>) -> Set<UUID> {
        turns.removeAll { gone.contains($0.id) }
        sync()
        return gone
    }

    /// Lets the folds under way finish.
    func settled() async { await thread.settled() }

    func saved() async throws {
        for _ in 0..<5000 where thread.conversation.savingFold != nil { try await Task.sleep(for: .milliseconds(2)) }
        try #require(thread.conversation.savingFold == nil)
    }

    /// Memory gets the topic's episode on its own time.
    func remembered(_ folds: [Int]) async throws -> Bool {
        for _ in 0..<2000 where await episodes.folds != folds { try await Task.sleep(for: .milliseconds(2)) }
        return await episodes.folds == folds
    }

    /// Whether every request from `first` on extends the one before.
    func extends(from first: Int) -> Bool {
        zip(requests[first...], requests[(first + 1)...]).allSatisfy { Array($1.prefix($0.count)) == $0 }
    }
}

@MainActor
struct FreshStartTests {
    @Test func theContextClearsAtOnceAndTheSummaryComesLaterWithTheNextMessage() async throws {
        let writer = GatedTopicWriter(isOpen: false)
        let chat = try ThreadFixture(writer: writer)
        for text in ["Plan a trip to Lisbon.", "In May.", "Two people."] { await chat.exchange(text) }
        chat.save()
        // Nothing was waited for.
        let saved = try #require(chat.state.folds.first)
        #expect(chat.state.folds.count == 1 && saved.isSaving == true && saved.title == "Plan a trip to Lisbon.")
        #expect(saved.coveredTurnIDs == chat.turns.map(\.id))
        #expect(chat.thread.conversation.messages().count == 1)
        #expect(chat.thread.folds == chat.state.folds)
        let placeholder = try #require(chat.stubs.first)

        await chat.exchange("What is a good name for a cat?")
        await writer.open()
        try await chat.saved()
        #expect(chat.state.folds[0].title.hasPrefix("Saved"))
        #expect(chat.thread.folds == chat.state.folds)
        #expect(chat.stubs == [placeholder])
        #expect(try await chat.remembered([1]))

        await chat.exchange("And for a dog?")
        await chat.exchange("And for a fish?")
        #expect(chat.extends(from: 3))
        #expect(chat.stubs == [placeholder])
        func carrying() -> Int { chat.thread.conversation.messages().count { $0.content?.contains("Decision") == true } }
        #expect(carrying() == 1, "the summary goes with one message, once")
        let sent = chat.thread.conversation.messages()
        #expect(sent[3].content?.contains("[Earlier topic F1 · Saved") == true)

        // The next change to the prompt moves it into the stub.
        #expect(FoldPass.idleRebuild(chat.thread.conversation))
        #expect(chat.stubs[0].hasPrefix("[Folded topic F1 · Saved") && chat.stubs[0].contains("Decision"))
        #expect(carrying() == 1)
        #expect(!FoldPass.idleRebuild(chat.thread.conversation))
    }

    @Test func aMessageDoesNotWaitForTheSummaryAndAFailedOneIsWrittenAgain() async throws {
        let writer = GatedTopicWriter(fails: true)
        let chat = try ThreadFixture(writer: writer)
        await chat.exchange("Plan a trip.")
        chat.save()
        for _ in 0..<5000 where await writer.requests.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        await chat.begin("Something else.")
        #expect(chat.thread.conversation.savingFold != nil)
        await writer.recover()
        chat.end()
        try await chat.saved()
        #expect(await writer.requests.count >= 2)
    }

    @Test func aSummaryThatWasNotWrittenIsWrittenAfterARelaunch() async throws {
        let writer = GatedTopicWriter(isOpen: false)
        let chat = try ThreadFixture(writer: writer)
        await chat.exchange("Plan a trip.")
        chat.save()
        chat.reopen()
        await writer.open()
        #expect(chat.thread.conversation.savingFold != nil)
        chat.thread.resumeSaving()
        try await chat.saved()
        #expect(chat.state.folds.count == 1 && chat.state.folds[0].summary.hasPrefix("Summary"))
    }

    @Test func topicsThatFoldedOnTheirOwnStayAndOnlyTheRestIsFiled() async throws {
        let writer = GatedTopicWriter()
        let chat = try ThreadFixture(writer: writer, budget: 4000)
        while chat.state.folds.isEmpty {
            await chat.exchange(FoldFixture.text("question", tokens: 100), FoldFixture.text("answer", tokens: 100))
            try await Task.sleep(for: .milliseconds(5))
            try #require(chat.turns.count < 200)
        }
        let automatic = chat.state.folds
        chat.save()
        #expect(chat.state.folds.count == automatic.count + 1)
        #expect(zip(chat.state.folds, automatic).allSatisfy { $0.id == $1.id && $0.coveredTurnIDs == $1.coveredTurnIDs })
        #expect(Set(chat.state.folds.flatMap(\.coveredTurnIDs)) == Set(chat.turns.map(\.id)))
        #expect(chat.state.filed == Set(chat.turns.map(\.id)) && chat.thread.segment == 1)
        try await chat.saved()

        // No later turn joins a topic from before the fresh start.
        let before = await writer.requests.count
        let folds = chat.state.folds.count
        while chat.state.folds.count == folds {
            await chat.exchange(FoldFixture.text("later", tokens: 100), FoldFixture.text("answer", tokens: 100))
            try await Task.sleep(for: .milliseconds(5))
            try #require(chat.turns.count < 400)
        }
        #expect(await writer.requests.dropFirst(before).allSatisfy { request in
            request.topics.allSatisfy { $0.number > folds }
        })
        #expect(chat.state.folds.prefix(folds).map(\.coveredTurnIDs).flatMap(\.self).count == chat.state.filed?.count)

        // Everything is filed: saving again only files what came since.
        chat.save()
        #expect(chat.thread.segment == 2)
        chat.save()
        #expect(chat.thread.segment == 2)
    }

    @Test func aRenameShowsAtOnceAndReachesThePromptAtTheNextFold() async throws {
        let writer = GatedTopicWriter(isOpen: false)
        let chat = try ThreadFixture(writer: writer)
        await chat.exchange("Plan a trip.")
        chat.save()
        chat.thread.rename(chat.state.folds[0], to: "Lisbon in May")
        #expect(chat.thread.folds[0].title == "Lisbon in May")
        await chat.exchange("Something else.")
        await writer.open()
        try await chat.saved()
        #expect(chat.thread.folds[0].title == "Lisbon in May", "the summary doesn't rename it")
        chat.thread.rename(chat.state.folds[0], to: "Portugal")
        await chat.exchange("One more.")
        #expect(chat.extends(from: 1))
        #expect(!chat.stubs[0].contains("Portugal"))
        #expect(FoldPass.idleRebuild(chat.thread.conversation))
        #expect(chat.stubs[0].hasPrefix("[Folded topic F1 · Portugal · "))
        chat.reopen()
        #expect(chat.thread.folds[0].title == "Portugal")
    }

    @Test func aLongTopicTakesSeveralCallsAndIsOneTopic() async throws {
        let writer = GatedTopicWriter()
        let chat = try ThreadFixture(writer: writer, budget: 100_000)
        for index in 0..<30 {
            await chat.exchange(FoldFixture.text("question \(index)", tokens: 500), FoldFixture.text("answer", tokens: 500))
        }
        chat.save()
        try await chat.saved()
        let calls = await writer.requests.count
        #expect(calls > 1)
        #expect(await writer.requests.flatMap { $0.exchanges.map(\.index) } == Array(0..<30))
        let fold = try #require(chat.state.folds.first)
        #expect(chat.state.folds.count == 1 && fold.title == "Saved \(calls)" && fold.pieces.count == calls)
        #expect(fold.pieces.map(\.summary) == (1...calls).map { "Summary \($0)." })
        #expect(try await chat.remembered([1]))
    }

    @Test func itsSummaryCannotBeReadBeforeItIsWrittenButItsTurnsCan() async throws {
        let chat = try ThreadFixture(writer: GatedTopicWriter(isOpen: false))
        await chat.exchange("Plan a trip to Lisbon.")
        chat.save()
        let conversation = chat.thread.conversation
        let read = try await FoldReader.read("F1", level: .turns, query: nil, part: nil, in: conversation)
        #expect(read.text.contains("Lisbon"))
        await #expect(throws: FoldReader.ReadError.notWritten) {
            try await FoldReader.read("F1", level: .summary, query: nil, part: nil, in: conversation)
        }
    }

    @Test func topicsFromBeforeThisCountAsFiled() async throws {
        let turns = (0..<4).map { ChatTurn(role: $0 % 2 == 0 ? .user : .assistant, content: "Turn \($0)") }
        // As an earlier build wrote it.
        let old = """
            {"droppedUnpackTurnIDs": [], "passes": [], "resultFolds": [], "folds": [{"id": "\(UUID())", "number": 1,
             "topicID": "\(UUID())", "title": "Trip", "line": "L", "summary": "S", "decisions": [], "openItems": [],
             "references": [], "coveredTurnIDs": ["\(turns[0].id)", "\(turns[1].id)"], "createdInPass": 1, "depth": 0}]}
            """
        let state = try JSONDecoder().decode(FoldState.self, from: Data(old.utf8))
        let chat = try ThreadFixture(writer: GatedTopicWriter(isOpen: false), state: state)
        chat.turns = turns
        chat.sync()
        #expect(chat.state.filed == Set(turns[0..<2].map(\.id)))
        #expect(chat.state.unrecordedUntil == turns[3].createdAt)
        chat.reopen()
        #expect(chat.state.filed?.count == 2, "it is decided once")
        chat.save()
        #expect(chat.state.folds.map(\.coveredTurnIDs) == [turns[0..<2].map(\.id), turns[2..<4].map(\.id)])

        let new = try ThreadFixture(writer: GatedTopicWriter(isOpen: false))
        await new.exchange("Hello.")
        #expect(new.state.filed == [] && new.state.unrecordedUntil == nil)
    }

    @Test func aSavedSummaryStaysInViewAfterTheNextFreshStart() async throws {
        let chat = try ThreadFixture(writer: GatedTopicWriter())
        await chat.exchange("Plan a trip to Lisbon.")
        chat.save()
        try await chat.saved()
        // This message carries the summary, and is filed next.
        await chat.exchange("Name the boat.")
        #expect(chat.stubs.first?.contains("Summary 1.") == false)
        chat.save()
        #expect(chat.stubs.first?.contains("Summary 1.") == true)
        try await chat.saved()
        await chat.exchange("Find a dentist.")
        chat.discard()
        #expect(chat.stubs.count == 2 && chat.stubs[1].contains("Summary 2."))
        let first = chat.requests.count
        for text in ["What is new?", "And now?"] { await chat.exchange(text) }
        #expect(chat.extends(from: first))
    }

    // MARK: Discard

    @Test func discardTakesWhatFoldedFromItAndKeepsSavedTopics() async throws {
        let chat = try ThreadFixture(writer: GatedTopicWriter(), budget: 3000)
        for text in ["Plan a trip to Lisbon.", "In May."] { await chat.exchange(text) }
        chat.save()
        try await chat.saved()
        let kept = chat.turns.map(\.id)
        // Enough for folds of its own.
        for index in 0..<14 {
            await chat.exchange("Question \(index)? " + String(repeating: "word ", count: 120), String(repeating: "reply ", count: 120))
            await chat.settled()
        }
        let folded = chat.state.folds.count
        #expect(folded > 1, "nothing folded on its own")
        let last = try #require(chat.state.folds.map(\.number).max())
        chat.discard()
        #expect(chat.turns.map(\.id) == kept)
        #expect(chat.state.folds.map(\.coveredTurnIDs) == [kept])
        #expect(chat.state.resultFolds.isEmpty && chat.state.filed == Set(kept))
        #expect(chat.thread.folds == chat.state.folds && chat.stubs.count == 1)
        await #expect(throws: FoldReader.ReadError.unknown(["F1"])) {
            try await FoldReader.read("F\(last)", level: .summary, query: nil, part: nil, in: chat.thread.conversation)
        }

        // Requests extend each other again, and no handle means two topics.
        let first = chat.requests.count
        for text in ["What is new?", "And now?"] { await chat.exchange(text) }
        #expect(chat.extends(from: first))
        chat.save()
        #expect(chat.state.folds.last?.number == last + 1)
        chat.reopen()
        #expect(chat.state.folds.count == 2)
    }

    @Test func discardLeavesAnOlderTopicWhatItHadBefore() {
        let (old, new) = ([UUID(), UUID()], [UUID(), UUID()])
        func fold(_ covered: [UUID], _ name: String) -> TopicFold {
            TopicFold(
                id: UUID(), number: 1, topicID: UUID(), title: name, line: name, summary: name + " summary.", decisions: [name],
                openItems: [], references: [], coveredTurnIDs: covered, createdInPass: 1)
        }
        let order = Dictionary(uniqueKeysWithValues: (old + new).enumerated().map { ($1, $0) })
        let both = fold(old, "Old").joined(with: fold(new, "New"), order: order, stubCharacters: 1000)
        #expect(both.coveredTurnIDs == old + new && both.fullDetails.contains("New"))
        let left = both.without(Set(new))
        #expect(left?.coveredTurnIDs == old && left?.summary == "Old summary." && left?.earlier == nil)
        #expect(left?.fullDetails.contains("New") == false)
        #expect(both.without(Set(old + new)) == nil)
        #expect(both.without([UUID()]) == both)
    }

    @Test func discardRightAfterASaveHasNothingToTake() async throws {
        let chat = try ThreadFixture(writer: GatedTopicWriter(isOpen: false))
        await chat.exchange("Plan a trip to Lisbon.")
        chat.save()
        #expect(chat.discard().isEmpty && chat.turns.count == 2)
        // A summary that is still being written isn't lost by a later discard.
        await chat.exchange("Something else.")
        #expect(chat.discard().count == 2)
        #expect(chat.state.folds.first?.isSaving == true)
        await (chat.writer as? GatedTopicWriter)?.open()
        try await chat.saved()
        #expect(chat.state.folds.first?.title.hasPrefix("Saved") == true)
    }

    // MARK: Delete

    @Test func aDeletedTopicIsGoneAndTheOthersStay() async throws {
        let chat = try ThreadFixture(writer: GatedTopicWriter())
        for text in ["Plan a trip to Lisbon.", "Name the boat.", "Find a dentist."] {
            await chat.exchange(text)
            chat.save()
            try await chat.saved()
        }
        // This message brings the three summaries along.
        await chat.exchange("What is new?")
        #expect(chat.thread.conversation.messages().compactMap(\.content).joined().contains("Summary 2."))
        let boat = chat.state.folds[1]
        let first = chat.requests.count
        #expect(chat.delete(boat) == Set(boat.coveredTurnIDs))
        #expect(chat.turns.count == 6)
        #expect(chat.state.folds.map(\.number) == [1, 3] && chat.thread.folds.count == 2)
        #expect(HomeThread.topics(of: chat.id).map(\.number) == [1, 3])
        let sent = chat.thread.conversation.messages().compactMap(\.content).joined()
        #expect(!sent.contains("Summary 2.") && !sent.contains("F2"))
        #expect(sent.contains("Summary 1.") && sent.contains("Summary 3."))
        await #expect(throws: FoldReader.ReadError.unknown(["F1", "F3"])) {
            try await FoldReader.read("F2", level: .turns, query: nil, part: nil, in: chat.thread.conversation)
        }
        for text in ["And now?", "And then?"] { await chat.exchange(text) }
        #expect(chat.extends(from: first))
        chat.reopen()
        #expect(chat.state.folds.map(\.number) == [1, 3])
        #expect(!chat.thread.conversation.messages().compactMap(\.content).joined().contains("Summary 2."))

        // The newest one's handle isn't given out again.
        chat.delete(chat.state.folds[1])
        chat.save()
        #expect(chat.state.folds.map(\.number) == [1, 4])
    }

    @Test func aTopicCanGoWhileItsSummaryIsWritten() async throws {
        let writer = GatedTopicWriter(isOpen: false)
        let chat = try ThreadFixture(writer: writer)
        await chat.exchange("Plan a trip to Lisbon.")
        chat.save()
        chat.delete(try #require(chat.state.folds.first))
        await writer.open()
        await chat.settled()
        #expect(chat.state.folds.isEmpty && chat.turns.isEmpty)
        #expect(await chat.episodes.folds.isEmpty)
    }

    @Test func attachedTextLosesOnlyTheDeletedTopic() {
        func block(_ handle: String) -> String { "[Earlier topic \(handle) · T]\nBody \(handle)\n[End of earlier topic]" }
        let all = ["F1", "F2", "F12"].map(block).joined(separator: "\n")
        #expect(FoldUnpacker.removing(["F1"], from: all) == ["F2", "F12"].map(block).joined(separator: "\n"))
        #expect(FoldUnpacker.removing(["F2"], from: all) == ["F1", "F12"].map(block).joined(separator: "\n"))
        #expect(FoldUnpacker.removing(["F12", "F1", "F2"], from: all) == nil)
        #expect(FoldUnpacker.removing(["F3"], from: all) == all)
    }
}
