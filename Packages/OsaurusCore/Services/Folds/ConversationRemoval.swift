//
//  ConversationRemoval.swift
//  osaurus
//
//  What else holds something of the exchanges the user takes out of the
//  Orchestrator's conversation: memory with its search index, the notes file,
//  and the requests quoted in the configuration history.
//

import Foundation

struct ConversationRemoval: Sendable {
    let memory: MemoryRemoval

    /// Every part is tried. Returns whether all of them went through.
    func run() async -> Bool {
        var isComplete = true
        func attempt(_ part: String, _ work: () async throws -> Void) async {
            do { try await work() } catch {
                isComplete = false
                foldLogger.error("removing from \(part, privacy: .public) failed: \(error, privacy: .public)")
            }
        }
        await attempt("memory") { try await MemoryService.shared.remove(memory) }
        if memory.forgets {
            await attempt("notes") {
                guard try OrchestratorNotes.remove(memory.turns) else { return }
                // The history has changed as well, so the prompt may.
                await MainActor.run { _ = CapabilityIndexStore.idleRebuild() }
            }
        }
        await attempt("configuration history") { try ConfigHistoryRecorder.database.removeRequests(of: memory.turns) }
        return isComplete
    }
}
