//
//  ClassicRootUpgradeTests.swift
//  osaurusTests
//
//  First 1.x launch on a data root written by Osaurus Classic 0.25.33's own
//  stores (Upgrade/ClassicRootFixture, from scripts/classic-fixture). Runs the
//  launch migrations in launch order on a copy, checks what carries over,
//  that Classic's files still read the same for a reinstall, and that a
//  second launch changes nothing.
//

import Foundation
import Testing

@testable import OsaurusCore

struct ClassicRootUpgradeTests {
    static let agentId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000A1")!
    static let chatId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000C1")!
    static let agentChatId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000C2")!
    static let providerId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000B1")!
    static let mcpId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000D1")!
    static let themeId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000E1")!
    static let cronScheduleId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000F1")!
    static let dailyScheduleId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000F2")!
    static let watcherId = UUID(uuidString: "C1A55100-0000-4000-8000-0000000000F3")!

    struct LaunchResult {
        var themes: ClassicThemeMigrator.Result
        var remainingThemes: ClassicThemeMigrator.Result
        var events: EventMigration.Marker?
        var channelAccounts: ChannelAccountMigration.Report?
    }

    @Test func firstLaunchCarriesClassicDataOverAndSecondLaunchChangesNothing() async throws {
        try await StoragePathsTestLock.shared.run {
            try await AgentChannelConfigurationTestLock.shared.run { @MainActor in
                let fixture = try #require(
                    Bundle.module.url(forResource: "ClassicRootFixture", withExtension: nil))
                let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                    "osaurus-classic-upgrade-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.copyItem(at: fixture, to: root)
                let previousRoot = OsaurusPaths.overrideRoot
                OsaurusPaths.overrideRoot = root
                TelegramConnectionConfigurationStore.resetCache()
                defer {
                    OsaurusPaths.overrideRoot = previousRoot
                    TelegramConnectionConfigurationStore.resetCache()
                    StorageEncryptionPolicy.shared.invalidateCache()
                    StorageKeyManager.shared.wipeCache()
                    try? FileManager.default.removeItem(at: root)
                }
                try StorageEncryptionPolicy.shared.setDesiredMode(.plaintext)
                StorageKeyManager.shared.wipeCache()

                let classicFiles = try Self.jsonFiles(under: root)
                #expect(classicFiles.keys.contains("schedules/\(Self.cronScheduleId.uuidString).json"))
                #expect(classicFiles.keys.contains("watchers/\(Self.watcherId.uuidString).json"))
                #expect(classicFiles.keys.contains("themes/\(Self.themeId.uuidString).json"))

                let activeTheme = try Self.classicActiveThemeId(in: fixture)
                #expect(activeTheme == Self.themeId)

                let ledger = EventRunDatabase()
                try ledger.openInMemory()
                let first = Self.launch(activeTheme: activeTheme, ledger: ledger)

                // Themes: the active Classic theme converts and stays active.
                #expect(first.themes.activation == .theme(Self.themeId))
                #expect(first.themes.converted == [Self.themeId])
                let library = ThemeLibraryFiles.directory()
                #expect(
                    FileManager.default.fileExists(
                        atPath: ThemeLibraryFiles.url(for: Self.themeId, in: library).path))

                // Agents, providers, MCP servers.
                let agent = try #require(AgentStore.load(id: Self.agentId))
                #expect(agent.name == "Fixture Researcher")
                #expect(agent.systemPrompt == "You research questions and cite your sources.")
                // Classic had no model lock, so its model was the last pick.
                #expect(agent.lastUsedModel == "fixture/remote-model")
                #expect(agent.defaultModel == nil)
                #expect(agent.temperature == 0.4)
                let provider = try #require(
                    RemoteProviderConfigurationStore.load().providers.first { $0.id == Self.providerId })
                #expect(provider.name == "Fixture Provider")
                #expect(provider.host == "api.fixture.invalid")
                #expect(provider.basePath == "/v1")
                let mcp = try #require(MCPProviderConfigurationStore.load().providers.first { $0.id == Self.mcpId })
                #expect(mcp.url == "https://mcp.fixture.invalid/mcp")

                // Chats, opened in place from Classic's database.
                let chats = ChatHistoryDatabase()
                try chats.open()
                defer { chats.close() }
                let chat = try #require(chats.loadSession(id: Self.chatId))
                #expect(chat.title == "Fixture chat")
                #expect(chat.turns.map(\.content) == ["What is the capital of France?", "Paris."])
                #expect(chat.turns.map(\.role) == [.user, .assistant])
                let agentChat = try #require(chats.loadSession(id: Self.agentChatId))
                #expect(agentChat.agentId == Self.agentId)
                #expect(agentChat.pinned)

