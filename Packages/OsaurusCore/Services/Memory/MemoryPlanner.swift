//
//  MemoryPlanner.swift
//  osaurus
//
//  Fused recall: search pinned facts, episodes and (when the query points
//  back in time or at earlier words) transcript turns, keep the hits that
//  clear a relevance floor, order them by weighted reciprocal-rank fusion
//  and pack them under ONE token budget. The relevance gate's heuristics no
//  longer pick a single section; they boost a lane's weight and lower its
//  floor. Identity overrides stay separate — tiny, user-authored, always on.
//

import Foundation

/// One retrieved item and what the planner decided about it. Returned for
/// diagnostics (`POST /memory/context`, evals) — never injected.
public struct MemoryRecallCandidate: Sendable, Codable, Equatable {
    public enum Lane: String, Sendable, Codable {
        case pinned, episode, transcript
    }

    public enum Outcome: String, Sendable, Codable {
        case injected
        case belowThreshold
        case overBudget
    }

    public let lane: Lane
    public let line: String
    /// Position within its lane's search results (0 = best).
    public let rank: Int
    /// Raw hybrid score from the vector index; nil for text-fallback hits.
    public let vectorScore: Double?
    /// Share of the query's content terms the item contains (saturating).
    public let lexicalScore: Double
    public let fusedScore: Double
    public var outcome: Outcome
}

public struct MemoryFusedRecall: Sendable {
    public let text: String
    public let candidates: [MemoryRecallCandidate]

    public static let empty = MemoryFusedRecall(text: "", candidates: [])
}

public enum MemoryPlanner {
    /// Per-lane fusion weight and relevance floors. A hit is kept when its
    /// lexical OR vector relevance clears the floor.
    struct LanePolicy: Equatable {
        let weight: Double
        let lexicalFloor: Double
        let vectorFloor: Double

        /// A lane the query's phrasing points at (a gate heuristic fired):
        /// twice the weight, lexical floor cut by a third. The vector floor
        /// stays put: it already sits just above the unrelated-hit ceiling.
        var boosted: LanePolicy {
            LanePolicy(weight: weight * 2, lexicalFloor: lexicalFloor * 2 / 3, vectorFloor: vectorFloor)
        }

        static let ungated = LanePolicy(weight: 1, lexicalFloor: 0, vectorFloor: 0)
    }

    /// Vector floors are on VecturaKit's hybrid scale (0.5·cosine + 0.5·BM25,
    /// so a hit sharing no words tops out at half its cosine) and calibrated
    /// for potion-base-4M: unrelated pinned facts peaked at 0.174, relevant
    /// no-shared-word facts landed at 0.13–0.25 (docs/MEMORY.md).
    static let pinnedPolicy = LanePolicy(weight: 1.0, lexicalFloor: 0.3, vectorFloor: 0.19)
    static let episodePolicy = LanePolicy(weight: 1.0, lexicalFloor: 0.3, vectorFloor: 0.19)
    static let transcriptPolicy = LanePolicy(weight: 0.5, lexicalFloor: 0.5, vectorFloor: 0.25)
    /// RRF constant. Small, because each lane returns a handful of hits and
    /// rank 1 vs rank 5 should matter.
    static let rrfK = 10.0

    static func policy(
        for lane: MemoryRecallCandidate.Lane,
        signals: MemoryRelevanceGate.Signals,
        mode: MemoryRelevanceGateMode
    ) -> LanePolicy {
        guard mode != .off else { return .ungated }
        switch lane {
        case .pinned: return signals.pointsAtPinned ? pinnedPolicy.boosted : pinnedPolicy
        case .episode: return signals.pointsAtEpisodes ? episodePolicy.boosted : episodePolicy
        case .transcript: return signals.literalRecall ? transcriptPolicy.boosted : transcriptPolicy
        }
    }

