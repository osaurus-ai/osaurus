//
//  MemoryDatabase+Removal.swift
//  osaurus
//
//  Takes exchanges of the agent-mode conversation out of memory. Their
//  transcript rows always go. When the user also wants to forget them, so does
//  every entry that no other source supports, and an entry that one of those
//  had replaced comes back. The removed turns are remembered, so a write that
//  was still on its way when they went doesn't bring them back.
//

import Foundation
import OsaurusSQLCipher

/// Exchanges to take out of memory.
struct MemoryRemoval: Sendable {
    /// What an earlier build kept without recording the turn, found by its
    /// text instead.
    struct Unrecorded: Sendable {
        let role: String
        let content: String
        let at: Date
    }

    let agentId: String
    let conversation: UUID
    let turns: Set<UUID>
    /// Also what was learned from them.
    let forgets: Bool
    var unrecorded: [Unrecorded] = []
    /// Summaries of topics that are among the turns, as their episodes hold
    /// them. For episodes without a recorded turn.
    var unrecordedEpisodes: Set<String> = []
}

/// What a removal took out and brought back.
struct RemovedMemory: Sendable, Equatable {
    var facts: [String] = []
    var restoredFacts: [String] = []
    var episodes: [Int] = []
    var identity: [String] = []
    var chunks: [Int] = []
    /// The text of every entry that is gone, for copies of it elsewhere.
    var texts: [String] = []
}

/// The transcript rows one agent or project held of a deleted chat.
struct RemovedTranscript: Sendable, Equatable {
    let agentId: String
    let conversation: String
    let chunks: [Int]
}

extension MemoryDatabase {
    static let removedTurnsTable = """
        CREATE TABLE IF NOT EXISTS memory_removed_turns (
            turn_id TEXT PRIMARY KEY,
            is_forgotten INTEGER NOT NULL DEFAULT 0
        )
        """

    /// Which of these turns the user removed, or removed and wants forgotten.
    func removedTurns(of turns: [UUID], forgotten: Bool) throws -> Set<UUID> {
        guard !turns.isEmpty, try hasSourceTables() else { return [] }
        return try withSourceTables { connection in
            Set(try turns.filter { try Self.isRemoved($0.uuidString, forgotten: forgotten, on: connection) })
        }
    }

    static func isRemoved(_ turn: String, forgotten: Bool, on connection: OpaquePointer) throws -> Bool {
        try !strings(
            on: connection,
            "SELECT turn_id FROM memory_removed_turns WHERE turn_id = ?1" + (forgotten ? " AND is_forgotten = 1" : ""), [turn]
        ).isEmpty
    }

    func remove(_ removal: MemoryRemoval) throws -> RemovedMemory {
        try withSourceTables { connection in
            var removed = RemovedMemory()
            let turns = removal.turns.map(\.uuidString).sorted()
            for turn in turns {
                try Self.run(
                    on: connection,
                    """
                    INSERT INTO memory_removed_turns (turn_id, is_forgotten) VALUES (?1, ?2)
                    ON CONFLICT(turn_id) DO UPDATE SET is_forgotten = MAX(is_forgotten, excluded.is_forgotten)
                    """, [turn, removal.forgets ? "1" : "0"])
            }
            try Self.removeTranscript(removal, turns, on: connection, &removed)
            try Self.removeSignals(removal, turns, on: connection)
            guard removal.forgets else { return removed }
            for id in try Self.unsupported(.fact, turns, on: connection) {
                try Self.removeFact(id, on: connection, &removed)
            }
            try Self.removeIdentity(try Self.unsupported(.identity, turns, on: connection), on: connection, &removed)
            var episodes = try Self.unsupported(.episode, turns, on: connection)
            episodes += try Self.unrecordedEpisodes(removal, on: connection)
            for id in episodes {
                removed.texts += try Self.strings(on: connection, "SELECT summary FROM episodes WHERE id = ?1", [id])
                try Self.run(on: connection, "DELETE FROM episodes WHERE id = ?1", [id])
                try Self.dropSources(.episode, id, on: connection)
                if let id = Int(id) { removed.episodes.append(id) }
            }
            return removed
        }
    }

