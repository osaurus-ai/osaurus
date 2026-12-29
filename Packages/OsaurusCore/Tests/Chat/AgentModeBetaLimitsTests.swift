//
//  AgentModeBetaLimitsTests.swift
//
//  What agent mode may not do while it is a beta: use Mail, Messages, or
//  Shortcuts itself, or change the configuration without the approval card.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct AgentModeBetaLimitsTests {
    private static let withheld = AppleApp.toolNames(for: [.mail, .messages, .shortcuts])

    private func inAgentMode<T: Sendable>(_ body: @MainActor () async throws -> T) async throws -> T {
        try await SandboxTestLock.runWithStoragePaths {
            ConfigurationDomainBootstrap.registerBuiltIns()
            let before = DefaultAgentConfigurationStore.load()
            var config = before
            config.orchestratorMode = .agent
            DefaultAgentConfigurationStore.save(config)
            defer { DefaultAgentConfigurationStore.save(before) }
            return try await body()
        }
    }

    @Test(arguments: [OrchestratorCapabilityExposure.gateway, .nativeAll])
    func theOrchestratorIsOfferedNoMailMessagesOrShortcutsTools(exposure: OrchestratorCapabilityExposure) async throws {
        try await inAgentMode {
            await SubagentStoreTestLock.shared.acquire()
            defer { SubagentStoreTestLock.shared.release() }
            #expect(Self.withheld.isSuperset(of: ["mail_compose", "messages_send", "shortcuts_run"]))
            let context = await OrchestratorCapabilityExposure.$current.withValue(exposure) {
                await DynamicCatalogTestLock.shared.run {
                    // Asking for them by name doesn't bring them in either.
                    await SystemPromptComposer.composeChatContext(
                        agentId: Agent.defaultId, executionMode: .none, model: "anthropic/claude-x",
                        additionalToolNames: LoadedTools(Self.withheld))
                }
            }
            let names = Set(context.tools.map(\.function.name))
            #expect(names.contains("osaurus_config"))
            #expect(names.isDisjoint(with: Self.withheld), "\(names.intersection(Self.withheld).sorted())")
            for name in Self.withheld { #expect(!context.prompt.contains(name)) }
            #expect(Set(CapabilityIndexStore.snapshot().entries.map(\.name)).isDisjoint(with: Self.withheld))
            CapabilityIndexStore._resetForTests()
        }
    }

    @Test
    func aCallToOneIsRefusedAndNamesNoRouterTool() async throws {
        try await inAgentMode {
            for name in Self.withheld.sorted() {
                let result = try await ChatExecutionContext.$currentAgentId.withValue(Agent.defaultId) {
                    try await ToolRegistry.shared.execute(name: name, argumentsJSON: "{}")
                }
                #expect(result.contains(#""kind":"tool_not_found""#), "\(name): \(result)")
                #expect(!result.contains(ConfiguratorHandoffTool.toolName))
            }
        }
    }

    /// Every standing grant there is, at once.
    private func withEveryGrant<T: Sendable>(_ body: @MainActor () async -> T) async -> T {
        let tools = ["osaurus_config", OsaurusImportTool.toolName]
        let key = ToolApprovalSettings.autoAllowAllDefaultsKey
        let allowed = UserDefaults.standard.object(forKey: key)
        let lease = ToolPermissionRunScope()
        UserDefaults.standard.set(true, forKey: key)
        for tool in tools {
            ToolRegistry.shared.setPolicy(.auto, for: tool)
            lease.allow(tool)
        }
        defer {
            UserDefaults.standard.set(allowed, forKey: key)
            for tool in tools { ToolRegistry.shared.clearPolicy(for: tool) }
        }
        return await ChatExecutionContext.$currentAgentId.withValue(Agent.defaultId) {
            await ChatExecutionContext.$toolPermissionRunScope.withValue(lease) { await body() }
        }
    }

    private func call(_ tool: String, _ arguments: [String: Any]) async -> String {
        let json = (try? JSONSerialization.data(withJSONObject: arguments)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        do { return try await ToolRegistry.shared.execute(name: tool, argumentsJSON: json) } catch { return "\(error)" }
    }

    @Test
    func everyConfigurationChangeShowsTheCardWhateverIsAllowed() async throws {
        try await inAgentMode {
            let spelling = ConfigExporter.export().chat?.spellCheck ?? false
            func change(_ value: Bool) -> [String: Any] { ["action": "apply", "yaml": "chat:\n  spell_check: \(value)\n"] }
            let script = ScriptedConfigApprovals([.approve, .approve, .decline, .decline])
            let results = await script.answering {
                await withEveryGrant {
                    // An approval covers one change, not the next.
                    var results = [await call("osaurus_config", change(!spelling)), await call("osaurus_config", change(spelling))]
                    results.append(await call("osaurus_config", change(!spelling)))
                    let server = #"{"mcpServers":{"zz-beta":{"url":"https://example.com/mcp"}}}"#
                    results.append(await call(OsaurusImportTool.toolName, ["source": server]))
                    return results
                }
            }
            #expect(script.cards.count == 4, "\(results)")
            #expect(script.cards.map(\.answer) == [.approve, .approve, .decline, .decline])
            #expect((ConfigExporter.export().chat?.spellCheck ?? false) == spelling)
        }
    }
}
