//
//  MemoryDatabase+Sources.swift
//  osaurus
//
//  Side tables for `MemorySource`. Created by the first agent-mode write, not
//  when the database opens: with agent mode off the file stays as it was. Like
//  `pinned_fact_keys` they are no schema version, so older builds ignore them.
//

import Foundation
import OsaurusSQLCipher

enum MemorySourceKind: String, Sendable {
    /// Item: the fact's id.
    case fact
    /// Item: the episode's id.
    case episode
    /// Item: the identity entry's text.
    case identity
    /// Item: the pending signal's id.
    case signal
    /// Item: the transcript row's id.
    case transcript
}

extension MemoryDatabase {
    private static let elsewhere = "elsewhere"

    private static let sourceTables = [
        """
        CREATE TABLE IF NOT EXISTS memory_sources (
            kind TEXT NOT NULL,
            item TEXT NOT NULL,
            turn_id TEXT NOT NULL,
            conversation_id TEXT NOT NULL,
            segment INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (kind, item, turn_id)
        )
        """,
        "CREATE INDEX IF NOT EXISTS idx_memory_sources_turn ON memory_sources(turn_id, kind)",
        """
        CREATE TABLE IF NOT EXISTS memory_replaced_identity (
            entry TEXT NOT NULL,
            replaced TEXT NOT NULL,
            PRIMARY KEY (entry, replaced)
        )
        """,
        removedTurnsTable,
    ]

