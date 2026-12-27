//
//  CapabilityUseLogTests.swift
//
//  The hot set follows use in the app, and only at an idle rebuild.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct CapabilityUseLogTests {
    private let config = HotSetConfig(provisional: true, source: "test", maxEntries: 2, minUses: 2, windowDays: 10)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func counts(_ uses: [(String, Int)], at date: Date) -> CapabilityUseCounts {
        var counts = CapabilityUseCounts()
        for (name, times) in uses { for _ in 0..<times { counts.note(name, at: date, windowDays: 10) } }
        return counts
    }

    @Test
    func theMostUsedEligibleEntriesArePromoted() {
        let used = counts([("a", 2), ("b", 5), ("c", 3), ("once", 1), ("gone", 9)], at: now)
        let eligible: Set = ["a", "b", "c", "once"]
        #expect(used.promoted(eligible: eligible, current: [], config: config, now: now) == ["b", "c"])
    }

    @Test
    func aTieKeepsWhatIsPromotedAlready() {
        let used = counts([("a", 2), ("b", 2), ("c", 2)], at: now)
        #expect(used.promoted(eligible: ["a", "b", "c"], current: ["c"], config: config, now: now) == ["c", "a"])
    }

    @Test
    func oldUseStopsCounting() {
        var used = counts([("a", 5)], at: now)
        let later = now.addingTimeInterval(11 * 86_400)
        #expect(used.promoted(eligible: ["a"], current: ["a"], config: config, now: later).isEmpty)
        used.note("b", at: later, windowDays: 10)
        #expect(used.runs["a"] == nil)
    }

    @Test
    func useReachesTheSchemaOnlyAtAnIdleRebuildAndNeverUnlessTheAppTurnedItOn() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            await SubagentStoreTestLock.shared.acquire()
            defer { SubagentStoreTestLock.shared.release() }
            ConfigurationDomainBootstrap.registerBuiltIns()
            let before = DefaultAgentConfigurationStore.load()
            var stored = before
            stored.orchestratorMode = .agent
            DefaultAgentConfigurationStore.save(stored)
            let installed = EvalStubTools.install([
                .init(
                    name: "use_stub", description: "Stub.",
                    parameters: .object(["type": .string("object"), "properties": .object([:])]), kind: .mcp)
            ])
            let wasOn = CapabilityUseLog.isOn
            defer {
                CapabilityUseLog.isOn = wasOn
                EvalStubTools.uninstall(installed)
                CapabilityIndexStore._resetForTests()
                DefaultAgentConfigurationStore.save(before)
                try? FileManager.default.removeItem(at: OsaurusPaths.capabilityUseFile())
            }
            CapabilityIndexStore.idleRebuild()
            func use(_ times: Int) async throws {
                for _ in 0..<times {
                    _ = try await ChatExecutionContext.$currentAgentId.withValue(Agent.defaultId) {
                        try await ToolRegistry.shared.execute(name: "use_stub", argumentsJSON: "{}")
                    }
                }
            }
            CapabilityUseLog.isOn = false
            try await use(4)
            #expect(CapabilityUseLog.read() == CapabilityUseCounts())

            CapabilityUseLog.isOn = true
            let needed = try #require(CapabilityUseLog.config?.minUses)
            try await use(needed)
            #expect(CapabilityIndexStore.snapshot().hotSet.isEmpty)
            #expect(CapabilityIndexStore.isStale)
            #expect(CapabilityIndexStore.idleRebuild().hotSet == ["use_stub"])
            CapabilityUseLog.isOn = false
            #expect(CapabilityIndexStore.idleRebuild().hotSet.isEmpty)
        }
    }
}
