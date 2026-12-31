//
//  MemoryProvider.swift
//  osaurus
//
//  The seam between Osaurus and a memory backend. The built-in engine
//  (SQLite + VecturaKit) is one provider; at most one external provider
//  (a local MCP memory server) runs beside it. `MemoryCoordinator` is the
//  only caller: chat, HTTP, subagents, tools and previews talk to the
//  coordinator, never to a provider directly.
//

import Foundation

public struct MemoryProviderCapabilities: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let recall = MemoryProviderCapabilities(rawValue: 1 << 0)
    public static let recordTurn = MemoryProviderCapabilities(rawValue: 1 << 1)
    public static let sessionEnd = MemoryProviderCapabilities(rawValue: 1 << 2)
    public static let search = MemoryProviderCapabilities(rawValue: 1 << 3)
    public static let store = MemoryProviderCapabilities(rawValue: 1 << 4)
}

/// One per-turn recall: what the next model call should be told it remembers.
public struct MemoryRecallRequest: Sendable, Equatable {
    /// Agent namespace (uppercase UUID string, or a namespace key).
    public var agentId: String
    public var query: String
    /// Project whose shared memory is recalled as a second lane.
    public var projectId: UUID?
    /// False when the agent's own memory is off. The project lane still
    /// assembles, because every chat in a project shares project memory.
    public var includeAgentLane: Bool
    /// Overrides `memoryBudgetTokens` for this call.
    public var budgetTokens: Int?
    /// False keeps the call on-engine (no external provider round trip).
    public var includeExternal: Bool

    public init(
        agentId: String,
        query: String,
        projectId: UUID? = nil,
        includeAgentLane: Bool = true,
        budgetTokens: Int? = nil,
        includeExternal: Bool = true
    ) {
        self.agentId = agentId
        self.query = query
        self.projectId = projectId
        self.includeAgentLane = includeAgentLane
        self.budgetTokens = budgetTokens
        self.includeExternal = includeExternal
    }
}

/// One finished user/assistant exchange, with every lane it should land in.
public struct MemoryTurnRecord: Sendable {
    public enum Distill: Sendable, Equatable {
        /// Transcript only; no pending signal.
        case none
        /// The agent's own session: buffers a signal and tracks the session.
        case session(MemoryService.TurnProvenance)
        /// A spawned run on the agent's behalf: buffers a signal without
        /// re-pointing the agent's live session.
        case delegated
    }

    public var agentId: String
    /// Key the distiller groups pending signals by.
    public var conversationId: String
    /// Key transcript rows are written under. Nil skips both transcript
    /// lanes (agent and project), e.g. a chat with no persisted session.
    public var transcriptConversationId: String?
    /// Without the contract a delegated task is sent with.
    public var userMessage: String
    /// A host-authored user turn (helper report) is never stored as the
    /// user's words; the assistant's reply to it still is.
    public var userIsHostAuthored: Bool
    public var assistantMessage: String?
    /// Transcript chunk index of the user row; the assistant row is +1.
    public var userChunkIndex: Int
    public var title: String?
    /// `yyyy-MM-dd` the distiller dates the session with.
    public var sessionDate: String?
    /// `created_at` override for transcript rows (bulk ingest of dated history).
    public var transcriptDate: String?
    public var projectId: UUID?
    /// The agent's own transcript lane. False when the agent's memory is off.
    public var writesAgentTranscript: Bool
    public var distill: Distill
    /// The exchange of the agent-mode conversation this is; nil in every other chat.
    public var source: MemorySource?

    public init(
        agentId: String,
        conversationId: String,
        transcriptConversationId: String?,
        userMessage: String,
        userIsHostAuthored: Bool = false,
        assistantMessage: String?,
        userChunkIndex: Int,
        title: String? = nil,
        sessionDate: String? = nil,
        transcriptDate: String? = nil,
        projectId: UUID? = nil,
        writesAgentTranscript: Bool,
        distill: Distill,
        source: MemorySource? = nil
    ) {
        self.agentId = agentId
        self.conversationId = conversationId
        self.transcriptConversationId = transcriptConversationId
        self.userMessage = DispatchEnvelope.withoutDelegationContract(userMessage)
        self.userIsHostAuthored = userIsHostAuthored
        self.assistantMessage = assistantMessage
        self.userChunkIndex = userChunkIndex
        self.title = title
        self.sessionDate = sessionDate
        self.transcriptDate = transcriptDate
        self.projectId = projectId
        self.writesAgentTranscript = writesAgentTranscript
        self.distill = distill
        self.source = source
    }

    /// External providers see only the user's own exchanges in the agent's
    /// own memory: never helper reports, delegated runs, or memory-off agents.
    var isExternallyRecordable: Bool {
        guard writesAgentTranscript, !userIsHostAuthored else { return false }
        if case .session(.user) = distill { return true }
        return false
    }
}

public enum MemorySearchScope: String, Sendable, CaseIterable {
    case pinned
    case episodes
    case transcript
}