                // Schedules, the watcher and the Telegram route become events.
                let marker = try #require(first.events)
                #expect(marker.schedules == 2)
                #expect(marker.watchers == 1)
                #expect(marker.channelEvents == 1)
                #expect(marker.importedRuns == 1)
                let events = EventStore.loadAll()
                let cron = try #require(events.first { $0.id == Self.cronScheduleId })
                #expect(cron.source == .schedule(ScheduleSourceConfig(frequency: .cron(expression: "0 9 * * 1-5"))))
                #expect(cron.target == .local(Self.agentId))
                #expect(cron.isEnabled)
                #expect(cron.nextFireDate(asOf: Date()) != nil)
                #expect(try ledger.runs(eventId: Self.cronScheduleId).map(\.status) == [.succeeded])
                let daily = try #require(events.first { $0.id == Self.dailyScheduleId })
                #expect(!daily.isEnabled)
                let watcher = try #require(events.first { $0.id == Self.watcherId })
                #expect(watcher.sourceKind == .folder)
                #expect(watcher.target == .local(Self.agentId))
                let telegram = try #require(events.first { $0.sourceKind == .channelMessage })
                #expect(telegram.target == .local(Self.agentId))
                #expect(telegram.source.channelMessage?.requireMention == false)

                // A reinstalled Classic reads its own files unchanged.
                let afterFirst = try Self.jsonFiles(under: root)
                for (path, data) in classicFiles {
                    #expect(afterFirst[path] == data, "\(path) changed on the first 1.x launch")
                }

                // Second launch: nothing migrates again.
                let eventCount = EventStore.loadAll().count
                let second = Self.launch(activeTheme: nil, ledger: ledger)
                #expect(second.events == nil)
                #expect(second.channelAccounts == nil)
                #expect(second.remainingThemes.converted.isEmpty)
                #expect(EventStore.loadAll().count == eventCount)
                #expect(try Self.jsonFiles(under: root) == afterFirst)
            }
        }
    }

    // MARK: - Helpers

    /// The launch migrations in the order 1.x runs them: themes at theme
    /// load (the active one first, the rest in the background), then the
    /// event ledger's migrations.
    @MainActor
    private static func launch(activeTheme: UUID?, ledger: EventRunDatabase) -> LaunchResult {
        let legacyThemes = OsaurusPaths.resolvePath(new: OsaurusPaths.themes(), legacy: "Themes")
        let library = ThemeLibraryFiles.directory()
        var themes = ClassicThemeMigrator.Result()
        if let activeTheme {
            themes = ClassicThemeMigrator.migrate(
                legacyDirectory: legacyThemes, libraryDirectory: library, activeID: activeTheme, only: activeTheme)
        }
        var remaining = ClassicThemeMigrator.Result()
        if !ClassicThemeMigrator.isCompleted(libraryDirectory: library) {
            remaining = ClassicThemeMigrator.migrate(
                legacyDirectory: legacyThemes, libraryDirectory: library, activeID: nil)
            ClassicThemeMigrator.markCompleted(libraryDirectory: library)
        }
        let events = EventMigration.runIfNeeded(ledger: ledger)
        _ = EmailAutomationMigration.runIfNeeded(ledger: ledger)
        let channelAccounts = ChannelAccountMigration.runIfNeeded(messageStore: nil)
        return LaunchResult(
            themes: themes, remainingThemes: remaining, events: events, channelAccounts: channelAccounts)
    }

    /// Classic keeps the active theme in UserDefaults; the generator records it.
    private static func classicActiveThemeId(in fixture: URL) throws -> UUID? {
        let data = try Data(contentsOf: fixture.appendingPathComponent("FIXTURE_DEFAULTS.json"))
        let defaults = try JSONDecoder().decode([String: String?].self, from: data)
        return (defaults["activeThemeId"] ?? nil).flatMap(UUID.init(uuidString:))
    }

    /// Every JSON file under `root`, keyed by its path relative to `root`.
    private static func jsonFiles(under root: URL) throws -> [String: Data] {
        let base = root.resolvingSymlinksInPath().path + "/"
        var files: [String: Data] = [:]
        let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
        while let url = walker?.nextObject() as? URL {
            guard url.pathExtension == "json",
                (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true
            else { continue }
            let path = url.resolvingSymlinksInPath().path
            files[String(path.dropFirst(base.count))] = try Data(contentsOf: url)
        }
        return files
    }
}
