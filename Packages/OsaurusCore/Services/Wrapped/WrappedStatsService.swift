//
//  WrappedStatsService.swift
//  osaurus
//
//  Year-in-review ("Wrapped") aggregation. Reads the sync store (every
//  chat message with its timestamp, plus each assistant turn's tokens,
//  speed and timing) and the side databases (tasks, workflow runs, file
//  changes, configuration history, memory) and folds them into one
//  plain `WrappedStats` value. Everything stays on this Mac.
//
//  The activity log is deliberately not used: it keeps 30 days by
//  default, so it cannot describe a year.
//

import CryptoKit
import Foundation
import OsaurusSQLCipher
import OsaurusSync
import os

/// One year of usage, already aggregated. Holds counts and model/tool
/// names only, never message text or chat titles.
public struct WrappedStats: Sendable {
    public struct Ranked: Sendable {
        public var name: String
        public var count: Int
    }

    public var year: Int

    // Chats
    public var chatsStarted = 0
    public var activeChats = 0
    public var importedChatsSkipped = 0
    public var delegatedChatsSkipped = 0
    public var messagesSent = 0
    public var assistantReplies = 0
    public var toolCalls = 0
    public var attachmentsShared = 0
    public var longestChatMessages = 0
    public var firstMessageAt: Date?
    public var chatsBySource: [Ranked] = []

    // Generation
    public var outputTokens = 0
    public var inputTokens = 0
    public var cachedInputTokens = 0
    public var averageTokensPerSecond: Double = 0
    public var fastestTokensPerSecond: Double = 0
    public var averageTimeToFirstToken: Double = 0
    public var totalWorkSeconds: Double = 0
    public var longestTurnSeconds: Double = 0

    // Models
    public var topModels: [Ranked] = []
    public var localReplies = 0
    public var cloudReplies = 0

    // Tools and agents
    public var topTools: [Ranked] = []
    /// Time spent running tools, from each turn's per-call durations.
    public var toolSeconds: Double = 0
    public var longestToolSeconds: Double = 0
    public var topAgentIds: [Ranked] = []

    // Time
    public var activeDays = 0
    public var longestStreakDays = 0
    public var busiestDay: Date?
    public var busiestDayMessages = 0
    /// Messages per hour of day, 0...23, local time.
    public var messagesByHour = [Int](repeating: 0, count: 24)
    /// Messages per weekday, 1 = Sunday ... 7 = Saturday (`Calendar` order).
    public var messagesByWeekday = [Int](repeating: 0, count: 8)
    /// Messages per month, 1...12.
    public var messagesByMonth = [Int](repeating: 0, count: 13)

    // Side databases
    public var tasksRun = 0
    public var tasksByOrigin: [Ranked] = []
    public var workflowRuns = 0
    public var fileChangeSets = 0
    public var filesChanged = 0
    public var configChanges = 0
    public var memoriesSummarized = 0
    public var factsPinned = 0
    /// Topics from memory summaries. Derived from chat content, so the UI may
    /// show them to the user but they must never be logged or sent anywhere.
    public var topTopics: [Ranked] = []

    public var busiestHour: Int? {
        guard let max = messagesByHour.max(), max > 0 else { return nil }
        return messagesByHour.firstIndex(of: max)
    }

    /// Days with at least one message before a Wrapped is worth showing.
    public static let minimumActiveDays = 30

    /// False when there's too little history for a meaningful year in review.
    /// Debug builds skip the minimum so the slides can be tested on any Mac.
    public var isEligible: Bool {
        #if DEBUG
            return activeDays > 0
        #else
            return activeDays >= Self.minimumActiveDays
        #endif
    }

    /// Tool calls for every message the user sent.
    public var toolCallsPerMessage: Double {
        messagesSent == 0 ? 0 : Double(toolCalls) / Double(messagesSent)
    }

    public var localShare: Double {
        let total = localReplies + cloudReplies
        return total == 0 ? 0 : Double(localReplies) / Double(total)
    }
}

public enum WrappedStatsService {
    private static let log = Logger(subsystem: "ai.osaurus", category: "wrapped.stats")

