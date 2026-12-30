//
//  OrchestratorTargetsTests.swift
//
//  What the agent-mode Orchestrator can hand work to: helpers, agents,
//  workflows, and the Architect, in the index and through the gateway, with
//  a schema that doesn't move when one is added. Also its notes file and
//  configuration through a scripted approval card.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct OrchestratorTargetsTests {
    private func inAgentMode(_ body: @MainActor @Sendable () async throws -> Void) async throws {
        try await SandboxTestLock.runWithStoragePaths {
            await SubagentStoreTestLock.shared.acquire()
            defer { SubagentStoreTestLock.shared.release() }
            ConfigurationDomainBootstrap.registerBuiltIns()
            await SkillManager.shared.refresh()
            let before = DefaultAgentConfigurationStore.load()
            var config = before
            config.orchestratorMode = .agent
            DefaultAgentConfigurationStore.save(config)
            CapabilityIndexStore._resetForTests()
            defer {
                DefaultAgentConfigurationStore.save(before)
                CapabilityIndexStore._resetForTests()
                try? FileManager.default.removeItem(at: OsaurusPaths.orchestratorNotesFile())
            }
            try await body()
        }
    }

    private func compose(_ exposure: OrchestratorCapabilityExposure) async -> ComposedContext {
        await OrchestratorCapabilityExposure.$current.withValue(exposure) {
            await SystemPromptComposer.composeChatContext(
                agentId: Agent.defaultId, executionMode: .none, model: "anthropic/claude-x")
        }
    }

    private func asOrchestrator(_ tool: any OsaurusTool, _ arguments: String) async throws -> String {
        try await ChatExecutionContext.$currentAgentId.withValue(Agent.defaultId) {
            try await ChatExecutionContext.$currentSessionId.withValue("targets-test") {
                try await tool.execute(argumentsJSON: arguments)
            }
        }
    }

    private func installWorkflow(_ name: String) throws -> (installed: UUID, template: UUID) {
        let definition = WorkflowDefinition(
            inputSchema: WF.object(["task": WF.string]), outputSchema: WF.object([:]),
            nodes: [WF.code("echo", input: .object([:]), output: WF.object([:]))], edges: [])
        let template = try TemplateStore.shared.save(WF.template(definition, name: name))
        let installed = try InstalledWorkflowStore.shared.install(template, bindings: InstallBindings())
        try InstalledWorkflowStore.shared.setOrchestratorVisible(true, id: installed.id)
        return (installed.id, template.id)
    }

    @Test
    func theIndexListsHelpersAndTheArchitectButNotTheFilesHelper() async throws {
        try await inAgentMode {
            let index = CapabilityIndexStore.snapshot()
            #expect(index.entry(named: "Research")?.backing == .agent)
            #expect(index.entry(named: "Research")?.kind == .agent)
            #expect(index.entry(named: OrchestratorTargets.architectName)?.backing == .architect)
            #expect(index.entry(named: "Files") == nil)
            let catalogOnly = CapabilityIndexScope.$team.withValue(false) { OrchestratorTargets.agents() }
            #expect(catalogOnly.isEmpty)
        }
    }

    @Test
    func helpersCanBeHandedWorkInBothExposures() async throws {
        try await inAgentMode {
            let native = await compose(.nativeAll).tools.first { $0.function.name == RunWorkflowTool.toolName }
            let nativeSchema = try #require(native?.function.parameters?.compactJSONString)
            #expect(nativeSchema.contains("Research"))
            #expect(!nativeSchema.contains("\"Files\""))
            let gateway = await compose(.gateway).tools.first { $0.function.name == RunWorkflowTool.toolName }
            let gatewaySchema = try #require(gateway?.function.parameters?.compactJSONString)
            #expect(!gatewaySchema.contains("Research"), "the index lists the names")
        }
    }

    @Test
    func aWorkflowInstalledMidConversationWaitsForTheRebuildAndMovesNoBytes() async throws {
        try await inAgentMode {
            let before = await compose(.gateway)
            let ids = try installWorkflow("Zz weekly digest")
            defer {
                InstalledWorkflowStore.shared.delete(id: ids.installed)
                try? TemplateStore.shared.delete(id: ids.template)
            }
            let during = await compose(.gateway)
            #expect(during.prompt == before.prompt)
            #expect(try OrchestratorAgentModeComposeTests.renderTools(during.tools) == OrchestratorAgentModeComposeTests.renderTools(before.tools))

            CapabilityIndexStore.idleRebuild()
            let after = await compose(.gateway)
            #expect(after.prompt.contains("- Zz weekly digest (workflow)"))
            #expect(try OrchestratorAgentModeComposeTests.renderTools(after.tools) == OrchestratorAgentModeComposeTests.renderTools(before.tools))
            let contract = try await asOrchestrator(
                CapabilityGatewayTool(), #"{"action":"describe","name":"Zz weekly digest"}"#)
            #expect(contract.contains("echo"), "the contract lists the steps: \(contract)")
        }
    }

    @Test
    func invokingAnAgentThroughTheGatewayPassesTheTaskToRunWorkflow() async throws {
        try await inAgentMode {
            let seen = SeenCall()
            let result = try await EvaluatorToolStubs.$names.withValue([RunWorkflowTool.toolName]) {
                try await EvaluatorToolStubs.$respond.withValue({ tool, arguments in
                    seen.record(tool, arguments)
                    return "Three sources found."
                }) {
                    _ = try await asOrchestrator(CapabilityGatewayTool(), #"{"action":"describe","name":"Research"}"#)
                    return try await asOrchestrator(
                        CapabilityGatewayTool(),
                        #"{"action":"invoke","name":"Research","arguments":{"task":"Find three sources."}}"#)
                }
            }
            #expect(result.contains("Three sources found."))
            let call = try #require(seen.calls.first)
            #expect(call.tool == RunWorkflowTool.toolName)
            let sent = JSONValue.parse(call.arguments)?.objectValue
            #expect(sent?["workflow"]?.stringValue == "Research")
            #expect(sent?["input"]?.objectValue?["task"]?.stringValue == "Find three sources.")
        }
    }

    @Test
    func notesAreBoundedAndReachThePromptOnlyAtARebuild() async throws {
        try await inAgentMode {
            let tool = WorkingNotesTool()
            let before = await compose(.gateway)
            #expect(before.tools.contains { $0.function.name == WorkingNotesTool.toolName })
            let saved = try await asOrchestrator(tool, #"{"action":"add","text":"Prefers metric units."}"#)
            #expect(saved.contains("Prefers metric units."))
            #expect(await compose(.gateway).prompt == before.prompt)
            CapabilityIndexStore.idleRebuild()
            #expect(await compose(.gateway).prompt.contains("Your notes:\nPrefers metric units."))

            let limit = try #require(AgentModeRuntimeConfig.bundled?.notes.maxCharacters)
            let long = String(repeating: "x", count: limit)
            let refused = try await asOrchestrator(tool, #"{"action":"add","text":"\#(long)"}"#)
            #expect(refused.contains("Nothing was saved"))
            #expect(OrchestratorNotes.read() == "Prefers metric units.")
            _ = try await asOrchestrator(tool, #"{"action":"replace","old":"metric","text":"imperial"}"#)
            #expect(OrchestratorNotes.read() == "Prefers imperial units.")
            _ = try await asOrchestrator(tool, #"{"action":"replace","old":"Prefers imperial units.","text":""}"#)
            #expect(OrchestratorNotes.read().isEmpty)
        }
    }

    @Test
    func routerModeHasNoNotesTool() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            let names = await compose(.nativeAll).tools.map(\.function.name)
            #expect(!names.contains(WorkingNotesTool.toolName))
            let refused = try await asOrchestrator(WorkingNotesTool(), #"{"action":"read"}"#)
            #expect(refused.contains(#""ok":false"#))
        }
    }

    @Test
    func aScriptedCardDeclinesThenApprovesAndCreditsTheOrchestrator() async throws {
        try await ConfigHistoryLiveLock.withDatabase { database in
            try await MainActor.run { DefaultAgentConfigurationStore.load() }.withMode(.agent) {
                let original = await MainActor.run { ConfigExporter.export().chat?.spellCheck ?? false }
                let call = #"{"action":"apply","yaml":"chat:\n  spell_check: \#(!original)\n"}"#
                let script = await ScriptedConfigApprovals([.decline, .approve])
                let results = await script.answering {
                    var results: [String] = []
                    for _ in 0 ..< 2 {
                        let result = try? await ChatExecutionContext.$currentAgentId.withValue(Agent.defaultId) {
                            try await ChatExecutionContext.$currentSessionId.withValue("scripted") {
                                try await OsaurusConfigTool().execute(argumentsJSON: call)
                            }
                        }
                        results.append(result ?? "")
                    }
                    return results
                }
                let cards = await script.cards
                #expect(cards.map(\.answer) == [.decline, .approve], "\(results)")
                #expect(cards.allSatisfy { $0.scripted && $0.summary.contains("chat") })
                let row = try #require(try ConfigHistoryLiveLock.latestApply(database))
                #expect(row.caller == .orchestrator(sessionId: "scripted"))
                #expect(row.approvalId != nil)
                #expect(try database.list(limit: 50).filter { !$0.caller.isObserved }.count == 1, "the declined change left no row")
            }
        }
    }
}

private final class SeenCall: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [(tool: String, arguments: String)] = []
    var calls: [(tool: String, arguments: String)] { lock.withLock { stored } }
    func record(_ tool: String, _ arguments: String) { lock.withLock { stored.append((tool, arguments)) } }
}

private extension DefaultAgentConfiguration {
    /// Runs `body` with this configuration in `mode`, then restores it.
    func withMode(_ mode: OrchestratorMode, _ body: @Sendable () async throws -> Void) async throws {
        var changed = self
        changed.orchestratorMode = mode
        let stored = changed
        await MainActor.run { DefaultAgentConfigurationStore.save(stored) }
        do { try await body() } catch {
            await MainActor.run { DefaultAgentConfigurationStore.save(self) }
            throw error
        }
        await MainActor.run { DefaultAgentConfigurationStore.save(self) }
    }
}
