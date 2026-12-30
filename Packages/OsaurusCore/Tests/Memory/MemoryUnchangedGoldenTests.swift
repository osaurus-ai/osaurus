//
//  MemoryUnchangedGoldenTests.swift
//
//  The memory part of the router-unchanged check. With agent mode off, one
//  scripted day of memory must leave the same prompts, tables, rows, and files
//  as before the Orchestrator's memory recorded its sources. Record it again
//  (OSAURUS_RECORD_ROUTER_GOLDENS=1) only on a commit whose memory is unchanged
//  from `main` in router mode.
//

import Foundation
import OsaurusSQLCipher
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct MemoryUnchangedGoldenTests {
    private actor Prompts {
        private(set) var all: [String] = []
        func add(_ prompt: String, _ system: String) -> Int {
            all.append("[system]\n\(system)\n[prompt]\n\(prompt)")
            return all.count
        }
    }

    private nonisolated static let replies = [
        #"{"episode":{"summary":"The user moved to Lisbon and plans a trip.","topics":["travel"],"decisions":["Fly on Friday"],"action_items":["Book the hotel"],"salience":0.7},"entities":["Lisbon"],"pinned_candidates":[{"content":"The user's home city is Lisbon.","salience":0.8,"tags":["home"],"key":"user.home_city"},{"content":"The user prefers aisle seats on flights.","salience":0.7,"tags":[]}],"identity_facts":["User lives in Lisbon","User's name is Eric"]}"#,
        #"{"episode":{"summary":"The user moved again, to Porto.","topics":["home"],"decisions":[],"action_items":[],"salience":0.6},"entities":["Porto"],"pinned_candidates":[{"content":"The user's home city is Porto now.","salience":0.8,"tags":["home"],"key":"user.home_city"},{"content":"The user prefers aisle seats on flights.","salience":0.7,"tags":[]}],"identity_facts":["User lives in Porto"]}"#,
    ]

    /// One day of memory in two chats, and what it left behind.
    private func day(first: UUID, second: UUID) async throws -> String {
        let prompts = Prompts()
        await MemoryService.shared.setDistillGenerateOverrideForTests { prompt, system in
            let call = await prompts.add(prompt, system)
            return Self.replies[min(call, Self.replies.count) - 1]
        }
        let agent = Agent.defaultId.uuidString
        let words = String(repeating: "I moved to a new city and like aisle seats. ", count: 12)
        for (index, chat) in [first, second].enumerated() {
            for turn in 0 ..< 2 {
                try await MemoryCoordinator.shared.recordTurn(
                    MemoryTurnRecord(
                        agentId: agent, conversationId: chat.uuidString, transcriptConversationId: chat.uuidString,
                        userMessage: "\(index).\(turn) " + words, assistantMessage: "Noted \(index).\(turn).",
                        userChunkIndex: turn * 2 + 1, title: "Chat \(index)", sessionDate: "2026-12-0\(index + 1)",
                        transcriptDate: "2026-12-0\(index + 1)", writesAgentTranscript: true, distill: .session(.user)))
            }
            _ = await MemoryService.shared.flushSessionAndWait(agentId: agent, conversationId: chat.uuidString)
        }
        for (content, key) in [
            ("The user's gym is Ironwood.", "user.gym"), ("The user's gym is Basalt Climbing.", "user.gym"),
            ("The user's gym is Basalt Climbing.", "user.gym"), ("The user is allergic to walnuts.", nil),
        ] as [(String, String?)] {
            _ = await MemoryCoordinator.shared.store(
                MemoryStoreRequest(agentId: agent, content: content, salience: 0.8, tags: ["source:agent"], key: key))
        }
        await MemoryService.shared.setDistillGenerateOverrideForTests(nil)
        let seen = await prompts.all
        return try (seen + [dump()]).joined(separator: "\n====\n")
            .replacingOccurrences(of: first.uuidString, with: "<first>")
            .replacingOccurrences(of: second.uuidString, with: "<second>")
            .replacingOccurrences(of: #"\d{4}-\d\d-\d\dT[\d:]+Z"#, with: "<time>", options: .regularExpression)
            .replacingOccurrences(of: #"\[\d{4}-\d\d-\d\d\]"#, with: "[<day>]", options: .regularExpression)
    }

    /// The schema and every row, without what differs between runs.
    private func dump() throws -> String {
        var out: [String] = []
        var tables: [String] = []
        try MemoryDatabase.shared.prepareAndExecute(
            "SELECT name, sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY name", bind: { _ in },
            process: { stmt in
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let sql = String(cString: sqlite3_column_text(stmt, 1))
                    out.append(sql.split(whereSeparator: \.isWhitespace).joined(separator: " "))
                    if sql.hasPrefix("CREATE TABLE") { tables.append(String(cString: sqlite3_column_text(stmt, 0))) }
                }
            })
        let varying: Set = ["created_at", "last_used", "generated_at", "superseded_at", "duration_ms", "valid_from"]
        var names: [String: String] = [:]
        for table in tables where !table.contains("fts") && table != "sqlite_sequence" {
            out.append("-- \(table)")
            try MemoryDatabase.shared.prepareAndExecute(
                "SELECT * FROM \(table) ORDER BY rowid", bind: { _ in },
                process: { stmt in
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        let row = (0 ..< sqlite3_column_count(stmt)).compactMap { column -> String? in
                                let name = String(cString: sqlite3_column_name(stmt, column))
                                if table == "processing_log", name == "id" { return nil }
                                guard let text = sqlite3_column_text(stmt, column) else { return "\(name)=NULL" }
                                var value = String(cString: text)
                                if varying.contains(name) { value = "<time>" }
                                if UUID(uuidString: value) != nil, value != Agent.defaultId.uuidString {
                                    names[value] = names[value] ?? "<id \(names.count)>"
                                    value = names[value]!
                                }
                                return "\(name)=\(value)"
                            }.joined(separator: " | ")
                        // Switching chats also tries the last one, when it can.
                        if !row.contains("not_resident") { out.append(row) }
                    }
                })
        }
        let root = OsaurusPaths.root()
        let files = FileManager.default.enumerator(atPath: root.path)?.compactMap { $0 as? String } ?? []
        out.append("-- files")
        out += files.filter { path in
            !path.localizedCaseInsensitiveContains("vectura")
                && (path.localizedCaseInsensitiveContains("memory") || path.contains("orchestrator"))
        }.sorted()
        return out.joined(separator: "\n")
    }

    private func run<T: Sendable>(_ mode: OrchestratorMode, home: UUID?, _ body: @MainActor @Sendable () async throws -> T) async throws -> T {
        try await ChatHistoryTestStorage.run {
            MemoryConfigurationStore.invalidateCache()
            MemoryDatabase.shared.close()
            try MemoryDatabase.shared.openInMemory()
            defer {
                MemoryDatabase.shared.close()
                MemoryConfigurationStore.invalidateCache()
            }
            var memory = MemoryConfiguration.default
            memory.enabled = true
            memory.extractionMode = .manual
            MemoryConfigurationStore.save(memory)
            var chat = ChatConfigurationStore.load()
            chat.coreModelName = "fixture-distiller"
            chat.coreModelProvider = nil
            ChatConfigurationStore.save(chat)
            var agent = DefaultAgentConfigurationStore.load()
            agent.orchestratorMode = mode
            if let home { agent.agentModeConversations = AgentModeConversations(home: home) }
            DefaultAgentConfigurationStore.save(agent)
            return try await body()
        }
    }

    @Test func withTheFlagOffMemoryIsWhatItWasOnMain() async throws {
        let actual = try await run(.router, home: nil) {
            try await day(first: UUID(), second: UUID())
        }
        let url = RouterUnchangedGoldenTests.goldenDirectory.appendingPathComponent("memory-day.txt")
        if RouterUnchangedGoldenTests.recording {
            try actual.write(to: url, atomically: true, encoding: .utf8)
        } else {
            #expect(try actual == String(contentsOf: url, encoding: .utf8), "memory-day.txt differs from the router golden")
        }
    }

    /// Agent mode was on before, so its conversation exists. With the flag off
    /// it is a chat like any other.
    @Test func afterAgentModeIsTurnedOffItIsStillWhatItWasOnMain() async throws {
        let home = UUID()
        let actual = try await run(.router, home: home) { try await day(first: home, second: UUID()) }
        let url = RouterUnchangedGoldenTests.goldenDirectory.appendingPathComponent("memory-day.txt")
        #expect(try actual == String(contentsOf: url, encoding: .utf8))
    }
}