    /// Fetch every lane, threshold, fuse and pack under `budgetTokens`.
    public static func assembleFused(
        agentId: String,
        query: String,
        budgetTokens: Int,
        signals: MemoryRelevanceGate.Signals,
        mode: MemoryRelevanceGateMode,
        transcriptDays: Int
    ) async -> MemoryFusedRecall {
        var blocks: [String] = []
        var budgetChars = budgetTokens * MemoryConfiguration.charsPerToken

        if signals.identityCurious {
            let identity = assembleIdentity(budgetTokens: max(1, budgetTokens / 2))
            if !identity.isEmpty {
                blocks.append(identity)
                budgetChars -= identity.count + 2
            }
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3 || mode == .off else {
            return MemoryFusedRecall(text: blocks.joined(separator: "\n\n"), candidates: [])
        }

        let includeTranscript = mode == .off || signals.pointsAtTranscript
        async let pinnedHits = MemorySearchService.shared.searchPinnedFactsScored(
            query: trimmed,
            agentId: agentId,
            topK: max(3, min(15, budgetTokens / 60))
        )
        async let episodeHits = MemorySearchService.shared.searchEpisodesScored(
            query: trimmed,
            agentId: agentId,
            topK: max(2, min(8, budgetTokens / 120))
        )
        async let transcriptHits = transcriptLane(
            include: includeTranscript,
            query: trimmed,
            agentId: agentId,
            days: transcriptDays,
            topK: max(2, min(6, budgetTokens / 200))
        )

        let queryTerms = MemoryLexicalRelevance.weightedQueryTerms(trimmed)
        let pinned = await pinnedHits
        let keyInfo = (try? MemoryDatabase.shared.pinnedFactKeyInfo(factIds: pinned.map(\.item.id))) ?? [:]

        var candidates: [MemoryRecallCandidate] = []
        var pinnedIdByCandidate: [Int: String] = [:]
        func add(_ lane: MemoryRecallCandidate.Lane, rank: Int, line: String, text: String, vector: Double?) {
            let policy = policy(for: lane, signals: signals, mode: mode)
            let lexical = MemoryLexicalRelevance.score(queryTerms: queryTerms, text: text)
            let passes = lexical >= policy.lexicalFloor || vector.map { $0 >= policy.vectorFloor } ?? false
            candidates.append(
                MemoryRecallCandidate(
                    lane: lane,
                    line: line,
                    rank: rank,
                    vectorScore: vector,
                    lexicalScore: lexical,
                    fusedScore: policy.weight / (rrfK + Double(rank + 1)),
                    outcome: passes ? .injected : .belowThreshold
                )
            )
        }

        for (rank, hit) in pinned.enumerated() {
            let fact = hit.item
            let date = keyInfo[fact.id]?.validFrom ?? String(fact.createdAt.prefix(10))
            let line = date.isEmpty ? "- \(fact.content)" : "- [\(date)] \(fact.content)"
            pinnedIdByCandidate[candidates.count] = fact.id
            add(.pinned, rank: rank, line: line, text: fact.content, vector: hit.vectorScore)
        }
        for (rank, hit) in (await episodeHits).enumerated() {
            let ep = hit.item
            add(
                .episode,
                rank: rank,
                line: episodeLine(ep),
                text: [ep.summary, ep.topicsCSV, ep.entitiesCSV, ep.decisions].joined(separator: " "),
                vector: hit.vectorScore
            )
        }
        for (rank, hit) in (await transcriptHits).enumerated() {
            let turn = hit.item
            add(.transcript, rank: rank, line: transcriptLine(turn), text: turn.content, vector: hit.vectorScore)
        }

        // Pack in fused order; render grouped by lane in a fixed order.
        let order = candidates.indices
            .filter { candidates[$0].outcome == .injected }
            .sorted {
                let a = candidates[$0], b = candidates[$1]
                if a.fusedScore != b.fusedScore { return a.fusedScore > b.fusedScore }
                return max(a.lexicalScore, a.vectorScore ?? 0) > max(b.lexicalScore, b.vectorScore ?? 0)
            }
        var used = 0
        var startedLanes: Set<MemoryRecallCandidate.Lane> = []
        for index in order {
            let candidate = candidates[index]
            let headerCost = startedLanes.contains(candidate.lane) ? 0 : header(candidate.lane).count + 3
            let cost = candidate.line.count + 1 + headerCost
            if used + cost > budgetChars {
                candidates[index].outcome = .overBudget
                continue
            }
            used += cost
            startedLanes.insert(candidate.lane)
        }

        for lane in [MemoryRecallCandidate.Lane.pinned, .episode, .transcript] {
            let lines = candidates.filter { $0.lane == lane && $0.outcome == .injected }
                .sorted { $0.rank < $1.rank }
                .map(\.line)
            guard !lines.isEmpty else { continue }
            blocks.append(header(lane) + "\n" + lines.joined(separator: "\n") + "\n")
        }

        let usedPinned = pinnedIdByCandidate.compactMap { index, id in
            candidates[index].outcome == .injected ? id : nil
        }
        if !usedPinned.isEmpty {
            // Usage feeds the consolidator's promotion/decay.
            try? MemoryDatabase.shared.bumpPinnedFactUsage(ids: usedPinned)
        }
        return MemoryFusedRecall(text: blocks.joined(separator: "\n\n"), candidates: candidates)
    }

    private static func transcriptLane(
        include: Bool,
        query: String,
        agentId: String,
        days: Int,
        topK: Int
    ) async -> [MemoryScoredHit<TranscriptTurn>] {
        guard include else { return [] }
        return await MemorySearchService.shared.searchTranscriptScored(
            query: query,
            agentId: agentId,
            days: days,
            topK: topK
        )
    }

    static func header(_ lane: MemoryRecallCandidate.Lane) -> String {
        switch lane {
        case .pinned: return "## Things I remember"
        case .episode: return "## What we discussed before"
        case .transcript: return "## Earlier in our chats"
        }
    }

    private static func episodeLine(_ ep: Episode) -> String {
        let date = String(ep.conversationAt.prefix(10))
        var line = "- [\(date)] \(ep.summary)"
        if let firstDecision = ep.decisions.split(separator: "\n").first.map(String.init), !firstDecision.isEmpty {
            line += " (decision: \(firstDecision))"
        }
        return line
    }

    private static func transcriptLine(_ turn: TranscriptTurn) -> String {
        let date = String(turn.createdAt.prefix(10))
        let preview = String(turn.content.prefix(220))
        let suffix = turn.content.count > 220 ? "…" : ""
        return "- [\(date), \(turn.role)] \(preview)\(suffix)"
    }

    /// Identity overrides. Always small enough to ignore the budget.
    public static func assembleIdentityOverridesOnly() -> String {
        guard let id = try? MemoryDatabase.shared.loadIdentity() else { return "" }
        let overrides = MemoryDistillateScreen.resolvedIdentityOverrides(id.overrides)
        guard !overrides.isEmpty else { return "" }
        var block = "## What I should always remember\n"
        for override in overrides {
            block += "- \(override)\n"
        }
        return block
    }

    private static func assembleIdentity(budgetTokens: Int) -> String {
        guard let id = try? MemoryDatabase.shared.loadIdentity() else { return "" }
        let overrides = MemoryDistillateScreen.resolvedIdentityOverrides(id.overrides)
        let hasOverrides = !overrides.isEmpty
        let hasContent = !id.content.isEmpty
        guard hasOverrides || hasContent else { return "" }

        var block = "## About you\n"
        if hasOverrides {
            for override in overrides {
                block += "- \(override)\n"
            }
        }
        if hasContent {
            if hasOverrides { block += "\n" }
            block += truncateToTokenBudget(id.content, budgetTokens: budgetTokens)
        }
        return block
    }

    private static func truncateToTokenBudget(_ text: String, budgetTokens: Int) -> String {
        let budgetChars = budgetTokens * MemoryConfiguration.charsPerToken
        if text.count <= budgetChars { return text }
        return String(text.prefix(max(0, budgetChars - 1))) + "…"
    }
}

/// Query/item term overlap, the relevance signal that works with or without
/// the vector index (the index is skipped while a local model is loaded).
enum MemoryLexicalRelevance {
    /// Conversational words that carry no topic, on top of
    /// `FTSQueryTerms.stopwords`. Contractions split at the apostrophe, so
    /// "don't" arrives as "don".
    static let conversationalStopwords: Set<String> = [
        "don", "doesn", "didn", "isn", "aren", "wasn", "weren", "won", "wouldn", "couldn", "shouldn",
        "know", "say", "tell", "let", "get", "got", "want", "wants", "need", "like", "make", "give",
        "thing", "things", "anything", "something", "answer", "briefly", "good", "new", "one", "now",
        "today", "really", "think", "help",
    ]

