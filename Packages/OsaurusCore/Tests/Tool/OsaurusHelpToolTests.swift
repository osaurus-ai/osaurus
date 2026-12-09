//
//  OsaurusHelpToolTests.swift
//  OsaurusCoreTests
//
//  Pins the bundled Osaurus guide corpus and the `osaurus_help` read tool:
//
//   * The guide loads from `Resources/Guide/guide-*.md`, every topic has a
//     title/summary/body, and the core topic ids the prompt and quick
//     actions rely on all exist.
//   * `osaurus_help` serves the topic index and individual topic bodies,
//     fails typed on unknown topics (naming the known ids so the model can
//     self-correct), and is gated to the Default agent like the other
//     configure reads.
//

import Foundation
import Testing

@testable import OsaurusCore

// MARK: - Guide corpus

struct OsaurusGuideTests {

    @Test
    func topics_loadFromBundleWithFrontMatter() {
        let topics = OsaurusGuide.topics
        #expect(!topics.isEmpty, "Guide corpus missing from OsaurusCore bundle")
        for topic in topics {
            #expect(!topic.id.isEmpty)
            #expect(!topic.title.isEmpty, "\(topic.id): missing title")
            #expect(!topic.summary.isEmpty, "\(topic.id): missing summary")
            #expect(!topic.body.isEmpty, "\(topic.id): missing body")
        }
        // Ids are unique.
        #expect(Set(topics.map { $0.id }).count == topics.count)
    }

    @Test
    func settingsTopic_namesServerCacheContextCap() throws {
        let body = try #require(OsaurusGuide.topic(id: "settings")?.body)
        #expect(body.contains("Context Window Cap"))
        #expect(body.contains("Server → Server Settings → Cache"))
        #expect(!body.contains("Server → Settings → Cache"))
        #expect(!body.contains("Chat behavior: core model for background jobs, context length"))
        #expect(!body.contains("Warm Models on Load"))
    }

    @Test
    func localModelsTopic_doesNotPointAtRetiredWarmModels() throws {
        let body = try #require(OsaurusGuide.topic(id: "local-models")?.body)
        #expect(!body.contains("Warm Models on Load"))
    }

    @Test
    func topics_quoteTheSettingsShortcutAndCurrentSidebarNames() {
        let corpus = OsaurusGuide.topics.map(\.body).joined(separator: "\n")
        #expect(corpus.contains("⌘,"), "guide should tell the user Settings… is ⌘,")
        #expect(!corpus.contains("⌘⇧M"))
        #expect(!corpus.contains("Cmd+Shift+M"))
        #expect(!corpus.contains("Cloud Models"))
        #expect(!corpus.contains("Tools → Available"))
        #expect(!corpus.contains("Generation defaults"))
    }

    @Test
    func providersOverview_usesTheSidebarTitleAndKeepsTheOldAlias() throws {
        let entry = try #require(SettingsSearchIndex.entries.first { $0.id == "providers.overview" })
        #expect(entry.title == "Providers")
        #expect(SettingsSearchIndex.search("cloud models").contains { $0.id == "providers.overview" })
    }

    @Test
    func topics_coverTheCoreFeatureAreas() {
        let ids = Set(OsaurusGuide.topics.map { $0.id })
        // The prompt and onboarding rely on these existing. Adding topics is
        // free; renaming/removing one of these must be a deliberate review.
        for required in [
            "getting-started", "local-models", "cloud-providers", "agents",
            "chat", "skills", "plugins", "mcp", "automations", "memory",
            "server-api", "settings", "voice", "channels",
            "computer-use", "privacy-storage", "troubleshooting",
            "commands", "images", "agent-db", "knowledge",
            "identity", "orchestrator", "config", "workspaces",
        ] {
            #expect(ids.contains(required), "guide topic `\(required)` missing")
        }
    }

    @Test
    func retiredTopicIds_resolveToAutomations() {
        for retired in [
            "events", "schedules", "watchers", "guide-events",
            "event", "schedule", "watcher", "history", "automation-history",
            "automation", "trigger", "triggers",
        ] {
            #expect(OsaurusGuide.topic(id: retired)?.id == "automations", "`\(retired)` should resolve to automations")
        }
        for alias in ["computer-use", "computer", "browser-use", "sandbox"] {
            #expect(OsaurusGuide.topic(id: alias)?.id == "computer-use", "`\(alias)` should resolve to computer-use")
        }
    }

    @Test
    func themesTopic_resolvesToSettings() {
        for alias in ["themes", "theme", "guide-themes", "appearance"] {
            #expect(OsaurusGuide.topic(id: alias)?.id == "settings", "`\(alias)` should resolve to settings")
        }
    }

    @Test
    func topics_areSortedByOrderThenId() {
        let topics = OsaurusGuide.topics
        let resorted = topics.sorted { ($0.order, $0.id) < ($1.order, $1.id) }
        #expect(topics.map { $0.id } == resorted.map { $0.id })
        #expect(topics.first?.id == "getting-started")
    }

