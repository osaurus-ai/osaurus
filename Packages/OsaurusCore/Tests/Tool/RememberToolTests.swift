//
//  RememberToolTests.swift
//  OsaurusCoreTests
//
//  `remember` writes into the calling agent's own memory through
//  `MemoryCoordinator.store`: tagged `source:agent`, screened like distilled
//  facts, superseded by key, refused when memory is off.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct RememberToolTests {
    private static func withIsolatedMemory(
        enabled: Bool = true,
        _ body: @escaping @Sendable () async throws -> Void
    ) async throws {
        try await SandboxTestLock.runWithStoragePaths {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "osaurus-remember-\(UUID().uuidString)",
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let previousRoot = OsaurusPaths.overrideRoot
            OsaurusPaths.overrideRoot = root
            MemoryConfigurationStore.invalidateCache()
            MemoryDatabase.shared.close()
            try MemoryDatabase.shared.openInMemory()
            defer {
                MemoryDatabase.shared.close()
                MemoryConfigurationStore.invalidateCache()
                OsaurusPaths.overrideRoot = previousRoot
                try? FileManager.default.removeItem(at: root)
            }
            var config = MemoryConfiguration.default
            config.enabled = enabled
            MemoryConfigurationStore.save(config)
            try await body()
        }
    }

    private static func run(_ agent: UUID, _ json: String) async throws -> String {
        try await ChatExecutionContext.$currentAgentId.withValue(agent) {
            try await RememberTool().execute(argumentsJSON: json)
        }
    }

    @Test func storesIntoTheCallingAgentsLaneTaggedAsAgent() async throws {
        try await Self.withIsolatedMemory {
            let agent = UUID()
            let result = try await Self.run(agent, #"{"content":"The user's sailboat is named Peregrine Dusk."}"#)
            #expect(!ToolEnvelope.isError(result))
            #expect(result.contains("Saved to memory"))
            let facts = try MemoryDatabase.shared.loadPinnedFacts(agentId: agent.uuidString, limit: 10)
            #expect(facts.map(\.content) == ["The user's sailboat is named Peregrine Dusk."])
            #expect(facts.first?.tags.contains("source:agent") == true)
            #expect(try MemoryDatabase.shared.loadPinnedFacts(agentId: Agent.defaultId.uuidString, limit: 10).isEmpty)
        }
    }

    @Test func sameKeyReplacesTheOlderFactAndRepeatsAreNoOps() async throws {
        try await Self.withIsolatedMemory {
            let agent = UUID()
            _ = try await Self.run(agent, #"{"content":"The user's gym is Ironwood Fitness.","key":"user.gym"}"#)
            let second = try await Self.run(
                agent,
                #"{"content":"The user's gym is Basalt Athletic Club.","key":"user.gym"}"#
            )
            #expect(second.contains("replaces 1 older fact"))
            let again = try await Self.run(
                agent,
                #"{"content":"The user's gym is Basalt Athletic Club.","key":"user.gym"}"#
            )
            #expect(again.contains("Already in memory"))
            let facts = try MemoryDatabase.shared.loadPinnedFacts(agentId: agent.uuidString, limit: 10)
            #expect(facts.map(\.content) == ["The user's gym is Basalt Athletic Club."])
        }
    }

    @Test func rejectsEmptyAndOversizedContent() async throws {
        try await Self.withIsolatedMemory {
            let empty = try await Self.run(UUID(), #"{"content":"   "}"#)
            #expect(ToolEnvelope.isError(empty))
            let long = String(repeating: "a", count: RememberTool.maxContentChars + 1)
            let oversized = try await Self.run(UUID(), #"{"content":"\#(long)"}"#)
            #expect(ToolEnvelope.isError(oversized))
        }
    }

    @Test func refusesWhenMemoryIsOff() async throws {
        try await Self.withIsolatedMemory(enabled: false) {
            let agent = UUID()
            let result = try await Self.run(agent, #"{"content":"The user's sailboat is named Peregrine Dusk."}"#)
            #expect(ToolEnvelope.isError(result))
            #expect(try MemoryDatabase.shared.loadPinnedFacts(agentId: agent.uuidString, limit: 10).isEmpty)
        }
    }

    @Test func isNeverReachableFromExternalSurfaces() {
        #expect(ToolRegistry.externallyDeniedToolNames.contains("remember"))
    }
}