    /// Takes every transcript row of these conversations out, whichever agent
    /// or project holds it. Returns what went, for the search indexes.
    func removeTranscripts(of conversations: Set<String>) throws -> [RemovedTranscript] {
        try inTransaction { connection in
            var removed: [RemovedTranscript] = []
            for conversation in conversations.sorted() {
                var chunks: [String: [Int]] = [:]
                try Self.prepareAndExecute(
                    on: connection, "SELECT agent_id, chunk_index FROM transcript WHERE conversation_id = ?1",
                    bind: { Self.bindText($0, index: 1, value: conversation) },
                    process: { stmt in
                        while sqlite3_step(stmt) == SQLITE_ROW {
                            chunks[String(cString: sqlite3_column_text(stmt, 0)), default: []]
                                .append(Int(sqlite3_column_int(stmt, 1)))
                        }
                    })
                guard !chunks.isEmpty else { continue }
                try Self.run(on: connection, "DELETE FROM transcript WHERE conversation_id = ?1", [conversation])
                removed += chunks.map { RemovedTranscript(agentId: $0.key, conversation: conversation, chunks: $0.value) }
            }
            return removed
        }
    }

    // MARK: - One kind at a time

    private static func removeTranscript(
        _ removal: MemoryRemoval, _ turns: [String], on connection: OpaquePointer, _ removed: inout RemovedMemory
    ) throws {
        func delete(_ rows: [String]) throws {
            for id in rows {
                removed.chunks += try strings(on: connection, "SELECT chunk_index FROM transcript WHERE id = ?1", [id])
                    .compactMap { Int($0) }
                try run(on: connection, "DELETE FROM transcript WHERE id = ?1", [id])
                try dropSources(.transcript, id, on: connection)
            }
        }
        try delete(try turns.flatMap { try items(.transcript, of: $0, on: connection) })
        for turn in removal.unrecorded {
            // The nearest in time, if the same thing was said more than once.
            try delete(
                try strings(
                    on: connection,
                    """
                    SELECT id FROM transcript
                    WHERE conversation_id = ?1 AND role = ?2 AND content = ?3
                        AND CAST(id AS TEXT) NOT IN (SELECT item FROM memory_sources WHERE kind = 'transcript')
                    ORDER BY ABS(julianday(created_at) - julianday(?4)) LIMIT 1
                    """,
                    [
                        removal.conversation.uuidString, turn.role, turn.content,
                        ISO8601DateFormatter().string(from: turn.at),
                    ]))
        }
    }

    /// A turn waiting for the distiller goes only when it is to be forgotten.
    /// One the distiller has read has no use left either way.
    private static func removeSignals(_ removal: MemoryRemoval, _ turns: [String], on connection: OpaquePointer) throws {
        let done = removal.forgets ? "" : " AND status != 'pending'"
        for id in try turns.flatMap({ try items(.signal, of: $0, on: connection) }) {
            try run(on: connection, "DELETE FROM pending_signals WHERE id = ?1" + done, [id])
            if try strings(on: connection, "SELECT id FROM pending_signals WHERE id = ?1", [id]).isEmpty {
                try dropSources(.signal, id, on: connection)
            }
        }
        for turn in removal.unrecorded where turn.role == "user" {
            try run(
                on: connection,
                """
                DELETE FROM pending_signals WHERE conversation_id = ?1 AND user_message = ?2
                    AND CAST(id AS TEXT) NOT IN (SELECT item FROM memory_sources WHERE kind = 'signal')
                """ + done, [removal.conversation.uuidString, turn.content])
        }
    }

    /// Entries these turns support and nothing that isn't forgotten does.
    private static func unsupported(
        _ kind: MemorySourceKind, _ turns: [String], on connection: OpaquePointer
    ) throws -> [String] {
        var seen: Set<String> = []
        return try turns.flatMap { try items(kind, of: $0, on: connection) }.filter { item in
            guard seen.insert(item).inserted else { return false }
            return try strings(
                on: connection,
                """
                SELECT turn_id FROM memory_sources WHERE kind = ?1 AND item = ?2
                    AND turn_id NOT IN (SELECT turn_id FROM memory_removed_turns WHERE is_forgotten = 1) LIMIT 1
                """, [kind.rawValue, item]
            ).isEmpty
        }
    }

