//
//  AgentDatabaseCancellationTests.swift
//  osaurusTests
//
//  `AgentDatabaseCancellation` interrupts SQLite mid-statement, leaves the
//  database consistent, and keeps the connection usable. Also covers the
//  step-loop and bulk-write error reporting that cancellation relies on.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite
struct AgentDatabaseCancellationTests {

    private static let runawayCTE =
        "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT count(*) FROM c"

    private func makeDB() throws -> AgentDatabase {
        let db = AgentDatabase(agentId: UUID())
        try db.openInMemory()
        try db.createTable(
            name: "items",
            purpose: "cancellation test rows",
            columns: [AgentColumnSpec(name: "v", type: "INTEGER", nullable: false)],
            indexes: [AgentIndexSpec(name: "items_v", columns: ["v"], unique: true)],
            actor: .agent
        )
        return db
    }

    private func count(_ db: AgentDatabase, _ table: String) throws -> Int64 {
        let result = try db.query(sql: "SELECT count(*) FROM \(table)")
        guard case .integer(let n) = result.rows.first?.first else { return -1 }
        return n
    }

    /// Run `body` on a background thread, cancel its token `delay` after the
    /// body has started, and report the outcome plus how long the body took
    /// to stop. Both timestamps are taken next to the work they bound, so a
    /// starved cooperative pool under full-suite load does not count as
    /// stop latency.
    private func runAndCancel<T: Sendable>(
        after delay: Duration = .milliseconds(200),
        _ body: @escaping @Sendable (AgentDatabaseCancellation) throws -> T
    ) async -> (result: Result<T, Error>, stopSeconds: Double) {
        let token = AgentDatabaseCancellation()
        let started = AtomicBool(false)
        let task = Task.detached { () -> (Result<T, Error>, Date) in
            started.store(true)
            let result = Result { try body(token) }
            return (result, Date())
        }
        while !started.load() { try? await Task.sleep(for: .milliseconds(5)) }
        try? await Task.sleep(for: delay)
        let cancelledAt = Date()
        token.cancel()
        let (result, finishedAt) = await task.value
        return (result, finishedAt.timeIntervalSince(cancelledAt))
    }

    private func committedRows(of result: Result<some Any, Error>) -> Int? {
        guard case .failure(let error) = result,
            case .cancelled(let committed) = error as? AgentDatabaseError
        else { return nil }
        return committed
    }

    @Test("a runaway recursive CTE stops promptly and the connection stays usable")
    func runawayQueryIsInterrupted() async throws {
        let db = try makeDB()
        let (result, stopSeconds) = await runAndCancel { token in
            try db.query(sql: Self.runawayCTE, cancellation: token)
        }
        #expect(committedRows(of: result) == 0)
        #expect(stopSeconds < 2)

        let after = try db.query(sql: "SELECT 41 + 1")
        #expect(after.rows.first?.first == .integer(42))
        _ = try db.insert(table: "items", row: ["v": .integer(1)], actor: .agent)
        #expect(try count(db, "items") == 1)
    }

    @Test("a cancelled write leaves rows and _changelog unchanged")
    func cancelledWriteRollsBack() async throws {
        let db = try makeDB()
        _ = try db.insert(table: "items", row: ["v": .integer(0)], actor: .agent)
        let rowsBefore = try count(db, "items")
        let changelogBefore = try count(db, "_changelog")

        let (result, stopSeconds) = await runAndCancel { token in
            try db.execute(
                sql: "INSERT INTO items (v) WITH RECURSIVE c(x) AS "
                    + "(SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT x FROM c",
                actor: .agent,
                cancellation: token
            )
        }
        #expect(committedRows(of: result) == 0)
        #expect(stopSeconds < 2)
        #expect(try count(db, "items") == rowsBefore)
        #expect(try count(db, "_changelog") == changelogBefore)
    }

