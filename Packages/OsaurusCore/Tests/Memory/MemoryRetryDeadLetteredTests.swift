//
//  MemoryRetryDeadLetteredTests.swift
//
//  "Retry failed sessions" in Memory → Diagnostics (#3976), through the real
//  service and database with a scripted distiller.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct MemoryRetryDeadLetteredTests {
    private typealias Fixture = MemorySourceFixture
    private struct Failure: Error {}

    /// A session from `date` that distillation gave up on.
    private func deadLetter(_ conversation: UUID, writtenAt date: String) async throws {
        try await Fixture.record("The dentist is Dr. Vale.", in: conversation, turn: nil)
        let db = MemoryDatabase.shared
        let ids = try db.loadPendingSignals(conversationId: conversation.uuidString).map(\.id)
        #expect(!ids.isEmpty)
        _ = try db.executeUpdate(
            "UPDATE pending_signals SET created_at = '\(date)' WHERE conversation_id = '\(conversation.uuidString)'"
        ) { _ in }
        _ = try db.recordDistillFailure(ids: ids, maxAttempts: 1)
    }

    @Test func aRetriedSessionIsDistilledUnderItsOwnDate() async throws {
        try await Fixture.run(.router, reply: { _ in Fixture.reply() }) { _ in
            let conversation = UUID()
            try await deadLetter(conversation, writtenAt: "2026-11-03 09:30:00")
            await MemoryService.shared.syncNow(force: true)
            #expect(try MemoryDatabase.shared.loadEpisodes(agentId: Fixture.agent).isEmpty)

            #expect(try await MemoryService.shared.retryDeadLettered() == 1)
            let episodes = try MemoryDatabase.shared.loadEpisodes(agentId: Fixture.agent)
            #expect(episodes.map(\.conversationAt) == ["2026-11-03T09:30:00Z"])
            let summary = try MemoryDatabase.shared.pendingSignalsSummary()
            #expect(summary.deadLetteredSignals == 0 && summary.totalSignals == 0)
            #expect(try await MemoryService.shared.retryDeadLettered() == 0)
        }
    }

    @Test func aSessionThatFailsAgainStaysQueuedWithItsAttemptsCounted() async throws {
        try await Fixture.run(.router, reply: { _ in Fixture.reply() }) { _ in
            let conversation = UUID()
            try await deadLetter(conversation, writtenAt: "2026-11-03 09:30:00")
            await MemoryService.shared.setDistillGenerateOverrideForTests { _, _ in throw Failure() }

            for attempt in 1 ... MemoryConfiguration.distillMaxAttempts {
                if attempt == 1 {
                    #expect(try await MemoryService.shared.retryDeadLettered() == 1)
                } else {
                    await MemoryService.shared.syncNow(force: true)
                }
                let dead = try MemoryDatabase.shared.pendingSignalsSummary().deadLetteredSignals
                #expect((dead > 0) == (attempt == MemoryConfiguration.distillMaxAttempts))
            }
        }
    }
}
