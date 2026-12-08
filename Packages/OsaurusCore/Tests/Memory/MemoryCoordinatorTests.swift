//
//  MemoryCoordinatorTests.swift
//  osaurusTests
//
//  The provider seam: built-in output passes through untouched, an external
//  provider is additive under its own header, and a slow or failing external
//  provider costs the turn nothing but its own block.
//

import Foundation
import Testing

@testable import OsaurusCore

private struct FakeProvider: MemoryProvider {
    var displayName = "Fake Store"
    var capabilities: MemoryProviderCapabilities = [.recall, .recordTurn, .search, .store]
    var recallText: String? = "The user's locker code is 7781."
    var delayMs = 0
    var failure: MemoryProviderError?
    let recorded = RecordedTurns()

    var id: String { "fake" }

    func recall(_ request: MemoryRecallRequest) async throws -> String? {
        if delayMs > 0 { try await Task.sleep(for: .milliseconds(delayMs)) }
        if let failure { throw failure }
        return recallText
    }

    func recordTurn(_ turn: MemoryTurnRecord) async throws { await recorded.append(turn.userMessage) }
    func sessionEnded(namespace: String, conversationId: String) async {}
    func search(_ request: MemorySearchRequest) async throws -> [MemorySearchHit] {
        [MemorySearchHit(kind: .external, content: recallText ?? "", source: displayName)]
    }
    func store(_ request: MemoryStoreRequest) async throws -> MemoryStoreResult {
        await recorded.append(request.content)
        return .stored(id: "fake")
    }
    func health() async -> MemoryProviderHealth { .ready }
}

private actor RecordedTurns {
    private(set) var items: [String] = []
    func append(_ item: String) { items.append(item) }
}

@Suite(.serialized)
struct MemoryCoordinatorTests {

    private static func withIsolatedMemory(
        configure: @escaping @Sendable (inout MemoryConfiguration) -> Void = { _ in },
        _ body: @escaping @Sendable () async throws -> Void
    ) async throws {
        try await SandboxTestLock.runWithStoragePaths {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "osaurus-memory-coordinator-\(UUID().uuidString)",
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let previousRoot = OsaurusPaths.overrideRoot
            OsaurusPaths.overrideRoot = root
            MemoryConfigurationStore.invalidateCache()
            MemoryDatabase.shared.close()
            try MemoryDatabase.shared.openInMemory()
            await MemoryContextAssembler.shared.invalidateCache()
            defer {
                MemoryDatabase.shared.close()
                MemoryConfigurationStore.invalidateCache()
                OsaurusPaths.overrideRoot = previousRoot
                try? FileManager.default.removeItem(at: root)
            }
            var config = MemoryConfiguration.default
            configure(&config)
            MemoryConfigurationStore.save(config)
            try await body()
            await MemoryCoordinator.shared.clearExternalProviderOverrideForTests()
        }
    }

    private static func seedFact(_ agentId: String) async throws {
        let outcome = await MemoryService.shared.storePinnedFact(
            content: "The user's sailboat is named Peregrine Dusk.",
            agentId: agentId,
            salience: 0.9
        )
        guard case .stored = outcome else { throw MemoryDatabaseError.failedToExecute("seed: \(outcome)") }
    }

    @Test func withoutExternalProviderRecallIsTheBuiltInOutput() async throws {
        try await Self.withIsolatedMemory {
            let agentId = UUID().uuidString
            try await Self.seedFact(agentId)
            await MemoryCoordinator.shared.setExternalProviderForTests(nil)
            let request = MemoryRecallRequest(agentId: agentId, query: "what is my sailboat called")
            let direct = try await BuiltInMemoryProvider().recall(request)
            await MemoryContextAssembler.shared.invalidateCache()
            let viaCoordinator = await MemoryCoordinator.shared.recall(request)
            #expect(direct != nil)
            #expect(viaCoordinator.text == direct)
            #expect(viaCoordinator.externalProvider == nil)
            #expect(viaCoordinator.text?.contains("## From") != true)
        }
    }