public struct MemorySearchRequest: Sendable, Equatable {
    public var scope: MemorySearchScope
    public var query: String
    /// Nil searches every agent (the `search_memory` tool's documented default).
    public var agentId: String?
    public var days: Int
    public var topK: Int

    public init(scope: MemorySearchScope, query: String, agentId: String?, days: Int = 365, topK: Int = 10) {
        self.scope = scope
        self.query = query
        self.agentId = agentId
        self.days = days
        self.topK = topK
    }
}

public struct MemorySearchHit: Sendable, Equatable {
    public enum Kind: String, Sendable { case pinned, episode, transcript, external }

    public var kind: Kind
    public var content: String
    /// Stored date string as the engine keeps it (ISO or SQLite datetime).
    public var date: String
    public var salience: Double?
    public var title: String?
    public var role: String?
    public var topicsCSV: String?
    public var decisions: String?
    /// Display name of the provider, for external hits.
    public var source: String?

    public init(
        kind: Kind,
        content: String,
        date: String = "",
        salience: Double? = nil,
        title: String? = nil,
        role: String? = nil,
        topicsCSV: String? = nil,
        decisions: String? = nil,
        source: String? = nil
    ) {
        self.kind = kind
        self.content = content
        self.date = date
        self.salience = salience
        self.title = title
        self.role = role
        self.topicsCSV = topicsCSV
        self.decisions = decisions
        self.source = source
    }
}

/// An explicit write ("remember this"), from the agent tool or the
/// sandbox bridge. Goes through the same screen the distiller uses.
public struct MemoryStoreRequest: Sendable, Equatable {
    public var agentId: String
    public var content: String
    public var salience: Double
    public var tags: [String]
    /// `yyyy-MM-dd` the fact was stated; nil means now.
    public var statedAt: String?
    /// Subject/attribute key ("user.gym") for supersession; nil derives none.
    public var key: String?
    /// The exchange of the agent-mode conversation that asked for it.
    public var source: MemorySource?

    public init(
        agentId: String,
        content: String,
        salience: Double = 0.7,
        tags: [String] = [],
        statedAt: String? = nil,
        key: String? = nil,
        source: MemorySource? = nil
    ) {
        self.agentId = agentId
        self.content = content
        self.salience = salience
        self.tags = tags
        self.statedAt = statedAt
        self.key = key
        self.source = source
    }
}

public enum MemoryStoreResult: Sendable, Equatable {
    case stored(id: String)
    /// Stored, and marked these older same-key facts superseded.
    case superseded(id: String, replacedIds: [String])
    /// Stored as history: a newer same-key fact already exists.
    case historical(id: String, supersededBy: String)
    case duplicate(existingId: String)
    case rejected(reason: String)

    public var statusName: String {
        switch self {
        case .stored: return "stored"
        case .superseded: return "superseded"
        case .historical: return "historical"
        case .duplicate: return "duplicate"
        case .rejected: return "rejected"
        }
    }
}

public enum MemoryProviderHealth: Sendable, Equatable {
    case ready
    case degraded(String)
    case unavailable(String)

    public var isReady: Bool { self == .ready }

    public var message: String? {
        switch self {
        case .ready: return nil
        case .degraded(let m), .unavailable(let m): return m
        }
    }
}

public enum MemoryProviderError: Error, LocalizedError, Equatable {
    case serverNotFound
    case serverDisabled(String)
    /// The configured server is neither stdio nor a loopback HTTP URL.
    case notLocal(String)
    case toolNotConfigured(String)
    case invalidArgumentsTemplate(String)
    case timedOut(milliseconds: Int)
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .serverNotFound:
            return L("The selected MCP server no longer exists.")
        case .serverDisabled(let name):
            return String(format: L("MCP server “%@” is turned off."), name)
        case .notLocal(let url):
            return String(
                format: L("Memory providers must run on this Mac: “%@” is not a local stdio server or loopback URL."),
                url
            )
        case .toolNotConfigured(let which):
            return String(format: L("No %@ tool is configured."), which)
        case .invalidArgumentsTemplate(let detail):
            return String(format: L("The arguments template is not a JSON object: %@"), detail)
        case .timedOut(let ms):
            return String(format: L("The memory provider did not answer within %d ms."), ms)
        case .unsupported(let what):
            return String(format: L("This memory provider does not support %@."), what)
        }
    }
}

public protocol MemoryProvider: Sendable {
    var id: String { get }
    var displayName: String { get }
    var capabilities: MemoryProviderCapabilities { get }

    /// Text to inject for this turn, or nil when nothing is relevant.
    func recall(_ request: MemoryRecallRequest) async throws -> String?
    func recordTurn(_ turn: MemoryTurnRecord) async throws
    func sessionEnded(namespace: String, conversationId: String) async
    func search(_ request: MemorySearchRequest) async throws -> [MemorySearchHit]
    func store(_ request: MemoryStoreRequest) async throws -> MemoryStoreResult
    func health() async -> MemoryProviderHealth
}
