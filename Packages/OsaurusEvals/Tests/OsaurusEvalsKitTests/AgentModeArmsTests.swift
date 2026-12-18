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
