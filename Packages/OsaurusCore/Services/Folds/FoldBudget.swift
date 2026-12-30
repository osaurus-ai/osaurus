//
//  FoldBudget.swift
//  osaurus
//
//  The marks a fold pass works between, from `agent-mode-runtime.json`,
//  resolved for one context window.
//

import Foundation

struct FoldConfig: Codable, Sendable, Equatable {
    var provisional: Bool
    var source: String
    /// The history budget: this share of the context window, at most
    /// `historyMaxTokens`.
    var historyWindowFraction: Double
    var historyMaxTokens: Int
    /// A pass starts at the high mark and folds down to the low one.
    var highWater: Double
    var lowWater: Double
    /// Where the next pass starts being prepared while the user stays.
    var prepareWater: Double
    /// Where a pass may start while the user is away.
    var idleWater: Double
    /// The newest exchanges that never fold: at least this many, and as many
    /// as fit in this share of the history budget.
    var liveTailMinExchanges: Int
    var liveTailFraction: Double
    /// A tool result at least this long folds on its own.
    var bulkyResultTokens: Int
    /// The most one `read_fold` call returns.
    var readMaxCharacters: Int
    /// The most folds one `read_fold` search returns, within
    /// `readMaxCharacters`.
    var searchMaxFolds: Int
    /// What the fold model sees of each message and each tool result.
    var foldMessageCharacters: Int
    var foldResultCharacters: Int
    var foldMaxTokens: Int
    /// The most history one fold call is offered. A pass that needs more asks
    /// again, so a call stays short enough to finish.
    var foldRequestTokens: Int
    /// The same for a call made while the user stays. A message stops it, so
    /// it is shorter.
    var backgroundRequestTokens: Int
    /// After a pass that left the history above the high mark, the share of
    /// the history budget it must grow by before a pressure pass tries again.
    var retryGrowthFraction: Double
    var foldTimeoutSeconds: Double
    /// Passes after which a settled fold shrinks to its title line, and then
    /// leaves the prompt.
    var titleAfterPasses: Int
    var outOfContextAfterPasses: Int
    /// How long the stub of a joined fold may be before its older pieces are
    /// shortened, then left out.
    var joinedStubCharacters: Int
    /// Least similarity between a user message and a folded topic for the
    /// host to attach that topic's summary.
    var unpackMinSimilarity: Double
}

/// `FoldConfig` for one context window.
struct FoldBudget: Sendable, Equatable {
    let config: FoldConfig
    let historyTokens: Int

    init(config: FoldConfig, contextWindow: Int) {
        self.config = config
        historyTokens = min(config.historyMaxTokens, Int(Double(max(0, contextWindow)) * config.historyWindowFraction))
    }

    var highWaterTokens: Int { Int(Double(historyTokens) * config.highWater) }
    var prepareWaterTokens: Int { Int(Double(historyTokens) * config.prepareWater) }
    var idleWaterTokens: Int { Int(Double(historyTokens) * config.idleWater) }
    var lowWaterTokens: Int { Int(Double(historyTokens) * config.lowWater) }
    var retryGrowthTokens: Int { Int(Double(historyTokens) * config.retryGrowthFraction) }
    var liveTailTokens: Int { Int(Double(historyTokens) * config.liveTailFraction) }
}