    /// Builds the stats for `year` on a background thread.
    public static func compute(year: Int, calendar: Calendar = .current) async -> WrappedStats {
        // In-memory provider list, read on the main actor; everything else runs
        // on a background thread.
        let cloudPrefixes = await MainActor.run { cloudProviderPrefixes() }
        return await Task.detached(priority: .utility) {
            build(year: year, calendar: calendar, cloudPrefixes: cloudPrefixes)
        }.value
    }

    static func build(year: Int, calendar: Calendar, cloudPrefixes: Set<String>) -> WrappedStats {
        StorageMutationGate.blockingAwaitNotMutating()
        var stats = WrappedStats(year: year)
        guard
            let start = calendar.date(from: DateComponents(year: year, month: 1, day: 1)),
            let end = calendar.date(from: DateComponents(year: year + 1, month: 1, day: 1))
        else { return stats }

        let started = Date()
        addChatStats(into: &stats, start: start, end: end, calendar: calendar, cloudPrefixes: cloudPrefixes)
        addDatabaseStats(into: &stats, start: start, end: end)
        log.info("wrapped stats built in \(Date().timeIntervalSince(started), privacy: .public)s")
        return stats
    }

    // MARK: - Chats

    private static let pageSize: UInt32 = 500

    private static func addChatStats(
        into stats: inout WrappedStats,
        start: Date,
        end: Date,
        calendar: Calendar,
        cloudPrefixes: Set<String>
    ) {
        guard let core = SyncService.shared.core, let conversations = try? core.conversations() else { return }
        let startMs = UInt64(start.timeIntervalSince1970 * 1000)
        let endMs = UInt64(end.timeIntervalSince1970 * 1000)
        let localModels = localModelKeys()

        var sources: [String: Int] = [:]
        var models: [String: Int] = [:]
        var tools: [String: Int] = [:]
        var agents: [String: Int] = [:]
        var messagesPerDay: [Date: Int] = [:]
        var speeds: [Double] = []
        var firstTokenTimes: [Double] = []

        for conversation in conversations where conversation.kind == .conversation {
            if SyncConversationMapper.isAppInternal(conversation) { continue }
            let source = conversation.tags.first { $0.key == SyncConversationMapper.TagKey.source }?.value ?? "chat"
            // Imported chats are history from other apps, not a year in Osaurus.
            if source == SessionSource.imported.rawValue {
                stats.importedChatsSkipped += 1
                continue
            }
            // Chats an agent opened for a subtask aren't the user's chats.
            if source == SessionSource.delegation.rawValue {
                stats.delegatedChatsSkipped += 1
                continue
            }

            let session = sessionObject(of: conversation)
            let model = (session?["selectedModel"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let agentId = conversation.tags.first { $0.key == SyncConversationMapper.TagKey.agentId }?.value

            var messagesInYear = 0
            var cursor: PageCursor?
            pages: repeat {
                guard let page = try? core.messages(scope: conversation.scope, before: cursor, limit: pageSize) else {
                    break
                }
                // Pages run newest to oldest; each page is oldest first.
                for message in page.messages {
                    guard message.timestampMs >= startMs, message.timestampMs < endMs else { continue }
                    messagesInYear += 1
                    let at = Date(timeIntervalSince1970: Double(message.timestampMs) / 1000)

                    switch message.role {
                    case .user:
                        stats.messagesSent += 1
                        stats.attachmentsShared += message.blobs.count
                        messagesPerDay[calendar.startOfDay(for: at), default: 0] += 1
                        stats.messagesByHour[calendar.component(.hour, from: at)] += 1
                        stats.messagesByWeekday[calendar.component(.weekday, from: at)] += 1
                        stats.messagesByMonth[calendar.component(.month, from: at)] += 1
                        if stats.firstMessageAt.map({ at < $0 }) ?? true { stats.firstMessageAt = at }
                    case .assistant:
                        stats.assistantReplies += 1
                        if let model {
                            models[model, default: 0] += 1
                            if isLocal(model, installed: localModels, cloudPrefixes: cloudPrefixes) {
                                stats.localReplies += 1
                            } else {
                                stats.cloudReplies += 1
                            }
                        }
                        if let turn = turnObject(of: message) {
                            addTurn(turn, into: &stats, speeds: &speeds, firstTokenTimes: &firstTokenTimes)
                        }
                    case .toolResult:
                        stats.toolCalls += 1
                        if let name = message.toolName, !name.isEmpty { tools[name, default: 0] += 1 }
                    case .toolCall, .system:
                        break
                    }
                }
                cursor = page.nextCursor
                if let oldest = page.messages.first, oldest.timestampMs < startMs { break pages }
            } while cursor != nil

            guard messagesInYear > 0 else { continue }
            stats.activeChats += 1
            if conversation.createdMs >= startMs, conversation.createdMs < endMs { stats.chatsStarted += 1 }
            stats.longestChatMessages = max(stats.longestChatMessages, messagesInYear)
            sources[source, default: 0] += 1
            if let agentId { agents[agentId, default: 0] += 1 }
        }

        stats.chatsBySource = ranked(sources)
        stats.topModels = ranked(models, limit: 5)
        stats.topTools = ranked(tools, limit: 10)
        stats.topAgentIds = ranked(agents, limit: 5)
        stats.averageTokensPerSecond = speeds.isEmpty ? 0 : speeds.reduce(0, +) / Double(speeds.count)
        stats.fastestTokensPerSecond = speeds.max() ?? 0
        stats.averageTimeToFirstToken =
            firstTokenTimes.isEmpty ? 0 : firstTokenTimes.reduce(0, +) / Double(firstTokenTimes.count)

        stats.activeDays = messagesPerDay.count
        stats.longestStreakDays = longestStreak(Set(messagesPerDay.keys), calendar: calendar)
        if let busiest = messagesPerDay.max(by: { $0.value < $1.value }) {
            stats.busiestDay = busiest.key
            stats.busiestDayMessages = busiest.value
        }
    }

    private static func addTurn(
        _ turn: [String: Any],
        into stats: inout WrappedStats,
        speeds: inout [Double],
        firstTokenTimes: inout [Double]
    ) {
        stats.outputTokens += int(turn["generationTokenCount"])
        stats.inputTokens += int(turn["inputTokenCount"])
        stats.cachedInputTokens += int(turn["cachedInputTokenCount"])
        if let durations = turn["toolCallDurations"] as? [String: Any] {
            for value in durations.values {
                guard let seconds = double(value), seconds > 0, seconds < 3600 else { continue }
                stats.toolSeconds += seconds
                stats.longestToolSeconds = max(stats.longestToolSeconds, seconds)
            }
        }
        if let speed = double(turn["generationTokensPerSecond"]), speed > 0, speed < 10_000 { speeds.append(speed) }
        if let ttft = double(turn["timeToFirstToken"]), ttft > 0, ttft < 600 { firstTokenTimes.append(ttft) }

        // Dates are encoded as epoch milliseconds.
        guard let completed = double(turn["completedAt"]),
            let begun = double(turn["requestedAt"]) ?? double(turn["createdAt"])
        else { return }
        let seconds = (completed - begun) / 1000
        // Ignore clock skew and turns left open for hours.
        guard seconds > 0, seconds < 3 * 3600 else { return }
        stats.totalWorkSeconds += seconds
        stats.longestTurnSeconds = max(stats.longestTurnSeconds, seconds)
    }

    private static func sessionObject(of conversation: Conversation) -> [String: Any]? {
        guard let entry = conversation.appData.first(where: { $0.namespace == SyncConversationMapper.sessionNamespace })
        else { return nil }
        return try? JSONSerialization.jsonObject(with: entry.bytes) as? [String: Any]
    }

    private static func turnObject(of message: SyncMessage) -> [String: Any]? {
        guard let entry = message.appData.first(where: { $0.namespace == SyncConversationMapper.turnNamespace })
        else { return nil }
        return try? JSONSerialization.jsonObject(with: entry.bytes) as? [String: Any]
    }

    // MARK: - Local models

    /// Model id prefixes of the configured cloud providers, built the same way
    /// `RemoteProviderService` prefixes its model ids.
    @MainActor private static func cloudProviderPrefixes() -> Set<String> {
        Set(
            RemoteProviderManager.shared.configuration.providers.map {
                $0.name.lowercased()
                    .replacingOccurrences(of: " ", with: "-")
                    .replacingOccurrences(of: "/", with: "-")
            }
        )
    }

    /// Hugging Face orgs and markers that only ship on-device MLX weights.
    private static let localModelOrgs: Set<String> = ["osaurusai", "mlx-community", "lmstudio-community"]
    private static let localModelMarkers = ["mlx", "jang", "-4bit", "-6bit", "-8bit"]

    /// Lowercased ids and last path components of installed local models.
    private static func localModelKeys() -> Set<String> {
        var keys: Set<String> = ["foundation"]
        for model in ModelManager.localModelsSnapshotNonBlocking() {
            let id = model.id.lowercased()
            keys.insert(id)
            if let last = id.split(separator: "/").last { keys.insert(String(last)) }
        }
        return keys
    }

    /// Installed models are local. A model behind a configured cloud provider
    /// is cloud. For the rest (a removed local model, a deleted provider) the
    /// id decides: MLX orgs and quantization markers mean it ran on this Mac.
    private static func isLocal(_ model: String, installed: Set<String>, cloudPrefixes: Set<String>) -> Bool {
        let id = model.lowercased()
        let parts = id.split(separator: "/").map(String.init)
        if installed.contains(id) { return true }
        // A cloud prefix wins over a bare-name match, so openrouter/qwen/qwen3-8b
        // is not counted as local just because mlx-community/qwen3-8b is installed.
        if parts.count > 1, cloudPrefixes.contains(parts[0]) { return false }
        if parts.last.map(installed.contains) == true { return true }
        if parts.count > 1, localModelOrgs.contains(parts[0]) { return true }
        return localModelMarkers.contains { id.contains($0) }
    }

    // MARK: - Side databases

    private static func addDatabaseStats(into stats: inout WrappedStats, start: Date, end: Date) {
        let key = try? StorageKeyManager.shared.currentKey()
        let from = start.timeIntervalSince1970
        let to = end.timeIntervalSince1970
        let range: [WrappedSQLite.Bind] = [.double(from), .double(to)]
        let yearText = String(stats.year)

        WrappedSQLite.read(OsaurusPaths.tasksDatabaseFile().path, key: key) { db in
            stats.tasksRun = db.int("SELECT COUNT(*) FROM tasks WHERE created_at >= ?1 AND created_at < ?2", range)
            stats.tasksByOrigin = db.pairs(
                "SELECT origin, COUNT(*) FROM tasks WHERE created_at >= ?1 AND created_at < ?2 GROUP BY 1 ORDER BY 2 DESC",
                range
            )
        }
        WrappedSQLite.read(OsaurusPaths.workflowRunsDatabaseFile().path, key: key) { db in
            stats.workflowRuns = db.int(
                "SELECT COUNT(*) FROM workflow_runs WHERE is_test = 0 AND started_at >= ?1 AND started_at < ?2",
                range
            )
        }
        WrappedSQLite.read(OsaurusPaths.fileHistoryDatabaseFile().path, key: key) { db in
            stats.fileChangeSets = db.int(
                "SELECT COUNT(*) FROM file_change_sets WHERE created_at >= ?1 AND created_at < ?2",
                range
            )
            stats.filesChanged = db.int(
                """
                SELECT COUNT(DISTINCT e.path) FROM file_change_entries e
                JOIN file_change_sets s ON s.id = e.set_id
                WHERE s.created_at >= ?1 AND s.created_at < ?2
                """,
                range
            )
        }
        WrappedSQLite.read(OsaurusPaths.configHistoryDatabaseFile().path, key: key) { db in
            stats.configChanges = db.int(
                "SELECT COUNT(*) FROM config_snapshots WHERE taken_at >= ?1 AND taken_at < ?2",
                range
            )
        }
        WrappedSQLite.read(OsaurusPaths.memoryDatabaseFile().path, key: key) { db in
            // Memory timestamps are text (ISO 8601 or SQLite datetime); both
            // start with the year.
            stats.memoriesSummarized = db.int(
                "SELECT COUNT(*) FROM episodes WHERE status = 'active' AND substr(conversation_at, 1, 4) = ?1",
                [.text(yearText)]
            )
            stats.factsPinned = db.int(
                "SELECT COUNT(*) FROM pinned_facts WHERE status = 'active' AND substr(created_at, 1, 4) = ?1",
                [.text(yearText)]
            )
            var topics: [String: Int] = [:]
            for csv in db.strings(
                "SELECT topics_csv FROM episodes WHERE status = 'active' AND substr(conversation_at, 1, 4) = ?1",
                [.text(yearText)]
            ) {
                for topic in csv.split(separator: ",") {
                    let trimmed = topic.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !trimmed.isEmpty { topics[trimmed, default: 0] += 1 }
                }
            }
            stats.topTopics = ranked(topics, limit: 5)
        }
    }

    // MARK: - Helpers

    private static func ranked(_ counts: [String: Int], limit: Int = .max) -> [WrappedStats.Ranked] {
        counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(limit)
            .map { WrappedStats.Ranked(name: $0.key, count: $0.value) }
    }

    private static func longestStreak(_ days: Set<Date>, calendar: Calendar) -> Int {
        var best = 0
        for day in days {
            // Only count from the first day of each run.
            guard let previous = calendar.date(byAdding: .day, value: -1, to: day), !days.contains(previous) else {
                continue
            }
            var length = 1
            var cursor = day
            while let next = calendar.date(byAdding: .day, value: 1, to: cursor), days.contains(next) {
                length += 1
                cursor = next
            }
            best = max(best, length)
        }
        return best
    }

    private static func int(_ value: Any?) -> Int {
        (value as? NSNumber)?.intValue ?? 0
    }

    private static func double(_ value: Any?) -> Double? {
        (value as? NSNumber)?.doubleValue
    }
}

// MARK: - Read-only SQLite access

/// Opens one store read-only for a few aggregate queries, then closes it.
enum WrappedSQLite {
    enum Bind {
        case text(String)
        case double(Double)
    }

    final class Reader {
        let connection: OpaquePointer
        init(_ connection: OpaquePointer) { self.connection = connection }

        func int(_ sql: String, _ binds: [Bind] = []) -> Int {
            var value = 0
            run(sql, binds) { stmt in value = Int(sqlite3_column_int64(stmt, 0)) }
            return value
        }

        func strings(_ sql: String, _ binds: [Bind] = []) -> [String] {
            var values: [String] = []
            run(sql, binds) { stmt in
                if let text = sqlite3_column_text(stmt, 0) { values.append(String(cString: text)) }
            }
            return values
        }

        func pairs(_ sql: String, _ binds: [Bind] = []) -> [WrappedStats.Ranked] {
            var values: [WrappedStats.Ranked] = []
            run(sql, binds) { stmt in
                guard let text = sqlite3_column_text(stmt, 0) else { return }
                values.append(.init(name: String(cString: text), count: Int(sqlite3_column_int64(stmt, 1))))
            }
            return values
        }

        private func run(_ sql: String, _ binds: [Bind], row: (OpaquePointer) -> Void) {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK, let stmt = statement else {
                return
            }
            defer { sqlite3_finalize(stmt) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for (index, bind) in binds.enumerated() {
                let position = Int32(index + 1)
                switch bind {
                case .text(let text): sqlite3_bind_text(stmt, position, text, -1, transient)
                case .double(let number): sqlite3_bind_double(stmt, position, number)
                }
            }
            while sqlite3_step(stmt) == SQLITE_ROW { row(stmt) }
        }
    }

    static func read(_ path: String, key: SymmetricKey?, _ body: (Reader) -> Void) {
        guard FileManager.default.fileExists(atPath: path) else { return }
        let format = StorageFileFormat.detect(path: path)
        if format == .empty || (format == .encrypted && key == nil) { return }
        guard
            let connection = try? EncryptedSQLiteOpener.open(
                path: path,
                key: format == .encrypted ? key : nil,
                applyPerfPragmas: false,
                applyForeignKeys: false,
                cacheTier: .cold
            )
        else { return }
        defer { sqlite3_close_v2(connection) }
        sqlite3_exec(connection, "PRAGMA query_only = ON", nil, nil, nil)
        body(Reader(connection))
    }
}
