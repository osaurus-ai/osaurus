//
//  AgentDatabaseCancellation.swift
//  osaurus
//
//  Cancellation token for one Agent DB operation. The caller flips it from
//  any thread (typically a `withTaskCancellationHandler` in a `db_*` tool);
//  `AgentDatabase` polls it from SQLite's progress handler while a statement
//  runs, so a runaway query or write stops at the next VM checkpoint instead
//  of holding the agent's serial queue until it finishes.
//

import Foundation
import OsaurusSQLCipher

public final class AgentDatabaseCancellation: @unchecked Sendable {
    private let flag = AtomicBool(false)

    public init() {}

    public var isCancelled: Bool { flag.load() }

    public func cancel() { flag.store(true) }

    /// VM instructions between progress-handler polls. Small enough that a
    /// cancelled statement stops within microseconds, large enough that the
    /// poll (one unfair-lock load) is noise next to the work it interrupts.
    static let pollInterval: Int32 = 1000

    /// Install the progress handler on `connection` for the duration of
    /// `body`. Must run on the database's serial queue. A cancelled token
    /// throws before any SQL runs; an interrupt raised mid-statement
    /// surfaces as `AgentDatabaseError.cancelled(committedRows: 0)`.
    static func interruptible<T>(
        _ token: AgentDatabaseCancellation?,
        connection: OpaquePointer,
        _ body: () throws -> T
    ) throws -> T {
        guard let token else { return try body() }
        if token.isCancelled { throw AgentDatabaseError.cancelled(committedRows: 0) }
        sqlite3_progress_handler(
            connection,
            pollInterval,
            { context in
                guard let context else { return 0 }
                let token = Unmanaged<AgentDatabaseCancellation>.fromOpaque(context)
                    .takeUnretainedValue()
                return token.isCancelled ? 1 : 0
            },
            Unmanaged.passUnretained(token).toOpaque()
        )
        defer { sqlite3_progress_handler(connection, 0, nil, nil) }
        do {
            return try body()
        } catch {
            if token.isCancelled || sqlite3_errcode(connection) == SQLITE_INTERRUPT {
                throw AgentDatabaseError.cancelled(committedRows: 0)
            }
            throw error
        }
    }
}
