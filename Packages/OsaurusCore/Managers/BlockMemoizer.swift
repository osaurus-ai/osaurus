//
//  BlockMemoizer.swift
//  osaurus
//
//  Memoizes content block generation with incremental updates during streaming.
//  Supports three cache paths to minimize NSTableView re-layout:
//    1. Fast path   – nothing changed, return cached blocks
//    2. Incremental – only last turn's content changed (streaming)
//    3. Append      – one or more turns added at the end
//  Falls back to full rebuild when none of the above apply.
//

import Foundation

final class BlockMemoizer {
    private var cached: [ContentBlock] = []
    private var cachedGroupHeaderMap: [UUID: UUID] = [:]
    private var lastCount = 0
    private var lastTurnId: UUID?
    private var lastContentLen = 0
    private var lastContentRevision: UInt64 = 0
    private var lastThinkingLen = 0
    /// Completed Responses calls can arrive after text/reasoning and preview
    /// state have stopped changing, so tool state is part of the fast-path
    /// key. `toolStateRevision` bumps on every `toolCalls` / `toolResults` /
    /// `toolCallDurations` write, so identity plus revision is the whole key.
    /// Snapshotting the values instead kept the previous dictionaries alive,
    /// and the turn's next write then copied its whole tool-result map.
    private struct ToolStateKey: Equatable {
        /// Held strongly so a later turn can't reuse its address.
        let turn: ChatTurn
        let revision: UInt64

        init(_ turn: ChatTurn) {
            self.turn = turn
            revision = turn.toolStateRevision
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.turn === rhs.turn && lhs.revision == rhs.revision
        }
    }
    private var lastToolStates: [ToolStateKey] = []
    /// Final engine statistics arrive after the last content delta. They can
    /// change without a text/version tick, so they belong in the cache key.
    private struct GenerationStatsKey: Equatable {
        let ttft: TimeInterval?
        let tokensPerSecond: Double?
        let tokenCount: Int?
        let unclosedReasoning: Bool
        let modelLoad: TimeInterval?
        /// Ends of the footer's total-response-time span; stamped with no
        /// content delta, like the stats above.
        let lastOutputAt: Date?
        let completedAt: Date?
        let prefillProgress: PrefillProgressState?
        let isLoadingModel: Bool
        let modelReloadCause: ModelUnloadCause?
        let isReasoningActive: Bool
        let thinkingDuration: TimeInterval?

        init(_ turn: ChatTurn) {
            ttft = turn.timeToFirstToken
            tokensPerSecond = turn.generationTokensPerSecond
            tokenCount = turn.generationTokenCount
            unclosedReasoning = turn.unclosedReasoning
            modelLoad = turn.modelLoadSeconds
            lastOutputAt = turn.lastOutputAt
            completedAt = turn.completedAt
            prefillProgress = turn.prefillProgress
            isLoadingModel = turn.isLoadingModel
            modelReloadCause = turn.modelReloadCause
            isReasoningActive = turn.isReasoningActive
            thinkingDuration = turn.thinkingDuration
        }
    }
    private var lastGenerationStats: GenerationStatsKey?
    private var lastPendingToolName: String?
    private var lastPendingToolArgSize = 0
    /// Remote-agent (Mode 2) tool-activity counter of the streaming turn. A
    /// trace can change the persistent remote tool chips without touching
    /// content/thinking length or `pendingToolName`, so without this the fast
    /// path would keep returning the stale cached blocks and the chips would
    /// never appear/transition during a remote run.
    private var lastRemoteToolTick = 0
    private var lastVersion = -1
    /// The agent name baked into cached header blocks. A change (e.g. switching
    /// from a local agent to a remote one) must force a full rebuild so stale
    /// "Osaurus" headers aren't kept by the fast / incremental paths.
    private var lastAgentName: String?
    /// The session source baked into cached user-message blocks (it gates the
    /// marker-less watcher envelope parse). A change forces a full rebuild.
    private var lastSessionSource: SessionSource?
    /// Must match `streamingTurnId` for the fast path — `generateBlocks` depends on it for typing / prefill UI.
    private var lastStreamingTurnId: UUID?
    /// Must match `activeTurnId` for the fast path — it drives the pending
    /// tool chip and the finishing-phase indicator during the engine tail.
    private var lastActiveTurnId: UUID?
    /// The same while a reply streams and after it: the cost of an update
    /// goes by what changed, not by how many rows sit above, and one limit
    /// keeps older rows from coming and going around every reply.
    private let maxBlocks = 400
    /// Blocks retained in `cached`. The view never shows more than
    /// `maxBlocks`, so older blocks were only memory; the
    /// headroom keeps a turn boundary inside the trimmed range.
    private let cacheMaxBlocks = 600
    /// A turn the reader jumped to (minimap, find). While set, both caps
    /// stretch back to it so its row exists to scroll to and stays put.
    private var revealedTurnId: UUID?
    /// callId → occurrence ordinal of that exact call (name + canonical args)
    /// since the last user message; feeds the "×N" repeat badge. Owned HERE
    /// rather than computed inside `generateBlocks` because the incremental /
    /// append paths hand `generateBlocks` only a SUFFIX of the turns — a
    /// counter local to it would undercount repeats spanning earlier turns
    /// and the badge would change value on the next full rebuild. Recomputed
    /// only when call/result metadata changes (canonicalising args is a JSON
    /// parse per call — too much for every unchanged streaming sync).
    private var cachedRepeatCounts: [String: Int] = [:]
    private var lastRepeatCallTotal = -1

