//
//  CapabilityGatewayTests.swift
//
//  The agent-mode gateway: a fixed `capability` tool over a frozen index,
//  argument checks before anything runs, and signal hooks that stay inert
//  while no fitted weights exist.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct CapabilityGatewayTests {
    private static let schema: JSONValue = .object([
        "type": .string("object"),
        "properties": .object([
            "city": .object(["type": .string("string")]),
            "days": .object(["type": .string("integer")]),
        ]),
        "required": .array([.string("city")]),
    ])

    private static let stubs = [
        EvalStubTools.Spec(name: "gw_stub_weather", description: "Weather for a city.", parameters: schema, kind: .mcp),
        EvalStubTools.Spec(name: "gw_stub_atlas", description: "Look up a place.", parameters: schema, kind: .skill),
    ]

    private func withStubs<T>(_ body: () async throws -> T) async rethrows -> T {
        let installed = EvalStubTools.install(Self.stubs)
        CapabilityIndexStore.idleRebuild()
        defer {
            EvalStubTools.uninstall(installed)
            CapabilityIndexStore._resetForTests()
        }
        return try await body()
    }

    private func call(_ arguments: JSONValue) async throws -> [String: Any] {
        let json = String(decoding: try JSONEncoder().encode(arguments), as: UTF8.self)
        let result = try await CapabilityGatewayTool().execute(argumentsJSON: json)
        return try #require(try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])
    }

    private func text(_ envelope: [String: Any]) -> String {
        (envelope["result"] as? [String: Any])?["text"] as? String ?? ""
    }

    private func compose(exposure: OrchestratorCapabilityExposure) async -> ComposedContext {
        ConfigurationDomainBootstrap.registerBuiltIns()
        let before = DefaultAgentConfigurationStore.load()
        var config = before
        config.orchestratorMode = .agent
        DefaultAgentConfigurationStore.save(config)
        defer { DefaultAgentConfigurationStore.save(before) }
        return await OrchestratorCapabilityExposure.$current.withValue(exposure) {
            await DynamicCatalogTestLock.shared.run {
                await SystemPromptComposer.composeChatContext(
                    agentId: Agent.defaultId, executionMode: .none, model: "anthropic/claude-x")
            }
        }
    }

    @Test
    func indexIsSortedDeduplicatedAndKeepsOnlyToolBackedHotNames() {
        let entry = { (name: String, backing: CapabilityEntry.Backing) in
            CapabilityEntry(name: name, kind: .plugin, useWhen: "Use \(name).\nSecond line.", parameters: nil, backing: backing)
        }
        let index = CapabilityIndex(
            entries: [entry("b_tool", .tool), entry("a_skill", .skill), entry("b_tool", .tool)],
            hotSet: ["b_tool", "a_skill", "missing"])
        #expect(index.entries.map(\.name) == ["a_skill", "b_tool"])
        #expect(index.hotSet == ["b_tool"])
        #expect(index.renderedLines == "- a_skill (plugin): Use a_skill. Second line.\n- b_tool (plugin): Use b_tool. Second line.")
        #expect(CapabilityIndex.empty.renderedLines == nil)
    }

    @Test
    func validatorReportsMissingUndeclaredAndMistypedArguments() {
        #expect(CapabilityArgumentValidator.errors(#"{"city":"Oslo","days":3}"#, schema: Self.schema).isEmpty)
        #expect(
            CapabilityArgumentValidator.errors(#"{"days":1.5,"when":"now"}"#, schema: Self.schema)
                == ["missing required `city`", "`days` is not integer", "undeclared `when`"])
        #expect(CapabilityArgumentValidator.errors("[1]", schema: Self.schema) == ["arguments are not a JSON object"])
    }

    @Test
    func hooksAreInertWithoutFittedWeights() async {
        let entries = ["a", "b", "c"].map {
            CapabilityEntry(name: $0, kind: .plugin, useWhen: "", parameters: nil, backing: .tool)
        }
        let missing = await UnfittedCapabilityPriorProvider().prior(over: entries.map(\.name))
        #expect(missing.missingReason == UnfittedCapabilityPriorProvider.reason)
        #expect(CapabilityGatewayHooks.resultOrder(entries, prior: missing) == entries)
        let measured = CapabilityGatewayHooks.resultOrder(entries, prior: .measured(["c": 0.9, "a": 0.1, "b": 0.1]))
        #expect(measured.map(\.name) == ["c", "a", "b"])
        #expect(CapabilityGatewayHooks.decodingBias(prior: .measured(["a": 1])).missingReason != nil)
        #expect(
            CapabilityGatewayHooks.disagreementRetry(callProbability: .measured(0.01), prior: .measured(["a": 1]))
                .missingReason != nil)
    }

    @Test
    func describeInvokeAndDiscoverGoThroughTheIndex() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            try await withStubs {
                let described = try await call(.object(["action": .string("describe"), "name": .string("gw_stub_weather")]))
                #expect(described["ok"] as? Bool == true)
                #expect(text(described).contains(#""kind":"mcp""#))

                let invoked = try await call(
                    .object([
                        "action": .string("invoke"), "name": .string("gw_stub_weather"),
                        "arguments": .object(["city": .string("Oslo")]),
                    ]))
                #expect(invoked["ok"] as? Bool == true, "got \(invoked)")

                let invalid = try await call(
                    .object([
                        "action": .string("invoke"), "name": .string("gw_stub_weather"),
                        "arguments": .object(["town": .string("Oslo")]),
                    ]))
                #expect(invalid["kind"] as? String == "invalid_args")
                #expect((invalid["message"] as? String)?.contains("missing required `city`") == true)

                let unknown = try await call(.object(["action": .string("invoke"), "name": .string("gw_stub_nope")]))
                #expect(unknown["kind"] as? String == "not_found")

                let skills = try await call(.object(["action": .string("discover"), "kind": .string("skill")]))
                #expect(text(skills).contains("gw_stub_atlas (skill)"))
                #expect(!text(skills).contains("gw_stub_weather"))
            }
        }
    }

    @Test
    func gatewayExposureKeepsCatalogOutOfTheSchemaAndListsItInThePrompt() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            await SubagentStoreTestLock.shared.acquire()
            defer { SubagentStoreTestLock.shared.release() }
            try await withStubs {
                let names = Self.stubs.map(\.name)
                let gateway = await compose(exposure: .gateway)
                let gatewayTools = Set(gateway.tools.map(\.function.name))
                #expect(gatewayTools.contains(CapabilityGatewayTool.toolName))
                #expect(gatewayTools.isDisjoint(with: names), "got \(gatewayTools.sorted())")
                #expect(gateway.prompt.contains("Installed capabilities:\n"))
                #expect(gateway.prompt.contains("- gw_stub_weather (mcp): Weather for a city."))

                let native = await compose(exposure: .nativeAll)
                let nativeTools = Set(native.tools.map(\.function.name))
                #expect(nativeTools.isSuperset(of: names))
                #expect(!nativeTools.contains(CapabilityGatewayTool.toolName))
                #expect(!native.prompt.contains("Installed capabilities:"))
            }
        }
    }

    @Test
    func hotSetJoinsTheSchemaOnlyAfterAnIdleRebuild() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            await SubagentStoreTestLock.shared.acquire()
            defer { SubagentStoreTestLock.shared.release() }
            let before = DefaultAgentConfigurationStore.load()
            defer { DefaultAgentConfigurationStore.save(before) }
            try await withStubs {
                var config = DefaultAgentConfigurationStore.load()
                config.capabilityHotSet = ["gw_stub_weather"]
                DefaultAgentConfigurationStore.save(config)
                let beforeRebuild = Set(await compose(exposure: .gateway).tools.map(\.function.name))
                #expect(!beforeRebuild.contains("gw_stub_weather"))

                CapabilityIndexStore.idleRebuild()
                let afterRebuild = Set(await compose(exposure: .gateway).tools.map(\.function.name))
                #expect(afterRebuild.contains("gw_stub_weather"))
                #expect(!afterRebuild.contains("gw_stub_atlas"))
            }
        }
    }

    @Test
    func noBaselineCarriesTheGateway() {
        ConfigurationDomainBootstrap.registerBuiltIns()
        #expect(ToolRegistry.shared.builtInToolNames.contains(CapabilityGatewayTool.toolName))
        for mode in [ExecutionMode.none] {
            let names = ToolRegistry.shared.alwaysLoadedSpecs(mode: mode).map(\.function.name)
            #expect(!names.contains(CapabilityGatewayTool.toolName))
        }
    }
}