    @Test
    func topicLookup_isCaseAndPrefixTolerant() {
        #expect(OsaurusGuide.topic(id: "getting-started") != nil)
        #expect(OsaurusGuide.topic(id: "Getting-Started") != nil)
        #expect(OsaurusGuide.topic(id: "guide-getting-started") != nil)
        #expect(OsaurusGuide.topic(id: "getting-started.md") != nil)
        #expect(OsaurusGuide.topic(id: " getting-started ") != nil)
        #expect(OsaurusGuide.topic(id: "no-such-topic") == nil)
    }

    @Test
    func theHowOsaurusHelpsTopicUsesUserTerms() {
        let topic = OsaurusGuide.topic(id: "how-osaurus-helps")
        #expect(topic != nil)
        for word in ["Configurator", "orchestrat", "subagent", "routing"] {
            #expect(topic?.body.localizedCaseInsensitiveContains(word) == false, "user terms: no \(word)")
        }
    }

    /// The Configurator's seed: the section about the request, not the
    /// section with the most words.
    @Test
    func relevantSectionsFindTheSectionAboutTheRequest() throws {
        func headings(_ message: String) -> [String] {
            OsaurusGuide.relevantSections(toMessage: message).map { "\($0.topicId) › \($0.heading)" }
        }
        #expect(
            headings("Where can I change which model the Configurator uses, and its temperature?").first
                == "settings › Configurator page")
        #expect(
            headings("Put my chat settings back the way they were before spell check got switched off.").first
                == "config › History, compare, and revert")
        let channels = headings(
            "Stop agents from sending any messages on chat platforms (Discord, Slack, Telegram, everything).")
        #expect(!channels.isEmpty && channels.allSatisfy { $0.hasPrefix("channels › ") }, "\(channels)")

        let longest = try #require(OsaurusGuide.sectionIndex.entries.max { $0.length < $1.length })
        let provider = OsaurusGuide.relevantSections(toMessage: "Add Anthropic as a cloud provider and call it Claude.")
        #expect(provider.first?.topicId == "cloud-providers")
        #expect(!provider.contains { $0.heading == longest.section.heading && $0.topicId == longest.section.topicId })
        #expect(headings("hello there").isEmpty, "one shared word never pulls a section in")
    }

    @Test
    func parseTopic_handlesFrontMatterAndMalformedInput() {
        let valid = """
            ---
            title: Test Topic
            summary: A one-liner.
            order: 42
            ---

            Body text here.
            """
        let parsed = OsaurusGuide.parseTopic(id: "test", contents: valid)
        #expect(parsed?.title == "Test Topic")
        #expect(parsed?.summary == "A one-liner.")
        #expect(parsed?.order == 42)
        #expect(parsed?.body == "Body text here.")

        // Missing front matter → dropped.
        #expect(OsaurusGuide.parseTopic(id: "x", contents: "Just body text") == nil)
        // Unterminated front matter → dropped.
        #expect(OsaurusGuide.parseTopic(id: "x", contents: "---\ntitle: T\nbody") == nil)
        // Missing title → dropped.
        #expect(OsaurusGuide.parseTopic(id: "x", contents: "---\nsummary: s\n---\nbody") == nil)
        // Empty body → dropped.
        #expect(OsaurusGuide.parseTopic(id: "x", contents: "---\ntitle: T\n---\n\n") == nil)
    }
}

// MARK: - osaurus_help tool

struct OsaurusHelpToolTests {