    /// Maps each block's turnId to its visual group's header turnId.
    /// Updated alongside blocks in `blocks(from:...)`.
    var groupHeaderMap: [UUID: UUID] { cachedGroupHeaderMap }

    func blocks(
        from turns: [ChatTurn],
        streamingTurnId: UUID?,
        activeTurnId: UUID? = nil,
        agentName: String,
        sessionSource: SessionSource = .chat,
        version: Int = 0
    ) -> [ContentBlock] {
        let count = turns.count
        // The last turn is "live" for incremental purposes while either id
        // points at it: deltas painting (`streamingTurnId`) or the run still
        // open on the engine tail (`activeTurnId`, e.g. pending-tool arg ticks).
        let liveTurnId = streamingTurnId ?? activeTurnId
        let lastId = turns.last?.id
        let contentLen = turns.last?.contentLength ?? 0
        let contentRevision = turns.last?.contentRevision ?? 0
        let thinkingLen = turns.last?.thinkingLength ?? 0
        let generationStats = turns.last.map(GenerationStatsKey.init)
        let pendingToolName = turns.last?.pendingToolName
        let pendingToolArgSize = turns.last?.pendingToolArgSize ?? 0
        let remoteToolTick = turns.last?.remoteToolActivityTick ?? 0
        let toolStates = turns.map(ToolStateKey.init)
        let toolStateChanged = toolStates != lastToolStates
        // Incremental/append regeneration may retain a stable prefix only
        // when the tool state in that prefix really is unchanged. Late calls
        // still belong to their original assistant, not the current tail.
        let retainedPrefixCount = max(0, min(count, lastCount) - 1)
        let earlierToolStateChanged = zip(toolStates, lastToolStates)
            .prefix(retainedPrefixCount).contains { $0.0 != $0.1 }
        // The header name is baked into cached blocks; a change must invalidate
        // the fast / incremental / append paths so headers re-render with it.
        let agentNameChanged = agentName != lastAgentName || sessionSource != lastSessionSource

        // Fast path: nothing changed (including which turn is streaming — drives typing indicator / placeholders).
        if !agentNameChanged
            && count == lastCount && lastId == lastTurnId
            && contentLen == lastContentLen && thinkingLen == lastThinkingLen
            && contentRevision == lastContentRevision
            && generationStats == lastGenerationStats
            && pendingToolName == lastPendingToolName
            && pendingToolArgSize == lastPendingToolArgSize
            && remoteToolTick == lastRemoteToolTick
            && !toolStateChanged
            && version == lastVersion && !cached.isEmpty
            && streamingTurnId == lastStreamingTurnId
            && activeTurnId == lastActiveTurnId
        {
            return limited()
        }

        // Refresh the repeat-badge map when the set of calls could have
        // changed: a new call arrived (total moved) or the transcript was
        // structurally replaced (version bump / turn-count change with an
        // unchanged total, e.g. history reload).
        let callTotal = turns.reduce(0) { $0 + ($1.toolCalls?.count ?? 0) }
        if toolStateChanged || callTotal != lastRepeatCallTotal || version != lastVersion || count != lastCount {
            cachedRepeatCounts = Self.repeatCounts(for: turns)
            lastRepeatCallTotal = callTotal
        }

        // Incremental: only last turn's content changed during streaming
        let canIncrement =
            !agentNameChanged
            && !earlierToolStateChanged
            && liveTurnId != nil
            && count == lastCount && lastId == lastTurnId
            && lastId != nil && !cached.isEmpty

        // Append: one or more turns added at the end; previous last turn still matches
        let canAppend =
            !agentNameChanged
            && !earlierToolStateChanged
            && !canIncrement
            && count > lastCount && !cached.isEmpty
            && lastCount >= 1 && turns[lastCount - 1].id == lastTurnId

        let blocks: [ContentBlock]

        let wasIncremental: Bool
        if canIncrement {
            // Last turn's content changed during streaming.
            blocks = regenerateFromTurn(
                at: count - 1,
                in: turns,
                streamingTurnId: streamingTurnId,
                activeTurnId: activeTurnId,
                agentName: agentName,
                sessionSource: sessionSource
            )
            wasIncremental = true
        } else if canAppend {
            // Regenerate from the previous last turn onwards — it may have been
            // modified (e.g. tool calls added) before the new turns were appended.
            blocks = regenerateFromTurn(
                at: lastCount - 1,
                in: turns,
                streamingTurnId: streamingTurnId,
                activeTurnId: activeTurnId,
                agentName: agentName,
                sessionSource: sessionSource
            )
            wasIncremental = false
        } else {
            // Full rebuild (first load, reset, or structural change)
            blocks = ContentBlock.generateBlocks(
                from: turns,
                streamingTurnId: streamingTurnId,
                activeTurnId: activeTurnId,
                agentName: agentName,
                sessionSource: sessionSource,
                repeatCounts: cachedRepeatCounts
            )
            wasIncremental = false
        }

        // Update cache state
        cached = Self.trimmedAtTurnBoundary(blocks, keeping: max(cacheMaxBlocks, revealedSpan(in: blocks)))
        lastCount = count
        lastTurnId = lastId
        lastContentLen = contentLen
        lastContentRevision = contentRevision
        lastThinkingLen = thinkingLen
        lastGenerationStats = generationStats
        lastPendingToolName = pendingToolName
        lastPendingToolArgSize = pendingToolArgSize
        lastRemoteToolTick = remoteToolTick
        lastToolStates = toolStates
        lastVersion = version
        lastStreamingTurnId = streamingTurnId
        lastActiveTurnId = activeTurnId
        lastAgentName = agentName
        lastSessionSource = sessionSource

        // incremental path: only rebuild the suffix portion of the map; preserve stable prefix
        if wasIncremental, let prefixEnd = blocks.firstIndex(where: { $0.turnId == turns[count - 1].id }) {
            let suffixBlocks = Array(blocks.suffix(from: prefixEnd))
            let suffixMap = Self.buildGroupHeaderMap(from: suffixBlocks)
            cachedGroupHeaderMap.merge(suffixMap) { _, new in new }
        } else {
            cachedGroupHeaderMap = Self.buildGroupHeaderMap(from: cached)
        }

        return limited()
    }

