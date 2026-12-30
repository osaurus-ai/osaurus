//
//  FoldTestSupport.swift
//

import Foundation

@testable import OsaurusCore

/// Puts each offered exchange in its own topic, or runs `reply`.
actor ScriptedFoldWriter: FoldWriter {
    private(set) var requests: [FoldRequest] = []
    private let reply: (@Sendable (FoldRequest, Int) throws -> String)?

    init(_ reply: (@Sendable (FoldRequest, Int) throws -> String)? = nil) { self.reply = reply }

    func write(_ request: FoldRequest, config: FoldConfig) async throws -> String {
        requests.append(request)
        return try reply?(request, requests.count) ?? Self.onePerExchange(request)
    }

    static func onePerExchange(_ request: FoldRequest) -> String {
        let topics = request.exchanges.map { exchange in
            """
            {"exchanges": [\(exchange.index)], "continues": null, "title": "Topic \(exchange.index)",
             "line": "Line \(exchange.index).", "summary": "Summary \(exchange.index).",
             "decisions": ["Decision \(exchange.index)"], "open_items": [], "references": [], "still_active": false}
            """
        }
        return "{\"topics\": [\(topics.joined(separator: ","))]}"
    }
}

actor SeenEpisodes: FoldEpisodeSink {
    private(set) var folds: [Int] = []
    func record(_ fold: TopicFold, conversation: UUID, at: Date) { folds.append(fold.number) }
}

struct FixedRecall: FoldRecallProvider {
    let scores: [Int: Double]
    func score(_ message: String, folds: [TopicFold]) async -> [Int: Double] {
        scores.filter { number, _ in folds.contains { $0.number == number } }
    }
}

@MainActor
enum FoldFixture {
    static var config: FoldConfig { AgentModeRuntimeConfig.bundled!.folds }

    /// A window whose history budget is `tokens`.
    static func budget(_ tokens: Int, _ edit: (inout FoldConfig) -> Void = { _ in }) -> FoldBudget {
        var config = config
        edit(&config)
        return FoldBudget(config: config, contextWindow: Int(Double(tokens) / config.historyWindowFraction))
    }

    static func text(_ label: String, tokens: Int) -> String {
        label + " " + String(repeating: "word ", count: tokens * 4 / 5)
    }

    static func exchange(_ conversation: HomeConversation, _ label: String, tokens: Int = 200, result: Int? = nil) {
        conversation.appendUser(text("question \(label)", tokens: tokens / 2))
        var rest: [ChatMessage] = []
        if let result {
            let call = ToolCall(
                id: "call_\(label)", type: "function", function: ToolCallFunction(name: "web_search", arguments: "{}"))
            rest.append(ChatMessage(role: "assistant", content: nil, tool_calls: [call], tool_call_id: nil))
            rest.append(
                ChatMessage(
                    role: "tool", content: text("result \(label)", tokens: result), tool_calls: nil,
                    tool_call_id: "call_\(label)"))
        }
        rest.append(ChatMessage(role: "assistant", content: text("answer \(label)", tokens: tokens / 2)))
        conversation.append(rest)
    }

    static func bytes(_ messages: [ChatMessage]) -> Data {
        messages.reduce(into: Data()) { $0 += HomeConversation.rendered($1) + Data([0x0A]) }
    }
}
