//
//  BuiltInMemoryProvider.swift
//  osaurus
//
//  The on-device engine behind the `MemoryProvider` seam: identity, pinned
//  facts, episodes and transcript in SQLite, VecturaKit vectors, and the
//  debounced distiller. Recall output is byte-identical to the composer's
//  former inline assembly (guarded by `MemoryUserPrefixTests`).
//

import Foundation

public struct BuiltInMemoryProvider: MemoryProvider {
    public init() {}

    public var id: String { "builtin" }
    public var displayName: String { L("Osaurus Memory") }
    public var capabilities: MemoryProviderCapabilities {
        [.recall, .recordTurn, .sessionEnd, .search, .store]
    }

    // MARK: - Recall

    public func recall(_ request: MemoryRecallRequest) async throws -> String? {
        let section =
            request.includeAgentLane
            ? await agentSection(agentId: request.agentId, query: request.query, budgetTokens: request.budgetTokens)
            : nil
        return await appendProjectMemory(to: section, projectId: request.projectId, query: request.query)
    }

    /// The agent lane: nil when memory is disabled, blank, or empty after
    /// trimming; otherwise the assembler's untrimmed output.
    func agentSection(agentId: String, query: String, budgetTokens: Int? = nil) async -> String? {
        let config = MemoryConfigurationStore.load()
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let assembled = await MemoryContextAssembler.assembleContext(
            agentId: agentId,
            config: config,
            query: trimmedQuery,
            budgetTokensOverride: budgetTokens
        )
        let trimmed = assembled.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : assembled
    }

    /// The assembler's raw output, for budget estimates and previews.
    func assembledContext(agentId: String, query: String, config: MemoryConfiguration) async -> String {
        await MemoryContextAssembler.assembleContext(agentId: agentId, config: config, query: query)
    }

    /// Second recall lane for project chats: assemble the `project:<id>`
    /// namespace and append it under its own header. Non-project chats
    /// (`projectId == nil`) return `agentSection` untouched — the agent
    /// memory pipeline is byte-identical with or without this feature.
    ///
    /// Budgeting is agent-first: the project lane gets whatever the agent
    /// lane left of the per-message budget, floored at a quarter of it so
    /// a memory-heavy agent can't starve project recall entirely. Combined
    /// output therefore never exceeds ~1.25x the configured budget.
    private func appendProjectMemory(
        to agentSection: String?,
        projectId: UUID?,
        query: String
    ) async -> String? {
        guard let projectId else { return agentSection }
        let config = MemoryConfigurationStore.load()
        guard config.enabled else { return agentSection }

        let namespaceKey = MemoryNamespace.project(projectId).key
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let budget = config.memoryBudgetTokens
        let agentTokens = (agentSection?.count ?? 0) / MemoryConfiguration.charsPerToken
        let projectBudget = max(budget / 4, budget - agentTokens)

        // Curated lane: distilled episodes / pinned facts (may be empty
        // until the background distillation has run).
        let curated = await MemoryContextAssembler.assembleContext(
            agentId: namespaceKey,
            config: config,
            query: trimmedQuery,
            budgetTokensOverride: projectBudget,
            includeGlobalBlocks: false
        ).trimmingCharacters(in: .whitespacesAndNewlines)

        // Immediate lane: raw transcript turns mirrored on write, so a fact
        // stated seconds ago is recallable before any distillation. Only
        // meaningful with a query to retrieve against. Deduped against the
        // curated lane so a fact that's already been distilled isn't echoed.
        let curatedTokens = curated.split(separator: "\n").map {
            TextSimilarity.tokenize(String($0).trimmingCharacters(in: .whitespaces))
        }
        var transcriptLines: [String] = []
        if !trimmedQuery.isEmpty {
            let hits = await MemorySearchService.shared.searchTranscript(
                query: trimmedQuery,
                agentId: namespaceKey,
                topK: 4
            )
            for hit in hits {
                let text = hit.content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard text.count > 3 else { continue }
                let clipped = text.count > 220 ? String(text.prefix(220)) + "…" : text
                let tokens = TextSimilarity.tokenize(clipped)
                let alreadyCurated = curatedTokens.contains {
                    TextSimilarity.jaccardTokenized($0, tokens) > 0.85
                }
                if !alreadyCurated { transcriptLines.append("- \(clipped)") }
            }
        }

        var parts: [String] = []
        if !curated.isEmpty { parts.append(curated) }
        if !transcriptLines.isEmpty {
            parts.append("## Recent project notes\n" + transcriptLines.joined(separator: "\n"))
        }
        let trimmed = parts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return agentSection }

