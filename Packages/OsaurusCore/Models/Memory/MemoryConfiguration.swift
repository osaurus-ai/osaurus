//
//  MemoryConfiguration.swift
//  osaurus
//
//  User-configurable settings for the v2 memory system.
//
//  v2 collapses 18 tunable settings down to 8: the big losses are the
//  per-section budget knobs, MMR/recall tuning, profile regeneration
//  thresholds, and the verification thresholds. The new model has a single
//  overall token budget and a single salience floor; everything else is
//  internal.
//

import Foundation
import os

/// How aggressively the memory system distills new content from chat.
public enum MemoryExtractionMode: String, Codable, Sendable {
    /// Buffer turns and run a single distillation pass at session end
    /// (debounced or on nav-away). Default. Most turns produce zero LLM calls.
    case sessionEnd
    /// No automatic distillation — only `flushSession` and `syncNow` triggers
    /// produce episodes. Useful for benchmark ingestion or for users who
    /// want full control.
    case manual
}

/// Strategy for the per-turn relevance gate that decides whether memory
/// should be injected at all.
public enum MemoryRelevanceGateMode: String, Codable, Sendable {
    /// Always consider memory for every turn (the gate returns `.episode`
    /// unconditionally). Bypasses the heuristic so recall is never silently
    /// skipped — set this in the persisted memory config
    /// (`relevanceGateMode: "off"`) when verifying that stored memory is
    /// actually retrievable (issue #1632 U2). Heavier per-turn than
    /// `.heuristic`; intended for testing / always-on recall rather than the
    /// default chat path.
    case off
    /// Cheap rule-based check: pronouns referencing prior context, entity
    /// hits in the graph, temporal markers, and identity-curious phrases.
    case heuristic

    /// A retired `"llm"` mode (never wired to a classifier) and any unknown
    /// value decode as `.heuristic`, so an old config keeps loading.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = MemoryRelevanceGateMode(rawValue: raw) ?? .heuristic
    }
}

public struct MemoryConfiguration: Codable, Equatable, Sendable {
    /// Master toggle for the memory system.
    public var enabled: Bool

    /// When the write pipeline runs distillation. Default `sessionEnd`.
    public var extractionMode: MemoryExtractionMode

    /// How the read pipeline decides whether to inject memory.
    public var relevanceGateMode: MemoryRelevanceGateMode

    /// Single overall budget for memory context injected per turn (tokens).
    /// The planner picks one section and stays within this cap. Identity
    /// overrides are exempt (they're tiny and always included).
    public var memoryBudgetTokens: Int

    /// Inactivity (seconds) before the writer flushes a session and runs
    /// distillation.
    public var summaryDebounceSeconds: Int

    /// Longest one distillation model call may take, in seconds. A failed call
    /// is tried again within the same attempt, and a session whose attempts all
    /// time out is dead-lettered, so a slow Mac needs room to finish (#3976).
    public var distillTimeoutSeconds: Int

    /// How often the consolidator runs, in hours (decay, dedup, evict, promote).
    public var consolidationIntervalHours: Int

    /// Salience floor for `pinned_facts`. Pinned facts whose decayed
    /// salience falls below this threshold are evicted by the consolidator
    /// (subject to the use-count and last-used grace period).
    public var salienceFloor: Double

    /// Episodes (and their parent transcripts) older than this are pruned
    /// by the consolidator. Set to 0 to keep forever.
    public var episodeRetentionDays: Int

    /// Optional second memory store on this Mac (a local MCP server).
    public var externalProvider: ExternalMemoryProviderConfiguration

    public static let distillTimeoutRange = 30 ... 600
    public static let defaultDistillTimeoutSeconds = 60

    // MARK: - Internal Constants (not user-configurable)

