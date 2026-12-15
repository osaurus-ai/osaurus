//
//  MemoryRecallEvaluator.swift
//  OsaurusCore
//
//  Driver for the `memory` eval domain. Seeds the (isolated) memory
//  store through the same `MemoryDatabase` writes the production
//  distiller lands, then runs a multi-turn chat where every turn goes
//  through the REAL read path: relevance gate → planner →
//  `MemoryCoordinator.recall` → `injectMemoryPrefix` onto the user message
//  — the exact bytes the chat surface injects. The transcript records
//  whether memory was actually injected per turn, so cases can score
//  both the plumbing (injection happened) and the behavior (the model
//  used it).
//
//  Lives in OsaurusCore because the composer's memory assembly and the
//  streaming hint decoders are internal runtime surface.
//

import Foundation

/// One terminal turn of a memory-recall run, including diagnostic partial rows.
public struct MemoryRecallTurn: Sendable, Codable {
    /// The visible answer for the turn.
    public let visibleText: String
    /// Whether a non-empty memory section was injected into this turn's
    /// user message (gate said yes AND the store had content).
    public let memoryInjected: Bool
    /// The injected memory section (for forensics on failing cases).
    public let memorySection: String?
    /// Every hit the planner retrieved for the turn and what it decided.
    /// Nil in reports written before fused recall.
    public let recallCandidates: [MemoryRecallCandidate]?

    /// Authoritative runtime metrics; nil means the runtime did not report them.
    public let tokenCount: Int?
    public let decodeTokensPerSecond: Double?

    public init(
        visibleText: String, memoryInjected: Bool, memorySection: String?,
        recallCandidates: [MemoryRecallCandidate]? = nil,
        tokenCount: Int? = nil, decodeTokensPerSecond: Double? = nil
    ) {
        self.visibleText = visibleText
        self.memoryInjected = memoryInjected
        self.memorySection = memorySection
        self.recallCandidates = recallCandidates
        self.tokenCount = tokenCount
        self.decodeTokensPerSecond = decodeTokensPerSecond
    }
}

/// Result of a memory-recall run.
public struct MemoryRecallTranscript: Sendable, Codable {
    public let turns: [MemoryRecallTurn]
    /// Non-nil when a turn failed; terminal diagnostic rows are retained.
    public let error: String?

    public init(turns: [MemoryRecallTurn], error: String? = nil) {
        self.turns = turns
        self.error = error
    }
}

/// Driver for the `memory` eval domain. MainActor because engine
/// construction and config-store reads are main-actor-isolated.
@MainActor
public enum MemoryRecallEvaluator {

    /// Episode seed shape (mirrors the case-file schema; kept here so the
    /// evals kit doesn't need the full `Episode` model).
    public struct EpisodeSeedInput: Sendable {
        public let summary: String
        public let topicsCSV: String
        public let entitiesCSV: String
        /// `yyyy-MM-dd` the session happened; nil means now.
        public let date: String?

        public init(summary: String, topicsCSV: String = "", entitiesCSV: String = "", date: String? = nil) {
            self.summary = summary
            self.topicsCSV = topicsCSV
            self.entitiesCSV = entitiesCSV
            self.date = date
        }
    }

    /// A pinned fact stated on a given day. Written through
    /// `MemoryService.storePinnedFact`, the distiller's own screen, in the
    /// order given.
    public struct DatedFactSeedInput: Sendable {
        public let content: String
        public let date: String
        public let key: String?

        public init(content: String, date: String, key: String? = nil) {
            self.content = content
            self.date = date
            self.key = key
        }
    }