        // Dedupe against the agent lane. Exact match catches the same
        // agent's dual-written distillates (literal copies); the Jaccard
        // pass additionally drops near-identical phrasings of the same
        // fact distilled from different sessions. The 0.85 threshold is
        // deliberately much stricter than the 0.6 the pinned-fact store
        // uses: a fact from ANOTHER agent that merely resembles one of
        // this agent's lines is real information and must survive —
        // only virtually-verbatim repeats are suppressed.
        let agentLineTexts = (agentSection ?? "").split(separator: "\n").map {
            $0.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
        let agentLines = Set(agentLineTexts)
        let agentLineTokens = agentLineTexts.map { TextSimilarity.tokenize($0) }
        let freshLines = trimmed.split(separator: "\n").filter { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("#") { return true }
            if agentLines.contains(t) { return false }
            let tokens = TextSimilarity.tokenize(t)
            return !agentLineTokens.contains {
                TextSimilarity.jaccardTokenized($0, tokens) > 0.85
            }
        }
        // Headers survive the filter unconditionally, so require at least
        // one real content line before paying for the block at all.
        let hasContent = freshLines.contains { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            return !t.isEmpty && !t.hasPrefix("#")
        }
        guard hasContent else { return agentSection }
        let fresh = freshLines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fresh.isEmpty else { return agentSection }

        let projectBlock = "## Shared project memory\n\n\(fresh)"
        guard let agentSection, !agentSection.isEmpty else { return projectBlock }
        return agentSection + "\n\n" + projectBlock
    }

    // MARK: - Write

    /// Writes every lane the record asks for. A failed transcript insert is
    /// logged and skipped so the remaining lanes still land; the first such
    /// error is rethrown once everything else has been attempted.
    public func recordTurn(_ turn: MemoryTurnRecord) async throws {
        var firstError: Error?
        let assistant = turn.assistantMessage.flatMap { $0.isEmpty ? nil : $0 }
        let userTokens = TokenEstimator.estimate(turn.userMessage)
        let assistantTokens = assistant.map { TokenEstimator.estimate($0) } ?? 0
        var rows: [(role: String, content: String, chunk: Int, tokens: Int)] = []
        if !turn.userIsHostAuthored {
            rows.append(("user", turn.userMessage, turn.userChunkIndex, userTokens))
        }
        if let assistant {
            rows.append(("assistant", assistant, turn.userChunkIndex + 1, assistantTokens))
        }

        if let transcriptId = turn.transcriptConversationId {
            if turn.writesAgentTranscript, let source = turn.source {
                do {
                    try await record(rows, of: turn, in: transcriptId, source: source)
                } catch {
                    MemoryLogger.database.warning("Failed to insert transcript turns: \(error)")
                    firstError = error
                }
            } else if turn.writesAgentTranscript {
                for row in rows {
                    do {
                        try MemoryDatabase.shared.insertTranscriptTurn(
                            agentId: turn.agentId,
                            conversationId: transcriptId,
                            chunkIndex: row.chunk,
                            role: row.role,
                            content: row.content,
                            tokenCount: row.tokens,
                            title: turn.title,
                            createdAt: turn.transcriptDate
                        )
                    } catch {
                        MemoryLogger.database.warning("Failed to insert \(row.role) transcript turn: \(error)")
                        if firstError == nil { firstError = error }
                        continue
                    }
                    await MemorySearchService.shared.indexTranscriptTurn(
                        TranscriptTurn(
                            conversationId: transcriptId,
                            chunkIndex: row.chunk,
                            role: row.role,
                            content: row.content,
                            tokenCount: row.tokens,
                            agentId: turn.agentId
                        )
                    )
                }
            }
            // Projects always share: the mirror runs even when the agent's
            // own memory is off (the global switch still applies inside).
            if let projectId = turn.projectId {
                for row in rows {
                    await MemoryService.shared.mirrorTranscriptToProject(
                        projectId: projectId,
                        conversationId: transcriptId,
                        chunkIndex: row.chunk,
                        role: row.role,
                        content: row.content,
                        tokenCount: row.tokens,
                        title: turn.title
                    )
                }
            }
            await MemoryService.shared.removeTranscriptIfDeleted(
                chat: transcriptId, chunks: rows.map(\.chunk),
                agentIds: [turn.agentId] + (turn.projectId.map { [MemoryNamespace.project($0).key] } ?? []))
        }

        // Distillation reads each buffered `userMessage` as the user's
        // words, so a helper-report turn is never buffered.
        if !turn.userIsHostAuthored {
            switch turn.distill {
            case .none:
                break
            case .session(let provenance):
                await MemoryService.shared.bufferTurn(
                    userMessage: turn.userMessage,
                    assistantMessage: turn.assistantMessage,
                    agentId: turn.agentId,
                    conversationId: turn.conversationId,
                    sessionDate: turn.sessionDate,
                    projectId: turn.projectId,
                    provenance: provenance,
                    source: turn.source
                )
            case .delegated:
                await MemoryService.shared.bufferDelegatedTurn(
                    userMessage: turn.userMessage,
                    assistantMessage: turn.assistantMessage,
                    agentId: turn.agentId,
                    conversationId: turn.conversationId,
                    sessionDate: turn.sessionDate
                )
            }
        }
        if let firstError { throw firstError }
    }

