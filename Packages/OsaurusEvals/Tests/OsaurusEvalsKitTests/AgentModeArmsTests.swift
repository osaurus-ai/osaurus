//
//  AgentModeArmsTests.swift
//  OsaurusEvalsKitTests
//
//  How each arm's first capability use is read and classified, and how a
//  native call's arguments are checked against the entry's schema.
//

import Foundation
import OsaurusCore
import Testing

@testable import OsaurusEvalsKit

struct AgentModeArmsTests {
    private let names: Set<String> = ["weather_forecast", "compress_files", "daily_digest"]

    private func call(_ name: String, _ arguments: String = "{}") -> AgentModeArmRow.Call {
        .init(name: name, arguments: arguments)
    }

    @Test
    func nativeAllReadsTheFirstCatalogCall() {
        let calls = [call("web_search"), call("compress_files"), call("weather_forecast")]
        #expect(AgentModeArms.chosen(calls, arm: .nativeAll, catalogNames: names) == "compress_files")
        #expect(AgentModeArms.chosen([call("web_search")], arm: .nativeAll, catalogNames: names) == nil)
    }

    @Test
    func routerReadsTheRouteTarget() {
        let workflow = call("run_workflow", #"{"workflow":" daily_digest ","input":{}}"#)
        #expect(AgentModeArms.chosen([call("status"), workflow], arm: .router, catalogNames: names) == "daily_digest")
        #expect(
            AgentModeArms.chosen([call("configurator_handoff")], arm: .router, catalogNames: names)
                == "configurator_handoff")
        #expect(AgentModeArms.chosen([call("run_workflow", "{}")], arm: .router, catalogNames: names) == "run_workflow")
        #expect(AgentModeArms.chosen([call("status")], arm: .router, catalogNames: names) == nil)
    }

    @Test
    func classificationCoversEveryOutcome() {
        func classify(_ chosen: String?, _ expect: String, _ arm: AgentModeArm) -> AgentModeOutcome {
            AgentModeArms.classify(chosen: chosen, expect: expect, arm: arm, catalogNames: names)
        }
        #expect(classify(nil, "none", .nativeAll) == .correctNone)
        #expect(classify(nil, "weather_forecast", .nativeAll) == .missedUse)
        #expect(classify("weather_forecast", "none", .nativeAll) == .unneededUse)
        #expect(classify("weather_forecast", "weather_forecast", .nativeAll) == .correct)
        #expect(classify("compress_files", "weather_forecast", .nativeAll) == .wrongCapability)
        #expect(classify("Daily_Digest", "daily_digest", .router) == .correct)
        #expect(classify("compress_files", "daily_digest", .router) == .wrongCapability)
        #expect(classify("Code", "daily_digest", .router) == .usedUnidentified)
        #expect(classify("configurator_handoff", "none", .router) == .unneededUse)
    }

    @Test
    func everyRouteToolIsStubbedInBothArms() {
        #expect(AgentModeArms.routeToolNames.isSubset(of: AgentModeArms.stubbedToolNames))
        #expect(AgentModeArms.stubbedToolNames.contains("run_workflow"))
    }

    @Test
    func heldOutAggregateCarriesNoCaseContent() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("arm-heldout-synthetic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let secretId = "synthetic.heldout-case-7f3a"
        let secretText = "Pack the quarterly invoices into one archive"
        let caseJSON = """
            {"id":"\(secretId)","tags":["paraphrase"],"fixtures":{"catalog":"small",
            "conversation":[{"role":"user","content":"\(secretText)"}]},"expect":{"capability":"compress_files"}}
            """
        try Data(caseJSON.utf8).write(to: dir.appendingPathComponent("case.json"))
        let loaded = try SignalReplay.loadCases(dir, filter: nil)
        #expect(loaded.map(\.id) == [secretId])

        func row(_ run: Int, _ outcome: AgentModeOutcome, chosen: String?) -> AgentModeArmRow {
            AgentModeArmRow(
                caseId: secretId, tags: loaded[0].tags, expectCapability: loaded[0].expect.capability,
                catalog: "small", catalogSize: 10, arm: .nativeAll, run: run, modelId: "m",
                toolCalls: chosen.map { [call($0, #"{"paths":"\#(secretText)"}"#)] } ?? [], chosen: chosen,
                outcome: outcome, argumentErrors: outcome == .correct ? [] : nil,
                calibration: .missing(reason: "x"), iterations: 1, hitIterationCap: false, finalText: secretText,
                error: nil, turns: [])
        }
        let aggregate = AgentModeAggregate(
            rows: [row(1, .correct, chosen: "compress_files"), row(2, .missedUse, chosen: nil)], modelId: "m")
        let group = try #require(aggregate.groups.first)
        #expect(group.runs == 2)
        #expect(group.overall.missedUse == .init(numerator: 1, denominator: 2))
        #expect(group.overall.argumentError == .init(numerator: 0, denominator: 1))
        #expect(group.byTagKind["paraphrase"]?.rows == 2)
        let json = String(decoding: try JSONEncoder().encode(aggregate), as: UTF8.self)
        #expect(!json.contains(secretId))
        #expect(!json.contains(secretText))
        #expect(!json.contains("compress_files"))
    }

    @Test
    func argumentsAreCheckedAgainstTheSchema() {
        let schema: JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "location": .object(["type": .string("string")]),
                "days": .object(["type": .string("integer")]),
            ]),
            "required": .array([.string("location")]),
        ])
        #expect(AgentModeArms.argumentErrors(#"{"location":"Lyon","days":3}"#, schema: schema).isEmpty)
        #expect(AgentModeArms.argumentErrors(#"{"days":3}"#, schema: schema) == ["missing required `location`"])
        #expect(AgentModeArms.argumentErrors(#"{"location":"  "}"#, schema: schema) == ["empty required `location`"])
        #expect(
            AgentModeArms.argumentErrors(#"{"location":"Lyon","days":2.5,"unit":"c"}"#, schema: schema)
                == ["`days` is not integer", "undeclared `unit`"])
        #expect(AgentModeArms.argumentErrors("not json", schema: schema) == ["arguments are not a JSON object"])
    }
}
