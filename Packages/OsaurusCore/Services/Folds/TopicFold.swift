//
//  TopicFold.swift
//  osaurus
//
//  What a fold pass leaves behind in an agent-mode conversation. A fold
//  points at the turns it covers and never holds their text; the transcript
//  is not edited. The same fold always renders to the same stub.
//

import Foundation

struct FoldReference: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable, CaseIterable {
        case file, artifact, run, config, link
    }

    let kind: Kind
    let label: String
}

/// How much of a fold is in the prompt. Shrinks at an idle rebuild, or in a
/// pass that has nothing else left to fold.
enum FoldDepth: Int, Codable, Sendable, Comparable {
    case summary, title, outOfContext

    static func < (a: FoldDepth, b: FoldDepth) -> Bool { a.rawValue < b.rawValue }
}

struct TopicFold: Codable, Sendable, Equatable, Identifiable {
    let id: UUID
    /// The short handle the Orchestrator reads and names, counted per
    /// conversation: `F1`, `F2`.
    let number: Int
    /// Folds a direct pass writes can share a topic; the background pass joins
    /// them.
    let topicID: UUID
    var title: String
    /// One line, for the title depth.
    var line: String
    var summary: String
    var decisions: [String]
    var openItems: [String]
    var references: [FoldReference]
    /// In transcript order, whole exchanges only. Topics interleave, so these
    /// need not be next to each other; the stub stands where the first one was.
    var coveredTurnIDs: [UUID]
    let createdInPass: Int
    var depth: FoldDepth = .summary
    /// What earlier calls wrote about the topic, oldest first; the fields
    /// above are the newest. Nil for a fold that was never joined.
    var earlier: [FoldPiece]?
    /// The user has started fresh since, so no later turn joins it.
    var isClosed: Bool?
    /// The user saved it and its summary isn't written yet.
    var isSaving: Bool?
    /// Its summary came after its stub was sent, and no message carries it yet.
    var isUnannounced: Bool?
    /// The user named it, so no model does.
    var isRenamed: Bool?
    /// The stub as it was sent, when the fold has changed since. Kept until
    /// the next pass or idle rebuild, so nothing already sent changes.
    var sentStub: String?

    var handle: String { "F\(number)" }

    /// What stands in for the covered turns; nil once out of context.
    var stub: String? {
        if let sentStub, depth != .outOfContext { return sentStub }
        let head = "[Folded topic \(handle) · \(title) · \(coveredTurnIDs.count) messages]"
        switch depth {
        case .summary: return head + "\n" + details
        case .title: return head + " " + line
        case .outOfContext: return nil
        }
    }

    /// Summary, decisions, open items, and references.
    var details: String { Self.render(earlier ?? [], newest: newestPiece) }
}

/// One line that stands in for a long tool result while its turn stays.
struct ResultFold: Codable, Sendable, Equatable {
    let number: Int
    let turnID: UUID
    let tool: String
    let characters: Int

    var handle: String { "R\(number)" }
    var stub: String { "[Folded result \(handle) · \(tool) · \(characters) characters]" }
}

/// One fold pass, for the log.
struct FoldPassRecord: Codable, Sendable, Equatable {
    enum Trigger: String, Codable, Sendable {
        case idle, pressure
    }

    let number: Int
    let trigger: Trigger
    let at: Date
    let tokensBefore: Int
    var tokensAfter: Int
    var folds: [Int] = []
    /// What the fold calls wrote for them, when they were joined by topic.
    var pieces: Int?
    var resultFolds: [Int] = []
    var droppedUnpacks = 0
    /// Older stubs this pass had to shorten.
    var shortenedStubs = 0
    /// Where the rendered history first differs from the one before; nil when
    /// nothing changed.
    var earliestChangedMessage: Int?
    var earliestChangedByte: Int?
    /// Tokens after that point, which the next request evaluates again.
    var tokensReevaluated = 0
    /// Spent writing and applying it.
    var seconds = 0.0
    /// How much of that the user waited for.
    var waitedSeconds: Double?
    /// Its folds were written ahead of it, and how many calls a message
    /// stopped meanwhile.
    var isPrepared: Bool?
    var cancelledCalls: Int?
    /// Why the pass stopped above its low-water mark.
    var problem: String?
}

/// Everything folding knows about one conversation.
struct FoldState: Codable, Sendable, Equatable {
    var folds: [TopicFold] = []
    var resultFolds: [ResultFold] = []
    /// Turns whose unpacked fold content is no longer sent.
    var droppedUnpackTurnIDs: Set<UUID> = []
    var passes: [FoldPassRecord] = []
    /// Turns from before the newest fresh start, and those of topics that
    /// were there before the user could start fresh. Nil until a build that
    /// tracks them has read the conversation.
    var filed: Set<UUID>?
    /// How often the user has started fresh.
    var freshStarts: Int?
    /// Turns up to here are from a build that didn't record what memory kept
    /// of them.
    var unrecordedUntil: Date?
    /// The highest number any topic has had, once one was removed, so its
    /// handle never comes to mean another.
    var lastNumber: Int?

    func fold(number: Int) -> TopicFold? { folds.first { $0.number == number } }

    /// The newest fold of each topic, oldest topic first.
    var topics: [TopicFold] {
        var order: [UUID] = []
        var newest: [UUID: TopicFold] = [:]
        for fold in folds {
            if newest[fold.topicID] == nil { order.append(fold.topicID) }
            newest[fold.topicID] = fold
        }
        return order.compactMap { newest[$0] }
    }
}

/// Keeps `FoldState` on disk, one file per conversation.
struct FoldStore: Sendable {
    let directory: URL

    init(directory: URL = OsaurusPaths.orchestratorFoldsDirectory()) {
        self.directory = directory
    }

    private func file(_ conversation: UUID) -> URL {
        directory.appendingPathComponent("\(conversation.uuidString).json")
    }

    func load(_ conversation: UUID) -> FoldState {
        guard let data = try? Data(contentsOf: file(conversation)) else { return FoldState() }
        return (try? JSONDecoder().decode(FoldState.self, from: data)) ?? FoldState()
    }

    func remove(_ conversation: UUID) { try? FileManager.default.removeItem(at: file(conversation)) }

    func save(_ state: FoldState, for conversation: UUID) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(state).write(to: file(conversation), options: .atomic)
    }
}
