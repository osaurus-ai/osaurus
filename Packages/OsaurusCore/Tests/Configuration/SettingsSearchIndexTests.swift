//
//  SettingsSearchIndexTests.swift
//  OsaurusCoreTests
//
//  Guardrails for the settings-search index: every entry must point at a
//  tab that actually renders in the sidebar, ids must be unique (they double
//  as landing-anchor ids for scroll-to + glow), and inner-navigation subTab
//  raw values must decode into the destination tab's own sub-tab enum so a
//  rename there can't silently break search deep-links.
//

import Foundation
import Testing

@testable import OsaurusCore

struct SettingsSearchIndexTests {

    @Test func everyEntryTargetsAVisibleTab() {
        let visible = Set(ManagementTab.visibleCases).union(ManagementTab.mainWindowCases)
        for entry in SettingsSearchIndex.entries {
            #expect(
                visible.contains(entry.tab),
                "\(entry.id) targets \(entry.tab.rawValue), which is neither in the sidebar nor a main-window surface"
            )
        }
    }

    @Test func entryIdsAreUnique() {
        let ids = SettingsSearchIndex.entries.map(\.id)
        #expect(ids.count == Set(ids).count, "duplicate SettingsSearchEntry ids")
    }

    /// subTab raw values are consumed by the destination views' own tab
    /// enums; a stale string would navigate to the tab but land on the
    /// wrong sub-tab with no glow.
    @Test func subTabRawValuesDecodeIntoDestinationEnums() {
        for entry in SettingsSearchIndex.entries {
            guard let subTab = entry.subTab else { continue }
            switch entry.tab {
            case .voice:
                #expect(
                    VoiceTab(rawValue: subTab) != nil,
                    "\(entry.id): \(subTab) is not a VoiceTab raw value"
                )
            case .server:
                #expect(
                    ServerSettingsSection(rawValue: subTab) != nil,
                    "\(entry.id): \(subTab) is not a ServerSettingsSection raw value"
                )
            case .imageGeneration:
                #expect(
                    ImageGenerationTab(rawValue: subTab) != nil,
                    "\(entry.id): \(subTab) is not an ImageGenerationTab raw value"
                )
            case .memory:
                #expect(
                    MemoryTab(rawValue: subTab) != nil,
                    "\(entry.id): \(subTab) is not a MemoryTab raw value"
                )
            case .privacy:
                #expect(
                    PrivacyTab(rawValue: subTab) != nil,
                    "\(entry.id): \(subTab) is not a PrivacyTab raw value"
                )
            case .tools:
                #expect(
                    ToolsTab(rawValue: subTab) != nil,
                    "\(entry.id): \(subTab) is not a ToolsTab raw value"
                )
            case .automations:
                #expect(
                    AutomationsPage(rawValue: subTab) != nil,
                    "\(entry.id): \(subTab) is not an AutomationsPage raw value"
                )
            case .keys:
                #expect(
                    KeysTab(rawValue: subTab) != nil,
                    "\(entry.id): \(subTab) is not a KeysTab raw value"
                )
            case .workspaces:
                #expect(
                    WorkspaceDetailView.Tab(subTab: subTab) != nil,
                    "\(entry.id): \(subTab) is not a WorkspaceDetailView tab"
                )
            case .agents:
                // Routed by `AgentsView.routeSettingsLanding` from the landing
                // id; the subTab must still be a real detail tab raw value.
                #expect(
                    AgentDetailTabRoute.resolve(subTab) != nil,
                    "\(entry.id): \(subTab) is not an agent detail tab raw value"
                )
            case .models:
                #expect(
                    LocalModelKind(rawValue: subTab) != nil,
                    "\(entry.id): \(subTab) is not a LocalModelKind raw value"
                )
            case .settings:
                #expect(
                    GeneralSubPage(rawValue: subTab) != nil,
                    "\(entry.id): \(subTab) is not a GeneralSubPage raw value"
                )
            case .workflows:
                #expect(
                    ChatWindowState.WorkflowsDestination(subTab: subTab) != nil,
                    "\(entry.id): \(subTab) is not a Workflows window tab or page"
                )
            case .computerUse:
                #expect(
                    ComputerUseTab(rawValue: subTab) != nil,
                    "\(entry.id): \(subTab) is not a ComputerUseTab raw value"
                )
            default:
                Issue.record(
                    "\(entry.id) declares subTab \(subTab) but \(entry.tab.rawValue) has no sub-tab routing in ManagementView.handleResultSelected"
                )
            }
        }
    }

    @Test func breadcrumbCollapsesSectionMatchingTabLabel() {
        // "General › General › Global Hotkey" would read as a stutter; the
        // breadcrumb drops a section that just repeats the tab label.
        let entry = SettingsSearchEntry(
            id: "test.collapse",
            tab: .settings,
            section: "General",
            title: "Global Hotkey"
        )
        #expect(entry.breadcrumb == ["General", "Global Hotkey"])

        let nested = SettingsSearchEntry(
            id: "test.nested",
            tab: .voice,
            section: "Speech to Text",
            title: "Pause Detection"
        )
        #expect(nested.breadcrumb == ["Voice", "Speech to Text", "Pause Detection"])

        let child = SettingsSearchEntry(
            id: "test.child",
            tab: .configurator,
            section: "Model & Generation",
            title: "Temperature"
        )
        #expect(child.breadcrumb == ["Agents › Configurator", "Model & Generation", "Temperature"])
    }

    @Test func searchFindsRelocatedStorageEntries() {
        // The standalone Storage tab is gone: model folders and sources live
        // on Local Models → Sources, encryption and file history on Privacy &
        // Security → Data & Storage. General holds none of them.
        let directoryHits = SettingsSearchIndex.search("models directory")
        #expect(directoryHits.contains { $0.id == "storage.location" && $0.tab == .models })

        let externalHits = SettingsSearchIndex.search("lm studio")
        #expect(externalHits.contains { $0.id == "storage.externalModels" && $0.tab == .models })

        let storage = PrivacyTab.storage.rawValue
        let encryptionHits = SettingsSearchIndex.search("sqlcipher")
        #expect(encryptionHits.contains { $0.id == "storage.encryption" && $0.tab == .privacy && $0.subTab == storage })

        let historyHits = SettingsSearchIndex.search("file history")
        #expect(
            historyHits.contains {
                $0.id == "storage.fileHistory.retention" && $0.tab == .privacy && $0.subTab == storage
            })
        #expect(!SettingsSearchIndex.entries.contains { $0.id.hasPrefix("storage.") && $0.tab == .settings })
    }

    @Test func searchFindsRelocatedCLIAndToolPermissionEntries() {
        // Command Line Tool moved from General to Server → Overview.
        let cliHits = SettingsSearchIndex.search("command line tool")
        // The Server page opens on Overview by default, so the row carries no subTab.
        #expect(cliHits.contains { $0.id == "server.cli" && $0.tab == .server && $0.subTab == nil })
        #expect(!SettingsSearchIndex.entries.contains { $0.id == "settings.general.cli" })

        // Auto-Allow moved from Chat to Tools & MCP → All Tools.
        let autoAllowHits = SettingsSearchIndex.search("auto allow")
        #expect(autoAllowHits.contains { $0.id == "tools.autoAllowAll" && $0.tab == .tools && $0.subTab == "All" })
        #expect(!SettingsSearchIndex.entries.contains { $0.id == "settings.chat.autoAllowAllTools" })

        // Retired toast knobs have no rows.
        for retired in [
            "settings.notifications.position", "settings.notifications.timeout",
            "settings.notifications.maxVisible", "settings.toolPermissions",
        ] {
            #expect(!SettingsSearchIndex.entries.contains { $0.id == retired }, "\(retired) should be gone")
        }
    }

    @Test func toolsServicesRowsLandOnTheServicesTab() {
        for id in ["tools.services", "tools.addService", "tools.directory"] {
            let entry = SettingsSearchIndex.entries.first { $0.id == id }
            #expect(entry?.tab == .tools, "\(id) must live on Tools & MCP")
            #expect(entry?.subTab == ToolsTab.services.rawValue, "\(id) must open the Services tab")
        }
        #expect(SettingsSearchIndex.search("mcp").contains { $0.id == "tools.services" })
        #expect(SettingsSearchIndex.search("add connection").contains { $0.id == "tools.addService" })
    }

    @Test func voiceRowsUseTheSplitSubTabs() {
        let transcription = SettingsSearchIndex.entries.filter { $0.subTab == VoiceTab.transcription.rawValue }
        #expect(transcription.contains { $0.id == "voice.transcription.enable" })
        #expect(transcription.contains { $0.id == "voice.stt.hotkey" })
        #expect(transcription.contains { $0.id == "voice.stt.stopMode" })
        let chatVoice = SettingsSearchIndex.entries.filter { $0.subTab == VoiceTab.speechToText.rawValue }
        #expect(chatVoice.map(\.id) == ["voice.chat.enable"])
        #expect(
            SettingsSearchIndex.entries.first { $0.id == "voice.stt.vad" }?.subTab == VoiceTab.vadMode.rawValue
        )
    }

    @Test func privacyRowsLandOnFilterRulesOrModels() {
        let privacyRows = SettingsSearchIndex.entries.filter { $0.tab == .privacy && $0.subTab != nil }
        #expect(!privacyRows.isEmpty)
        let live = Set(PrivacyTab.allCases.map(\.rawValue))
        for row in privacyRows {
            #expect(
                live.contains(row.subTab ?? ""),
                "\(row.id) points at a retired Privacy sub-tab"
            )
        }
        // The Rules sub-tab's five sections are all reachable from search.
        for id in [
            "privacy.rules.detectionPatterns", "privacy.rules.regions", "privacy.rules.presets",
            "privacy.rules.custom", "privacy.rules.test",
        ] {
            #expect(
                SettingsSearchIndex.entries.contains { $0.id == id && $0.subTab == PrivacyTab.rules.rawValue },
                "\(id) missing or not on the Rules sub-tab"
            )
        }
    }

    @Test func searchFindsAgentEntries() {
        // Both entries land on the Agents tab, whose header / agent grid
        // carry the matching `settingsLandingAnchor` ids.
        let agentHits = SettingsSearchIndex.search("agents")
        #expect(agentHits.contains { $0.id == "agents.overview" && $0.tab == .agents })

        let databaseHits = SettingsSearchIndex.search("agent database")
        #expect(databaseHits.contains { $0.id == "agents.database" && $0.tab == .agents })

        let tableHits = SettingsSearchIndex.search("saved views")
        #expect(tableHits.contains { $0.id == "agents.database" })
    }

    @Test func searchFindsAgentChannelIntegrationEntries() {
        let integrationHits = SettingsSearchIndex.search("integrations")
        #expect(integrationHits.contains { $0.id == "agentChannels.overview" && $0.tab == .agentChannels })

        let slackHits = SettingsSearchIndex.search("slack signing secret")
        #expect(slackHits.contains { $0.id == "agentChannels.slack" && $0.tab == .agentChannels })

        let telegramHits = SettingsSearchIndex.search("telegram bot token")
        #expect(telegramHits.contains { $0.id == "agentChannels.telegram" && $0.tab == .agentChannels })

        let whatsappHits = SettingsSearchIndex.search("whatsapp qr code")
        #expect(whatsappHits.contains { $0.id == "agentChannels.whatsapp" && $0.tab == .agentChannels })

        let killSwitchHits = SettingsSearchIndex.search("kill switch")
        #expect(killSwitchHits.contains { $0.id == "agentChannels.globalWrites" && $0.tab == .agentChannels })

        let n8nHits = SettingsSearchIndex.search("n8n")
        #expect(n8nHits.contains { $0.id == "agentChannels.n8n" && $0.tab == .agentChannels })
        let dockerHits = SettingsSearchIndex.search("host.docker.internal")
        #expect(dockerHits.contains { $0.id == "agentChannels.n8n" })
    }

    /// Searching "sampler" returned ZERO results in the live app, even though
    /// Settings has a "Sampling Defaults" section and Live Activity renders a
    /// row literally labelled "Sampler last used". The matcher is substring /
    /// token based with `allowFuzzy: false`, so "sampler" can never reach
    /// "sampling" — no stemming bridges the two. A user who types the word
    /// printed on screen found nothing.
    ///
    /// Both entries now carry the token explicitly. This test fails against
    /// the old keyword lists.
    @Test func searchFindsSamplerByTheWordShownOnScreen() {
        let hits = SettingsSearchIndex.search("sampler")
        #expect(hits.contains { $0.id == "server.generation" && $0.tab == .server })
        #expect(hits.contains { $0.id == "server.liveActivity" && $0.tab == .server })

        // The pre-existing spelling must keep working — this is an addition,
        // not a replacement.
        let sampling = SettingsSearchIndex.search("sampling")
        #expect(sampling.contains { $0.id == "server.generation" })

        // The other sampler knobs the Sampling Defaults panel exposes.
        for term in ["top k", "min p", "temperature"] {
            #expect(
                SettingsSearchIndex.search(term).contains { $0.id == "server.generation" },
                "\"\(term)\" should reach Sampling Defaults")
        }
    }

    @Test func everyVisibleTabHasAnIndexRow() {
        let indexed = Set(SettingsSearchIndex.entries.map(\.tab))
        for tab in ManagementTab.visibleCases {
            #expect(indexed.contains(tab), "\(tab.rawValue) has no SettingsSearchIndex row")
        }
    }

    @Test func contextBudgetRanksWindowCapAboveMemory() {
        let budgetHits = SettingsSearchIndex.search("context budget")
        let capIndex = budgetHits.firstIndex { $0.id == "settings.chat.contextLength" }
        let memoryIndex = budgetHits.firstIndex { $0.id == "memory.settings.budget" }
        #expect(capIndex != nil, "context budget must reach Context Window Cap")
        if let capIndex, let memoryIndex {
            #expect(capIndex < memoryIndex)
        }

        let memoryHits = SettingsSearchIndex.search("memory budget")
        #expect(memoryHits.contains { $0.id == "memory.settings.budget" })

        #expect(
            SettingsSearchIndex.search("context window").contains {
                $0.id == "settings.chat.contextLength"
            })
        #expect(
            SettingsSearchIndex.search("context length").contains {
                $0.id == "settings.chat.contextLength"
            })
        #expect(
            SettingsSearchIndex.search("max tokens").contains { $0.id == "server.generation" })
    }

    @Test func permissionsTitleIsNotToolCatalog() {
        let entry = SettingsSearchIndex.entries.first { $0.id == "permissions.tools" }
        #expect(entry?.title == "macOS Permissions")
        #expect(
            SettingsSearchIndex.search("tool catalog").contains { $0.id == "tools.overview" })
    }

    @Test func landingAnchorsInViewsAreIndexed() throws {
        let viewsRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Views")
        let privacyRoot = viewsRoot.deletingLastPathComponent()
            .appendingPathComponent("PrivacyFilter")
        let indexed = Set(SettingsSearchIndex.catalog.map(\.id))
        var missing: [String] = []
        for root in [viewsRoot, privacyRoot] {
            guard let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: nil
            ) else { continue }
            let pattern = /settingsLandingAnchor\("([^"]+)"\)|anchorId:\s*"([^"]+)"/
            for case let url as URL in enumerator where url.pathExtension == "swift" {
                let text = try String(contentsOf: url, encoding: .utf8)
                for match in text.matches(of: pattern) {
                    let id = String(match.1 ?? match.2 ?? "")
                    // Interpolated anchors (e.g. agentChannels.\(kind)) are
                    // not catalog ids — skip them.
                    guard !id.isEmpty, !id.contains("\\("), !indexed.contains(id) else { continue }
                    missing.append("\(id) in \(url.lastPathComponent)")
                }
            }
        }
        #expect(missing.isEmpty, "landing ids missing from SettingsSearchIndex: \(missing)")
    }

    /// A long, repetitive message (APPLE-MACOS-42Y) must rank like its
    /// distinct words: repeats are dropped instead of re-scanning the catalog.
    @Test func relevantIgnoresRepeatedWords() {
        let short = "transcription hotkey"
        let long = Array(repeating: short, count: 500).joined(separator: " ")
        #expect(
            SettingsSearchIndex.relevant(toMessage: long).map(\.id)
                == SettingsSearchIndex.relevant(toMessage: short).map(\.id))
    }

    /// Only the first `maxMessageWords` distinct content words are searched,
    /// so words past the cap can't change the result.
    @Test func relevantCapsDistinctWords() {
        let filler = (0 ..< SettingsSearchIndex.maxMessageWords).map { "zqxfiller\($0)" }.joined(separator: " ")
        #expect(SettingsSearchIndex.relevant(toMessage: filler + " transcription").isEmpty)
    }

    /// A row is findable by its on-screen label in a locale that has one:
    /// the Korean title of `server.proxy` hits at title rank, the way the
    /// English title does in the current locale.
    @Test func localizedTitleIsSearchableInItsLocale() {
        let ko = Locale(identifier: "ko")
        let hits = SettingsSearchIndex.searchScored("전역 프록시", locale: ko)
        #expect(hits.first?.entry.id == "server.proxy")
        #expect(hits.first?.rank == 0)
        #expect(SettingsSearchIndex.search("전역 프록시", locale: ko).map(\.id).contains("server.proxy"))
    }

    /// The same query in a locale without that label must not leak the
    /// Korean hit, and English matching is unchanged.
    @Test func localizedSearchDoesNotLeakAcrossLocales() {
        let en = Locale(identifier: "en")
        #expect(SettingsSearchIndex.search("전역 프록시", locale: en).isEmpty)
        #expect(SettingsSearchIndex.search("Global Proxy", locale: en).map(\.id).contains("server.proxy"))
        #expect(SettingsSearchIndex.search("Global Proxy").map(\.id).contains("server.proxy"))
    }

    /// A partial query in the label's language also hits: non-English
    /// labels tokenize coarsely, so token/substring matching matters.
    @Test func localizedPartialQueryMatches() {
        let ko = Locale(identifier: "ko")
        #expect(SettingsSearchIndex.search("프록시", locale: ko).map(\.id).contains("server.proxy"))
    }
}