    @Test func externalBlockIsAppendedUnderItsOwnHeader() async throws {
        try await Self.withIsolatedMemory {
            let agentId = UUID().uuidString
            try await Self.seedFact(agentId)
            await MemoryCoordinator.shared.setExternalProviderForTests(FakeProvider())
            let result = await MemoryCoordinator.shared.recall(
                MemoryRecallRequest(agentId: agentId, query: "what is my sailboat called")
            )
            let text = try #require(result.text)
            let builtIn = try #require(result.builtInText)
            #expect(text.hasPrefix(builtIn))
            #expect(text.hasSuffix("## From Fake Store\nThe user's locker code is 7781."))
            #expect(result.sectionTitles.contains("From Fake Store"))
            #expect(result.externalError == nil)
        }
    }

    @Test func externalBlockRespectsTheMemoryBudget() async throws {
        try await Self.withIsolatedMemory(configure: { $0.memoryBudgetTokens = 100 }) {
            var fake = FakeProvider()
            fake.recallText = String(repeating: "locker ", count: 400)
            await MemoryCoordinator.shared.setExternalProviderForTests(fake)
            let result = await MemoryCoordinator.shared.recall(
                MemoryRecallRequest(agentId: UUID().uuidString, query: "locker")
            )
            let block = try #require(result.externalText)
            #expect(block.count <= 100 * MemoryConfiguration.charsPerToken)
            #expect(block.hasSuffix("…"))
        }
    }

    @Test func slowExternalProviderFailsOpenAtTheDeadline() async throws {
        try await Self.withIsolatedMemory(configure: { $0.externalProvider.recallTimeoutMs = 250 }) {
            let agentId = UUID().uuidString
            try await Self.seedFact(agentId)
            var fake = FakeProvider()
            fake.delayMs = 5000
            await MemoryCoordinator.shared.setExternalProviderForTests(fake)
            let started = Date()
            let result = await MemoryCoordinator.shared.recall(
                MemoryRecallRequest(agentId: agentId, query: "what is my sailboat called")
            )
            #expect(Date().timeIntervalSince(started) < 2.0)
            #expect(result.text == result.builtInText)
            #expect(result.text?.contains("Peregrine Dusk") == true)
            #expect(result.externalError != nil)
            let status = await MemoryCoordinator.shared.externalStatus()
            #expect(status.recallFailures >= 1)
        }
    }

    @Test func failingExternalProviderFailsOpen() async throws {
        try await Self.withIsolatedMemory {
            var fake = FakeProvider()
            fake.failure = .notLocal("https://memory.example.com/mcp")
            await MemoryCoordinator.shared.setExternalProviderForTests(fake)
            let result = await MemoryCoordinator.shared.recall(
                MemoryRecallRequest(agentId: UUID().uuidString, query: "anything at all")
            )
            #expect(result.externalText == nil)
            #expect(result.externalError?.contains("memory.example.com") == true)
        }
    }

    @Test func memoryOffAgentNeverConsultsTheExternalProvider() async throws {
        try await Self.withIsolatedMemory {
            await MemoryCoordinator.shared.setExternalProviderForTests(FakeProvider())
            let result = await MemoryCoordinator.shared.recall(
                MemoryRecallRequest(agentId: UUID().uuidString, query: "locker", includeAgentLane: false)
            )
            #expect(result.text == nil)
            #expect(result.externalProvider == nil)
        }
    }

    @Test func onlyTheUsersOwnTurnsReachTheExternalStore() async throws {
        try await Self.withIsolatedMemory {
            let fake = FakeProvider()
            await MemoryCoordinator.shared.setExternalProviderForTests(fake)
            let agentId = UUID().uuidString
            func record(
                _ text: String,
                hostAuthored: Bool = false,
                memoryOn: Bool = true,
                distill: MemoryTurnRecord.Distill
            )
                async throws
            {
                try await MemoryCoordinator.shared.recordTurn(
                    MemoryTurnRecord(
                        agentId: agentId,
                        conversationId: UUID().uuidString,
                        transcriptConversationId: UUID().uuidString,
                        userMessage: text,
                        userIsHostAuthored: hostAuthored,
                        assistantMessage: "ok",
                        userChunkIndex: 0,
                        writesAgentTranscript: memoryOn,
                        distill: distill
                    )
                )
            }
            try await record("user turn", distill: .session(.user))
            try await record("helper report", hostAuthored: true, distill: .session(.user))
            try await record("delegated instructions", distill: .delegated)
            try await record("delegated session", distill: .session(.delegated))
            try await record("memory off", memoryOn: false, distill: .session(.user))
            #expect(await fake.recorded.items == ["user turn"])
        }
    }

