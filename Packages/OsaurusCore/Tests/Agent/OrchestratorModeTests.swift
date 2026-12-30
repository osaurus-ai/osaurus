//
//  OrchestratorModeTests.swift
//  osaurus
//
//  Existing configurations have no `orchestratorMode` key and must stay in
//  router mode; agent mode is only ever an explicit, persisted choice.
//

import Foundation
import Testing

@testable import OsaurusCore

struct OrchestratorModeTests {
    @Test func missingKeyDecodesAsRouter() throws {
        let config = try JSONDecoder().decode(DefaultAgentConfiguration.self, from: Data("{}".utf8))
        #expect(config.orchestratorMode == .router)
    }

    @Test func unrecognizedValueDecodesAsRouter() throws {
        let json = #"{"orchestratorMode": "something-else"}"#
        let config = try JSONDecoder().decode(DefaultAgentConfiguration.self, from: Data(json.utf8))
        #expect(config.orchestratorMode == .router)
    }

    @Test func agentModeRoundTrips() throws {
        let original = DefaultAgentConfiguration(orchestratorMode: .agent)
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(DefaultAgentConfiguration.self, from: data)
        #expect(decoded.orchestratorMode == .agent)
        #expect(decoded == original)
    }

    @Test func defaultIsRouter() {
        #expect(DefaultAgentConfiguration.default.orchestratorMode == .router)
    }
}
