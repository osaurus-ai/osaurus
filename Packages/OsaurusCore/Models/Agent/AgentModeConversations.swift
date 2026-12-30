//
//  AgentModeConversations.swift
//  osaurus
//
//  Which conversations belong to agent mode. The two modes keep their chats
//  apart: each lists only its own, and nothing is copied, merged, or deleted
//  when the user changes the mode. A chat belongs to the mode that was on
//  when it began, so a chat written by a schedule, a phone, or the API falls
//  on the right side without being marked.
//

import Foundation

public struct AgentModeConversations: Codable, Sendable, Equatable {
    /// A time agent mode was on; still on without an end.
    public struct Period: Codable, Sendable, Equatable {
        public let start: Date
        public var end: Date?
    }

    /// The Orchestrator's one conversation.
    public private(set) var home: UUID
    public private(set) var periods: [Period]

    public init(home: UUID = UUID(), periods: [Period] = []) {
        self.home = home
        self.periods = periods
    }

    /// The conversation was deleted; the next one is empty.
    mutating func startOver() { home = UUID() }

    mutating func modeChanged(to mode: OrchestratorMode, at now: Date) {
        let isOpen = periods.last.map { $0.end == nil } ?? false
        switch mode {
        case .agent where !isOpen: periods.append(Period(start: now))
        case .router where isOpen: periods[periods.count - 1].end = now
        default: break
        }
    }

    /// `isElsewhere` is a chat another of the user's Macs runs. That Mac has
    /// its own mode, so here it stays with the router's.
    func contains(id: UUID, createdAt: Date, isElsewhere: Bool) -> Bool {
        if id == home { return true }
        guard !isElsewhere else { return false }
        return periods.contains { createdAt >= $0.start && $0.end.map { end in createdAt < end } ?? true }
    }
}

extension DefaultAgentConfiguration {
    /// Whether the mode in use lists this chat. Everything is listed until
    /// agent mode has been on once.
    func lists(id: UUID, createdAt: Date, isElsewhere: Bool) -> Bool {
        guard let agentModeConversations else { return true }
        return agentModeConversations.contains(id: id, createdAt: createdAt, isElsewhere: isElsewhere)
            == (orchestratorMode == .agent)
    }
}