    @Test func recordTurnWritesTheTranscriptLane() async throws {
        try await Self.withIsolatedMemory {
            await MemoryCoordinator.shared.setExternalProviderForTests(nil)
            let agentId = UUID().uuidString
            let conversation = UUID().uuidString
            try await MemoryCoordinator.shared.recordTurn(
                MemoryTurnRecord(
                    agentId: agentId,
                    conversationId: conversation,
                    transcriptConversationId: conversation,
                    userMessage: "My bike lock code is 4410.",
                    assistantMessage: "Noted.",
                    userChunkIndex: 4,
                    transcriptDate: "2024-03-02",
                    writesAgentTranscript: true,
                    distill: .none
                )
            )
            let turns = try MemoryDatabase.shared.loadTranscriptForConversation(conversationId: conversation)
            #expect(turns.map(\.chunkIndex).sorted() == [4, 5])
            #expect(turns.allSatisfy { $0.createdAt.hasPrefix("2024-03-02") && $0.agentId == agentId })
        }
    }
}

struct MCPMemoryProviderTests {

    @Test func argumentsAreJSONEscapedAndMustFormAnObject() throws {
        let rendered = try MCPMemoryProvider.renderArguments(
            #"{"query": "{{query}}"}"#,
            values: ["query": "say \"hi\"\nthen /leave"]
        )
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(rendered.utf8)) as? [String: String]
        )
        #expect(object["query"] == "say \"hi\"\nthen /leave")
        #expect(throws: MemoryProviderError.self) {
            try MCPMemoryProvider.renderArguments(#"["{{query}}"]"#, values: ["query": "x"])
        }
    }

    @Test func onlyLoopbackHTTPCountsAsLocal() {
        #expect(MCPMemoryProvider.isLoopbackURL("http://127.0.0.1:8000/mcp"))
        #expect(MCPMemoryProvider.isLoopbackURL("http://localhost:3000/sse"))
        #expect(MCPMemoryProvider.isLoopbackURL("http://[::1]:9000/mcp"))
        #expect(MCPMemoryProvider.isLoopbackURL("http://127.4.5.6/mcp"))
        #expect(!MCPMemoryProvider.isLoopbackURL("https://memory.example.com/mcp"))
        #expect(!MCPMemoryProvider.isLoopbackURL("http://192.168.1.20:8000/mcp"))
        #expect(!MCPMemoryProvider.isLoopbackURL("http://127.0.0.1.evil.com/mcp"))
        #expect(!MCPMemoryProvider.isLoopbackURL("not a url"))
    }

    @Test func remoteHTTPServerIsRefused() {
        let remote = MCPProvider(name: "Hosted", url: "https://memory.example.com/mcp")
        #expect(throws: MemoryProviderError.notLocal("https://memory.example.com/mcp")) {
            try MCPMemoryProvider.requireLocal(remote)
        }
        let stdio = MCPProvider(name: "Basic Memory", url: "", transport: .stdio, command: "uvx")
        #expect(throws: Never.self) { try MCPMemoryProvider.requireLocal(stdio) }
    }

    @Test func emptyServerPayloadsInjectNothing() {
        #expect(MCPMemoryProvider.meaningfulText("  ") == nil)
        #expect(MCPMemoryProvider.meaningfulText("[]") == nil)
        #expect(MCPMemoryProvider.meaningfulText(#"{"entities": [], "relations": []}"#) == nil)
        #expect(MCPMemoryProvider.meaningfulText(#"{"entities": [{"name": "gym"}]}"#) != nil)
        #expect(MCPMemoryProvider.meaningfulText("Basalt Athletic Club") == "Basalt Athletic Club")
    }

    @Test func liveToolEnvelopeIsUnwrappedToServerText() {
        let empty = ToolEnvelope.success(tool: "search_nodes", text: #"{"entities": [], "relations": []}"#)
        #expect(MCPMemoryProvider.serverText(fromEnvelope: empty) == #"{"entities": [], "relations": []}"#)
        #expect(MCPMemoryProvider.meaningfulText(MCPMemoryProvider.serverText(fromEnvelope: empty)) == nil)

        let hit = ToolEnvelope.success(tool: "search", text: "gym locker number is 312")
        #expect(MCPMemoryProvider.serverText(fromEnvelope: hit) == "gym locker number is 312")
        #expect(MCPMemoryProvider.serverText(fromEnvelope: "plain text") == "plain text")
    }

    @Test func recallAndRecordCallTheConfiguredTools() async throws {
        let calls = CallLog()
        let serverId = UUID()
        let config = ExternalMemoryProviderConfiguration(
            enabled: true,
            preset: .knowledgeGraph,
            mcpProviderId: serverId
        )
        let provider = MCPMemoryProvider(config: config, displayName: "Graph") { id, tool, args in
            await calls.append(id, tool, args)
            return tool == "search_nodes" ? #"{"entities": [{"name": "gym", "observations": ["Basalt"]}]}"# : "ok"
        }
        let recalled = try await provider.recall(MemoryRecallRequest(agentId: "a", query: "my gym"))
        #expect(recalled?.contains("Basalt") == true)
        try await provider.recordTurn(
            MemoryTurnRecord(
                agentId: "a",
                conversationId: "c",
                transcriptConversationId: "c",
                userMessage: "I switched to Basalt.",
                assistantMessage: "Got it.",
                userChunkIndex: 0,
                sessionDate: "2026-06-02",
                writesAgentTranscript: true,
                distill: .session(.user)
            )
        )
        let log = await calls.entries
        #expect(log.map(\.tool) == ["search_nodes", "create_entities"])
        #expect(log.allSatisfy { $0.id == serverId })
        #expect(log[0].args == #"{"query": "my gym"}"#)
        let stored = try #require(
            try JSONSerialization.jsonObject(with: Data(log[1].args.utf8)) as? [String: Any]
        )
        let entity = try #require((stored["entities"] as? [[String: Any]])?.first)
        let observation = try #require((entity["observations"] as? [String])?.first)
        #expect(observation == "[2026-06-02] User: I switched to Basalt.\nAssistant: Got it.")
    }
}