    /// Approximate characters per token for budget calculations. Coarse
    /// but fine for conservative budgeting.
    public static let charsPerToken = 4
    /// Maximum allowed content length for any single stored value.
    public static let maxContentLength = 50_000
    /// How many recent episodes to feed back into distillation as
    /// cross-session context.
    public static let distillContextEpisodeCount = 3
    /// Minimum combined (user+assistant) char count before distillation
    /// considers a turn worth processing.
    public static let distillNoveltyMinChars = 80
    /// Max distillation attempts before a session's pending signals are
    /// dead-lettered (`status='dead_letter'`) so an unparseable / repeatedly
    /// failing session stops re-distilling on every launch/ingest/debounce
    /// forever (root cause of the "108 error / 5 empty" `processing_log`
    /// rows in issue #1632). Transient skips (no core model, breaker open,
    /// model unavailable) and cancellations deliberately do NOT count toward
    /// this cap — they stay `pending` and recover once the model is ready.
    public static let distillMaxAttempts = 3
    /// Cap on conversation turns folded into a single distillation prompt.
    /// Oversized sessions are clamped (opening head + most-recent tail) so
    /// the prompt can't overflow a small core model's context and get stuck
    /// erroring. Identity-bearing opening turns are preserved via the head.
    public static let distillMaxTurns = 80
    /// Per-message character clamp inside the distillation prompt. Long
    /// individual turns are truncated so one giant paste can't blow the
    /// context budget on its own.
    public static let distillMaxTurnChars = 2000
    /// Salience half-life in days, used by the consolidator's decay step.
    public static let salienceHalfLifeDays: Double = 30
    /// Number of episodes a candidate must appear in before the
    /// consolidator promotes it to a `pinned_fact`.
    public static let pinnedPromotionThreshold = 3
    /// Cosine similarity above which the consolidator merges two episodes.
    public static let episodeMergeCosineThreshold = 0.9
    /// Default LIMIT for the SQLite text-search fallback path.
    public static let fallbackSearchLimit = 20

    public init(
        enabled: Bool = true,
        extractionMode: MemoryExtractionMode = .sessionEnd,
        relevanceGateMode: MemoryRelevanceGateMode = .heuristic,
        memoryBudgetTokens: Int = 800,
        summaryDebounceSeconds: Int = 60,
        distillTimeoutSeconds: Int = MemoryConfiguration.defaultDistillTimeoutSeconds,
        consolidationIntervalHours: Int = 24,
        salienceFloor: Double = 0.2,
        episodeRetentionDays: Int = 365,
        externalProvider: ExternalMemoryProviderConfiguration = ExternalMemoryProviderConfiguration()
    ) {
        self.enabled = enabled
        self.extractionMode = extractionMode
        self.relevanceGateMode = relevanceGateMode
        self.memoryBudgetTokens = memoryBudgetTokens
        self.summaryDebounceSeconds = summaryDebounceSeconds
        self.distillTimeoutSeconds = distillTimeoutSeconds
        self.consolidationIntervalHours = consolidationIntervalHours
        self.salienceFloor = salienceFloor
        self.episodeRetentionDays = episodeRetentionDays
        self.externalProvider = externalProvider
    }

    /// Returns a copy with all values clamped to valid ranges.
    public func validated() -> MemoryConfiguration {
        var c = self
        c.memoryBudgetTokens = max(100, min(c.memoryBudgetTokens, 4000))
        c.summaryDebounceSeconds = max(10, min(c.summaryDebounceSeconds, 3600))
        c.distillTimeoutSeconds = max(
            Self.distillTimeoutRange.lowerBound, min(c.distillTimeoutSeconds, Self.distillTimeoutRange.upperBound))
        c.consolidationIntervalHours = max(1, min(c.consolidationIntervalHours, 168))
        c.salienceFloor = max(0.0, min(c.salienceFloor, 1.0))
        c.episodeRetentionDays = max(0, min(c.episodeRetentionDays, 3650))
        c.externalProvider = c.externalProvider.validated()
        return c
    }

    public init(from decoder: Decoder) throws {
        let defaults = MemoryConfiguration()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? defaults.enabled
        extractionMode =
            try c.decodeIfPresent(MemoryExtractionMode.self, forKey: .extractionMode) ?? defaults.extractionMode
        relevanceGateMode =
            try c.decodeIfPresent(MemoryRelevanceGateMode.self, forKey: .relevanceGateMode)
            ?? defaults.relevanceGateMode
        memoryBudgetTokens =
            try c.decodeIfPresent(Int.self, forKey: .memoryBudgetTokens) ?? defaults.memoryBudgetTokens
        summaryDebounceSeconds =
            try c.decodeIfPresent(Int.self, forKey: .summaryDebounceSeconds) ?? defaults.summaryDebounceSeconds
        distillTimeoutSeconds =
            try c.decodeIfPresent(Int.self, forKey: .distillTimeoutSeconds) ?? defaults.distillTimeoutSeconds
        consolidationIntervalHours =
            try c.decodeIfPresent(Int.self, forKey: .consolidationIntervalHours)
            ?? defaults.consolidationIntervalHours
        salienceFloor = try c.decodeIfPresent(Double.self, forKey: .salienceFloor) ?? defaults.salienceFloor
        episodeRetentionDays =
            try c.decodeIfPresent(Int.self, forKey: .episodeRetentionDays) ?? defaults.episodeRetentionDays
        externalProvider =
            (try? c.decodeIfPresent(ExternalMemoryProviderConfiguration.self, forKey: .externalProvider))
            ?? defaults.externalProvider
    }

