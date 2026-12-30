//
//  AgentModeConfigTurnTests.swift
//
//  Within one agent-mode turn a declined change isn't shown again, and
//  history keeps both the template a change came from and who asked for it.
//

import Foundation
import OsaurusSQLCipher
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct AgentModeConfigTurnTests {
    private static func apply(_ extra: [String: Any]) async -> String {
        let args = ["action": "apply"].merging(extra) { $1 }
        let json = (try? JSONSerialization.data(withJSONObject: args)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let result = try? await ChatExecutionContext.$currentAgentId.withValue(Agent.defaultId) {
            try await ChatExecutionContext.$currentSessionId.withValue("home") {
                try await OsaurusConfigTool().execute(argumentsJSON: json)
            }
        }
        return result ?? ""
    }

    private static func inAgentMode(_ body: @escaping @Sendable (ConfigHistoryDatabase) async throws -> Void) async throws {
        try await ConfigHistoryLiveLock.withDatabase { database in
            let before = await MainActor.run { DefaultAgentConfigurationStore.load() }
            await MainActor.run {
                var config = before
                config.orchestratorMode = .agent
                DefaultAgentConfigurationStore.save(config)
            }
            let result: Result<Void, Error>
            do { result = .success(try await body(database)) } catch { result = .failure(error) }
            await MainActor.run { DefaultAgentConfigurationStore.save(before) }
            try result.get()
        }
    }

    @Test
    func aDeclinedChangeIsRefusedForTheRestOfTheTurnOnly() async throws {
        try await Self.inAgentMode { database in
            let chat = await MainActor.run { ConfigExporter.export().chat }
            let spelling = !(chat?.spellCheck ?? false)
            let same = "chat:\n  spell_check: \(spelling)\n"
            // The same change, written differently.
            let reworded = "# as asked\nchat: {spell_check: \(spelling)}\n"
            let script = await ScriptedConfigApprovals([.decline, .decline, .decline])
            let results = await script.answering {
                var results: [String] = []
                await ChatExecutionContext.$declinedConfigChanges.withValue(DeclinedConfigChanges()) {
                    results.append(await Self.apply(["yaml": same]))
                    results.append(await Self.apply(["yaml": reworded]))
                    results.append(await Self.apply(["yaml": "chat:\n  spell_check: \(spelling)\n  auto_titles: false\n"]))
                }
                await ChatExecutionContext.$declinedConfigChanges.withValue(DeclinedConfigChanges()) {
                    results.append(await Self.apply(["yaml": same]))
                }
                return results
            }
            let cards = await script.cards
            #expect(cards.count == 3, "\(results)")
            #expect(results[1].contains("already declined"))
            #expect(!results[2].contains("already declined"), "a different change is shown")
            #expect(!results[3].contains("already declined"), "a later turn is asked again")
            let applied = try ConfigHistoryLiveLock.latestApply(database)
            #expect(applied == nil)
        }
    }

    @Test
    func aTemplateTheOrchestratorInstalledKeepsBothCredits() async throws {
        try await Self.inAgentMode { database in
            let name = "zz-asked-by-\(UUID().uuidString.prefix(8))"
            let result = await ChatExecutionContext.$autoApproveToolPrompts.withValue(true) {
                await Self.apply(["yaml": "{}", "template": "Sub Agent", "overrides": ["name": name]])
            }
            let row = try #require(try ConfigHistoryLiveLock.latestApply(database), "\(result)")
            await MainActor.run {
                if let agent = AgentManager.shared.agents.first(where: { $0.name == name }) {
                    Task { _ = await AgentManager.shared.delete(id: agent.id) }
                }
            }
            #expect(row.caller == .templateInstall(templateId: Template.slug(for: "Sub Agent")))
            #expect(row.askedBy == .orchestrator(sessionId: "home"))
            let shown = OsaurusConfigTool.historyRow(row, previous: nil)
            #expect(shown["asked_by"] as? String == ConfigChangeCaller.orchestrator(sessionId: "").displayName)
        }
    }

    @Test
    func historyFromBeforeTheFieldStillOpens() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("history-v1-\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        var old: OpaquePointer?
        try #require(sqlite3_open(path, &old) == SQLITE_OK)
        let sql = """
            CREATE TABLE config_snapshots (id TEXT PRIMARY KEY, sequence INTEGER NOT NULL UNIQUE, taken_at REAL NOT NULL,
                document BLOB NOT NULL, document_hash TEXT NOT NULL, sections_changed TEXT NOT NULL,
                caller_kind TEXT NOT NULL, caller_detail TEXT, approval_id TEXT, request_text TEXT, label TEXT);
            INSERT INTO config_snapshots VALUES ('\(UUID().uuidString)', 0, 1, 'chat: {}', 'h', '["chat"]',
                'template_install', 'sub-agent', NULL, 'asked', NULL);
            PRAGMA user_version = 1;
            """
        #expect(sqlite3_exec(old, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(old)
        let database = ConfigHistoryDatabase()
        try database.openForTests(path: path)
        defer { database.close() }
        let row = try #require(try database.latest())
        #expect(row.caller == .templateInstall(templateId: "sub-agent") && row.askedBy == nil)
        let next = try #require(
            try database.append(yaml: "chat:\n  spell_check: true\n", caller: row.caller, askedBy: .orchestrator(sessionId: "t")))
        #expect(try database.latest()?.askedBy == next.askedBy)
    }
}
