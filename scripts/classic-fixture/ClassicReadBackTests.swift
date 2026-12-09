//
//  ClassicReadBackTests.swift
//
//  Reads a data root with Classic's own stores, for the going-back check:
//  after 1.x has run on the fixture root, a reinstalled Classic must still
//  see its records. read-back.sh copies this into a Classic checkout and runs
//  it with OSAURUS_CLASSIC_READBACK_ROOT set; the root is copied first so it
//  is not changed.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct ClassicReadBackTests {
    static let sourceRoot = ProcessInfo.processInfo.environment["OSAURUS_CLASSIC_READBACK_ROOT"]

    static let agentId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000A1")!
    static let chatId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000C1")!
    static let agentChatId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000C2")!
    static let providerId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000B1")!
    static let mcpId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000D1")!
    static let cronScheduleId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000F1")!
    static let dailyScheduleId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000F2")!
    static let watcherId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000F3")!

    @MainActor
    @Test(.enabled(if: sourceRoot != nil, "set OSAURUS_CLASSIC_READBACK_ROOT to read a root back"))
    func classicStillReadsTheRoot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "osaurus-classic-readback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: Self.sourceRoot!), to: root)
        OsaurusPaths.overrideRoot = root
        defer {
            OsaurusPaths.overrideRoot = nil
            try? FileManager.default.removeItem(at: root)
        }

        let agent = try #require(AgentStore.load(id: Self.agentId))
        #expect(agent.name == "Fixture Researcher")

        try ChatHistoryDatabase.shared.open()
        defer { ChatHistoryDatabase.shared.close() }
        let chat = try #require(ChatHistoryDatabase.shared.loadSession(id: Self.chatId))
        #expect(chat.turns.map(\.content) == ["What is the capital of France?", "Paris."])
        let agentChat = try #require(ChatHistoryDatabase.shared.loadSession(id: Self.agentChatId))
        #expect(agentChat.agentId == Self.agentId)
        #expect(agentChat.pinned)

        #expect(RemoteProviderConfigurationStore.load().providers.contains { $0.id == Self.providerId })
        #expect(MCPProviderConfigurationStore.load().providers.contains { $0.id == Self.mcpId })

        let schedules = ScheduleStore.loadAll()
        let cron = try #require(schedules.first { $0.id == Self.cronScheduleId })
        #expect(cron.frequency == .cron(expression: "0 9 * * 1-5"))
        #expect(cron.isEnabled)
        #expect(cron.runHistory.contains { $0.status == .succeeded })
        #expect(schedules.contains { $0.id == Self.dailyScheduleId && !$0.isEnabled })
        #expect(WatcherStore.load(id: Self.watcherId) != nil)
        #expect(TelegramConnectionConfigurationStore.load().inboundDispatch.targetAgentId == Self.agentId)

        print("[readback] agent, 2 chats, provider, MCP server, 2 schedules, watcher, Telegram route read by Classic")
    }
}