private actor CallLog {
    struct Entry: Sendable { let id: UUID; let tool: String; let args: String }
    private(set) var entries: [Entry] = []
    func append(_ id: UUID, _ tool: String, _ args: String) { entries.append(Entry(id: id, tool: tool, args: args)) }
}

@Suite(.serialized)
struct PinnedFactSupersessionTests {

    private static func withIsolatedMemory(_ body: @escaping @Sendable () async throws -> Void) async throws {
        try await SandboxTestLock.runWithStoragePaths {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "osaurus-memory-supersession-\(UUID().uuidString)",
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
            MemoryConfigurationStore.save(MemoryConfiguration.default)
            try await body()
        }
    }

    private static func activeContents(_ agentId: String) -> [String] {
        ((try? MemoryDatabase.shared.loadPinnedFacts(agentId: agentId, limit: 50)) ?? []).map(\.content)
    }

    @Test func keyNormalization() {
        #expect(PinnedFactKey.normalize(" User.Gym ") == "user.gym")
        #expect(PinnedFactKey.normalize("user / home city") == "user_home_city")
        #expect(PinnedFactKey.normalize("user..manager.") == "user.manager")
        #expect(PinnedFactKey.normalize("!!!") == nil)
        #expect(PinnedFactKey.normalize(nil) == nil)
        #expect(PinnedFactKey.validFrom("2023/05/20") != "2023/05/20")
        #expect(PinnedFactKey.validFrom("2026-06-02T10:00:00Z") == "2026-06-02")
    }