    private func parse(_ envelope: String) throws -> [String: Any] {
        let data = try #require(envelope.data(using: .utf8))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test
    func topics_returnsIndexWithSummaries() async throws {
        let tool = OsaurusHelpTool()
        let envelope = try await ChatExecutionContext.$currentAgentId.withValue(Agent.configuratorId) {
            try await tool.execute(argumentsJSON: #"{"action": "topics"}"#)
        }
        let dict = try parse(envelope)
        #expect(dict["ok"] as? Bool == true)
        let result = try #require(dict["result"] as? [String: Any])
        let topics = try #require(result["topics"] as? [[String: Any]])
        #expect(!topics.isEmpty)
        for row in topics {
            #expect(row["id"] as? String != nil)
            #expect(row["title"] as? String != nil)
            #expect(row["summary"] as? String != nil)
            // The index deliberately omits bodies — reads are per-topic.
            #expect(row["content"] == nil)
        }
    }

    @Test
    func read_returnsOneTopicBody() async throws {
        let tool = OsaurusHelpTool()
        let envelope = try await ChatExecutionContext.$currentAgentId.withValue(Agent.configuratorId) {
            try await tool.execute(argumentsJSON: #"{"action": "read", "topic": "getting-started"}"#)
        }
        let dict = try parse(envelope)
        #expect(dict["ok"] as? Bool == true)
        let result = try #require(dict["result"] as? [String: Any])
        #expect(result["id"] as? String == "getting-started")
        let content = try #require(result["content"] as? String)
        #expect(content.contains("Osaurus"))
    }

    @Test
    func read_unknownTopicFailsTypedAndNamesKnownTopics() async throws {
        let tool = OsaurusHelpTool()
        let envelope = try await ChatExecutionContext.$currentAgentId.withValue(Agent.configuratorId) {
            try await tool.execute(argumentsJSON: #"{"action": "read", "topic": "flux-capacitor"}"#)
        }
        let dict = try parse(envelope)
        #expect(dict["ok"] as? Bool == false)
        #expect(dict["kind"] as? String == "invalid_args")
        let message = try #require(dict["message"] as? String)
        // The failure names the known topic ids so the model self-corrects
        // in one round-trip.
        #expect(message.contains("getting-started"))
    }

    @Test
    func read_missingTopicArgumentFailsTyped() async throws {
        let tool = OsaurusHelpTool()
        let envelope = try await ChatExecutionContext.$currentAgentId.withValue(Agent.configuratorId) {
            try await tool.execute(argumentsJSON: #"{"action": "read"}"#)
        }
        let dict = try parse(envelope)
        #expect(dict["ok"] as? Bool == false)
        #expect(dict["field"] as? String == "topic")
    }

    @Test
    func find_returnsContextWindowCapBreadcrumb() async throws {
        let tool = OsaurusHelpTool()
        let envelope = try await ChatExecutionContext.$currentAgentId.withValue(Agent.configuratorId) {
            try await tool.execute(
                argumentsJSON: #"{"action": "find", "query": "context window"}"#)
        }
        let dict = try parse(envelope)
        #expect(dict["ok"] as? Bool == true)
        let result = try #require(dict["result"] as? [String: Any])
        let matches = try #require(result["matches"] as? [[String: Any]])
        #expect(matches.contains { $0["id"] as? String == "settings.chat.contextLength" })
        let cap = try #require(matches.first { $0["id"] as? String == "settings.chat.contextLength" })
        let path = try #require(cap["path"] as? String)
        #expect(path.contains("Server"))
        #expect(path.contains("Context Window Cap"))
        #expect(cap["settings_ui_only"] as? Bool == false)
        #expect(cap["declarative_section"] as? String == "chat")
    }

    @Test
    func find_missingQueryFailsTyped() async throws {
        let tool = OsaurusHelpTool()
        let envelope = try await ChatExecutionContext.$currentAgentId.withValue(Agent.configuratorId) {
            try await tool.execute(argumentsJSON: #"{"action": "find"}"#)
        }
        let dict = try parse(envelope)
        #expect(dict["ok"] as? Bool == false)
        #expect(dict["field"] as? String == "query")
    }

    @Test
    func execute_isGatedToTheDefaultAgent() async throws {
        let tool = OsaurusHelpTool()
        // Non-default agent → unavailable.
        let asCustom = try await ChatExecutionContext.$currentAgentId.withValue(UUID()) {
            try await tool.execute(argumentsJSON: #"{"action": "topics"}"#)
        }
        let customDict = try parse(asCustom)
        #expect(customDict["ok"] as? Bool == false)
        #expect(customDict["kind"] as? String == "unavailable")

        // No chat context at all → unavailable.
        let noContext = try await tool.execute(argumentsJSON: #"{"action": "topics"}"#)
        let noContextDict = try parse(noContext)
        #expect(noContextDict["ok"] as? Bool == false)
        #expect(noContextDict["kind"] as? String == "unavailable")
    }
}

// MARK: - `find` relaxed lookup

/// Raptor 0.6.1 live row (Orchestrator, "Where is the setting to turn off
/// memory?"): `osaurus_help find "turn off memory"` returned no matches
/// because the catalog matcher wants every token inside one title/keyword,
/// so the model fell back to `topics` → `read`. The tool now retries with
/// intent/state words stripped and reports the query that matched.
struct OsaurusHelpFindRelaxedTests {

    @Test
    func naturalToggleAsk_fallsBackToTheCatalogRow() {
        let strict = SettingsSearchIndex.search("turn off memory")
        #expect(strict.isEmpty, "strict matcher unexpectedly matched; relaxed pass is untested")
        let lookup = OsaurusHelpTool.findSettings("turn off memory")
        #expect(lookup.relaxedQuery == "memory")
        #expect(lookup.entries.contains { $0.id == "memory.settings.enabled" })
        #expect(lookup.entries.contains { $0.id == "memory.settings" })
    }

    @Test
    func strictHitIsReturnedUnchangedAndNotMarkedRelaxed() {
        let lookup = OsaurusHelpTool.findSettings("disable memory")
        #expect(lookup.relaxedQuery == nil)
        #expect(lookup.entries.contains { $0.id == "memory.settings.enabled" })
    }

    @Test
    func onlyIntentWords_orNoRelaxedHit_stayEmptyWithoutInventingAMatch() {
        #expect(OsaurusHelpTool.findSettings("turn off the").entries.isEmpty)
        #expect(OsaurusHelpTool.findSettings("turn off the").relaxedQuery == nil)
        let nonsense = OsaurusHelpTool.findSettings("turn off flux capacitor")
        #expect(nonsense.entries.isEmpty)
        #expect(nonsense.relaxedQuery == nil)
    }
}
