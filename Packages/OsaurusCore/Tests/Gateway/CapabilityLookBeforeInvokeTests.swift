//
//  CapabilityLookBeforeInvokeTests.swift
//
//  The gateway's protocol: an undescribed capability's first invoke returns
//  its contract and runs nothing, `discover` orders by a stated need, and
//  every ranking says where it came from.
//

import Foundation
import Testing

@testable import OsaurusCore

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [CapabilityGatewayEvent] = []

    func append(_ event: CapabilityGatewayEvent) {
        lock.lock()
        stored.append(event)
        lock.unlock()
    }

    var events: [CapabilityGatewayEvent] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

private struct EmbedderDown: LocalizedError {
    var errorDescription: String? { "embedder is down" }
}

@Suite(.serialized)
@MainActor
struct CapabilityLookBeforeInvokeTests {
    private static let schema: JSONValue = .object([
        "type": .string("object"),
        "properties": .object(["city": .object(["type": .string("string")])]),
        "required": .array([.string("city")]),
    ])

    private static func specs(_ schema: JSONValue = schema) -> [EvalStubTools.Spec] {
        [
            .init(name: "lbi_stub_atlas", description: "Look up a place.", parameters: schema, kind: .plugin),
            .init(name: "lbi_stub_weather", description: "Weather for a city.", parameters: schema, kind: .mcp),
        ]
    }

    private func withStubs<T>(_ body: () async throws -> T) async rethrows -> T {
        let installed = EvalStubTools.install(Self.specs())
        CapabilityIndexStore.idleRebuild()
        CapabilityDescribedLog._resetForTests()
        defer {
            EvalStubTools.uninstall(installed)
            CapabilityIndexStore._resetForTests()
            CapabilityDescribedLog._resetForTests()
        }
        return try await body()
    }

    private func call(_ json: String, session: String = "s1") async throws -> [String: Any] {
        let result = try await ChatExecutionContext.$currentSessionId.withValue(session) {
            try await CapabilityGatewayTool().execute(argumentsJSON: json)
        }
        return try #require(try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])
    }

    /// A call whose result joins `conversation`, as the tool loop leaves it.
    private func call(_ json: String, id: String, in conversation: HomeConversation) async throws -> String {
        let envelope = try await ChatExecutionContext.$currentToolCallId.withValue(id) { try await call(json) }
        conversation.appendUser("Request \(id).")
        let made = ToolCall(id: id, type: "function", function: ToolCallFunction(name: "capability", arguments: json))
        conversation.append([
            ChatMessage(role: "assistant", content: nil, tool_calls: [made], tool_call_id: nil),
            ChatMessage(role: "tool", content: text(envelope), tool_calls: nil, tool_call_id: id),
            ChatMessage(role: "assistant", content: "Answer \(id)."),
        ])
        return text(envelope)
    }

    private func text(_ envelope: [String: Any]) -> String {
        (envelope["result"] as? [String: Any])?["text"] as? String ?? ""
    }

    private let invoke = #"{"action":"invoke","name":"lbi_stub_weather","arguments":{"city":"Oslo"}}"#
    private let describe = #"{"action":"describe","name":"lbi_stub_weather"}"#

