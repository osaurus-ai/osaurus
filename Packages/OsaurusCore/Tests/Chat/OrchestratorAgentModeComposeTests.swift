//
//  OrchestratorAgentModeComposeTests.swift
//
//  The Orchestrator in agent mode composes like a custom agent that also
//  holds the configure tools, with its own prompt; switching back to router
//  mode leaves the router output as it was before the switch.
//

import Combine
import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct OrchestratorAgentModeComposeTests {

    private func compose(model: String, mode: OrchestratorMode) async -> ComposedContext {
        ConfigurationDomainBootstrap.registerBuiltIns()
        let before = DefaultAgentConfigurationStore.load()
        var config = before
        config.orchestratorMode = mode
        DefaultAgentConfigurationStore.save(config)
        defer { DefaultAgentConfigurationStore.save(before) }
        return await DynamicCatalogTestLock.shared.run {
            await SystemPromptComposer.composeChatContext(
                agentId: Agent.defaultId, executionMode: .none, model: model)
        }
    }

    static func renderTools(_ tools: [Tool]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try tools.map { tool in
            String(decoding: try encoder.encode(tool.function), as: UTF8.self)
        }.joined(separator: "\n")
    }

    @Test(arguments: ["qwen3-8b", "anthropic/claude-x"])
    func switchingToAgentAndBackLeavesRouterOutputUnchanged(model: String) async throws {
        try await SandboxTestLock.runWithStoragePaths {
            await SubagentStoreTestLock.shared.acquire()
            defer { SubagentStoreTestLock.shared.release() }
            var before = await compose(model: model, mode: .router)
            var agent = before
            var after = before
            // The prompt lists the user's agents, and other suites add and
            // delete some meanwhile. Compare again only when that happened.
            for _ in 0 ..< 20 {
                var agentsChanged = false
                let watch = AgentManager.shared.$agents.dropFirst().sink { _ in agentsChanged = true }
                before = await compose(model: model, mode: .router)
                agent = await compose(model: model, mode: .agent)
                after = await compose(model: model, mode: .router)
                watch.cancel()
                if !agentsChanged { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(agent.prompt != before.prompt)
            #expect(after.prompt == before.prompt)
            let toolsBefore = try Self.renderTools(before.tools)
            let toolsAfter = try Self.renderTools(after.tools)
            #expect(toolsAfter == toolsBefore)
        }
    }

    @Test(arguments: ["qwen3-8b", "anthropic/claude-x"])
    func agentModeHoldsTheConfigureToolsAndNoRoutingOrLoaderTools(model: String) async throws {
        try await SandboxTestLock.runWithStoragePaths {
            await SubagentStoreTestLock.shared.acquire()
            defer { SubagentStoreTestLock.shared.release() }
            let names = Set(await compose(model: model, mode: .agent).tools.map(\.function.name))
            #expect(names.isSuperset(of: ToolRegistry.orchestratorAgentConfigureToolNames), "got \(names.sorted())")
            #expect(names.contains("clarify"))
            let absent: Set<String> = [
                StatusTool.toolName, ConfiguratorHandoffTool.toolName, ArchitectHandoffTool.toolName,
                "capabilities", "capabilities_load", "capabilities_discover",
            ]
            #expect(names.isDisjoint(with: absent), "got \(names.intersection(absent).sorted())")
        }
    }

    @Test
    func stubCatalogToolsAreNativeInAgentModeOnly() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            await SubagentStoreTestLock.shared.acquire()
            defer { SubagentStoreTestLock.shared.release() }
            let schema: JSONValue = .object([
                "type": .string("object"),
                "properties": .object(["city": .object(["type": .string("string")])]),
                "required": .array([.string("city")]),
            ])
            let specs = ["eval_stub_weather", "eval_stub_zip"].map {
                EvalStubTools.Spec(name: $0, description: "Stub \($0).", parameters: schema)
            }
            let installed = EvalStubTools.install(specs)
            defer { EvalStubTools.uninstall(installed) }
            #expect(installed == specs.map(\.name))
            let agent = Set(await compose(model: "anthropic/claude-x", mode: .agent).tools.map(\.function.name))
            let router = Set(await compose(model: "anthropic/claude-x", mode: .router).tools.map(\.function.name))
            #expect(agent.isSuperset(of: installed), "got \(agent.sorted())")
            #expect(router.isDisjoint(with: installed), "got \(router.sorted())")
        }
    }

    @Test
    func agentModePromptPutsIdentityFirstAndHasNoRouterText() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            await SubagentStoreTestLock.shared.acquire()
            defer { SubagentStoreTestLock.shared.release() }
            let prompt = await compose(model: "anthropic/claude-x", mode: .agent).prompt
            let identity = OrchestratorAgentPromptBuilder.identity(name: Agent.defaultAgentNameOverride ?? "Osaurus")
            let identityAt = try #require(prompt.range(of: identity))
            let rulesAt = try #require(prompt.range(of: "Rules:"))
            #expect(identityAt.lowerBound < rulesAt.lowerBound)
            #expect(!prompt.contains("configurator_handoff"))
            #expect(!prompt.contains("Routes:"))
            #expect(prompt.contains("`osaurus_config`"))
        }
    }

    @Test
    func configureGateOpensForTheOrchestratorOnlyInAgentMode() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            let before = DefaultAgentConfigurationStore.load()
            defer { DefaultAgentConfigurationStore.save(before) }
            @MainActor func gate(_ mode: OrchestratorMode) -> String? {
                var config = before
                config.orchestratorMode = mode
                DefaultAgentConfigurationStore.save(config)
                return ChatExecutionContext.$currentAgentId.withValue(Agent.defaultId) {
                    ConfigurationToolBase.defaultAgentGateFailure(tool: "osaurus_config")
                }
            }
            #expect(gate(.agent) == nil)
            #expect(gate(.router)?.contains("configurator_handoff") == true)
        }
    }

    @Test
    func identityStaysUnderOneHundredTokens() {
        #expect(TokenEstimator.estimate(OrchestratorAgentPromptBuilder.identity(name: "Osaurus")) < 100)
    }

    @Test
    func rulesNameOnlyToolsTheSchemaHolds() throws {
        OrchestratorAgentPromptBuilder._resetForTests()
        let bare = OrchestratorAgentPromptBuilder.render(
            name: "Osaurus", persona: "", toolsAvailable: true,
            exposure: .init(configure: false, delegate: false, clarify: false))
        #expect(!bare.contains("`osaurus_config`"))
        #expect(!bare.contains("`run_workflow`"))
        #expect(!bare.contains("`clarify`"))
        let full = OrchestratorAgentPromptBuilder.render(
            name: "Osaurus", persona: "Be playful.", toolsAvailable: true,
            exposure: .from(toolNames: ToolRegistry.orchestratorAgentConfigureToolNames.union(["run_workflow", "clarify"])))
        #expect(full.contains("`osaurus_config`"))
        #expect(full.contains("`run_workflow`"))
        #expect(full.contains("`clarify`"))
        let persona = try #require(full.range(of: "Be playful."))
        let rules = try #require(full.range(of: "Rules:"))
        #expect(persona.lowerBound < rules.lowerBound)
    }
}
