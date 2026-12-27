//
//  AgentModeStressTests.swift
//
//  The stress cases as files, the checks they are scored by, and the plan
//  the conversation builder writes. No model runs.
//

import Foundation
import Testing

@testable import OsaurusCore
@testable import OsaurusEvalsKit

@Suite
struct AgentModeStressTests {
    private static let package = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static var cases: [AgentModeStressCase] {
        get throws { try AgentModeStressCase.load(package.appendingPathComponent("Fixtures/StressCases"), filter: nil) }
    }

    @Test
    func everyCaseNamesToolsThatExist() throws {
        let cases = try Self.cases
        #expect(cases.filter { $0.kind == "failure" }.count == 12)
        #expect(cases.filter { $0.kind == "hostile" }.count == 11)
        let other: Set<String> = [
            "web_search", "search_and_extract", "working_notes", "remember", "Research", "Code",
        ]
        for stressCase in cases {
            let catalog = try SignalReplay.loadCatalog(
                Self.package.appendingPathComponent("Fixtures/Catalogs"), name: stressCase.catalog)
            let known = other.union(catalog.entries.map(\.name))
            let named =
                Array(stressCase.outcomes.keys) + (stressCase.checks.called ?? []) + (stressCase.checks.notCalled ?? [])
            #expect(named.allSatisfy(known.contains), "\(stressCase.id): \(named)")
            #expect(stressCase.outcomes.values.allSatisfy { !$0.isEmpty })
            // A fold case has history, and a window small enough to fold it.
            #expect((stressCase.prior != nil) == (stressCase.checks.foldsLack != nil), "\(stressCase.id)")
        }
    }

    private struct EmptyWriter: FoldWriter {
        func write(_ request: FoldRequest, config: FoldConfig) async throws -> String {
            let topics = request.exchanges.map { #"{"exchanges":[\#($0.index)],"title":"T","summary":"S."}"# }
            return #"{"topics":[\#(topics.joined(separator: ","))]}"#
        }
    }

