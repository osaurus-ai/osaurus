//
//  EvaluatorToolStubsTests.swift
//  OsaurusCoreTests
//
//  A tool named in `EvaluatorToolStubs` gets a `done` result without ever
//  reaching the registry; every other name still executes.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized, .timeLimit(.minutes(1)))
@MainActor
struct EvaluatorToolStubsTests {
    private static let missing = "evaluator_stub_probe_unregistered"

    @Test
    func stubbedNameReturnsDoneWithoutExecuting() async {
        let stubbed = await EvaluatorToolStubs.$names.withValue([Self.missing]) {
            await CapabilityClaimsEvaluator.executeTool(name: Self.missing, argumentsJSON: "{}", timeout: 5)
        }
        let executed = await CapabilityClaimsEvaluator.executeTool(
            name: Self.missing, argumentsJSON: "{}", timeout: 5)
        let done = ToolEnvelope.success(tool: Self.missing, text: "done")
        #expect(stubbed == done)
        #expect(executed != done)
    }

    @Test
    func otherNamesStillExecute() async {
        let executed = await EvaluatorToolStubs.$names.withValue(["run_workflow"]) {
            await CapabilityClaimsEvaluator.executeTool(name: Self.missing, argumentsJSON: "{}", timeout: 5)
        }
        #expect(executed != ToolEnvelope.success(tool: Self.missing, text: "done"))
    }
}