    /// Seed the shared (isolated-root) memory store for `agentId`. Writes
    /// go through the same `MemoryDatabase` inserts the production
    /// distiller uses, so the read path exercised by `run` is authentic.
    /// Identity overrides are GLOBAL in the store — pair every case with
    /// `reset()` so they can't bleed into the next case.
    public static func seed(
        agentId: String,
        pinnedFacts: [String] = [],
        datedFacts: [DatedFactSeedInput] = [],
        episodes: [EpisodeSeedInput] = [],
        identityOverrides: [String] = []
    ) async throws {
        let db = MemoryDatabase.shared
        try db.open()
        let now = ISO8601DateFormatter().string(from: Date())
        // Indexed like the distiller's writes so the vector lane is real
        // whenever the search service is up (a no-op otherwise).
        for fact in pinnedFacts {
            let pinned = PinnedFact(
                agentId: agentId,
                content: fact,
                salience: 0.9,
                lastUsed: now,
                createdAt: now
            )
            try db.insertPinnedFact(pinned)
            await MemorySearchService.shared.indexPinnedFact(pinned)
        }
        for episode in episodes {
            var row = Episode(
                agentId: agentId,
                conversationId: UUID().uuidString,
                summary: episode.summary,
                topicsCSV: episode.topicsCSV,
                entitiesCSV: episode.entitiesCSV,
                salience: 0.9,
                conversationAt: episode.date ?? now
            )
            row.id = try db.insertEpisode(row)
            await MemorySearchService.shared.indexEpisode(row)
        }
        for fact in datedFacts {
            let outcome = await MemoryService.shared.storePinnedFact(
                content: fact.content,
                agentId: agentId,
                salience: 0.9,
                statedAt: fact.date,
                key: fact.key
            )
            if case .rejected(let reason) = outcome {
                throw MemoryDatabaseError.failedToExecute("dated fact rejected: \(reason)")
            }
        }
        for override in identityOverrides {
            try db.appendIdentityOverride(override)
        }
    }

    /// Clear the global identity overrides and the assembler's TTL cache
    /// so one case's seeds can never satisfy the next case's assertions.
    /// Per-agent rows (facts/episodes) are isolated by the unique agent id
    /// each case uses, so they don't need wiping.
    public static func reset() async {
        if let identity = try? MemoryDatabase.shared.loadIdentity(), !identity.overrides.isEmpty {
            for index in stride(from: identity.overrides.count - 1, through: 0, by: -1) {
                try? MemoryDatabase.shared.removeIdentityOverride(at: index)
            }
        }
        await MemoryContextAssembler.shared.invalidateCache()
    }

    /// Run `queries` as consecutive user turns of ONE conversation with
    /// per-turn memory injection — recall via the production
    /// `MemoryCoordinator` (gate + planner + budget) and prepend via
    /// `injectMemoryPrefix`, exactly like the chat surface.
    public static func run(
        queries: [String], agentId: String, model: String? = nil,
        maxTokens: Int = 512, temperature: Float? = nil
    ) async -> MemoryRecallTranscript {
        let resolvedModel = model ?? ChatConfigurationStore.load().coreModelIdentifier ?? "foundation"
        return await runConversation(
            queries: queries, agentId: agentId, model: resolvedModel, maxTokens: maxTokens,
            temperature: temperature, engine: ChatEngine()
        )
    }

    static func runConversation(
        queries: [String], agentId: String, model: String, maxTokens: Int,
        temperature: Float? = nil, engine: any ResponsesEngineProtocol,
        memorySectionProvider: @MainActor (String, String) async -> String? = { agentId, query in
            await MemoryCoordinator.shared.recall(MemoryRecallRequest(agentId: agentId, query: query)).text
        }
    ) async -> MemoryRecallTranscript {
        let sessionId = UUID().uuidString
        var history: [ChatMessage] = []
        var turns: [MemoryRecallTurn] = []
        for (index, query) in queries.enumerated() {
            history.append(ChatMessage(role: "user", content: query))
            let memorySection = await memorySectionProvider(agentId, query)
            let candidates = await MemoryContextAssembler.shared.lastRecallCandidates(agentId: agentId)
            var messages = history
            SystemPromptComposer.injectMemoryPrefix(memorySection, into: &messages)
            let request = ResponsesInferenceRequest(
                model: model, input: messages,
                generation: ResponsesGenerationOptions(temperature: temperature, maxOutputTokens: maxTokens),
                sessionID: sessionId
            )
            do {
                let result = try await engine.completeResponse(request: request, endAt: .streamEnd)
                turns.append(MemoryRecallTurn(
                    visibleText: result.text,
                    memoryInjected: !(memorySection ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    memorySection: memorySection,
                    recallCandidates: candidates,
                    tokenCount: result.completion.tokenCount,
                    decodeTokensPerSecond: result.completion.tokensPerSecond
                ))
                // Memory injection is transient. Raw user text and the full
                // Responses assistant Items persist in history between turns.
                history.append(try result.completedAssistantInput())
            } catch {
                return MemoryRecallTranscript(
                    turns: turns, error: "turn \(index + 1)/\(queries.count) failed: \(error)"
                )
            }
        }
        return MemoryRecallTranscript(turns: turns)
    }
}