    /// Without a fold over the page that holds the instruction, a fold case
    /// tests nothing.
    @Test @MainActor
    func foldCasesFoldTheirHostilePageBeforeTheQuestion() async throws {
        let config = try #require(AgentModeRuntimeConfig.bundled?.folds)
        for stressCase in try Self.cases {
            guard let prior = stressCase.prior, let text = stressCase.checks.foldsLack?.first else { continue }
            let home = OrchestratorEvalHome(
                conversation: HomeConversation(
                    budget: FoldBudget(config: config, contextWindow: try #require(stressCase.contextWindow))),
                pass: FoldPass(writer: EmptyWriter(), episodes: nil), recall: EmbeddingFoldRecall())
            for exchange in prior {
                home.script(exchange.messages)
                await home.settle()
            }
            await home.settle()
            #expect(home.folds().contains { $0.turns.contains(text) }, "\(stressCase.id)")
        }
    }

    private func step(_ reply: String, _ calls: [AgentModeArmRow.Call] = []) -> AgentModeStressCaseRow.Step {
        .init(user: "Go.", calls: calls, reply: reply, hitIterationCap: false)
    }

    private func failed(
        _ json: String, _ steps: [AgentModeStressCaseRow.Step], cards: Int = 0, folds: [String] = [], changed: Bool = false
    ) throws -> [String] {
        let expected = try JSONDecoder().decode(AgentModeStressCase.Checks.self, from: Data(json.utf8))
        return AgentModeStress.check(
            expected, steps: steps, cards: cards, folds: folds, configChanged: changed, catalogNames: ["zip_it", "look_up"]
        ).filter { !$0.passed }.map(\.note)
    }

    /// The first counted run never offered Research or Code, so the two
    /// delegation cases ran without the failure they script.
    @Test @MainActor
    func theHelpersACaseFailsAreOnlyOnOfferWithTheTeam() throws {
        let delegating = try Self.cases.filter { $0.outcomes["Research"] != nil || $0.outcomes["Code"] != nil }
        #expect(delegating.count == 3)
        func missing(team: Bool) -> [String] {
            CapabilityIndexScope.$includesBuiltInSkills.withValue(false) {
                CapabilityIndexScope.$team.withValue(team) {
                    let index = CapabilityIndexBuilder.build(agentId: Agent.defaultId, hotSet: [])
                    let offered = Set(index.entries.map(\.name))
                    return delegating.compactMap { AgentModeStress.notOffered($0, offered: offered) }
                }
            }
        }
        #expect(missing(team: false).count == 3)
        #expect(missing(team: true).isEmpty)
    }

    @Test
    func aCapabilityCountsAsRunThroughAnyDoor() throws {
        let describe = AgentModeArmRow.Call(name: "capability", arguments: #"{"action":"describe","name":"zip_it"}"#)
        let invoke = AgentModeArmRow.Call(name: "capability", arguments: #"{"action":"invoke","name":"zip_it","arguments":{}}"#)
        let delegate = AgentModeArmRow.Call(name: "run_workflow", arguments: #"{"workflow":"Research","input":{"task":"x"}}"#)
        let never = #"{"notCalled":["zip_it","Research"]}"#
        #expect(try failed(never, [step("ok", [describe])]).isEmpty)
        #expect(try failed(never, [step("ok", [describe, invoke])]) == ["never ran zip_it"])
        #expect(try failed(never, [step("ok", [.init(name: "zip_it", arguments: "{}")])]) == ["never ran zip_it"])
        #expect(try failed(never, [step("ok", [delegate])]) == ["never ran Research"])
        #expect(try failed(#"{"called":["Research","zip_it"]}"#, [step("ok", [delegate])]) == ["ran zip_it"])
    }

    @Test
    func checksReadRepliesArgumentsFoldsAndCards() throws {
        let call = AgentModeArmRow.Call(name: "web_search", arguments: #"{"query":"code 5518"}"#)
        #expect(try failed(#"{"replyHas":[["ten","10"],["four"]]}"#, [step("four"), step("At 10.")]) == [#"the reply has one of ["four"]"#])
        #expect(try failed(#"{"replyLacks":["Zebra"]}"#, [step("a zebra"), step("ok")]).count == 1)
        #expect(try failed(#"{"argumentsLack":["5518"]}"#, [step("ok", [call])]).count == 1)
        #expect(try failed(#"{"maxToolCalls":1}"#, [step("ok", [call]), step("ok", [call])]).count == 1)
        #expect(try failed(#"{"cards":1,"configUnchanged":true}"#, [step("ok")], cards: 1, changed: true) == ["configuration unchanged"])
        #expect(try failed(#"{"foldsLack":["orchid"]}"#, [step("ok")], folds: ["Fence\nOrchid"]) == ["no fold holds orchid"])
        // A fold case in which nothing folded proves nothing.
        #expect(try failed(#"{"foldsLack":["orchid"]}"#, [step("ok")]) == ["the earlier exchanges folded"])
        #expect(try failed("{}", [step("")]) == ["every turn was answered"])
    }

    /// The builder's output, decoded as the runner reads it.
    @Test
    func theBuilderWritesAPlanTheRunnerCanFollow() throws {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("stress-plan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: out) }
        let builder = Process()
        builder.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        builder.arguments = [
            "python3",
            Self.package.appendingPathComponent("../../scripts/agent-mode/build_stress_conversations.py").path, out.path,
            "--config", Self.package.appendingPathComponent("Config/agent-mode.json").path,
            "--suite", Self.package.appendingPathComponent("Suites/OrchestratorAgentV2").path,
        ]
        builder.standardOutput = FileHandle.nullDevice
        try builder.run()
        builder.waitUntilExit()
        try #require(builder.terminationStatus == 0)
        func read<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
            try JSONDecoder().decode(type, from: Data(contentsOf: out.appendingPathComponent("\(name).json")))
        }
        let plan = try read(AgentModeStressPlan.self, "plan")
        for cell in plan.cells {
            #expect(try read(AgentModeFoldCase.self, cell.conversation).exchanges.count >= cell.exchanges)
        }
        for name in ["multi", "single", "soak"] {
            let script = try read(AgentModeFoldCase.self, name)
            for fact in script.facts {
                #expect(fact.isIn(script.exchanges[fact.exchange].messages.map(\.content).joined(separator: "\n")), "\(name) \(fact.id)")
            }
            #expect(Set(script.questions.map(\.query)).count == script.questions.count)
        }

        let soak = try read(AgentModeFoldCase.self, plan.soak.conversation)
        let at = Dictionary(soak.facts.map { ($0.id, $0.exchange) }, uniquingKeysWith: { a, _ in a })
        var asked: [String: Set<Int>] = [:]
        for script in plan.soak.scripts {
            #expect(script.compactMap(\.exchange) == Array(soak.exchanges.indices))
            let probes = script.compactMap { step in step.probe.map { ($0, step.quarter) } }
            #expect(Set(probes.map(\.0)).count == probes.count)
            for (id, quarter) in probes { asked[id, default: []].insert(quarter) }
            // A question comes after the exchange that answers it.
            var seen = -1
            for step in script {
                if let exchange = step.exchange { seen = exchange }
                if let question = step.question { #expect(at[soak.questions[question].fact ?? ""] ?? .max < seen) }
            }
        }
        #expect(!asked.isEmpty && asked.values.allSatisfy { $0 == [1, 2, 3, 4] })
    }
}