    // MARK: - Private Helpers

    /// Preserves all cached blocks **before** the turn at `turnIndex`, then
    /// regenerates blocks from that turn through the end of `turns`.
    /// Falls back to a full rebuild if the turn ID is not found in the cache
    /// (e.g. after history reload with new ChatTurn objects).
    private func regenerateFromTurn(
        at turnIndex: Int,
        in turns: [ChatTurn],
        streamingTurnId: UUID?,
        activeTurnId: UUID?,
        agentName: String,
        sessionSource: SessionSource
    ) -> [ContentBlock] {
        let turnId = turns[turnIndex].id

        // Guard: if the turn ID is not in the cache, the cache is stale.
        // Fall back to full rebuild rather than mixing stale and fresh blocks.
        guard let prefixEnd = cached.firstIndex(where: { $0.turnId == turnId }) else {
            return ContentBlock.generateBlocks(
                from: turns,
                streamingTurnId: streamingTurnId,
                activeTurnId: activeTurnId,
                agentName: agentName,
                sessionSource: sessionSource,
                repeatCounts: cachedRepeatCounts
            )
        }

        let stablePrefix = Array(cached.prefix(prefixEnd))

        let turnsToGenerate = Array(turns.suffix(from: turnIndex))
        let previousTurn: ChatTurn? =
            turnIndex >= 1
            ? turns.prefix(turnIndex).last { $0.role != .tool }
            : nil
        // The response `previousTurn` belongs to may have started further
        // back; walk its assistant run so the footer's total time spans it all.
        // Stop at the latest run's keypress (a regenerated step joins the old
        // group), matching `ContentBlock.generateBlocks`.
        var previousGroupStartedAt: Date?
        if previousTurn?.role == .assistant {
            for turn in turns.prefix(turnIndex).reversed() where turn.role != .tool {
                guard turn.role == .assistant else { break }
                previousGroupStartedAt = turn.requestedAt ?? turn.createdAt
                if turn.requestedAt != nil { break }
            }
        }

        // `cachedRepeatCounts` is keyed by call id over the FULL transcript,
        // so handing it to a suffix regeneration stays correct.
        let freshBlocks = ContentBlock.generateBlocks(
            from: turnsToGenerate,
            streamingTurnId: streamingTurnId,
            activeTurnId: activeTurnId,
            agentName: agentName,
            previousTurn: previousTurn,
            previousGroupStartedAt: previousGroupStartedAt,
            sessionSource: sessionSource,
            repeatCounts: cachedRepeatCounts
        )

        return stablePrefix + freshBlocks
    }

