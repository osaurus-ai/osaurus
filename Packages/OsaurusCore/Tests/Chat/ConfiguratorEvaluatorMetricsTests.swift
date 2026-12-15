//
//  ConfiguratorEvaluatorMetricsTests.swift
//  OsaurusCoreTests
//
//  The Configurator eval lane's process lines: failures read from the full
//  result, lookups before the first change, the context split, billed
//  tokens, and replies that break the persona's rules.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct ConfiguratorEvaluatorMetricsTests {
    private func call(_ name: String, _ arguments: String, ok: Bool) -> HandoffToolCall {
        HandoffToolCall(
            name: name, argumentsJSON: arguments,
            result: ok
                ? ToolEnvelope.success(tool: name, result: ["status": "applied"])
                : ToolEnvelope.failure(kind: .invalidArgs, message: "Document is invalid", field: "yaml", tool: name))
    }

    @Test
    func countsCallsFailuresAndLookupsBeforeTheFirstChange() {
        let calls = [
            call("osaurus_help", #"{"action":"find","query":"memory"}"#, ok: true),
            call("osaurus_config", #"{"action":"apply","yaml":"memory: ["}"#, ok: false),
            call("osaurus_config", #"{"action":"apply","yaml":"memory:\n  enabled: false"}"#, ok: true),
        ]
        let lines = ConfiguratorEvaluator.processMetrics(
            calls: calls, finalText: "Memory is off now.", steps: 4,
            usage: [
                "completion_tokens": 300, "billed_input_tokens": 9000, "cached_input_tokens": 4000,
                "step_completion_tokens": [120, 90, 60, 30], "tokens_per_second": 31.5,
            ],
            context: .init(persona: 1200, tools: 2400, seed: 600))
        #expect(lines.contains("INFO tool calls 3: osaurus_config×2, osaurus_help×1"))
        #expect(lines.contains("INFO tools in order: osaurus_help.find → osaurus_config.apply → osaurus_config.apply"))
        #expect(lines.contains("INFO failed calls 1: osaurus_config.apply[invalid_args]"))
        #expect(lines.contains("INFO lookups before the first change: 1; changes accepted 1/2"))
        #expect(lines.contains("INFO steps 4/\(ConfiguratorHandoffTool.maxSteps)"))
        #expect(lines.contains("INFO context: persona 1200 tok, tools 2400 tok, seed 600 tok"))
        #expect(lines.contains("INFO billed tokens: input 9000, cached 4000, output 300"))
        #expect(lines.contains("INFO first step: 120 output tokens; per step [120, 90, 60, 30]"))
        #expect(lines.contains("INFO decode 31.5 tok/s"))
        #expect(lines.contains("INFO reply: 4 words"))
    }

    @Test
    func anAnswerWithNoChangeHasNoLookupLine() {
        let lines = ConfiguratorEvaluator.processMetrics(
            calls: [call("osaurus_inspect", #"{"action":"status"}"#, ok: true)],
            finalText: "Two providers are connected.", steps: 2, usage: nil, context: nil)
        #expect(!lines.contains { $0.hasPrefix("INFO lookups before the first change") })
        #expect(!lines.contains { $0.hasPrefix("INFO failed calls") })
    }

    @Test
    func flagsRepliesThatBreakThePersonasRules() {
        #expect(ConfiguratorEvaluator.replyIssue("Done. Memory is off.") == nil)
        #expect(ConfiguratorEvaluator.replyIssue("I used osaurus_config to turn it off.")?.contains("names osaurus_config") == true)
        #expect(
            ConfiguratorEvaluator.replyIssue(#"Calling {"action": "apply"} now."#)?
                .contains("types a tool call") == true)
        #expect(ConfiguratorEvaluator.replyIssue("Here:\n```yaml\nmemory:\n  enabled: false\n```")?.contains("YAML") == true)
        let long = Array(repeating: "word", count: ConfiguratorEvaluator.replyWordLimit + 1).joined(separator: " ")
        #expect(ConfiguratorEvaluator.replyIssue(long) == "\(ConfiguratorEvaluator.replyWordLimit + 1) words")
    }
}
