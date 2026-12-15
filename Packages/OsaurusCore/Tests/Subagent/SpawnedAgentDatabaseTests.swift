//
//  SpawnedAgentDatabaseTests.swift
//  osaurusTests
//
//  Agent DB in spawned and delegated runs: the child schema carries the
//  audited `db_*` tools from the real registry, the child writes its own
//  database, Stop drains a runaway query, and the child prompt is honest
//  about whether the database is reachable.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct SpawnedAgentDatabaseTests {

    /// `db_*` tools whose every invocation is cooperative in a spawned run.
    static let spawnSafeDBTools: Set<String> = [
        "db_schema", "db_list_views", "db_query", "db_run_view",
        "db_create_table", "db_alter_table", "db_insert", "db_upsert",
        "db_update", "db_delete", "db_restore", "db_define_view",
        "db_drop_view", "db_migrate", "db_execute",
    ]

    /// Names `autoChildToolNames` grants that the spawn gate deliberately
    /// drops, with the reason. A new capability tool that is neither audited
    /// nor listed here fails `everyChildToolFamilySurvivesOrIsAnException`.
    static let spawnGateExceptions: [String: String] = [
        "db_import": "file parse has no cancellation point; path resolves against the launcher folder",
        "db_export": "path resolves against the launcher folder; a cancel can leave a partial file",
        "render_chart": "not audited for spawned cancellation",
        "speak": "not audited for spawned cancellation",
        "search_memory": "not audited for spawned cancellation",
        "schedule_next_run": "main-actor scheduler slot; not audited",
        "cancel_next_run": "main-actor scheduler slot; not audited",
        "notify": "not audited for spawned cancellation",
        "write_knowledge": "interactive approval flow",
        "delete_knowledge": "interactive approval flow",
        "edit_knowledge": "interactive approval flow",
    ]

    private func withAgent(
        dbEnabled: Bool = true,
        body: @MainActor @Sendable (UUID) async throws -> Void
    ) async throws {
        try await SandboxTestLock.runWithStoragePaths {
            var agent = AgentManager.newCustomAgentRecord(
                name: "SpawnedDBAgent-\(UUID().uuidString.prefix(6))"
            )
            agent.settings.dbEnabled = dbEnabled
            AgentManager.shared.add(agent)
            defer { AgentDatabaseStore.shared.close(agent.id) }
            do { try await body(agent.id) } catch {
                _ = await AgentManager.shared.delete(id: agent.id)
                throw error
            }
            _ = await AgentManager.shared.delete(id: agent.id)
        }
    }

    private func invocation(_ name: String, _ args: [String: Any]) throws -> ServiceToolInvocation {
        let data = try JSONSerialization.data(withJSONObject: args, options: [.sortedKeys])
        return ServiceToolInvocation(toolName: name, jsonArguments: String(decoding: data, as: UTF8.self))
    }

    // MARK: - Schema

    @Test("in-process child of a Database agent carries the audited db_* schema")
    @MainActor
    func inProcessChildCarriesDatabaseTools() async throws {
        try await withAgent { agentId in
            let names = Set(TextSubagentKind.agentChildToolSpecs(agentId: agentId).map(\.function.name))
            let dbNames = names.intersection(SystemPromptComposer.agentDBToolNames)
            #expect(dbNames == Self.spawnSafeDBTools)
            #expect(!names.contains("db_import"))
            #expect(!names.contains("db_export"))
        }
    }

    @Test("in-process child of an agent with Database off carries no db_* tools")
    @MainActor
    func databaseOffChildHasNoDatabaseTools() async throws {
        try await withAgent(dbEnabled: false) { agentId in
            let names = Set(TextSubagentKind.agentChildToolSpecs(agentId: agentId).map(\.function.name))
            #expect(names.isDisjoint(with: SystemPromptComposer.agentDBToolNames))
        }
    }

    @Test("delegated chat session of a Database agent resolves every db_* tool")
    @MainActor
    func delegatedSessionResolvesDatabaseTools() async throws {
        try await withAgent { agentId in
            let tools = ChatExecutionContext.$currentSessionSource.withValue(.delegation) {
                SystemPromptComposer.resolveTools(agentId: agentId, executionMode: .none)
            }
            let names = Set(tools.map(\.function.name))
            #expect(names.isSuperset(of: SystemPromptComposer.agentDBToolNames))
        }
    }

    @Test("every capability tool a child is granted survives the spawn gate or is a listed exception")
    @MainActor
    func everyChildToolFamilySurvivesOrIsAnException() {
        let caps = AgentCapabilities(
            toolsEnabled: true,
            memoryEnabled: true,
            dbEnabled: true,
            renderChartEnabled: true,
            speakEnabled: true,
            searchMemoryEnabled: true,
            webSearchEnabled: true,
            selfSchedulingEnabled: true,
            knowledgeEnabled: true,
            knowledgeCuratorEnabled: true,
            enabledAppleApps: Set(AppleApp.allCases),
            calculatorEnabled: true
        )
        let granted = TextSubagentKind.autoChildToolNames(capabilities: caps)
        let survived = Set(
            ToolRegistry.shared.specsForSpawnedOperations(forTools: granted).map(\.function.name)
        )
        let dropped = Set(granted).subtracting(survived)
        #expect(
            dropped == Set(Self.spawnGateExceptions.keys),
            "dropped without a listed reason: \(dropped.subtracting(Self.spawnGateExceptions.keys).sorted()); listed but not dropped: \(Set(Self.spawnGateExceptions.keys).subtracting(dropped).sorted())"
        )
    }

    @Test("db_execute is cooperative for inline sql and unsupported for a script path")
    @MainActor
    func dbExecuteOwnershipIsArgumentAware() {
        let registry = ToolRegistry.shared
        #expect(registry.supportsSpawnedOwnership(name: "db_execute", argumentsJSON: #"{"sql":"SELECT 1"}"#))
        #expect(!registry.supportsSpawnedOwnership(name: "db_execute", argumentsJSON: #"{"path":"fix.sql"}"#))
        #expect(!registry.supportsSpawnedOwnership(name: "db_execute", argumentsJSON: "{}"))
        #expect(!registry.supportsSpawnedOwnership(name: "db_import", argumentsJSON: #"{"table":"t","path":"a.csv"}"#))
        #expect(!registry.supportsSpawnedOwnership(name: "db_export", argumentsJSON: #"{"sql":"SELECT 1","path":"a.csv"}"#))
        for name in Self.spawnSafeDBTools where name != "db_execute" {
            #expect(registry.supportsSpawnedOwnership(name: name, argumentsJSON: "{}"), "\(name)")
        }
    }

    // MARK: - Execution

    @Test("an in-process child bound to the target writes the target's database only")
    @MainActor
    func childWritesItsOwnDatabase() async throws {
        try await withAgent { target in
            let launcher = UUID()
            let toolset = await TextSubagentKind.makeToolset(
                feed: nil,
                agentSpecs: TextSubagentKind.agentChildToolSpecs(agentId: target),
                executionAgentId: TextSubagentKind.childToolExecutionAgentId(
                    targetAgentId: target,
                    launcherAgentId: launcher
                )
            )
            let set = try #require(toolset)
            let create = try invocation(
                "db_create_table",
                [
                    "name": "builds",
                    "purpose": "Delegated build log",
                    "columns": [["name": "status", "type": "TEXT"]],
                ]
            )
            let insert = try invocation("db_insert", ["table": "builds", "row": ["status": "green"]])
            let update = try invocation(
                "db_update",
                ["table": "builds", "set": ["status": "shipped"], "where": ["status": "green"]]
            )
            let results = await ChatExecutionContext.$currentAgentId.withValue(launcher) {
                [await set.execute(create), await set.execute(insert), await set.execute(update)]
            }
            for result in results { #expect(!ToolEnvelope.isError(result), "\(result)") }

            let rows = try AgentDatabaseStore.shared.database(for: target)
                .query(sql: "SELECT status FROM builds")
            #expect(rows.rows == [[.text("shipped")]])
            #expect(AgentDatabaseStore.shared.cachedOpenDatabase(for: launcher) == nil)
            #expect(
                !FileManager.default.fileExists(
                    atPath: OsaurusPaths.agentDatabaseFile(for: launcher).path
                )
            )
        }
    }

    @Test("Stop during a runaway db_query drains the owned operation and leaves the database usable")
    @MainActor
    func ownedQueryDrainsOnAbort() async throws {
        try await withAgent { agentId in
            _ = try AgentDatabaseStore.shared.database(for: agentId)
            let args = #"{"sql":"WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT count(*) FROM c"}"#
            let operation = OwnedSubagentOperation {
                try await ChatExecutionContext.$currentAgentId.withValue(agentId) {
                    try await ToolRegistry.shared.execute(
                        name: "db_query",
                        argumentsJSON: args,
                        permissionGateResolved: true,
                        ownsExecutionUntilTermination: true
                    )
                }
            }
            try await Task.sleep(for: .milliseconds(300))
            // The CTE never finishes on its own, so any bound proves the
            // interrupt; this one leaves room for a loaded test host.
            let start = Date()
            await operation.abortAndWait()
            #expect(Date().timeIntervalSince(start) < 10)

            let after = try LocalAgentBridge.shared.query(agentId: agentId, sql: "SELECT 1", params: [])
            #expect(after.rows == [[.integer(1)]])
        }
    }

    @Test("a view saved through db_define_view is queryable by name through db_query")
    @MainActor
    func savedViewIsQueryableThroughTools() async throws {
        try await withAgent { agentId in
            let results = try await ChatExecutionContext.$currentAgentId.withValue(agentId) {
                () async throws -> [String] in
                let created = try await DBExecuteTool().execute(
                    argumentsJSON: #"{"sql":"CREATE TABLE orders (cust TEXT, total INTEGER); INSERT INTO orders VALUES ('Ada',150),('Zara',200);"}"#
                )
                let defined = try await DBDefineViewTool().execute(
                    argumentsJSON: #"{"name":"spend","sql":"SELECT cust, SUM(total) AS total FROM orders GROUP BY cust","render_hint":"table","refresh":"always"}"#
                )
                let queried = try await DBQueryTool().execute(
                    argumentsJSON: #"{"sql":"SELECT cust FROM spend ORDER BY total DESC LIMIT 1"}"#
                )
                return [created, defined, queried]
            }
            for result in results { #expect(!ToolEnvelope.isError(result), "\(result)") }
            #expect(results.last?.contains("Zara") == true)
        }
    }

    // MARK: - Child prompt

    @Test("child prompt carries the schema when db_* tools are present")
    func childDatabaseSectionWithTools() {
        let section = TextSubagentKind.childDatabaseSection(
            dbEnabled: true,
            childToolNames: ["db_query", "web_search"],
            schemaSnapshot: { "## Your database\n(no tables yet)" }
        )
        #expect(section == "## Your database\n(no tables yet)")
    }

    @Test("child prompt says the database is unavailable when the toggle is on but no db_* tool survived")
    func childDatabaseSectionWithoutTools() {
        var snapshotRead = false
        let section = TextSubagentKind.childDatabaseSection(
            dbEnabled: true,
            childToolNames: ["web_search"],
            schemaSnapshot: {
                snapshotRead = true
                return "schema"
            }
        )
        #expect(section == TextSubagentKind.childDatabaseUnavailableLine)
        #expect(!snapshotRead)
    }

    @Test("child prompt has no database section when Database is off")
    func childDatabaseSectionWhenDisabled() {
        #expect(
            TextSubagentKind.childDatabaseSection(
                dbEnabled: false,
                childToolNames: ["db_query"],
                schemaSnapshot: { "schema" }
            ) == nil
        )
    }

    @Test("child system prompt stacks persona, knowledge and database sections")
    func childSystemPromptStacksSections() {
        #expect(
            TextSubagentKind.childSystemPrompt(
                persona: "You are P.",
                knowledgeSection: "K",
                databaseSection: "D"
            ) == "You are P.\n\nK\n\nD"
        )
        #expect(
            TextSubagentKind.childSystemPrompt(
                persona: " ",
                knowledgeSection: nil,
                databaseSection: "D"
            ) == "D"
        )
    }
}