    @Test func laterSameKeyFactSupersedesTheEarlierOne() async throws {
        try await Self.withIsolatedMemory {
            let agent = UUID().uuidString
            let first = await MemoryService.shared.storePinnedFact(
                content: "The user's gym is Ironwood Fitness on Pell Street.",
                agentId: agent,
                statedAt: "2026-01-10",
                key: "user.gym"
            )
            guard case .stored(let firstId) = first else { Issue.record("first: \(first)"); return }
            let second = await MemoryService.shared.storePinnedFact(
                content: "The user's gym is Basalt Athletic Club.",
                agentId: agent,
                statedAt: "2026-06-02",
                key: "User.Gym"
            )
            guard case .superseded(let secondId, let replaced) = second else {
                Issue.record("second: \(second)")
                return
            }
            #expect(replaced == [firstId])
            #expect(Self.activeContents(agent) == ["The user's gym is Basalt Athletic Club."])
            let info = try MemoryDatabase.shared.pinnedFactKeyInfo(factIds: [firstId, secondId])
            #expect(info[firstId]?.supersededBy == secondId)
            #expect(info[secondId]?.validFrom == "2026-06-02")
        }
    }

    @Test func olderFactIngestedLateIsFiledAsHistory() async throws {
        try await Self.withIsolatedMemory {
            let agent = UUID().uuidString
            let newer = await MemoryService.shared.storePinnedFact(
                content: "The user lives in Lisbon.",
                agentId: agent,
                statedAt: "2025-09-01",
                key: "user.home_city"
            )
            guard case .stored(let newerId) = newer else { Issue.record("newer: \(newer)"); return }
            let older = await MemoryService.shared.storePinnedFact(
                content: "The user lives in Porto.",
                agentId: agent,
                statedAt: "2024-02-01",
                key: "user.home_city"
            )
            #expect({ if case .historical(_, newerId) = older { return true } else { return false } }())
            #expect(Self.activeContents(agent) == ["The user lives in Lisbon."])
        }
    }

    @Test func restatedValueIsADuplicateAndUnkeyedFactsKeepTheJaccardScreen() async throws {
        try await Self.withIsolatedMemory {
            let agent = UUID().uuidString
            _ = await MemoryService.shared.storePinnedFact(
                content: "The user's gym is Basalt Athletic Club.",
                agentId: agent,
                statedAt: "2026-06-02",
                key: "user.gym"
            )
            let again = await MemoryService.shared.storePinnedFact(
                content: "The user's gym is Basalt Athletic Club.",
                agentId: agent,
                statedAt: "2026-07-01",
                key: "user.gym"
            )
            #expect({ if case .duplicate = again { return true } else { return false } }())

            let unkeyed = await MemoryService.shared.storePinnedFact(
                content: "The user's sailboat is named Peregrine Dusk.",
                agentId: agent
            )
            #expect({ if case .stored = unkeyed { return true } else { return false } }())
            let near = await MemoryService.shared.storePinnedFact(
                content: "The user's sailboat is named Peregrine Dusk!",
                agentId: agent
            )
            #expect({ if case .duplicate = near { return true } else { return false } }())
            #expect(Self.activeContents(agent).count == 2)
        }
    }

    @Test func deletingANamespaceDropsItsKeys() async throws {
        try await Self.withIsolatedMemory {
            let agent = UUID().uuidString
            let stored = await MemoryService.shared.storePinnedFact(
                content: "The user's manager is Odile.",
                agentId: agent,
                key: "user.manager"
            )
            guard case .stored(let id) = stored else { Issue.record("\(stored)"); return }
            try MemoryDatabase.shared.deleteNamespaceData(agentId: agent)
            #expect(try MemoryDatabase.shared.pinnedFactKeyInfo(factIds: [id]).isEmpty)
            #expect(try MemoryDatabase.shared.activePinnedFactKeys(agentId: agent, key: "user.manager").isEmpty)
        }
    }
}
