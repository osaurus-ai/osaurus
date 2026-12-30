//
//  MemorySource.swift
//  osaurus
//
//  Where in the agent-mode conversation something in memory came from, so a
//  topic the user deletes can take what memory learned from it along. Memory
//  is shared with router mode, so sources are kept beside it, in tables that
//  only agent mode creates and writes.
//

import Foundation
import os

/// One exchange of the Orchestrator's agent-mode conversation.
public struct MemorySource: Sendable, Hashable {
    public let conversation: UUID
    /// The user message the exchange starts with.
    public let turn: UUID
    /// How often the user had started fresh by then. The distiller never
    /// reads turns from both sides of a fresh start together.
    public let segment: Int

    public init(conversation: UUID, turn: UUID, segment: Int = 0) {
        self.conversation = conversation
        self.turn = turn
        self.segment = segment
    }

    /// The exchange running now, for code that runs outside its task: the
    /// sandbox's `memory` command arrives over a socket.
    static var running: MemorySource? {
        get { runningLock.withLock { $0 } }
        set { runningLock.withLock { $0 = newValue } }
    }

    private static let runningLock = OSAllocatedUnfairLock<MemorySource?>(initialState: nil)
}

/// Who stands behind a memory entry that is being written.
public enum MemorySupport: Sendable, Equatable {
    /// Not recorded: router mode, other agents, and imports.
    case unrecorded
    case turns([MemorySource])
    /// Another chat of the agent-mode Orchestrator. It keeps an entry that a
    /// topic also supports.
    case elsewhere

    /// What a write by `agentId` outside the agent-mode conversation counts as.
    static func outside(agentId: String) -> MemorySupport {
        DefaultAgentConfigurationStore.currentOrchestratorMode == .agent && agentId == Agent.defaultId.uuidString
            ? .elsewhere : .unrecorded
    }

    static func source(_ source: MemorySource?, agentId: String) -> MemorySupport {
        source.map { .turns([$0]) } ?? outside(agentId: agentId)
    }
}
