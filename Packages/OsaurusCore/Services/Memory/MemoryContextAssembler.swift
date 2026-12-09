//
//  MemoryContextAssembler.swift
//  osaurus
//
//  Thin facade over MemoryRelevanceGate + MemoryPlanner. Builds the memory
//  block to inject before the user's message.
//
//  v1 stitched five sections totaling ~17K tokens on every turn. Now the
//  gate's signals weight a fused, thresholded recall across the lanes under
//  one budget (default ~800 tokens), plus the always-on identity overrides
//  block (which is tiny).
//

import Foundation

public actor MemoryContextAssembler {
    public static let shared = MemoryContextAssembler()

    private struct CacheEntry {
        let context: String
        let candidates: [MemoryRecallCandidate]
        let timestamp: Date
    }

    private var lastCandidates: [String: [MemoryRecallCandidate]] = [:]

    /// Cache key includes the query so different queries produce different
    /// gate verdicts and don't share a slot.
    private var cache: [String: CacheEntry] = [:]
    private static let cacheTTL: TimeInterval = 10
    /// Hard ceiling on distinct cache slots. Each unique `(agentId, query)`
    /// produced a permanent entry that was only ever overwritten or cleared on
    /// explicit invalidation — a long session with many distinct queries grew
    /// the dict unbounded. Capped + TTL-swept on write.
    private static let maxCacheEntries = 256

    public init() {}

    /// Assemble the memory block for the given agent and (optional) query.
    /// Always includes identity overrides (cheap, user-authored). The
    /// dynamic section is chosen by the relevance gate.
    public static func assembleContext(
        agentId: String,
        config: MemoryConfiguration,
        query: String = "",
        budgetTokensOverride: Int? = nil,
        includeGlobalBlocks: Bool = true
    ) async -> String {
        await shared.assemble(
            agentId: agentId, config: config, query: query,
            budgetTokensOverride: budgetTokensOverride, includeGlobalBlocks: includeGlobalBlocks)
    }

    private func assemble(
        agentId: String,
        config: MemoryConfiguration,
        query: String,
        budgetTokensOverride: Int? = nil,
        includeGlobalBlocks: Bool = true
    ) async -> String {
        guard config.enabled else { return "" }
        guard await MemoryDatabase.waitForSharedOpen(timeoutSeconds: 0.5) else { return "" }

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // The override lands in the key so a different remaining budget (the
        // project lane sizes itself to the agent lane's leftovers) can't
        // serve a stale differently-sized block.
        let budgetKeyPart = budgetTokensOverride.map { "|b\($0)" } ?? ""
        let cacheKey = "\(agentId)|\(trimmedQuery.prefix(120))\(budgetKeyPart)"
        if let cached = cache[cacheKey], Date().timeIntervalSince(cached.timestamp) < Self.cacheTTL {
            lastCandidates[agentId] = cached.candidates
            return cached.context
        }

        let identity = (try? MemoryDatabase.shared.loadIdentity()) ?? Identity()

        // Identity overrides are always included (and tiny). They are
        // global, so the secondary project lane (which suppresses the date
        // line) skips them rather than repeating the agent lane's copy.
        let overridesBlock = includeGlobalBlocks ? MemoryPlanner.assembleIdentityOverridesOnly() : ""

        // Named entities the distiller extracted from recent episodes, plus
        // override words: a hit boosts the pinned lane. Every lane is
        // searched regardless, so plain fact words are not entities here —
        // counting them would boost any incidental word overlap.
        let recentEpisodes =
            (try? MemoryDatabase.shared.loadEpisodes(agentId: agentId, days: 90, limit: 25)) ?? []
        let knownEntities = Set(
            recentEpisodes.flatMap(\.entities)
                + identity.overrides.flatMap { $0.split(separator: " ").map(String.init) }
        ).filter { $0.count >= 4 }

        let signals = MemoryRelevanceGate.signals(query: trimmedQuery, knownEntities: Array(knownEntities))
        let fused = await MemoryPlanner.assembleFused(
            agentId: agentId,
            query: trimmedQuery,
            budgetTokens: budgetTokensOverride ?? config.memoryBudgetTokens,
            signals: signals,
            mode: config.relevanceGateMode,
            transcriptDays: config.episodeRetentionDays > 0 ? config.episodeRetentionDays : Self.unlimitedDays
        )
        let dynamic = fused.text

        var blocks: [String] = []
        if includeGlobalBlocks {
            let today = Self.naturalOutputFormatter.string(from: Date())
            blocks.append("\(Self.currentDatePrefix)\(today)")
        }
        if !overridesBlock.isEmpty { blocks.append(overridesBlock) }
        if !dynamic.isEmpty { blocks.append(dynamic) }

        // If only the date was added, skip injection entirely so we don't
        // pay context cost on no-op turns.
        let dynamicHadContent = !overridesBlock.isEmpty || !dynamic.isEmpty
        let result = dynamicHadContent ? blocks.joined(separator: "\n\n") : ""

        pruneCacheIfNeeded()
        cache[cacheKey] = CacheEntry(context: result, candidates: fused.candidates, timestamp: Date())
        lastCandidates[agentId] = fused.candidates
        return result
    }

    /// What the most recent assembly for `agentId` retrieved and why each
    /// hit was or wasn't injected. Diagnostics only.
    public func lastRecallCandidates(agentId: String) -> [MemoryRecallCandidate] {
        lastCandidates[agentId] ?? []
    }

    /// Transcript search window when retention is 0 (keep forever).
    static let unlimitedDays = 36_500

    /// Reclaim expired slots and enforce the hard cap so the cache can't grow
    /// without bound across a long session of distinct queries.
    private func pruneCacheIfNeeded() {
        let now = Date()
        cache = cache.filter { now.timeIntervalSince($0.value.timestamp) < Self.cacheTTL }
        if cache.count > Self.maxCacheEntries {
            let overflow = cache.count - Self.maxCacheEntries
            let oldestKeys =
                cache.sorted { $0.value.timestamp < $1.value.timestamp }
                .prefix(overflow)
                .map(\.key)
            for key in oldestKeys { cache.removeValue(forKey: key) }
        }
    }

    /// Invalidate cache. Pass `agentId` to clear just that agent's slots.
    public func invalidateCache(agentId: String? = nil) {
        if let agentId {
            cache = cache.filter { !$0.key.hasPrefix("\(agentId)|") }
        } else {
            cache.removeAll()
        }
    }

    static let currentDatePrefix = "Current date: "

    /// `section` without its `Current date:` line, for turns that already
    /// carry a `[Current Time]` block.
    static func removingCurrentDateLine(_ section: String) -> String {
        section
            .components(separatedBy: "\n\n")
            .filter { !$0.hasPrefix(currentDatePrefix) }
            .joined(separator: "\n\n")
    }

    private static let naturalOutputFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "d MMMM yyyy"
        f.locale = Locale(identifier: "en_US")
        return f
    }()
}
