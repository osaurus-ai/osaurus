//
//  ConfiguratorSeedProbe.swift
//  OsaurusCoreTests
//
//  Token-free view of what the Configurator starts with: for every
//  Configurator and AgentCreation eval case, the catalog rows and guide
//  sections `ConfiguratorHandoffTool.seedContent` picks for the case's
//  request, the seed's size, and whether the guide topic the case expects
//  `osaurus_help` to read is among the sections. Opt-in, because it only
//  reports:
//
//    OSAURUS_SEED_PROBE_OUTPUT=/tmp/seed-probe.json \
//      swift test --package-path Packages/OsaurusCore --filter ConfiguratorSeedProbe
//

import Foundation
import Testing

@testable import OsaurusCore

struct ConfiguratorSeedProbe {

    private static var suitesDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("OsaurusEvals/Suites")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["OSAURUS_SEED_PROBE_OUTPUT"] != nil))
    func reportSeedPerCase() throws {
        let output = try #require(ProcessInfo.processInfo.environment["OSAURUS_SEED_PROBE_OUTPUT"])
        var rows: [[String: Any]] = []
        for suite in ["Configurator", "AgentCreation"] {
            let directory = Self.suitesDirectory.appendingPathComponent(suite)
            let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
                .filter { $0.hasSuffix(".json") }
                .sorted()
            for file in files {
                let data = try Data(contentsOf: directory.appendingPathComponent(file))
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                    let id = object["id"] as? String,
                    let query = object["query"] as? String
                else { continue }
                rows.append(Self.row(id: id, query: query, expect: object["expect"] as? [String: Any]))
            }
        }
        #expect(!rows.isEmpty)
        let json = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
        try json.write(to: URL(fileURLWithPath: output))
    }

    private static func row(id: String, query: String, expect: [String: Any]?) -> [String: Any] {
        let handoff = Handoff(
            userMessage: query, brief: "", state: .empty,
            caller: CallerContext(sessionId: nil, agentId: Agent.defaultId))
        let seed = ConfiguratorHandoffTool.seedContent(for: handoff)
        let sections = OsaurusGuide.relevantSections(toMessage: query)
        var row: [String: Any] = [
            "id": id,
            "query": query,
            "seed_tokens": TokenEstimator.estimate(seed),
            "catalog_rows": SettingsSearchIndex.relevant(toMessage: query).map(\.id),
            "guide_sections": sections.map { "\($0.topicId) › \($0.heading) (\($0.body.count) chars)" },
        ]
        if let topic = expectedHelpTopic(expect) {
            row["expected_topic"] = topic
            let resolved = OsaurusGuide.topic(id: topic)?.id ?? topic
            row["expected_topic_seeded"] = sections.contains { $0.topicId == resolved }
        }
        return row
    }

    /// The `topic` of an `osaurus_help` read the case requires, if any.
    private static func expectedHelpTopic(_ expect: [String: Any]?) -> String? {
        let agent = expect?["defaultAgent"] as? [String: Any]
        let required = agent?["argsMustContain"] as? [[String: Any]] ?? []
        for entry in required where entry["tool"] as? String == "osaurus_help" {
            if let topic = (entry["args"] as? [String: Any])?["topic"] as? String { return topic }
        }
        return nil
    }
}
