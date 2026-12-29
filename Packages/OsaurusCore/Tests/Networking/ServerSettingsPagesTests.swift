//
//  ServerSettingsPagesTests.swift
//  OsaurusCoreTests
//
//  The Server sub-pages and their tabs, page-scoped Reset to Defaults, and
//  the overview's wording.
//

import Foundation
@preconcurrency import MLXLMCommon
import Testing

@testable import OsaurusCore

struct ServerSettingsPagesTests {
    @Test func everySectionLivesOnASettingsPage() {
        let pages: Set<ServerTab> = [.network, .generation, .performance, .memoryPower, .connectApps]
        for section in ServerSettingsSection.allCases {
            #expect(pages.contains(section.page), "\(section) is on \(section.page)")
        }
        for page in pages {
            #expect(!page.sections.isEmpty, "\(page) has no sections")
            #expect(ServerTab.drillInItems.contains(page))
        }
        #expect(ServerTab.models.sections.isEmpty)
        #expect(ServerTab.apiReference.sections.isEmpty)
        #expect(!ServerTab.connectApps.hasSaveBar)
        #expect(ServerTab.network.hasSaveBar)
    }

    @Test func resetTouchesOnlyThePageItsOn() {
        var draft = ServerRuntimeSettingsStore.resetDefaults(serverConfiguration: .default)
        draft.network.port = 4242
        draft.generation.temperature = 1.7
        draft.power.autoSleepEnabled.toggle()
        var legacy = ServerConfiguration.default
        legacy.globalProxyURL = "http://proxy.example:8080"
        legacy.loadModelWhileTyping = false

        let generationReset = ServerSettingsPageReset.runtime(draft, page: .generation)
        #expect(generationReset.generation.temperature != 1.7)
        #expect(generationReset.network.port == 4242)
        #expect(generationReset.power == draft.power)

        let networkReset = ServerSettingsPageReset.runtime(draft, page: .network)
        #expect(networkReset.network.port != 4242)
        #expect(networkReset.generation.temperature == 1.7)

        let networkLegacy = ServerSettingsPageReset.legacy(legacy, page: .network)
        #expect(networkLegacy.globalProxyURL == ServerConfiguration.default.globalProxyURL)
        #expect(networkLegacy.loadModelWhileTyping == false)

        let memoryLegacy = ServerSettingsPageReset.legacy(legacy, page: .memoryPower)
        #expect(memoryLegacy.globalProxyURL == "http://proxy.example:8080")
        #expect(memoryLegacy.loadModelWhileTyping == ServerConfiguration.default.loadModelWhileTyping)
    }

    @Test func searchBreadcrumbsNameThePage() throws {
        let port = try #require(SettingsSearchIndex.entries.first { $0.id == "server.connection.port" })
        #expect(port.breadcrumb.contains("Network & Access"))
        let cache = try #require(SettingsSearchIndex.entries.first { $0.id == "server.cache" })
        #expect(cache.breadcrumb.contains("Performance"))
        let cli = try #require(SettingsSearchIndex.entries.first { $0.id == "server.cli" })
        #expect(cli.breadcrumb.contains("Connect Apps"))
        let status = try #require(SettingsSearchIndex.entries.first { $0.id == "server.status" })
        #expect(status.subTab == ServerTab.overview.rawValue)
        let keys = try #require(SettingsSearchIndex.entries.first { $0.id == "server.accessKeys" })
        #expect(keys.breadcrumb == ["Server", "Network & Access", "Access Keys"])
        let sampling = try #require(SettingsSearchIndex.entries.first { $0.id == "server.generation" })
        #expect(!sampling.breadcrumb.contains("Sampling"))
    }

    @Test func tabsCoverEachPageInOrder() {
        for page in ServerTab.allCases {
            #expect(page.settingsTabs.flatMap(\.sections) == page.sections, "\(page)")
        }
        for tab in ServerSettingsTab.allCases {
            #expect(!tab.sections.isEmpty, "\(tab) has no sections")
            #expect(tab.sections.allSatisfy { $0.page == tab.page && $0.tab == tab })
        }
        #expect(ServerTab.network.settingsTabs == [.connection, .authentication, .accessKeys, .requestLimits, .proxy])
        #expect(ServerSettingsSection.accessKeys.tab == .accessKeys)
        #expect(ServerTab.models.settingsTabs.isEmpty)
    }