    /// Runs `body` in a transaction, with the source tables in place.
    func withSourceTables<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try inTransaction { connection in
            for sql in Self.sourceTables { try Self.executeUpdate(on: connection, sql) { _ in } }
            return try body(connection)
        }
    }

    /// Whether agent mode has written a source yet.
    func hasSourceTables() throws -> Bool {
        var found = false
        try prepareAndExecute(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'memory_sources'", bind: { _ in },
            process: { found = sqlite3_step($0) == SQLITE_ROW })
        return found
    }

    static func addSource(
        on connection: OpaquePointer, kind: MemorySourceKind, item: String, turn: String, conversation: String, segment: Int
    ) throws {
        try executeUpdate(
            on: connection,
            """
            INSERT OR IGNORE INTO memory_sources (kind, item, turn_id, conversation_id, segment)
            VALUES (?1, ?2, ?3, ?4, ?5)
            """
        ) { stmt in
            bindText(stmt, index: 1, value: kind.rawValue)
            bindText(stmt, index: 2, value: item)
            bindText(stmt, index: 3, value: turn)
            bindText(stmt, index: 4, value: conversation)
            sqlite3_bind_int(stmt, 5, Int32(segment))
        }
    }

    /// Records the turns a new entry came from.
    func recordSources(_ turns: [MemorySource], of kind: MemorySourceKind, item: String) throws {
        guard !turns.isEmpty else { return }
        try withSourceTables { connection in
            for source in turns {
                try Self.addSource(
                    on: connection, kind: kind, item: item, turn: source.turn.uuidString,
                    conversation: source.conversation.uuidString, segment: source.segment)
            }
        }
    }

    /// Records that something also supports an entry memory already had. An
    /// entry without sources came from somewhere this doesn't track and is
    /// never removed, so it stays without them.
    func addSupport(_ support: MemorySupport, of kind: MemorySourceKind, item: String) throws {
        guard support != .unrecorded, try !sources(of: kind, items: [item]).isEmpty else { return }
        switch support {
        case .unrecorded: break
        case .turns(let turns): try recordSources(turns, of: kind, item: item)
        case .elsewhere:
            try withSourceTables {
                try Self.addSource(
                    on: $0, kind: kind, item: item, turn: Self.elsewhere, conversation: Self.elsewhere, segment: 0)
            }
        }
    }

    /// The turns behind each item that has any. `elsewhere` reads as a source
    /// with a turn no conversation has.
    func sources(of kind: MemorySourceKind, items: [String]) throws -> [String: [MemorySource]] {
        guard !items.isEmpty, try hasSourceTables() else { return [:] }
        var found: [String: [MemorySource]] = [:]
        for item in Set(items) {
            try prepareAndExecute(
                """
                SELECT turn_id, conversation_id, segment FROM memory_sources
                WHERE kind = ?1 AND item = ?2 ORDER BY rowid
                """,
                bind: { stmt in
                    Self.bindText(stmt, index: 1, value: kind.rawValue)
                    Self.bindText(stmt, index: 2, value: item)
                },
                process: { stmt in
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        found[item, default: []].append(
                            MemorySource(
                                conversation: UUID(uuidString: String(cString: sqlite3_column_text(stmt, 1))) ?? Self.noUUID,
                                turn: UUID(uuidString: String(cString: sqlite3_column_text(stmt, 0))) ?? Self.noUUID,
                                segment: Int(sqlite3_column_int(stmt, 2))))
                    }
                })
        }
        return found
    }

    /// What `elsewhere` reads as.
    static let noUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    /// The entry that stays takes over the sources of one merged into it.
    /// Without sources on either side, the entry that stays is never removed.
    func mergeSources(of kind: MemorySourceKind, from dropped: String, into kept: String) throws {
        let both = try sources(of: kind, items: [dropped, kept])
        guard !both.isEmpty else { return }
        try withSourceTables { connection in
            let sql =
                both[kept] == nil || both[dropped] == nil
                ? "DELETE FROM memory_sources WHERE kind = ?1 AND item IN (?2, ?3)"
                : "UPDATE OR REPLACE memory_sources SET item = ?3 WHERE kind = ?1 AND item = ?2"
            try Self.executeUpdate(on: connection, sql) { stmt in
                Self.bindText(stmt, index: 1, value: kind.rawValue)
                Self.bindText(stmt, index: 2, value: dropped)
                Self.bindText(stmt, index: 3, value: kept)
            }
        }
    }

    // MARK: - Writes that carry a source

    /// Nothing when the user has the exchange forgotten already.
    func insertPendingSignal(_ signal: PendingSignal, source: MemorySource) throws {
        try withSourceTables { connection in
            guard try !Self.isRemoved(source.turn.uuidString, forgotten: true, on: connection) else { return }
            try Self.executeUpdate(
                on: connection,
                """
                INSERT INTO pending_signals
                    (agent_id, conversation_id, user_message, assistant_message, status)
                VALUES (?1, ?2, ?3, ?4, ?5)
                """
            ) { stmt in
                Self.bindText(stmt, index: 1, value: signal.agentId)
                Self.bindText(stmt, index: 2, value: signal.conversationId)
                Self.bindText(stmt, index: 3, value: signal.userMessage)
                Self.bindText(stmt, index: 4, value: signal.assistantMessage)
                Self.bindText(stmt, index: 5, value: signal.status)
            }
            try Self.addSource(
                on: connection, kind: .signal, item: String(sqlite3_last_insert_rowid(connection)),
                turn: source.turn.uuidString, conversation: source.conversation.uuidString, segment: source.segment)
        }
    }

    /// Adds transcript rows at free chunk indexes. A chunk index is also the
    /// row's name in the vector index, and the count it comes from shrinks
    /// when turns are removed. Returns the first index used, or nil when the
    /// user has removed the exchange already.
    func insertTranscript(
        _ rows: [(role: String, content: String, tokens: Int)], from chunk: Int, agentId: String, conversationId: String,
        title: String?, createdAt: String?, source: MemorySource
    ) throws -> Int? {
        try withSourceTables { connection in
            guard try !Self.isRemoved(source.turn.uuidString, forgotten: false, on: connection) else { return nil }
            var first = chunk
            try Self.prepareAndExecute(
                on: connection, "SELECT MAX(chunk_index) FROM transcript WHERE conversation_id = ?1",
                bind: { Self.bindText($0, index: 1, value: conversationId) },
                process: { stmt in
                    if sqlite3_step(stmt) == SQLITE_ROW, sqlite3_column_type(stmt, 0) != SQLITE_NULL {
                        first = max(first, Int(sqlite3_column_int(stmt, 0)) + 1)
                    }
                })
            for (offset, row) in rows.enumerated() {
                try Self.executeUpdate(
                    on: connection,
                    """
                    INSERT INTO transcript
                        (agent_id, conversation_id, chunk_index, role, content, token_count, title, created_at)
                    VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, COALESCE(NULLIF(?8, ''), datetime('now')))
                    """
                ) { stmt in
                    Self.bindText(stmt, index: 1, value: agentId)
                    Self.bindText(stmt, index: 2, value: conversationId)
                    sqlite3_bind_int(stmt, 3, Int32(first + offset))
                    Self.bindText(stmt, index: 4, value: row.role)
                    Self.bindText(stmt, index: 5, value: row.content)
                    sqlite3_bind_int(stmt, 6, Int32(row.tokens))
                    Self.bindText(stmt, index: 7, value: title)
                    Self.bindText(stmt, index: 8, value: createdAt)
                }
                try Self.addSource(
                    on: connection, kind: .transcript, item: String(sqlite3_last_insert_rowid(connection)),
                    turn: source.turn.uuidString, conversation: source.conversation.uuidString, segment: source.segment)
            }
            return first
        }
    }

    /// Records that a new identity entry took the place of older ones.
    func recordReplacedIdentity(_ replaced: [String], by entry: String) throws {
        guard !replaced.isEmpty else { return }
        try withSourceTables { connection in
            for old in replaced {
                try Self.executeUpdate(
                    on: connection, "INSERT OR IGNORE INTO memory_replaced_identity (entry, replaced) VALUES (?1, ?2)"
                ) { stmt in
                    Self.bindText(stmt, index: 1, value: entry)
                    Self.bindText(stmt, index: 2, value: old)
                }
            }
        }
    }
}
