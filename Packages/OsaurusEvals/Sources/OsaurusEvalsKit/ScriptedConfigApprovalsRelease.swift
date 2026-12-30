//
//  ScriptedConfigApprovalsRelease.swift
//  OsaurusEvalsKit
//
//  OsaurusCore leaves its approval-card script out of release builds. This
//  stand-in lets the evals still build that way. It stops the run instead of
//  going on, because an evaluator with no script approves every change.
//

#if !DEBUG
@MainActor
public final class ScriptedConfigApprovals {
    public enum Answer: String, Codable, Sendable {
        case approve, decline
    }

    public struct Card: Codable, Sendable, Equatable {
        public let summary: String
        public let diff: String?
        public let prune: Bool
        public let answer: Answer
        public let scripted: Bool
    }

    public let cards: [Card] = []

    public init(_ answers: [Answer]) {}

    public func answering<T: Sendable>(_ body: @MainActor () async -> T) async -> T {
        fatalError("Cases with approval cards need a debug build of osaurus-evals.")
    }
}
#endif
