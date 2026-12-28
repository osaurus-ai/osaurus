//
//  ReadFoldTool.swift
//  osaurus
//
//  `read_fold` and the host's own unpacking. Both add at the end of the
//  context and never touch a stub. The tool returns a fold's summary, or its
//  original turns a part at a time; the parts together hold every character
//  of every covered turn. A query searches all of them, whichever fold it
//  names, which is how a topic whose stub has left the prompt is still found.
//

import Foundation

enum FoldReadLevel: String, Codable, Sendable, CaseIterable {
    case summary, turns
}

struct FoldReadResult: Sendable, Equatable {
    let text: String
    /// 1-based.
    let part: Int
    let parts: Int
}

struct FoldSearchHit: Sendable, Equatable {
    let handle: String
    let title: String
    let result: FoldReadResult
}

@MainActor
enum FoldReader {
    enum ReadError: Error, Equatable {
        case unknown([String])
        case noSuchPart(Int)
        /// The embedder gave no reading, so nothing could be ranked.
        case noReading([String])
    }

    typealias Embed = @Sendable ([String]) async throws -> [[Float]]
    static let localEmbeddings: Embed = { try await EmbeddingService.shared.embed(texts: $0) }

    /// Reads fold `F…` or folded result `R…`. With a `query`, the part whose
    /// text is closest to it; otherwise `part`, or the first.
    static func read(
        _ handle: String, level: FoldReadLevel, query: String?, part: Int?, in conversation: HomeConversation,
        embed: Embed = localEmbeddings
    ) async throws -> FoldReadResult {
        let state = conversation.state
        let turns: [HomeTurn]
        if let fold = state.folds.first(where: { $0.handle == handle }) {
            if level == .summary { return FoldReadResult(text: fold.title + "\n" + fold.details, part: 1, parts: 1) }
            let covered = Set(fold.coveredTurnIDs)
            turns = conversation.turns.filter { covered.contains($0.id) }
        } else if let result = state.resultFolds.first(where: { $0.handle == handle }) {
            turns = conversation.turns.filter { $0.id == result.turnID }
        } else {
            throw ReadError.unknown(state.folds.map(\.handle) + state.resultFolds.map(\.handle))
        }
        let parts = Self.parts(turns, limit: conversation.budget.config.readMaxCharacters)
        var index = (part ?? 1) - 1
        if part == nil, let query, parts.count > 1 { index = await closest(parts, to: query, embed: embed) ?? 0 }
        guard parts.indices.contains(index) else { throw ReadError.noSuchPart(parts.count) }
        return FoldReadResult(text: parts[index], part: index + 1, parts: parts.count)
    }

    /// The folds and folded results holding the passages most similar to
    /// `query`, closest first, each with the part its passage is in. The fold
    /// named `first` leads, however close it is.
    static func search(
        _ query: String, first: String? = nil, in conversation: HomeConversation, embed: Embed = localEmbeddings
    ) async throws -> [FoldSearchHit] {
        let state = conversation.state
        let config = conversation.budget.config
        let covered = Set(state.folds.flatMap(\.coveredTurnIDs))
        var sources: [(handle: String, title: String, parts: [String])] = state.folds.map { fold in
            let ids = Set(fold.coveredTurnIDs)
            return (
                fold.handle, fold.title,
                Self.parts(conversation.turns.filter { ids.contains($0.id) }, limit: config.readMaxCharacters)
            )
        }
        sources += state.resultFolds.filter { !covered.contains($0.turnID) }.map { result in
            (
                result.handle, result.tool,
                Self.parts(conversation.turns.filter { $0.id == result.turnID }, limit: config.readMaxCharacters)
            )
        }
        var passages: [(source: Int, part: Int, text: String)] = []
        for (source, entry) in sources.enumerated() {
            passages += Self.passages(entry.parts).map { (source, $0.part, $0.text) }
        }
        guard let scores = await similarities(passages.map(\.text), to: query, embed: embed) else {
            throw ReadError.noReading(sources.map(\.handle))
        }
        var best: [Int: (part: Int, score: Double)] = [:]
        for (passage, score) in zip(passages, scores) {
            guard let score, score > best[passage.source]?.score ?? -.infinity else { continue }
            best[passage.source] = (passage.part, score)
        }
        var ranked = best.sorted { ($0.value.score, $1.key) > ($1.value.score, $0.key) }
        var limit = config.searchMaxFolds
        if let named = ranked.firstIndex(where: { sources[$0.key].handle == first }) {
            ranked.insert(ranked.remove(at: named), at: 0)
            limit += 1
        }
        var hits: [FoldSearchHit] = []
        var characters = 0
        for (source, match) in ranked.prefix(limit) {
            let entry = sources[source]
            let text = entry.parts[match.part]
            if !hits.isEmpty, characters + text.count > config.readMaxCharacters { continue }
            characters += text.count
            hits.append(
                FoldSearchHit(
                    handle: entry.handle, title: entry.title,
                    result: FoldReadResult(text: text, part: match.part + 1, parts: entry.parts.count)))
        }
        return hits
    }