    /// Drops leading blocks past `cap`, cutting only where a new turn starts
    /// so incremental regeneration still finds every kept turn whole.
    static func trimmedAtTurnBoundary(_ blocks: [ContentBlock], keeping cap: Int) -> [ContentBlock] {
        guard blocks.count > cap, ProcessEnvironment.value("USE_MOCK_CHAT_DATA") != "1" else { return blocks }
        var start = windowStart(of: blocks, keeping: cap)
        guard start > 0 else { return blocks }
        while start < blocks.count, start > 0, blocks[start].turnId == blocks[start - 1].turnId {
            start += 1
        }
        guard start < blocks.count else { return blocks }
        return Array(blocks[start...])
    }

    /// Index of the first of the last `cap` blocks. The rows a long reply is
    /// cut into count as one, so its length never pushes earlier messages
    /// out of the window.
    static func windowStart(of blocks: [ContentBlock], keeping cap: Int) -> Int {
        guard blocks.count > cap else { return 0 }
        var kept = 0
        var start = blocks.count
        while start > 0 {
            if !blocks[start - 1].continuesReply {
                if kept == cap { break }
                kept += 1
            }
            start -= 1
        }
        // Never open the window halfway through a reply.
        while start < blocks.count, blocks[start].continuesReply { start += 1 }
        return start
    }

    private func limited() -> [ContentBlock] {
        // synthetic stress thread for profiling — must not truncate (see MockChatData)
        if ProcessEnvironment.value("USE_MOCK_CHAT_DATA") == "1" {
            return rolledUp(cached)
        }
        let start = Self.windowStart(of: cached, keeping: max(maxBlocks, revealedSpan(in: cached)))
        let windowed = start > 0 ? Array(cached[start...]) : cached
        return rolledUp(windowed)
    }