    @Test func unsavedTabsNameOnlyTheEditedTab() {
        let saved = VMLXServerRuntimeSettings()
        let legacy = ServerConfiguration.default
        #expect(ServerSettingsUnsavedTabs.tabs(draft: saved, saved: saved, draftLegacy: legacy, savedLegacy: legacy).isEmpty)

        var draft = saved
        draft.network.timeoutSeconds = 42
        #expect(ServerSettingsUnsavedTabs.tabs(draft: draft, saved: saved, draftLegacy: legacy, savedLegacy: legacy) == [.authentication])

        draft = saved
        draft.network.port = 4242
        draft.memorySafety.keepModelInMemory.toggle()
        #expect(
            ServerSettingsUnsavedTabs.tabs(draft: draft, saved: saved, draftLegacy: legacy, savedLegacy: legacy)
                == [.connection, .memorySafety])

        var draftLegacy = legacy
        draftLegacy.globalProxyURL = "http://proxy.example:8080"
        #expect(ServerSettingsUnsavedTabs.tabs(draft: saved, saved: saved, draftLegacy: draftLegacy, savedLegacy: legacy) == [.proxy])
        #expect(
            ServerSettingsUnsavedTabs.tabs(
                draft: saved, saved: saved, draftLegacy: legacy, savedLegacy: legacy, contextChanged: true) == [.cache])
    }

    @Test func searchCanOpenEveryServerPage() {
        for page in ServerTab.allCases {
            #expect(ServerTab(rawValue: page.rawValue) == page)
            #expect(ServerSettingsSection(rawValue: page.rawValue) == nil, "\(page) collides with a section id")
        }
    }
}

struct ServerOverviewCopyTests {
    @Test func offSaysChatStillWorks() {
        let off = ServerOverviewCopy.whoCanConnect(isRunning: false, configuration: .default, address: "127.0.0.1")
        #expect(off.hasPrefix("Off."))
        #expect(off.contains("Chat in Osaurus"))
    }

    @Test func runningNamesWhoCanReachIt() {
        var config = ServerConfiguration.default
        let local = ServerOverviewCopy.whoCanConnect(isRunning: true, configuration: config, address: "127.0.0.1")
        #expect(local.contains("Only this Mac"))

        config.exposeToNetwork = true
        let network = ServerOverviewCopy.whoCanConnect(isRunning: true, configuration: config, address: "192.168.1.20")
        #expect(network.contains("192.168.1.20"))
    }

    @Test func audienceIsOneWord() {
        #expect(ServerOverviewCopy.audience(isRunning: false, exposed: true) == "No One")
        #expect(ServerOverviewCopy.audience(isRunning: true, exposed: false) == "This Mac")
        #expect(ServerOverviewCopy.audience(isRunning: true, exposed: true) == "Your Network")
    }

    @Test func uptimeRoundsToTwoUnits() {
        let start = Date(timeIntervalSince1970: 0)
        #expect(ServerOverviewCopy.uptime(since: start, now: start.addingTimeInterval(20)) == "Just now")
        #expect(ServerOverviewCopy.uptime(since: start, now: start.addingTimeInterval(2 * 3600 + 14 * 60)) == "2h 14m")
        #expect(ServerOverviewCopy.uptime(since: start, now: start.addingTimeInterval(3 * 86_400 + 5 * 3600)) == "3d 5h")
    }

    @Test func addressesListThisMacAndTheNetworkWhenExposed() {
        let local = ServerOverviewCopy.addresses(exposed: false, port: 1337, networkAddress: "192.168.1.20")
        #expect(local.map(\.url) == ["http://127.0.0.1:1337"])

        let exposed = ServerOverviewCopy.addresses(exposed: true, port: 1337, networkAddress: "192.168.1.20")
        #expect(exposed.map(\.url) == ["http://127.0.0.1:1337", "http://192.168.1.20:1337"])
        #expect(exposed.map(\.title) == ["This Mac", "Your Network"])

        let noAddress = ServerOverviewCopy.addresses(exposed: true, port: 1337, networkAddress: "127.0.0.1")
        #expect(noAddress.map(\.url) == ["http://127.0.0.1:1337"])
    }
}
