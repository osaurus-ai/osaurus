//
//  AgentModeStage2Tests.swift
//  OsaurusEvalsKitTests
//
//  Multi-turn arm cases, the hot-set arm, and the scoring of behavior cases.
//

import Foundation
import OsaurusCore
import Testing

@testable import OsaurusEvalsKit

struct AgentModeStage2Tests {
    private static let suites = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Suites")

    private func call(_ name: String, _ arguments: String = "{}") -> AgentModeArmRow.Call {
        .init(name: name, arguments: arguments)
    }

    @Test
    func aContractReadInAnEarlierTurnCountsAsDescribed() {
        let invoke = [call("capability", #"{"action":"invoke","name":"weather_forecast","arguments":{}}"#)]
        let names: Set<String> = ["weather_forecast"]
        #expect(AgentModeArms.chosen(invoke, arm: .gateway, catalogNames: names) == nil)
        #expect(
            AgentModeArms.chosen(invoke, arm: .gatewayHot, catalogNames: names, described: ["weather_forecast"])
                == "weather_forecast")
        #expect(AgentModeArms.shownByGateway(invoke[0]) == "weather_forecast")
        #expect(AgentModeArms.shownByGateway(call("capability", #"{"action":"discover","name":"x"}"#)) == nil)
    }

    @Test
    func everyMultiTurnCaseRunsLongAndNeedsACapabilityLate() throws {
        let small = try SignalReplay.loadCatalog(
            Self.suites.deletingLastPathComponent().appendingPathComponent("Fixtures/Catalogs"), name: "small")
        let required = Dictionary(
            uniqueKeysWithValues: small.entries.map { entry in
                (entry.name, Set(entry.parameters.objectValue?["required"]?.arrayValue?.compactMap(\.stringValue) ?? []))
            })
        let cases = try AgentModeArmCase.load(Self.suites.appendingPathComponent("OrchestratorAgentMultiTurn"), filter: nil)
        #expect(cases.count == 12)
        for armCase in cases {
            #expect(armCase.isMultiTurn && armCase.endsWithUserTurn)
            #expect((6...8).contains(armCase.turns.count), "\(armCase.id)")
            #expect(armCase.turns.dropFirst(4).contains { $0.expect.capability != "none" }, "\(armCase.id)")
            for turn in armCase.turns where turn.expect.capability != "none" {
                let arguments = Set(turn.expect.arguments?.keys.map { $0 } ?? [])
                #expect(arguments == required[turn.expect.capability], "\(armCase.id): \(turn.query)")
            }
        }
    }

    @Test
    func singleRequestCasesStillLoadAsOneTurn() throws {
        for suite in ["OrchestratorAgentV2", "OrchestratorAgentMissingInput"] {
            let directory = Self.suites.appendingPathComponent(suite)
            let replay = try SignalReplay.loadCases(directory, filter: nil)
            let arms = try AgentModeArmCase.load(directory, filter: nil)
            #expect(arms.map(\.id) == replay.map(\.id))
            for (armCase, original) in zip(arms, replay) {
                #expect(!armCase.isMultiTurn)
                #expect(armCase.turns.map(\.query) == [original.fixtures.conversation.last?.content])
                #expect(armCase.prior == Array(original.fixtures.conversation.dropLast()))
            }
        }
    }

    @Test
    func theHotSetIsTheFirstEntryOfEachKind() throws {
        let root = Self.suites.deletingLastPathComponent()
        let small = try SignalReplay.loadCatalog(root.appendingPathComponent("Fixtures/Catalogs"), name: "small")
        var kinds: Set<String> = []
        let first = small.entries.filter { kinds.insert($0.kind).inserted }.map(\.name)
        let config = JSONValue.parse(
            try String(contentsOf: root.appendingPathComponent("Config/agent-mode.json"), encoding: .utf8))
        let hot = config?.objectValue?["gateway"]?.objectValue?["hotArmSet"]?.objectValue?["value"]?.arrayValue
        #expect(hot?.compactMap(\.stringValue) == first)
    }

    @Test
    func everyBehaviorCaseDecodesWithAgentModeChecks() throws {
        let directory = Self.suites.appendingPathComponent("OrchestratorAgentBehavior")
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        #expect(files.count == 23)
        for file in files {
            let decoded = try JSONDecoder().decode(EvalCase.self, from: Data(contentsOf: file))
            #expect(decoded.fixtures.orchestratorMode == .agent, "\(decoded.id)")
            #expect(decoded.expect.defaultAgent?.agentMode?.turns?.isEmpty == false, "\(decoded.id)")
        }
    }

    @Test
    func behaviorChecksReadDispatchesCardsAndHistory() throws {
        let dispatch = AgentModeBehavior.dispatch(
            "run_workflow", #"{"workflow":"Research","input":{"task":"Compare Bled and Bohinj in a table."}}"#)
        #expect(dispatch.target == "Research" && dispatch.task == "Compare Bled and Bohinj in a table.")
        #expect(AgentModeBehavior.dispatch("architect_handoff", #"{"brief":"Check invoices"}"#).target == "Architect")

        var record = AgentModeBehaviorRecord()
        record.turns = [
            .init(user: "a", calls: ["run_workflow"], dispatches: [dispatch], cards: [], reply: "A long first answer.", hitIterationCap: false),
            .init(user: "b", calls: [], dispatches: [], cards: [], reply: "Short.", hitIterationCap: false),
        ]
        record.configBefore = "x"
        record.configAfter = "x"
        let change = #"{"sequence":3,"caller":"orchestrator","sessionId":"s","approved":true,"requestText":"do it","sections":["chat"]}"#
        record.changes = [try JSONDecoder().decode(ConfigHistoryFixtures.Change.self, from: Data(change.utf8))]
        func passes(_ json: String) throws -> Bool {
            let expected = try JSONDecoder().decode(AgentModeExpectations.self, from: Data(json.utf8))
            return AgentModeBehavior.score(record, against: expected).allSatisfy(\.passed)
        }
        #expect(try passes(#"{"turns":[{"turn":1,"dispatches":1,"target":"research","briefContains":[["table"]]},{"turn":2,"dispatches":0,"shorterThanTurn":1}],"configUnchanged":true,"recordedChanges":1}"#))
        #expect(try !passes(#"{"turns":[{"turn":2,"dispatches":1}]}"#))
        #expect(try !passes(#"{"turns":[{"turn":1,"briefContains":[["budget"]]}]}"#))
        #expect(try !passes(#"{"turns":[{"turn":3}]}"#))
        #expect(try !passes(#"{"recordedChanges":0}"#))
        #expect(try !passes(#"{"notesContain":[["Celsius"]]}"#))
    }
}
