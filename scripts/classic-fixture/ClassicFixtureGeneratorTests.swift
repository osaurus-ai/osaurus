//
//  ClassicFixtureGeneratorTests.swift
//
//  Writes a small Osaurus Classic data root with Classic's own stores, for
//  the 1.x upgrade tests. Not part of either test suite: generate.sh copies
//  it into a Classic checkout and runs it there with
//  OSAURUS_CLASSIC_FIXTURE_OUT set. Ids and dates are fixed so a rerun
//  produces the same records.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct ClassicFixtureGeneratorTests {
    static let outputRoot = ProcessInfo.processInfo.environment["OSAURUS_CLASSIC_FIXTURE_OUT"]

    static let agentId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000A1")!
    static let chatId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000C1")!
    static let agentChatId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000C2")!
    static let providerId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000B1")!
    static let mcpId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000D1")!
    static let themeId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000E1")!
    static let cronScheduleId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000F1")!
    static let dailyScheduleId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000F2")!
    static let watcherId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000F3")!

    static func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    @MainActor
    @Test(.enabled(if: outputRoot != nil, "set OSAURUS_CLASSIC_FIXTURE_OUT to generate"))
    func writeClassicRoot() throws {
        let root = URL(fileURLWithPath: Self.outputRoot!, isDirectory: true)
        try? FileManager.default.removeItem(at: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        OsaurusPaths.overrideRoot = root
        defer { OsaurusPaths.overrideRoot = nil }

        let created = Self.date("2026-10-01T17:00:00Z")

        AgentStore.save(
            Agent(
                id: Self.agentId,
                name: "Fixture Researcher",
                description: "Finds and summarizes sources.",
                systemPrompt: "You research questions and cite your sources.",
                themeId: Self.themeId,
                defaultModel: "fixture/remote-model",
                temperature: 0.4,
                createdAt: created,
                updatedAt: created
            ))

        try ChatHistoryDatabase.shared.open()
        defer { ChatHistoryDatabase.shared.close() }
        try ChatHistoryDatabase.shared.saveSession(
            ChatSessionData(
                id: Self.chatId,
                title: "Fixture chat",
                createdAt: created,
                updatedAt: Self.date("2026-10-01T17:01:00Z"),
                selectedModel: "fixture/remote-model",
                turns: [
                    ChatTurnData(
                        id: UUID(uuidString: "C1A55100-0000-4000-8000-0000000001C1")!, role: .user,
                        content: "What is the capital of France?"),
                    ChatTurnData(
                        id: UUID(uuidString: "C1A55100-0000-4000-8000-0000000002C1")!, role: .assistant,
                        content: "Paris."),
                ],
                agentId: Agent.defaultId
            ))
        try ChatHistoryDatabase.shared.saveSession(
            ChatSessionData(
                id: Self.agentChatId,
                title: "Researcher chat",
                createdAt: Self.date("2026-10-02T17:00:00Z"),
                updatedAt: Self.date("2026-10-02T17:02:00Z"),
                turns: [
                    ChatTurnData(
                        id: UUID(uuidString: "C1A55100-0000-4000-8000-0000000001C2")!, role: .user,
                        content: "Summarize the fixture."),
                    ChatTurnData(
                        id: UUID(uuidString: "C1A55100-0000-4000-8000-0000000002C2")!, role: .assistant,
                        content: "It is a small Classic data root."),
                ],
                agentId: Self.agentId,
                pinned: true
            ))

        RemoteProviderConfigurationStore.save(
            RemoteProviderConfiguration(providers: [
                RemoteProvider(
                    id: Self.providerId, name: "Fixture Provider", host: "api.fixture.invalid",
                    providerProtocol: .https, basePath: "/v1")
            ]))

        MCPProviderConfigurationStore.save(
            MCPProviderConfiguration(providers: [
                MCPProvider(id: Self.mcpId, name: "Fixture MCP", url: "https://mcp.fixture.invalid/mcp")
            ]))

        var theme = CustomTheme.darkDefault
        theme.metadata.id = Self.themeId
        theme.metadata.name = "Fixture Ocean"
        theme.metadata.author = "Fixture"
        theme.metadata.createdAt = created
        theme.metadata.updatedAt = created
        theme.isBuiltIn = false
        theme.colors.accentColor = "#1E88E5"
        ThemeConfigurationStore.saveTheme(theme)
        ThemeConfigurationStore.saveActiveThemeId(Self.themeId)
        // Classic keeps the active theme in UserDefaults, outside the root.
        let defaults = ["activeThemeId": UserDefaults.standard.string(forKey: "activeThemeId")]
        ThemeConfigurationStore.saveActiveThemeId(nil)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(defaults).write(to: root.appendingPathComponent("FIXTURE_DEFAULTS.json"))

        ScheduleStore.save(
            Schedule(
                id: Self.cronScheduleId,
                name: "Weekday standup (cron)",
                instructions: "Summarize what changed yesterday.",
                agentId: Self.agentId,
                frequency: .cron(expression: "0 9 * * 1-5"),
                lastRunAt: Self.date("2026-10-30T16:00:04Z"),
                lastTriggeredAt: Self.date("2026-10-30T16:00:00Z"),
                createdAt: created,
                updatedAt: Self.date("2026-10-30T16:00:04Z")
            ))
        // Classic's save records that run itself, under a random id.
        var cron = try #require(ScheduleStore.load(id: Self.cronScheduleId))
        #expect(cron.runHistory.count == 1)
        cron.runHistory[0].id = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000F9")!
        let scheduleEncoder = JSONEncoder()
        scheduleEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        scheduleEncoder.dateEncodingStrategy = .iso8601
        try scheduleEncoder.encode(cron).write(
            to: root.appendingPathComponent("schedules/\(Self.cronScheduleId.uuidString).json"), options: [.atomic])
        ScheduleStore.save(
            Schedule(
                id: Self.dailyScheduleId,
                name: "Evening wrap-up",
                instructions: "List open tasks.",
                frequency: .daily(hour: 18, minute: 30),
                isEnabled: false,
                createdAt: created,
                updatedAt: created
            ))

        WatcherStore.save(
            Watcher(
                id: Self.watcherId,
                name: "Downloads sorter",
                instructions: "File new downloads by type.",
                agentId: Self.agentId,
                watchPath: "/tmp/osaurus-classic-fixture-watch",
                recursive: true
            ))

        try TelegramConnectionConfigurationStore.save(
            TelegramConnectionConfiguration(
                readableChatIds: ["1001"],
                inboundDispatch: AgentChannelInboundDispatchConfiguration(
                    enabled: true, targetAgentId: Self.agentId, requireMention: false)
            ))
    }
}
