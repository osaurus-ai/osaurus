//
//  CapabilityIndexLoadingTests.swift
//
//  The capability index is never kept from before skills load, and the app
//  rebuilds it only when something changed and the user is away.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct CapabilityIndexLoadingTests {
    private func inAgentMode(_ body: @MainActor @Sendable () async throws -> Void) async throws {
        try await SandboxTestLock.runWithStoragePaths {
            await SubagentStoreTestLock.shared.acquire()
            defer { SubagentStoreTestLock.shared.release() }
            ConfigurationDomainBootstrap.registerBuiltIns()
            let before = DefaultAgentConfigurationStore.load()
            var config = before
            config.orchestratorMode = .agent
            DefaultAgentConfigurationStore.save(config)
            CapabilityIndexStore._resetForTests()
            do {
                try await body()
                DefaultAgentConfigurationStore.save(before)
                CapabilityIndexStore._resetForTests()
                await SkillManager.shared.refresh()
            } catch {
                DefaultAgentConfigurationStore.save(before)
                CapabilityIndexStore._resetForTests()
                await SkillManager.shared.refresh()
                throw error
            }
        }
    }

    private func gatewayPrompt() async -> String {
        await OrchestratorCapabilityExposure.$current.withValue(.gateway) {
            await SystemPromptComposer.composeChatContext(
                agentId: Agent.defaultId, executionMode: .none, model: "anthropic/claude-x").prompt
        }
    }

    @Test
    func theFirstRequestBeforeSkillsLoadStillListsThem() async throws {
        try await inAgentMode {
            await SkillManager.shared.refresh()
            let skill = try #require(SkillManager.shared.skills.first { $0.isBuiltIn }?.name)
            SkillManager.shared._unloadForTests()
            #expect(await gatewayPrompt().contains("- \(skill) (skill)"))
        }
    }

    @Test
    func aGatewayCallBeforeSkillsLoadFindsThem() async throws {
        try await inAgentMode {
            await SkillManager.shared.refresh()
            let skill = try #require(SkillManager.shared.skills.first { $0.isBuiltIn }?.name)
            SkillManager.shared._unloadForTests()
            let result = try await CapabilityGatewayTool().execute(
                argumentsJSON: #"{"action":"describe","name":"\#(skill)"}"#)
            #expect(result.contains(#""ok":true"#), "got \(result)")
        }
    }

    @Test
    func anIndexReadBeforeSkillsLoadIsNotKept() async throws {
        try await inAgentMode {
            await SkillManager.shared.refresh()
            SkillManager.shared._unloadForTests()
            #expect(!CapabilityIndexStore.snapshot().entries.contains { $0.backing == .skill })
            await SkillManager.shared.refresh()
            #expect(CapabilityIndexStore.snapshot().entries.contains { $0.backing == .skill })
        }
    }

    @Test
    func anInstallIsAppliedOnlyWhenTheUserIsAwayAndNothingRuns() async throws {
        try await inAgentMode {
            await SkillManager.shared.refresh()
            var idleSeconds = 0.0
            var working = true
            let idle = try #require(AgentModeRuntimeConfig.bundled?.idle)
            let rebuilder = CapabilityIndexIdleRebuilder(
                idle: idle, secondsSinceLastInput: { idleSeconds }, isWorkInProgress: { working })
            let before = CapabilityIndexStore.snapshot()
            let installed = EvalStubTools.install([
                .init(name: "idle_stub", description: "Late arrival.", parameters: .object(["type": .string("object")]), kind: .mcp)
            ])
            defer { EvalStubTools.uninstall(installed) }

            #expect(!rebuilder.rebuildIfIdle(), "nothing was reported changed")
            rebuilder.installedSetChanged()
            #expect(!rebuilder.rebuildIfIdle())
            idleSeconds = idle.thresholdSeconds
            #expect(!rebuilder.rebuildIfIdle(), "a run is in progress")
            working = false
            idleSeconds = idle.thresholdSeconds - 1
            #expect(!rebuilder.rebuildIfIdle(), "the user is present")
            #expect(CapabilityIndexStore.snapshot() == before)

            idleSeconds = idle.thresholdSeconds
            #expect(rebuilder.rebuildIfIdle())
            #expect(CapabilityIndexStore.snapshot().entry(named: "idle_stub") != nil)
            #expect(!rebuilder.rebuildIfIdle(), "one rebuild per change")
        }
    }

    @Test
    func aLateSkillLoadKeepsTheHotSetReadAtTheLastRebuild() async throws {
        try await inAgentMode {
            await SkillManager.shared.refresh()
            let installed = EvalStubTools.install([
                .init(name: "hot_stub", description: "Promoted later.", parameters: .object(["type": .string("object")]), kind: .mcp)
            ])
            defer { EvalStubTools.uninstall(installed) }
            SkillManager.shared._unloadForTests()
            _ = CapabilityIndexStore.snapshot()
            var config = DefaultAgentConfigurationStore.load()
            config.capabilityHotSet = ["hot_stub"]
            DefaultAgentConfigurationStore.save(config)
            await SkillManager.shared.refresh()
            #expect(CapabilityIndexStore.snapshot().hotSet.isEmpty)
            #expect(CapabilityIndexStore.idleRebuild().hotSet == ["hot_stub"])
        }
    }
}