    /// Saturating: matching min(|terms|, 4) of the query's content terms
    /// scores 1, so a long question isn't penalised for its extra words.
    static let saturation = 4

    /// A query content term. Names and identifiers (capitalised mid-sentence,
    /// or containing a digit: "Margarethe", "NUC", "KX-4471") are the
    /// strongest memory keys and count double.
    struct Term: Equatable {
        let text: String
        let weight: Double
    }

    static func tokens(_ text: String) -> [String] {
        fold(text).split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    static func weightedQueryTerms(_ query: String) -> [Term] {
        var terms: [Term] = []
        var seen: Set<String> = []
        var current = ""
        var atSentenceStart = true
        var tokenStartsSentence = true
        func emit() {
            defer { current = "" }
            let folded = fold(current)
            let isNumber = folded.allSatisfy(\.isNumber)
            guard folded.count >= 3 || (isNumber && folded.count >= 2) else { return }
            guard !FTSQueryTerms.stopwords.contains(folded), !conversationalStopwords.contains(folded) else { return }
            guard seen.insert(folded).inserted else { return }
            let isKey =
                current.contains(where: \.isNumber)
                || (!tokenStartsSentence && current.first?.isUppercase == true)
            terms.append(Term(text: folded, weight: isKey ? 2 : 1))
        }
        for ch in query {
            if ch.isLetter || ch.isNumber {
                if current.isEmpty { tokenStartsSentence = atSentenceStart }
                current.append(ch)
            } else {
                if !current.isEmpty {
                    emit()
                    atSentenceStart = false
                }
                if ".?!¿¡\n:;".contains(ch) { atSentenceStart = true }
            }
        }
        if !current.isEmpty { emit() }
        return terms
    }

    static func queryTerms(_ query: String) -> [String] {
        weightedQueryTerms(query).map(\.text)
    }

    static func score(queryTerms: [Term], text: String) -> Double {
        guard !queryTerms.isEmpty else { return 0 }
        let itemTokens = Set(tokens(text))
        let matched = queryTerms.filter { term in itemTokens.contains { matches(term.text, $0) } }
            .reduce(0) { $0 + $1.weight }
        return min(1, matched / Double(min(queryTerms.count, saturation)))
    }

    /// Exact, or a shared prefix of four or more characters either way
    /// ("name" ~ "named", "meetings" ~ "meeting").
    static func matches(_ term: String, _ token: String) -> Bool {
        if term == token { return true }
        if term.count >= 4, token.hasPrefix(term) { return true }
        if token.count >= 4, term.hasPrefix(token) { return true }
        return false
    }
}