    public static var `default`: MemoryConfiguration { MemoryConfiguration() }
}

// MARK: - External Provider

/// Starting points for well-known local MCP memory servers. Tool names and
/// argument templates stay editable: servers rename tools between versions.
public enum ExternalMemoryPreset: String, Codable, Sendable, CaseIterable, Identifiable {
    /// basic-memory (Markdown notes in a local folder).
    case basicMemory
    /// @modelcontextprotocol/server-memory (the official knowledge graph server).
    case knowledgeGraph
    /// cognee-mcp (local graph + vector memory).
    case cognee
    case custom

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .basicMemory: return "Basic Memory"
        case .knowledgeGraph: return L("Knowledge Graph Memory Server")
        case .cognee: return "Cognee"
        case .custom: return L("Custom")
        }
    }

    public var recallTool: String {
        switch self {
        case .basicMemory: return "search_notes"
        case .knowledgeGraph: return "search_nodes"
        case .cognee: return "search"
        case .custom: return ""
        }
    }

    public var recallArguments: String {
        switch self {
        case .basicMemory, .knowledgeGraph, .custom: return #"{"query": "{{query}}"}"#
        case .cognee: return #"{"search_query": "{{query}}", "search_type": "CHUNKS"}"#
        }
    }

    public var storeTool: String {
        switch self {
        case .basicMemory: return "write_note"
        case .knowledgeGraph: return "create_entities"
        case .cognee: return "cognify"
        case .custom: return ""
        }
    }

    public var storeArguments: String {
        switch self {
        case .basicMemory:
            return #"{"title": "Osaurus {{date}} {{id}}", "folder": "osaurus", "content": "{{content}}"}"#
        case .knowledgeGraph:
            return
                #"{"entities": [{"name": "osaurus-{{id}}", "entityType": "memory", "observations": ["{{content}}"]}]}"#
        case .cognee:
            return #"{"data": "{{content}}"}"#
        case .custom:
            return #"{"content": "{{content}}"}"#
        }
    }
}