    private static func removeFact(_ id: String, on connection: OpaquePointer, _ removed: inout RemovedMemory) throws {
        let content = try strings(on: connection, "SELECT content FROM pinned_facts WHERE id = ?1", [id])
        let newer = try strings(
            on: connection, "SELECT superseded_by FROM pinned_fact_keys WHERE fact_id = ?1 AND superseded_by IS NOT NULL", [id])
        if let newer = newer.first {
            // What it had replaced is replaced by what replaced it.
            try run(on: connection, "UPDATE pinned_fact_keys SET superseded_by = ?1 WHERE superseded_by = ?2", [newer, id])
        } else if !content.isEmpty {
            for older in try strings(on: connection, "SELECT fact_id FROM pinned_fact_keys WHERE superseded_by = ?1", [id]) {
                try run(on: connection, "UPDATE pinned_facts SET status = 'active' WHERE id = ?1", [older])
                try run(
                    on: connection, "UPDATE pinned_fact_keys SET superseded_by = NULL, superseded_at = NULL WHERE fact_id = ?1",
                    [older])
                removed.restoredFacts.append(older)
            }
        }
        try run(on: connection, "DELETE FROM pinned_facts WHERE id = ?1", [id])
        try run(on: connection, "DELETE FROM pinned_fact_keys WHERE fact_id = ?1", [id])
        try dropSources(.fact, id, on: connection)
        removed.facts.append(id)
        removed.restoredFacts.removeAll { $0 == id }
        removed.texts += content
    }

    private static func removeIdentity(
        _ entries: [String], on connection: OpaquePointer, _ removed: inout RemovedMemory
    ) throws {
        guard !entries.isEmpty,
            let stored = try strings(on: connection, "SELECT overrides FROM identity WHERE id = 1", []).first,
            var overrides = try? JSONDecoder().decode([String].self, from: Data(stored.utf8))
        else { return }
        for entry in entries {
            let replaced = try strings(on: connection, "SELECT replaced FROM memory_replaced_identity WHERE entry = ?1", [entry])
            let newer = try strings(on: connection, "SELECT entry FROM memory_replaced_identity WHERE replaced = ?1", [entry])
            for older in replaced {
                for newer in newer where newer != older {
                    try run(
                        on: connection, "INSERT OR IGNORE INTO memory_replaced_identity (entry, replaced) VALUES (?1, ?2)",
                        [newer, older])
                }
            }
            // An entry the user took out by hand brings nothing back.
            if let index = overrides.firstIndex(of: entry) {
                overrides.remove(at: index)
                overrides += replaced.filter { !overrides.contains($0) }
            }
            try run(on: connection, "DELETE FROM memory_replaced_identity WHERE entry = ?1 OR replaced = ?1", [entry])
            try dropSources(.identity, entry, on: connection)
        }
        let json = String(decoding: try JSONEncoder().encode(overrides), as: UTF8.self)
        try run(on: connection, "UPDATE identity SET overrides = ?1 WHERE id = 1", [json])
        removed.identity = entries
        removed.texts += entries
    }

    private static func unrecordedEpisodes(_ removal: MemoryRemoval, on connection: OpaquePointer) throws -> [String] {
        try removal.unrecordedEpisodes.sorted().flatMap {
            try strings(
                on: connection,
                """
                SELECT id FROM episodes WHERE agent_id = ?1 AND conversation_id = ?2 AND summary = ?3
                    AND CAST(id AS TEXT) NOT IN (SELECT item FROM memory_sources WHERE kind = 'episode')
                """, [removal.agentId, removal.conversation.uuidString, $0])
        }
    }

    // MARK: - Statements

    private static func items(_ kind: MemorySourceKind, of turn: String, on connection: OpaquePointer) throws -> [String] {
        try strings(on: connection, "SELECT item FROM memory_sources WHERE turn_id = ?1 AND kind = ?2", [turn, kind.rawValue])
    }

    private static func dropSources(_ kind: MemorySourceKind, _ item: String, on connection: OpaquePointer) throws {
        try run(on: connection, "DELETE FROM memory_sources WHERE kind = ?1 AND item = ?2", [kind.rawValue, item])
    }

    private static func run(on connection: OpaquePointer, _ sql: String, _ values: [String]) throws {
        try executeUpdate(on: connection, sql) { stmt in
            for (index, value) in values.enumerated() { bindText(stmt, index: Int32(index + 1), value: value) }
        }
    }

    /// The first column of every row.
    private static func strings(on connection: OpaquePointer, _ sql: String, _ values: [String]) throws -> [String] {
        var out: [String] = []
        try prepareAndExecute(
            on: connection, sql,
            bind: { stmt in
                for (index, value) in values.enumerated() { bindText(stmt, index: Int32(index + 1), value: value) }
            },
            process: { stmt in
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let text = sqlite3_column_text(stmt, 0) { out.append(String(cString: text)) }
                }
            })
        return out
    }
}
