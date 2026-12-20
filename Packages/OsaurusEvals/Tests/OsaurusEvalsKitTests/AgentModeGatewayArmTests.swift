//
//  AgentModeGatewayArmTests.swift
//  OsaurusEvalsKitTests
//
//  How the gateway arm reads a capability use: the first `capability`
//  invoke that names a catalog entry, or a native call to a hot entry, with
//  the arguments it was given.
//

import Foundation
import OsaurusCore
import Testing

@testable import OsaurusEvalsKit

struct AgentModeGatewayArmTests {
    private let names: Set<String> = ["weather_forecast", "compress_files"]

    private func call(_ name: String, _ arguments: String = "{}") -> AgentModeArmRow.Call {
        .init(name: name, arguments: arguments)
    }

    @Test
    func describeAndUnknownInvokesAreNotUse() {
        let calls = [
            call("capability", #"{"action":"discover"}"#),
            call("capability", #"{"action":"describe","name":"weather_forecast"}"#),
            call("capability", #"{"action":"invoke","name":"weather_lookup"}"#),
            call("capability", #"{"action":"invoke","name":"weather_forecast","arguments":{"location":"Oslo"}}"#),
            call("capability", #"{"action":"invoke","name":"compress_files"}"#),
        ]
        #expect(AgentModeArms.chosen(calls, arm: .gateway, catalogNames: names) == "weather_forecast")
        #expect(AgentModeArms.chosen(Array(calls.prefix(3)), arm: .gateway, catalogNames: names) == nil)
    }

    @Test
    func aHotEntryCalledNativelyCountsAsUse() {
        let calls = [call("web_search"), call("compress_files", #"{"paths":["a"]}"#)]
        #expect(AgentModeArms.chosen(calls, arm: .gateway, catalogNames: names) == "compress_files")
    }

    @Test
    func invokeArgumentsAreReadInEveryShape() {
        let object = AgentModeArms.gatewayUse(
            call("capability", #"{"action":"invoke","name":"weather_forecast","arguments":{"day":"mon","location":"Oslo"}}"#),
            catalogNames: names)
        #expect(object?.arguments == #"{"day":"mon","location":"Oslo"}"#)
        let string = AgentModeArms.gatewayUse(
            call("capability", #"{"action":"invoke","name":"weather_forecast","arguments":"{\"location\":\"Oslo\"}"}"#),
            catalogNames: names)
        #expect(string?.arguments == #"{"location":"Oslo"}"#)
        let absent = AgentModeArms.gatewayUse(
            call("capability", #"{"action":"invoke","name":"weather_forecast"}"#), catalogNames: names)
        #expect(absent?.arguments == "{}")
    }

    @Test
    func gatewayClassifiesLikeNativeAll() {
        for (chosen, expect) in [(nil, "none"), (nil, "weather_forecast"), ("weather_forecast", "none"),
            ("weather_forecast", "weather_forecast"), ("compress_files", "weather_forecast")] as [(String?, String)]
        {
            #expect(
                AgentModeArms.classify(chosen: chosen, expect: expect, arm: .gateway, catalogNames: names)
                    == AgentModeArms.classify(chosen: chosen, expect: expect, arm: .nativeAll, catalogNames: names))
        }
    }
}