/// The external memory provider: one local MCP server whose recall tool is
/// queried every turn (under a timeout, failing open) and whose store tool
/// receives the user's exchanges. One shared store for every agent with
/// memory on: servers like these have no per-agent namespace.
public struct ExternalMemoryProviderConfiguration: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var preset: ExternalMemoryPreset
    /// `MCPProvider.id` of the server under Settings → Tools → MCP.
    public var mcpProviderId: UUID?
    public var recallTool: String
    /// JSON object template. `{{query}}` is replaced with the JSON-escaped query.
    public var recallArguments: String
    /// Empty = recall only; nothing is written to the server.
    public var storeTool: String
    /// JSON object template. `{{content}}`, `{{date}}` and `{{id}}` are replaced.
    public var storeArguments: String
    /// Write each finished exchange through the store tool.
    public var recordTurns: Bool
    /// Recall deadline; past it the turn proceeds with built-in memory only.
    public var recallTimeoutMs: Int

    public static let defaultRecallTimeoutMs = 2000

    public init(
        enabled: Bool = false,
        preset: ExternalMemoryPreset = .basicMemory,
        mcpProviderId: UUID? = nil,
        recallTool: String? = nil,
        recallArguments: String? = nil,
        storeTool: String? = nil,
        storeArguments: String? = nil,
        recordTurns: Bool = true,
        recallTimeoutMs: Int = ExternalMemoryProviderConfiguration.defaultRecallTimeoutMs
    ) {
        self.enabled = enabled
        self.preset = preset
        self.mcpProviderId = mcpProviderId
        self.recallTool = recallTool ?? preset.recallTool
        self.recallArguments = recallArguments ?? preset.recallArguments
        self.storeTool = storeTool ?? preset.storeTool
        self.storeArguments = storeArguments ?? preset.storeArguments
        self.recordTurns = recordTurns
        self.recallTimeoutMs = recallTimeoutMs
    }

    /// A copy with every tool field reset to `preset`'s defaults.
    public func applying(preset: ExternalMemoryPreset) -> ExternalMemoryProviderConfiguration {
        var c = self
        c.preset = preset
        c.recallTool = preset.recallTool
        c.recallArguments = preset.recallArguments
        c.storeTool = preset.storeTool
        c.storeArguments = preset.storeArguments
        return c
    }

    public func validated() -> ExternalMemoryProviderConfiguration {
        var c = self
        c.recallTimeoutMs = max(250, min(c.recallTimeoutMs, 10_000))
        c.recallTool = c.recallTool.trimmingCharacters(in: .whitespacesAndNewlines)
        c.storeTool = c.storeTool.trimmingCharacters(in: .whitespacesAndNewlines)
        return c
    }

    /// Enabled with a server and a recall tool chosen.
    public var isActive: Bool {
        enabled && mcpProviderId != nil && !recallTool.isEmpty
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let preset = try c.decodeIfPresent(ExternalMemoryPreset.self, forKey: .preset) ?? .basicMemory
        self.init(
            enabled: try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false,
            preset: preset,
            mcpProviderId: try c.decodeIfPresent(UUID.self, forKey: .mcpProviderId),
            recallTool: try c.decodeIfPresent(String.self, forKey: .recallTool),
            recallArguments: try c.decodeIfPresent(String.self, forKey: .recallArguments),
            storeTool: try c.decodeIfPresent(String.self, forKey: .storeTool),
            storeArguments: try c.decodeIfPresent(String.self, forKey: .storeArguments),
            recordTurns: try c.decodeIfPresent(Bool.self, forKey: .recordTurns) ?? true,
            recallTimeoutMs: try c.decodeIfPresent(Int.self, forKey: .recallTimeoutMs)
                ?? Self.defaultRecallTimeoutMs
        )
    }
}

// MARK: - Store

public enum MemoryConfigurationStore: Sendable {
    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    private static let lock = OSAllocatedUnfairLock<MemoryConfiguration?>(initialState: nil)

    public static func load() -> MemoryConfiguration {
        if let cached = lock.withLock({ $0 }) { return cached }

        let url = OsaurusPaths.memoryConfigFile()
        // CRITICAL: see RemoteProviderConfigurationStore.load — never
        // auto-save an empty default on missing-file. The 2026-04
        // storage-migration recovery race showed this pattern can
        // permanently destroy user data.
        guard FileManager.default.fileExists(atPath: url.path) else {
            // Cache the default so repeat loads skip the fileExists stat —
            // view bodies call load() every render and the uncached
            // missing-file path was a main-thread disk hit each time.
            // save() replaces the cache when a config is first persisted.
            let defaults = MemoryConfiguration()
            lock.withLock { $0 = defaults }
            return defaults
        }
        do {
            let data = try Data(contentsOf: url)
            let config = try JSONDecoder().decode(MemoryConfiguration.self, from: data)
            let validated = config.validated()
            lock.withLock { $0 = validated }
            return validated
        } catch {
            MemoryLogger.config.error("Failed to load config: \(error)")
            return .default
        }
    }

    public static func save(_ config: MemoryConfiguration) {
        let validated = config.validated()
        let url = OsaurusPaths.memoryConfigFile()
        OsaurusPaths.ensureExistsSilent(url.deletingLastPathComponent())
        do {
            let data = try encoder.encode(validated)
            // Update the cache before the write so in-process reads see the new
            // value immediately; the disk write then lands off the main thread.
            // Tests run against an override root and write synchronously.
            lock.withLock { $0 = validated }
            ConfigDiskWriter.write(
                data,
                to: url,
                synchronous: OsaurusPaths.overrideRoot != nil,
                onError: { MemoryLogger.config.error("Failed to save config: \($0.localizedDescription)") }
            )
        } catch {
            MemoryLogger.config.error("Failed to save config: \(error)")
        }
    }

    public static func invalidateCache() {
        lock.withLock { $0 = nil }
    }
}
