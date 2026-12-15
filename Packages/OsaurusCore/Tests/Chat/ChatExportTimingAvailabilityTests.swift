import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct ChatExportTimingAvailabilityTests {
    @Test func metadataHydratesPersistedMetrics() async throws {
        try await ChatHistoryTestStorage.run {
            let full = ChatSessionData(
                title: "Restored chat",
                turns: [ChatTurnData(role: .assistant, content: "Answer", generationTokensPerSecond: 42)]
            )
            ChatSessionStore.save(full)
            let metadata = try #require(ChatSessionStore.loadMetadata(ids: [full.id]).first)
            #expect(metadata.turns.isEmpty)
            var requested: UUID?
            let available = await ChatSessionExportCoordinator.exportAvailability(metadataSession: metadata) { id in
                requested = id
                return ChatSessionStore.load(id: id)
            }
            #expect(requested == metadata.id)
            #expect(available.timing)
            #expect(!available.thinking)
        }
    }

    @Test func metadataHydratesPersistedThinking() async throws {
        try await ChatHistoryTestStorage.run {
            let full = ChatSessionData(
                title: "Reasoning chat",
                turns: [ChatTurnData(role: .assistant, content: "Answer", thinking: "Route to the handoff.")]
            )
            ChatSessionStore.save(full)
            let metadata = try #require(ChatSessionStore.loadMetadata(ids: [full.id]).first)
            #expect(metadata.turns.isEmpty)
            let available = await ChatSessionExportCoordinator.exportAvailability(metadataSession: metadata) { id in
                ChatSessionStore.load(id: id)
            }
            #expect(available.thinking)
        }
    }

    @Test func loadedMetricsDoNotNeedAnotherRead() async {
        let full = ChatSessionData(
            title: "Live chat",
            turns: [ChatTurnData(role: .assistant, content: "Answer", generationTokenCount: 8)]
        )
        var loaded = false
        let available = await ChatSessionExportCoordinator.exportAvailability(metadataSession: full) { _ in
            loaded = true
            return nil
        }
        #expect(available.timing)
        #expect(!available.thinking)
        #expect(!loaded)
    }

    @Test func untimedHistoryRemainsUnavailable() async {
        let metadata = ChatSessionData(title: "Imported chat", turns: [])
        var full = metadata
        full.turns = [ChatTurnData(role: .assistant, content: "Untimed answer")]
        let available = await ChatSessionExportCoordinator.exportAvailability(metadataSession: metadata) { _ in full }
        #expect(!available.timing)
        #expect(!available.thinking)
    }

    @Test func missingSessionDoesNotInventMetrics() async {
        let metadata = ChatSessionData(title: "Missing chat", turns: [])
        let available = await ChatSessionExportCoordinator.exportAvailability(metadataSession: metadata) { _ in nil }
        #expect(available == .init(timing: false, thinking: false))
    }
}
