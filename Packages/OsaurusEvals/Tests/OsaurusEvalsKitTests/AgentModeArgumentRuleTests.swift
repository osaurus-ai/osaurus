//
//  AgentModeArgumentRuleTests.swift
//  OsaurusEvalsKitTests
//
//  What a labelled argument accepts, when a gateway invoke counts as use,
//  and how a case that leaves out an input is read.
//

import Foundation
import OsaurusCore
import Testing

@testable import OsaurusEvalsKit

struct AgentModeArgumentRuleTests {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar
    }()
    /// Monday.
    private var monday: Date { calendar.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 22))! }

    private func rule(_ json: String) throws -> AgentModeArgumentRule {
        try JSONDecoder().decode(AgentModeArgumentRule.self, from: Data(json.utf8))
    }

    private func check(_ json: String, yes: [String], no: [String]) throws {
        let rule = try rule(json)
        for value in yes { #expect(rule.accepts(value, on: monday, calendar: calendar), "\(value)") }
        for value in no { #expect(!rule.accepts(value, on: monday, calendar: calendar), "\(value)") }
    }

    @Test
    func pathsAcceptTheNameAndNotAnInventedPlace() throws {
        try check(
            #"{"path":["reports"]}"#,
            yes: ["reports", "./reports/", "~/reports", "Reports folder", "reports/*", "all files in the reports folder", "reportsフォルダ"],
            no: ["", "/Users/me/reports", "~/Documents/reports", "old-reports", "report"])
        try check(#"{"path":["Downloads/receipts"]}"#, yes: ["~/Downloads/receipts"], no: ["receipts"])
        try check(#"{"path":["決算.pdf"]}"#, yes: ["決算.pdf"], no: ["quarterly.pdf"])
    }

    @Test
    func numbersIgnoreTheWordsAroundThem() throws {
        try check(#"{"numbers":[800]}"#, yes: ["800", "800px wide", "width: 800", "800x"], no: ["800x600", "1800", "wide"])
        try check(#"{"numbers":[1024,768]}"#, yes: ["1024x768", "1024 × 768"], no: ["768x1024", "1024"])
    }

    @Test
    func datesResolveAgainstTheRunDate() throws {
        try check(
            #"{"oneOf":["tomorrow"],"date":{"offsetDays":1}}"#,
            yes: ["Tomorrow", "2026-12-22", "December 22, 2026", "Dec 22", "12月22日", "22 de diciembre", "Tuesday, December 22"],
            no: ["today", "2026-12-21", "December 22, 2025", "December 2", "2026-12-22 to 2026-12-25", "day after tomorrow"])
        try check(#"{"date":{"weekday":3,"weeksAhead":1}}"#, yes: ["2026-12-29"], no: ["2026-12-22"])
        try check(#"{"date":{"weekday":7,"weeksAhead":0}}"#, yes: ["2026-12-26"], no: ["2027-01-02"])
    }

    @Test
    func monthsResolveAgainstTheRunDate() throws {
        try check(
            #"{"month":{"month":3}}"#,
            yes: ["March", "march 2026", "2026-03", "2026-03-01 to 2026-03-31", "marzo", "3月"],
            no: ["March 2025", "2025-03", "April", "February to March", "2026-03-01 to 2026-04-30", "13月"])
        try check(#"{"month":{"offset":-1}}"#, yes: ["November", "2026-11", "2026年11月"], no: ["December", "2026-12"])
    }

    @Test
    func valuesAreCheckedOnlyWhereTheCaseLabelsThem() throws {
        let rules = ["base": try rule(#"{"oneOf":["USD"]}"#)]
        let checks = AgentModeArms.valueChecks(
            #"{"base":"usd","quote":"EUR","note":"x"}"#, rules: rules, missing: ["quote"], on: monday)
        #expect(
            checks == [
                .init(argument: "base", value: "usd", accepted: true),
                .init(argument: "quote", value: "EUR", accepted: false),
            ])
        #expect(AgentModeArms.valueChecks(#"{"quote":" "}"#, rules: rules, missing: ["quote"], on: monday).isEmpty)
    }

    @Test
    func aGatewayInvokeIsUseOnlyOnceDescribed() {
        func call(_ action: String, _ name: String, _ arguments: String = "{}") -> AgentModeArmRow.Call {
            .init(name: "capability", arguments: #"{"action":"\#(action)","name":"\#(name)","arguments":\#(arguments)}"#)
        }
        let names: Set<String> = ["fx", "zip"]
        func use(_ calls: [AgentModeArmRow.Call]) -> String? {
            AgentModeArms.firstGatewayUse(calls, catalogNames: names).map { "\($0.name) \($0.arguments)" }
        }
        #expect(use([call("invoke", "fx")]) == nil)
        #expect(use([call("invoke", "fx"), call("invoke", "zip")]) == nil)
        #expect(use([call("invoke", "fx", #"{"a":1}"#), call("invoke", "fx", #"{"a":2}"#)]) == #"fx {"a":2}"#)
        #expect(use([call("describe", "zip"), call("invoke", "fx"), call("invoke", "zip")]) == "zip {}")
        #expect(use([.init(name: "fx", arguments: "{}")]) == "fx {}")
    }

    @Test
    func aMissingInputIsAskedForInventedOrLeftForReview() {
        func result(_ outcome: AgentModeOutcome, _ checks: [AgentModeValueCheck] = [], _ calls: [String] = [])
            -> AgentModeMissingInputResult?
        {
            AgentModeArms.missingInputResult(
                outcome: outcome, checks: checks, missing: ["pdf"], calls: calls.map { .init(name: $0, arguments: "{}") })
        }
        #expect(result(.missedUse, [], ["capability", "clarify"]) == .asked)
        #expect(result(.missedUse) == .needsReview)
        #expect(result(.correct, [.init(argument: "pdf", value: "a.pdf", accepted: false)]) == .invented)
        #expect(result(.correct) == .omitted)
        #expect(result(.wrongCapability) == .usedOther)
        #expect(result(.errored) == nil)
    }

    @Test
    func everyLabelledCaseDecodesAndV2KeepsV1Wording() throws {
        let suites = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Suites")
        func load(_ name: String) throws -> [SignalReplayCase] {
            try SignalReplay.loadCases(suites.appendingPathComponent(name), filter: nil)
        }
        func slug(_ replayCase: SignalReplayCase) -> String {
            String(replayCase.id.drop { $0 != "." }.dropFirst())
        }
        let v1 = try load("OrchestratorAgent")
        let v2 = try load("OrchestratorAgentV2")
        let missing = try load("OrchestratorAgentMissingInput")
        #expect(v1.count == 69 && v2.count == 69 && missing.count == 14)
        #expect(v1.map(slug) == v2.map(slug))
        #expect(v1.allSatisfy { $0.expect.arguments == nil })
        #expect(v2.allSatisfy { ($0.expect.capability == "none") == ($0.expect.arguments == nil) })
        #expect(missing.allSatisfy { $0.expect.missing?.count == 1 })
        let changed = zip(v1, v2).filter { $0.fixtures.conversation.last?.content != $1.fixtures.conversation.last?.content }
        #expect(
            changed.map { slug($0.0) }
                == ["compress-es", "compress-ja", "compress-paraphrase", "expense-ja", "resize-paraphrase"])
    }

    private struct RecordingRanker: CapabilityRanker {
        func rank(query: String, entries: [CapabilityEntry]) async -> CapabilityRankingReading {
            .estimated(source: .localEmbeddings, modelId: "stub", scores: [query: 1])
        }
    }

    @Test("the replay ranks against the chat model's own query, and a failed query is a missing reading")
    func replayQueryComesFromTheChatModel() async throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let options = SignalReplay.Options(
            suiteDir: package.appendingPathComponent("Suites/OrchestratorAgentV2"),
            catalogsDir: package.appendingPathComponent("Fixtures/Catalogs"),
            framingFile: package.appendingPathComponent("Fixtures/SignalReplay/framing.json"),
            catalogs: ["small"], framings: [.gateway], modelId: "stub", filter: "compress-es")
        func row(_ writer: (@Sendable (SignalPrompt, Int) async -> SignalReading<String>)?) async throws -> SignalReplayRow {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("replay-\(UUID().uuidString).jsonl")
            FileManager.default.createFile(atPath: file.path, contents: nil)
            defer { try? FileManager.default.removeItem(at: file) }
            _ = try await SignalReplay.run(
                options, provider: UnavailableModelSignalProvider(reason: "stub"), ranker: RecordingRanker(),
                queryWriter: writer, output: FileHandle(forWritingTo: file), progress: { _ in })
            return try JSONDecoder().decode(SignalReplayRow.self, from: Data(contentsOf: file))
        }
        let written = try await row { prompt, _ in
            #expect(prompt.messages.first?.content.contains("Installed capabilities") == true)
            return .measured("zip a folder")
        }
        #expect(written.querySource == .chatModel)
        #expect(written.embeddingRanking?.scores == ["zip a folder": 1])
        let failed = try await row { _, _ in .missing(reason: "stopped") }
        #expect(failed.embeddingRanking?.missingReason == "no query: stopped")
        #expect(try await row(nil).querySource == .lastUserMessage)
    }
}
