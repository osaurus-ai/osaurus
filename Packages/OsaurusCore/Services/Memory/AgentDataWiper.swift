//
//  AgentDataWiper.swift
//  osaurus
//
//  Executes per-agent memory-database wipes without swallowing errors so the
//  UI never reports "Selected data deleted" or evicts vectors when SQL deletes
//  fail.
//

import Foundation

enum AgentMemoryWipeCategory: String, Sendable, Equatable {
    case pinnedFacts = "pinned facts"
    case episodes = "episodes"
    case conversationMemory = "conversation memory"
}

enum AgentMemoryVectorCleanup: Sendable, Equatable {
    case none
    case evictAgent
    case deleteAgentIndex
}

struct AgentMemoryWipeOutcome: Sendable, Equatable {
    var deletedPinnedFacts: Bool = false
    var deletedEpisodes: Bool = false
    var deletedConversationMemory: Bool = false
    var failures: [AgentMemoryWipeCategory: String] = [:]

    var allSucceeded: Bool { failures.isEmpty }

    func vectorCleanup(
        requestedChats: Bool,
        requestedFacts: Bool,
        requestedEpisodes: Bool
    ) -> AgentMemoryVectorCleanup {
        if requestedChats && requestedFacts && requestedEpisodes
            && deletedConversationMemory && deletedPinnedFacts && deletedEpisodes
        {
            return .deleteAgentIndex
        }
        if (requestedFacts && deletedPinnedFacts) || (requestedEpisodes && deletedEpisodes) {
            return .evictAgent
        }
        return .none
    }

    var failureSummary: String {
        let order: [AgentMemoryWipeCategory] = [.pinnedFacts, .episodes, .conversationMemory]
        let items = order.compactMap { category -> String? in
            guard let detail = failures[category] else { return nil }
            return "\(category.rawValue): \(detail)"
        }
        return items.joined(separator: "; ")
    }
}

enum AgentDataWiper {
    /// Run the selected memory-database deletes for `agentScope`.
    /// Each requested category is attempted independently so a failure in one
    /// does not silently masquerade as full success.
    static func wipeMemory(
        agentScope: String,
        wipeFacts: Bool,
        wipeEpisodes: Bool,
        wipeChats: Bool,
        isOpen: () -> Bool,
        open: () throws -> Void,
        deletePinnedFacts: (String) throws -> Void,
        deleteEpisodes: (String) throws -> Void,
        deleteConversationMemory: (String) throws -> Void
    ) -> AgentMemoryWipeOutcome {
        var outcome = AgentMemoryWipeOutcome()
        guard wipeFacts || wipeEpisodes || wipeChats else { return outcome }

        if !isOpen() {
            do {
                try open()
            } catch {
                let message = error.localizedDescription
                if wipeFacts { outcome.failures[.pinnedFacts] = message }
                if wipeEpisodes { outcome.failures[.episodes] = message }
                if wipeChats { outcome.failures[.conversationMemory] = message }
                return outcome
            }
        }

        if wipeFacts {
            do {
                try deletePinnedFacts(agentScope)
                outcome.deletedPinnedFacts = true
            } catch {
                outcome.failures[.pinnedFacts] = error.localizedDescription
            }
        }
        if wipeEpisodes {
            do {
                try deleteEpisodes(agentScope)
                outcome.deletedEpisodes = true
            } catch {
                outcome.failures[.episodes] = error.localizedDescription
            }
        }
        if wipeChats {
            do {
                try deleteConversationMemory(agentScope)
                outcome.deletedConversationMemory = true
            } catch {
                outcome.failures[.conversationMemory] = error.localizedDescription
            }
        }
        return outcome
    }

    static func wipeMemory(
        agentScope: String,
        wipeFacts: Bool,
        wipeEpisodes: Bool,
        wipeChats: Bool,
        database: MemoryDatabase = .shared
    ) -> AgentMemoryWipeOutcome {
        wipeMemory(
            agentScope: agentScope,
            wipeFacts: wipeFacts,
            wipeEpisodes: wipeEpisodes,
            wipeChats: wipeChats,
            isOpen: { database.isOpen },
            open: { try database.open() },
            deletePinnedFacts: { try database.deletePinnedFacts(forAgent: $0) },
            deleteEpisodes: { try database.deleteEpisodes(forAgent: $0) },
            deleteConversationMemory: { try database.deleteConversationMemory(forAgent: $0) }
        )
    }
}