    /// Display-time shaping: adjacent tool groups join, a file write becomes
    /// one row, and (with the Chat settings toggle on) each run of activity
    /// rolls up. Applied to the array handed to the view and never stored in
    /// `cached`, which keeps the original per-turn blocks and their stable ids
    /// for incremental regeneration.
    private func rolledUp(_ cached: [ContentBlock]) -> [ContentBlock] {
        let blocks = ContentBlock.foldFileWrites(ContentBlock.coalesceToolGroups(cached))
        return ContentBlock.ActivityRollupSetting.isEnabled
            ? ContentBlock.rollupActivityBlocks(blocks)
            : blocks
    }

    /// Blocks from the revealed turn's first one to the end, counted the way
    /// `windowStart` counts them; 0 when nothing is revealed or the turn is
    /// gone.
    private func revealedSpan(in blocks: [ContentBlock]) -> Int {
        guard let revealedTurnId, let first = blocks.firstIndex(where: { $0.turnId == revealedTurnId })
        else { return 0 }
        return blocks[first...].count { !$0.continuesReply }
    }

    /// Widens the window back to `turnId` from the next `blocks(from:...)` on.
    func reveal(turnId: UUID) {
        revealedTurnId = turnId
        // Trimmed out of the cache: an empty cache makes the next call a full rebuild.
        if !cached.contains(where: { $0.turnId == turnId }) { cached = [] }
    }

    /// Returns to the normal window. False when nothing was revealed.
    func endReveal() -> Bool {
        guard revealedTurnId != nil else { return false }
        revealedTurnId = nil
        return true
    }

    /// `keepingReveal` is for reloading the same conversation under a reader.
    func clear(keepingReveal: Bool = false) {
        if !keepingReveal { revealedTurnId = nil }
        cached = []
        cachedGroupHeaderMap = [:]
        lastCount = 0
        lastTurnId = nil
        lastContentLen = 0
        lastContentRevision = 0
        lastThinkingLen = 0
        lastToolStates = []
        lastGenerationStats = nil
        lastPendingToolName = nil
        lastPendingToolArgSize = 0
        lastVersion = -1
        lastStreamingTurnId = nil
        lastActiveTurnId = nil
        lastAgentName = nil
        lastSessionSource = nil
        cachedRepeatCounts = [:]
        lastRepeatCallTotal = -1
    }

    // MARK: - Repeat counts

    /// Occurrence ordinal per call id: the Nth time the same call (name +
    /// canonical args, matching `AgentTaskState`'s dedupe signature exactly)
    /// appears since the last USER message. Resetting at user turns mirrors
    /// `AgentTaskState.beginMessage()` — a repeat is a within-message stuck
    /// signal, and the same question asked again in a later message must not
    /// badge its first call "×2".
    private static func repeatCounts(for turns: [ChatTurn]) -> [String: Int] {
        var ordinalBySignature: [String: Int] = [:]
        var byCallId: [String: Int] = [:]
        for turn in turns {
            if turn.role == .user {
                ordinalBySignature.removeAll(keepingCapacity: true)
                continue
            }
            for call in turn.toolCalls ?? [] {
                // U+1F is an unprintable joiner that cannot appear in a tool
                // name, so the key never collides across name/args boundaries.
                let key =
                    call.function.name + "\u{1F}"
                    + AgentTaskState.canonicalArgs(call.function.arguments)
                let ordinal = (ordinalBySignature[key] ?? 0) + 1
                ordinalBySignature[key] = ordinal
                byCallId[call.id] = ordinal
            }
        }
        return byCallId
    }

    // MARK: - Group Header Map

    private static func buildGroupHeaderMap(from blocks: [ContentBlock]) -> [UUID: UUID] {
        var map: [UUID: UUID] = [:]
        map.reserveCapacity(blocks.count)
        var currentGroupHeaderId: UUID?

        for block in blocks {
            if case .groupSpacer = block.kind {
                currentGroupHeaderId = nil
                continue
            }

            if case .header = block.kind {
                currentGroupHeaderId = block.turnId
            }

            if let groupId = currentGroupHeaderId {
                map[block.turnId] = groupId
            } else {
                map[block.turnId] = block.turnId
            }
        }
        return map
    }
}