    static func line(_ turn: HomeTurn) -> String? {
        let content = turn.message.content ?? ""
        switch turn.kind {
        case .user: return "User: " + content
        case .assistant:
            let calls = (turn.message.tool_calls ?? []).map { "[called \($0.function.name) \($0.function.arguments)]" }
            let text = (content.isEmpty ? calls : [content] + calls).joined(separator: "\n")
            return text.isEmpty ? nil : "Assistant: " + text
        case .toolResult: return "Result of \(turn.tool ?? "a tool"): " + content
        case .notice: return nil
        }
    }

    /// The turns in pieces of at most `limit` characters, cut between turns
    /// where one fits.
    static func parts(_ turns: [HomeTurn], limit: Int) -> [String] {
        var parts: [String] = []
        var current = ""
        for var line in turns.compactMap(line) {
            if !current.isEmpty, current.count + 2 + line.count > limit {
                parts.append(current)
                current = ""
            }
            while line.count > limit {
                parts.append(String(line.prefix(limit)))
                line = String(line.dropFirst(limit))
            }
            current += (current.isEmpty ? "" : "\n\n") + line
        }
        if !current.isEmpty || parts.isEmpty { parts.append(current) }
        return parts
    }

    /// The part holding the passage most similar to `query`; nil when the
    /// embedder gave no reading.
    private static func closest(_ parts: [String], to query: String, embed: Embed) async -> Int? {
        let passages = passages(parts)
        guard let scores = await similarities(passages.map(\.text), to: query, embed: embed) else { return nil }
        var best: (part: Int, score: Double)?
        for (passage, score) in zip(passages, scores) {
            guard let score, score > best?.score ?? -.infinity else { continue }
            best = (passage.part, score)
        }
        return best?.part
    }

    private static func passages(_ parts: [String]) -> [(part: Int, text: String)] {
        parts.enumerated().flatMap { index, part in
            part.components(separatedBy: "\n").filter { !$0.isEmpty }.map { (index, $0) }
        }
    }

    /// Per passage; nil when the embedder gave no reading.
    private static func similarities(_ passages: [String], to query: String, embed: Embed) async -> [Double?]? {
        guard let vectors = try? await embed([query] + passages), vectors.count == passages.count + 1 else { return nil }
        return vectors.dropFirst().map { LocalEmbeddingCapabilityRanker.cosine(vectors[0], $0) }
    }
}

final class ReadFoldTool: OsaurusTool, @unchecked Sendable {
    static let toolName = "read_fold"
    /// Replaces an earlier `read_fold` result at the next fold pass.
    static let droppedStub = "[Dropped after use. Read it again with read_fold if it is needed.]"

    /// The conversation being answered. The tool is offered only under it.
    @TaskLocal static var conversation: HomeConversation?

