//
//  AgentModeRuntimeConfig.swift
//  osaurus
//
//  Undecided agent-mode budgets, read from `agent-mode-runtime.json`, where
//  each is marked provisional with its source.
//

import Foundation

struct AgentModeRuntimeConfig: Decodable, Sendable {
    struct Idle: Decodable, Sendable {
        let provisional: Bool
        let source: String
        /// Seconds without input after which the user counts as away.
        let thresholdSeconds: Double
        /// How often pending idle work looks for that.
        let checkSeconds: Double
    }

    struct Notes: Decodable, Sendable {
        let provisional: Bool
        let source: String
        /// The most the Orchestrator's notes file may hold.
        let maxCharacters: Int
    }

    let idle: Idle
    let notes: Notes
    let hotSet: HotSetConfig
    let folds: FoldConfig

    /// Nil only if the app was packaged without the file.
    static let bundled: AgentModeRuntimeConfig? = {
        guard
            let url = Bundle.module.url(
                forResource: "agent-mode-runtime", withExtension: "json", subdirectory: "AgentMode")
                ?? Bundle.module.url(forResource: "agent-mode-runtime", withExtension: "json"),
            let data = try? Data(contentsOf: url)
        else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }()
}