    /// The agent transcript lane of the agent-mode conversation, with sources.
    private func record(
        _ rows: [(role: String, content: String, chunk: Int, tokens: Int)], of turn: MemoryTurnRecord, in transcriptId: String,
        source: MemorySource
    ) async throws {
        guard let chunk = rows.first?.chunk else { return }
        let inserted = try MemoryDatabase.shared.insertTranscript(
            rows.map { ($0.role, $0.content, $0.tokens) }, from: chunk, agentId: turn.agentId, conversationId: transcriptId,
            title: turn.title, createdAt: turn.transcriptDate, source: source)
        guard let first = inserted else { return }
        for (offset, row) in rows.enumerated() {
            await MemorySearchService.shared.indexTranscriptTurn(
                TranscriptTurn(
                    conversationId: transcriptId, chunkIndex: first + offset, role: row.role, content: row.content,
                    tokenCount: row.tokens, agentId: turn.agentId))
        }
        // Removed while its rows were being indexed.
        if try !MemoryDatabase.shared.removedTurns(of: [source.turn], forgotten: false).isEmpty {
            await MemorySearchService.shared.removeVectors(
                RemovedMemory(chunks: rows.indices.map { first + $0 }), conversation: transcriptId, agentId: turn.agentId)
        }
    }

    public func sessionEnded(namespace: String, conversationId: String) async {
        await MemoryService.shared.flushSession(agentId: namespace, conversationId: conversationId)
    }

    // MARK: - Search / Store

    public func search(_ request: MemorySearchRequest) async throws -> [MemorySearchHit] {
        switch request.scope {
        case .pinned:
            let facts = await MemorySearchService.shared.searchPinnedFacts(
                query: request.query,
                agentId: request.agentId,
                topK: request.topK
            )
            return facts.map {
                MemorySearchHit(kind: .pinned, content: $0.content, date: $0.createdAt, salience: $0.salience)
            }
        case .episodes:
            let episodes = await MemorySearchService.shared.searchEpisodes(
                query: request.query,
                agentId: request.agentId,
                topK: request.topK
            )
            return episodes.map {
                MemorySearchHit(
                    kind: .episode,
                    content: $0.summary,
                    date: $0.conversationAt,
                    salience: $0.salience,
                    topicsCSV: $0.topicsCSV,
                    decisions: $0.decisions
                )
            }
        case .transcript:
            let turns = await MemorySearchService.shared.searchTranscript(
                query: request.query,
                agentId: request.agentId,
                days: request.days,
                topK: request.topK
            )
            return turns.map {
                MemorySearchHit(
                    kind: .transcript,
                    content: $0.content,
                    date: $0.createdAt,
                    title: $0.conversationTitle,
                    role: $0.role
                )
            }
        }
    }

    public func store(_ request: MemoryStoreRequest) async throws -> MemoryStoreResult {
        let outcome = await MemoryService.shared.storePinnedFact(
            content: request.content,
            agentId: request.agentId,
            salience: request.salience,
            tags: request.tags,
            statedAt: request.statedAt,
            key: request.key,
            support: .source(request.source, agentId: request.agentId)
        )
        switch outcome {
        case .stored(let id): return .stored(id: id)
        case .superseded(let id, let replaced): return .superseded(id: id, replacedIds: replaced)
        case .historical(let id, let newer): return .historical(id: id, supersededBy: newer)
        case .duplicate(let existing): return .duplicate(existingId: existing)
        case .rejected(let reason): return .rejected(reason: reason)
        }
    }

    public func health() async -> MemoryProviderHealth {
        guard MemoryConfigurationStore.load().enabled else { return .unavailable(L("Memory is turned off.")) }
        return MemoryDatabase.shared.isOpen ? .ready : .degraded(L("The memory database is not open yet."))
    }
}