    let name = ReadFoldTool.toolName
    let description =
        "Read an earlier part of this conversation that was folded. `query` searches every folded topic, also those no "
        + "longer shown, and returns the closest original messages. `fold` reads one by the handle in its stub, such as F2 "
        + "or R1: `level` summary returns its summary; turns returns the original messages, one part at a time, and `part` "
        + "picks one by number. With both, that fold comes first and the closest others follow."

    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "fold": .object(["type": .string("string"), "description": .string("The handle, such as F2. Leave out to search every fold.")]),
            "level": .object([
                "type": .string("string"), "enum": .array(FoldReadLevel.allCases.map { .string($0.rawValue) }),
                "description": .string("Default turns."),
            ]),
            "query": .object(["type": .string("string"), "description": .string("What you are looking for.")]),
            "part": .object(["type": .string("integer"), "description": .string("1 is the first.")]),
        ]),
    ])

    var parameterOrder: [String]? { ["fold", "level", "query", "part"] }

    func execute(argumentsJSON: String) async throws -> String {
        guard let conversation = Self.conversation else {
            return ToolEnvelope.failure(
                kind: .unavailable, message: "This conversation has no folds.", tool: name, retryable: false)
        }
        let args = JSONValue.parse(argumentsJSON)?.objectValue ?? [:]
        let query = args["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let handle = args["fold"]?.stringValue?.trimmingCharacters(in: .whitespaces), !handle.isEmpty else {
            guard !query.isEmpty else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs, message: "Pass `query` to search every fold, or `fold` to read one.", field: "query",
                    tool: name)
            }
            if let found = await search(query, first: nil, in: conversation) { return found }
            return await Self.noSearch(conversation)
        }
        let level = args["level"]?.stringValue.flatMap(FoldReadLevel.init(rawValue:)) ?? .turns
        // Without a reading, the named fold alone is read below.
        if !query.isEmpty, level == .turns, args["part"] == nil,
            let found = await search(query, first: handle, in: conversation)
        {
            return found
        }
        do {
            let result = try await FoldReader.read(
                handle, level: level, query: query.isEmpty ? nil : query,
                part: args["part"].flatMap { Int($0.compactJSONString) }, in: conversation)
            let more = result.parts > 1 ? "\n\n[Part \(result.part) of \(result.parts). Pass `part` for another.]" : ""
            return ToolEnvelope.success(tool: name, text: result.text + more)
        } catch FoldReader.ReadError.unknown(let known) {
            return ToolEnvelope.failure(
                kind: .invalidArgs, message: "No fold \(handle). Folds: \(known.joined(separator: ", ")).", field: "fold",
                tool: name)
        } catch FoldReader.ReadError.noSuchPart(let count) {
            return ToolEnvelope.failure(
                kind: .invalidArgs, message: "It has \(count) parts.", field: "part", tool: name)
        }
    }

    /// nil when there was no reading or nothing to search.
    private func search(_ query: String, first: String?, in conversation: HomeConversation) async -> String? {
        guard let hits = try? await FoldReader.search(query, first: first, in: conversation), !hits.isEmpty else { return nil }
        let text = hits.map { hit in
            let part = hit.result.parts > 1 ? " · part \(hit.result.part) of \(hit.result.parts)" : ""
            return "[\(hit.handle) · \(hit.title)\(part)]\n\(hit.result.text)"
        }
        return ToolEnvelope.success(tool: name, text: text.joined(separator: "\n\n"))
    }

    @MainActor
    private static func noSearch(_ conversation: HomeConversation) -> String {
        let known = conversation.state.folds.map(\.handle) + conversation.state.resultFolds.map(\.handle)
        return ToolEnvelope.failure(
            kind: .unavailable,
            message: known.isEmpty
                ? "Nothing in this conversation has folded."
                : "Searching isn't available. Read one by handle: \(known.joined(separator: ", ")).",
            tool: toolName, retryable: false)
    }
}

// MARK: - Host unpacking

/// Whether a user message points back at a folded topic. One small interface,
/// so a decision model can be added later without a redesign.
protocol FoldRecallProvider: Sendable {
    /// Similarity per fold number; empty when there is no reading.
    func score(_ message: String, folds: [TopicFold]) async -> [Int: Double]
}

struct EmbeddingFoldRecall: FoldRecallProvider {
    var embed: FoldReader.Embed = { try await EmbeddingService.shared.embed(texts: $0) }

    func score(_ message: String, folds: [TopicFold]) async -> [Int: Double] {
        guard !folds.isEmpty,
            let vectors = try? await embed([message] + folds.map { "\($0.title). \($0.line) \($0.summary)" }),
            vectors.count == folds.count + 1
        else { return [:] }
        var scores: [Int: Double] = [:]
        for (fold, vector) in zip(folds, vectors.dropFirst()) {
            scores[fold.number] = LocalEmbeddingCapabilityRanker.cosine(vectors[0], vector)
        }
        return scores
    }
}

@MainActor
enum FoldUnpacker {
    /// The block to freeze into a user turn: the closest fold's summary, if
    /// it is close enough and not already in the prompt in full.
    static func block(
        for message: String, in conversation: HomeConversation, recall: any FoldRecallProvider, reminds: Bool = true
    ) async -> (block: String?, scores: [Int: Double]) {
        let hidden = conversation.state.folds.filter { $0.depth > .summary }
        let scores = await recall.score(message, folds: hidden)
        guard let best = scores.max(by: { ($0.value, $1.key) < ($1.value, $0.key) }),
            best.value >= conversation.budget.config.unpackMinSimilarity,
            let fold = conversation.state.fold(number: best.key)
        else { return (nil, scores) }
        return ("[Earlier topic \(fold.handle) · \(fold.title)]\n\(fold.details)\n\(reminds ? end : plainEnd)", scores)
    }

    /// The same text every time. Without the reminder the model took the
    /// summary for all there is and answered without searching.
    static let end =
        "[End of earlier topic. This is a summary and leaves details out. If it doesn't state the answer, search the "
        + "original messages with `read_fold` and a `query` before you answer or say it isn't there.]"

    /// What an eval arm sends to measure the reminder.
    static let plainEnd = "[End of earlier topic]"
}