    @Test("an already-cancelled token writes nothing")
    func preCancelledTokenWritesNothing() throws {
        let db = try makeDB()
        let token = AgentDatabaseCancellation()
        token.cancel()
        #expect(throws: AgentDatabaseError.self) {
            _ = try db.insert(
                table: "items",
                row: ["v": .integer(7)],
                actor: .agent,
                cancellation: token
            )
        }
        #expect(try count(db, "items") == 0)
    }

    @Test("a runtime error mid-scan throws instead of returning a short result")
    func midScanErrorThrows() throws {
        let db = try makeDB()
        _ = try db.insertMany(
            table: "items",
            rows: (1 ... 5).map { ["v": .integer(Int64($0))] },
            actor: .agent
        )
        // Rows 1–3 step fine; row 4 raises "malformed JSON" during the scan.
        let sql = "SELECT json(CASE WHEN v > 3 THEN '{bad' ELSE '1' END) FROM items"
        #expect(throws: AgentDatabaseError.self) {
            _ = try db.query(sql: sql)
        }
        var streamed = 0
        #expect(throws: AgentDatabaseError.self) {
            _ = try db.forEachQueryRow(sql: sql) { _, _ in
                streamed += 1
                return true
            }
        }
        #expect(streamed == 3)
        #expect(throws: AgentDatabaseError.self) {
            _ = try db.execute(sql: sql, actor: .agent)
        }
    }

    @Test("a bulk write that fails after earlier chunks reports the committed rows")
    func bulkFailureReportsCommittedRows() throws {
        let db = try makeDB()
        // Chunks of 2: [1,2] [3,4] commit, then [5,1] hits the UNIQUE index.
        let rows: [[String: AgentSQLValue]] = [1, 2, 3, 4, 5, 1].map { ["v": .integer($0)] }
        do {
            _ = try db.insertMany(table: "items", rows: rows, chunkSize: 2, actor: .agent)
            Issue.record("expected the duplicate chunk to fail")
        } catch AgentDatabaseError.partiallyCommitted(let committed, _) {
            #expect(committed == 4)
        }
        #expect(try count(db, "items") == 4)
    }

    @Test("a bulk write cancelled mid-chunk reports the committed rows")
    func bulkCancelReportsCommittedRows() async throws {
        let db = try makeDB()
        // Row v = 3 fires a trigger that cross-joins 3000³ rows, so the
        // second chunk is still running when the token fires.
        try db.executeRawSQLForTests(
            """
            CREATE TABLE big (n INTEGER);
            WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3000)
                INSERT INTO big SELECT x FROM c;
            CREATE TABLE sink (n INTEGER);
            CREATE TRIGGER items_slow AFTER INSERT ON items WHEN NEW.v = 3
            BEGIN
                INSERT INTO sink SELECT count(*) FROM big a, big b, big c;
            END;
            """
        )
        let rows: [[String: AgentSQLValue]] = (1 ... 6).map { ["v": .integer(Int64($0))] }
        let (result, stopSeconds) = await runAndCancel(after: .milliseconds(300)) { token in
            try db.insertMany(
                table: "items",
                rows: rows,
                chunkSize: 2,
                actor: .agent,
                cancellation: token
            )
        }
        #expect(committedRows(of: result) == 2)
        #expect(stopSeconds < 2)
        #expect(try count(db, "items") == 2)
        #expect(try count(db, "sink") == 0)
    }

    @Test("isOpen answers while a long statement holds the database queue")
    func isOpenDoesNotWaitOnTheQueue() async throws {
        let db = try makeDB()
        let token = AgentDatabaseCancellation()
        let started = AtomicBool(false)
        let running = Task.detached {
            started.store(true)
            return Result { try db.query(sql: Self.runawayCTE, cancellation: token) }
        }
        while !started.load() { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        // The query only ends when the token fires below, so an `isOpen`
        // that waited on the queue would never return.
        let start = Date()
        let open = db.isOpen
        let elapsed = Date().timeIntervalSince(start)
        token.cancel()
        _ = await running.value
        #expect(open)
        #expect(elapsed < 0.5)
    }
}