    @Test
    func firstInvokeReturnsTheContractAndTheSecondRuns() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            try await withStubs {
                let log = EventLog()
                try await CapabilityGatewayObserver.$current.withValue({ log.append($0) }) {
                    let first = try await call(invoke)
                    #expect(first["ok"] as? Bool == true)
                    #expect((first["warnings"] as? [String])?.first?.contains("did not run") == true)
                    let second = try await call(invoke)
                    #expect(text(second) == "done")
                    let described = try await call(describe, session: "s2")
                    #expect(text(first) == text(described))
                    #expect(described["warnings"] == nil)
                }
                #expect(log.events.map(\.outcome) == [.contractReturned, .ran, .described])
                #expect(log.events.map(\.name) == Array(repeating: "lbi_stub_weather", count: 3))
            }
        }
    }

    @Test
    func aContractThatFoldedAwayIsReadAgain() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            try await withStubs {
                let conversation = HomeConversation(budget: FoldFixture.budget(2000))
                let contract = try await call(describe, id: "c1", in: conversation)
                #expect(try await call(invoke, id: "c2", in: conversation) == "done")
                for index in 0..<12 { FoldFixture.exchange(conversation, "\(index)") }
                #expect(CapabilityDescribedLog.names(sessionId: "s1") == ["lbi_stub_weather"])

                let pass = FoldPass(writer: ScriptedFoldWriter(), episodes: nil)
                _ = await pass.run(conversation, trigger: .pressure)
                #expect(conversation.state.folds.contains { $0.coveredTurnIDs.contains(conversation.turns[2].id) })
                #expect(CapabilityDescribedLog.names(sessionId: "s1").isEmpty)
                #expect(try await call(invoke, id: "c3", in: conversation) == contract)
                #expect(try await call(invoke, id: "c4", in: conversation) == "done")
            }
        }
    }

    @Test
    func describingCountsForOneConversationAndOneCapability() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            try await withStubs {
                _ = try await call(describe, session: "s1")
                #expect(text(try await call(invoke, session: "s1")) == "done")
                #expect(text(try await call(invoke, session: "s2")) != "done")
                let other = #"{"action":"invoke","name":"lbi_stub_atlas","arguments":{"city":"Oslo"}}"#
                #expect(text(try await call(other, session: "s1")) != "done")
            }
        }
    }

    @Test
    func aChangedContractIsShownAgain() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            try await withStubs {
                _ = try await call(describe)
                EvalStubTools.uninstall(["lbi_stub_weather"])
                let changed: JSONValue = .object([
                    "type": .string("object"),
                    "properties": .object(["city": .object(["type": .string("string")]), "day": .object(["type": .string("string")])]),
                    "required": .array([.string("city")]),
                ])
                _ = EvalStubTools.install([Self.specs(changed)[1]])
                CapabilityIndexStore.idleRebuild()
                #expect(text(try await call(invoke)).contains(#""day""#))
                #expect(text(try await call(invoke)) == "done")
            }
        }
    }

    @Test
    func badArgumentsAfterDescribeAreReportedAndNothingRuns() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            try await withStubs {
                let log = EventLog()
                try await CapabilityGatewayObserver.$current.withValue({ log.append($0) }) {
                    _ = try await call(describe)
                    let bad = try await call(#"{"action":"invoke","name":"lbi_stub_weather","arguments":{"town":"Oslo"}}"#)
                    #expect(bad["kind"] as? String == "invalid_args")
                }
                #expect(log.events.map(\.outcome) == [.described, .invalidArguments])
            }
        }
    }

    @Test
    func discoverOrdersByTheStatedNeedAndRecordsTheReading() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            try await withStubs {
                let ranker = LocalEmbeddingCapabilityRanker(modelId: "fake/embedder") { texts in
                    texts.map { $0.contains("Weather") || $0 == "will it rain" ? [1, 0] : [0, 1] }
                }
                let log = EventLog()
                try await CapabilityGatewayHooks.$ranker.withValue(ranker) {
                    try await CapabilityGatewayObserver.$current.withValue({ log.append($0) }) {
                        let plain = text(try await call(#"{"action":"discover"}"#))
                        let ranked = text(try await call(#"{"action":"discover","query":"will it rain"}"#))
                        #expect(ranked.hasPrefix("- lbi_stub_weather (mcp)"))
                        #expect(Set(plain.split(separator: "\n")) == Set(ranked.split(separator: "\n")))
                        #expect(plain == CapabilityIndexStore.snapshot().renderedLines)
                    }
                }
                #expect(log.events.first?.reading == nil)
                let reading = try #require(log.events.last?.reading)
                #expect(reading.source == .localEmbeddings)
                #expect(reading.basis == .estimated)
                #expect(reading.modelId == "fake/embedder")
                #expect(!reading.weightsFitted)
                #expect(reading.scores["lbi_stub_weather"] == 1)
            }
        }
    }

    @Test
    func aFailedReadingIsMissingAndLeavesIndexOrder() async {
        let entries = ["b", "a", "c"].map {
            CapabilityEntry(name: $0, kind: .plugin, useWhen: "use \($0)", parameters: nil, backing: .tool)
        }
        let down = LocalEmbeddingCapabilityRanker(modelId: "m") { _ in throw EmbedderDown() }
        let failed = await down.rank(query: "q", entries: entries)
        #expect(failed.basis == .missing)
        #expect(failed.missingReason == "embedding failed: embedder is down")
        #expect(CapabilityGatewayHooks.resultOrder(entries, prior: failed.prior) == entries)

        let blank = LocalEmbeddingCapabilityRanker(modelId: "m") { $0.map { $0 == "q" ? [0, 0] : [1, 0] } }
        #expect(await blank.rank(query: "q", entries: entries).missingReason == "the query has no embedding")
    }

    /// The eval compares the two exposures, so without the app's own skills
    /// each must reach exactly what the other does.
    @Test
    func bothExposuresReachTheSameCapabilities() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            await SubagentStoreTestLock.shared.acquire()
            defer { SubagentStoreTestLock.shared.release() }
            ConfigurationDomainBootstrap.registerBuiltIns()
            let before = DefaultAgentConfigurationStore.load()
            var config = before
            config.orchestratorMode = .agent
            DefaultAgentConfigurationStore.save(config)
            defer { DefaultAgentConfigurationStore.save(before) }
            try await CapabilityIndexScope.$includesBuiltInSkills.withValue(false) {
                try await withStubs {
                    func tools(_ exposure: OrchestratorCapabilityExposure) async -> Set<String> {
                        await OrchestratorCapabilityExposure.$current.withValue(exposure) {
                            await DynamicCatalogTestLock.shared.run {
                                await SystemPromptComposer.composeChatContext(
                                    agentId: Agent.defaultId, executionMode: .none, model: "anthropic/claude-x")
                            }
                        }.tools.reduce(into: []) { $0.insert($1.function.name) }
                    }
                    let indexed = Set(CapabilityIndexStore.snapshot().entries.map(\.name))
                    let native = await tools(.nativeAll)
                    let gateway = await tools(.gateway).subtracting([CapabilityGatewayTool.toolName])
                    #expect(indexed.isSuperset(of: ["lbi_stub_atlas", "lbi_stub_weather"]))
                    #expect(native == gateway.union(indexed), "\(native.symmetricDifference(gateway.union(indexed)).sorted())")
                }
            }
        }
    }

    @Test
    func builtInSkillsLeaveTheIndexOnlyWhenScopedOut() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            await SkillManager.shared.refresh()
            let builtIn = Set(SkillManager.shared.skills.filter(\.isBuiltIn).map(\.name))
            @MainActor func skillNames() -> Set<String> {
                Set(CapabilityIndexStore.idleRebuild().entries.filter { $0.backing == .skill }.map(\.name))
            }
            defer { CapabilityIndexStore._resetForTests() }
            #expect(!builtIn.isEmpty)
            #expect(!skillNames().isDisjoint(with: builtIn))
            #expect(CapabilityIndexScope.$includesBuiltInSkills.withValue(false) { skillNames() }.isDisjoint(with: builtIn))
        }
    }
}
