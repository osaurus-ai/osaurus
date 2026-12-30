//
//  TopicFoldJoin.swift
//  osaurus
//
//  Joins the folds of one topic, so it has one fold and one stub however many
//  calls wrote it. No piece is lost: the stub shows the newest ones that fit,
//  and `read_fold` and the host's unpacking reach the rest.
//

import Foundation

/// What one fold call wrote about a topic, kept once a newer one continues it.
struct FoldPiece: Codable, Sendable, Equatable {
    /// How much of it the stub shows. Decided when the fold is joined, so the
    /// same fold always renders to the same bytes.
    enum Shown: String, Codable, Sendable {
        case full
        /// Its line and its decisions.
        case line
        case hidden
    }

    /// The last turn it covers, which orders the pieces.
    let lastTurnID: UUID?
    let line: String
    let summary: String
    let decisions: [String]
    let openItems: [String]
    let references: [FoldReference]
    var shown = Shown.full

    var details: String { TopicFold.details(summary, decisions: decisions, open: openItems, references: references) }

    fileprivate func characters(_ shown: Shown) -> Int {
        switch shown {
        case .full: details.count
        case .line: line.count + decisions.reduce(0) { $0 + $1.count }
        case .hidden: 0
        }
    }
}

extension TopicFold {
    /// This fold's own text as a piece, without its earlier ones.
    var newestPiece: FoldPiece {
        FoldPiece(
            lastTurnID: coveredTurnIDs.last, line: line, summary: summary, decisions: decisions, openItems: openItems,
            references: references)
    }

    /// Oldest first.
    var pieces: [FoldPiece] { (earlier ?? []) + [newestPiece] }

    /// The summaries its memory episodes may have: a pass leaves one for all
    /// it adds to the topic, whichever pieces those were.
    var episodeSummaries: Set<String> {
        let summaries = pieces.map(\.summary)
        return Set(summaries.indices.flatMap { first in
            (first ..< summaries.count).map { summaries[first ... $0].joined(separator: "\n") }
        })
    }

    /// Everything written about the topic, whatever the stub shows.
    var fullDetails: String { Self.render(all: pieces) }

    /// Whether the prompt lacks part of what was written about the topic.
    var isPartlyHidden: Bool { depth > .summary || earlier?.contains { $0.shown != .full } == true }

    static func render(all pieces: [FoldPiece]) -> String {
        guard let newest = pieces.last else { return "" }
        return render(pieces.dropLast().map { piece in
            var piece = piece
            piece.shown = .full
            return piece
        }, newest: newest)
    }

    static func details(_ summary: String, decisions: [String], open: [String], earlierOpen: [String] = [], references: [FoldReference]) -> String {
        func list(_ heading: String, _ items: [String]) -> String {
            items.isEmpty ? "" : "\n\(heading):\n" + items.map { "- " + $0 }.joined(separator: "\n")
        }
        return summary + list("Decided", decisions) + list("Open", open) + list("Open earlier", earlierOpen)
            + list("Refers to", references.map { "\($0.kind.rawValue): \($0.label)" })
    }

    static func render(_ earlier: [FoldPiece], newest: FoldPiece) -> String {
        let hidden = earlier.count { $0.shown == .hidden }
        let shown = earlier.filter { $0.shown != .hidden }
        let full = shown.filter { $0.shown == .full }
        let head = hidden == 0 ? [] : ["(\(hidden) earlier parts are not shown. read_fold has them.)"]
        return details(
            (head + shown.map { $0.shown == .full ? $0.summary : $0.line } + [newest.summary]).joined(separator: "\n"),
            decisions: unique(shown.flatMap(\.decisions) + newest.decisions), open: newest.openItems,
            earlierOpen: unique(full.flatMap(\.openItems)).filter { !newest.openItems.contains($0) },
            references: unique(full.flatMap(\.references) + newest.references))
    }

    private static func unique<T: Equatable>(_ items: [T]) -> [T] {
        items.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    /// This topic without some of its turns, and without what was written
    /// about them. Nil when nothing is left of it.
    func without(_ gone: Set<UUID>) -> TopicFold? {
        guard coveredTurnIDs.contains(where: gone.contains) else { return self }
        var left = pieces.filter { $0.lastTurnID.map { !gone.contains($0) } ?? true }
        guard let newest = left.popLast() else { return nil }
        var fold = self
        fold.coveredTurnIDs.removeAll(where: gone.contains)
        guard !fold.coveredTurnIDs.isEmpty else { return nil }
        fold.line = newest.line
        fold.summary = newest.summary
        fold.decisions = newest.decisions
        fold.openItems = newest.openItems
        fold.references = newest.references
        fold.earlier = left.isEmpty ? nil : left
        fold.sentStub = nil
        fold.isUnannounced = nil
        return fold
    }

    /// This fold and another of its topic as one. It keeps its number and
    /// title, because the model and the user have seen them. `order` is each
    /// turn's place in the transcript.
    func joined(with other: TopicFold, order: [UUID: Int], stubCharacters: Int) -> TopicFold {
        func place(_ piece: FoldPiece) -> Int { piece.lastTurnID.flatMap { order[$0] } ?? -1 }
        var all = (pieces + other.pieces).enumerated().sorted { (place($0.element), $0.offset) < (place($1.element), $1.offset) }
            .map(\.element)
        let newest = all.removeLast()
        // Newest first: in full while it fits, then as a line, then not at all.
        var left = stubCharacters - newest.characters(.full)
        var level = FoldPiece.Shown.full
        for index in all.indices.reversed() {
            if level == .full, all[index].characters(.full) > left { level = .line }
            if level == .line, all[index].characters(.line) > left { level = .hidden }
            all[index].shown = level
            left -= all[index].characters(level)
        }
        return TopicFold(
            id: id, number: number, topicID: topicID, title: title, line: newest.line, summary: newest.summary,
            decisions: newest.decisions, openItems: newest.openItems, references: newest.references,
            coveredTurnIDs: (coveredTurnIDs + other.coveredTurnIDs).sorted { (order[$0] ?? 0) < (order[$1] ?? 0) },
            createdInPass: max(createdInPass, other.createdInPass), earlier: all,
            isClosed: isClosed, isRenamed: isRenamed)
    }
}

extension [TopicFold] {
    /// Adds a fold, joined into its topic's if there is one. Returns the
    /// number it can be read under.
    mutating func join(_ fold: TopicFold, order: [UUID: Int], stubCharacters: Int) -> Int {
        guard let index = firstIndex(where: { $0.topicID == fold.topicID }) else {
            append(fold)
            return fold.number
        }
        self[index] = self[index].joined(with: fold, order: order, stubCharacters: stubCharacters)
        return self[index].number
    }
}
