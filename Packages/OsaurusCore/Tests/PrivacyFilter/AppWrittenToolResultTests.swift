//
//  AppWrittenToolResultTests.swift
//  OsaurusCoreTests
//
//  `workflow_discover`'s models list is never scanned: the classifier took model names
//  for people and held the Architect's every turn for review. Outside text it brings in still is.
//

import Foundation
import Testing

@testable import OsaurusCore

struct AppWrittenToolResultTests {

    private func transcript(action: String, result: String) -> [ChatMessage] {
        let call = ToolCall(
            id: "call_1", type: "function",
            function: ToolCallFunction(
                name: WorkflowDiscoverTool.toolName, arguments: #"{"action":"\#(action)"}"#))
        return [
            ChatMessage(role: "user", content: "Build me a video workflow", tool_calls: nil, tool_call_id: nil),
            ChatMessage(role: "assistant", content: nil, tool_calls: [call], tool_call_id: nil),
            ChatMessage(role: "tool", content: result, tool_calls: nil, tool_call_id: "call_1"),
        ]
    }

    @Test func modelsListIsNotScanned() {
        let messages = transcript(action: "models", result: "Qwen, Kling, Wan · context 32768")
        #expect(!messages.scrubbableTexts().contains { $0.contains("Qwen") })
        #expect(!messages.originSegments().contains { $0.text.contains("Qwen") })
        #expect(messages.scrubbableTexts().contains("Build me a video workflow"))
    }

    @Test func outsideTextIsStillScanned() {
        // `agents`: shared workspace agents' names, written by other people; `apps`: its hint repeats the query.
        for action in ["agents", "apps", "docs", "registry", "mcp", "templates"] {
            let messages = transcript(action: action, result: "Contact alice@example.com")
            #expect(messages.scrubbableTexts().contains("Contact alice@example.com"))
            #expect(messages.originSegments().contains { $0.text == "Contact alice@example.com" })
        }
    }

    @Test func otherToolsAreStillScanned() {
        let call = ToolCall(
            id: "c", type: "function",
            function: ToolCallFunction(name: "read_file", arguments: #"{"action":"models"}"#))
        let messages = [
            ChatMessage(role: "assistant", content: nil, tool_calls: [call], tool_call_id: nil),
            ChatMessage(role: "tool", content: "Qwen", tool_calls: nil, tool_call_id: "c"),
        ]
        #expect(messages.scrubbableTexts().contains("Qwen"))
    }

    @Test func leakScanSkipsItEvenWhenOnlyTheResultChanged() {
        let messages = transcript(action: "models", result: "Docs at alice@example.com")
        let ruleset = RegexEntityDetector.EffectiveRuleSet.build(from: PrivacyFilterConfiguration())
        #expect(PrivacyFilterPipeline.scanForLeaks(in: messages, ruleset: ruleset, dirtyIndices: [2]).isEmpty)
    }
}

struct WorkflowAgentStepPrivacyTests {
    @Test func agentStepsInARunRedactWithoutAsking() async {
        #expect(AgentSubagentRunner.privacyReviewMode == .interactive)
        await ChatExecutionContext.$currentWorkflowRunId.withValue(UUID()) {
            #expect(AgentSubagentRunner.privacyReviewMode == .autoScrub)
        }
    }

    // MARK: workflow_test

    private func testTranscript(_ result: String) -> [ChatMessage] {
        let call = ToolCall(
            id: "t", type: "function",
            function: ToolCallFunction(name: WorkflowTestTool.toolName, arguments: #"{"input":{}}"#))
        return [
            ChatMessage(role: "assistant", content: nil, tool_calls: [call], tool_call_id: nil),
            ChatMessage(role: "tool", content: result, tool_calls: nil, tool_call_id: "t"),
        ]
    }

    private let testResult =
        #"{"ok":true,"result":{"run_id":"83392A98-1585-40C5-8AE2-F079B58BD272","nodes":[{"id":"rewrite","#
        + #""model":"anthropic/claude-haiku-5-5","status":"done","input":{"note":"Call Priya Raman"},"#
        + #""output":{"email":"Write to priya@example.com"}}]}}"#

    @Test func testResultFrameIsNotScanned() {
        let texts = testTranscript(testResult).scrubbableTexts().joined()
        #expect(!texts.contains("claude-haiku"))
        #expect(!texts.contains("83392A98"))
        #expect(!texts.contains("\"done\""))
        #expect(!testTranscript(testResult).originSegments().contains { $0.text.contains("claude-haiku") })
    }

    @Test func testResultStepsAreStillScannedAsWritten() {
        let texts = testTranscript(testResult).scrubbableTexts().joined()
        #expect(texts.contains("Call Priya Raman"))
        #expect(texts.contains("Write to priya@example.com"))
    }

    @Test func testResultValueAStepGaveOutStays() {
        let result = #"{"nodes":[{"id":"fetch","output":{"step":"fetch"}}]}"#
        #expect(testTranscript(result).scrubbableTexts().joined().contains("\"fetch\""))
    }

    @Test func testResultOutsideTextOutsideStepsIsScanned() {
        let result =
            #"{"run_id":"83392A98-1585-40C5-8AE2-F079B58BD272","status":"done","nodes":[{"id":"fetch","#
            + #""fetches":["GET api.example.com/users?email=jane@acme.com"]}],"#
            + #""files":[{"filename":"John Smith.pdf","path":"/Users/jane.doe/Patients/John Smith.pdf","#
            + #""source":"output","settings":{"prompt":"Portrait of Priya Raman"}}],"#
            + #""picked_inputs":{"file":"/Users/jane.doe/Notes.txt"},"hint":"Ask Priya first"}"#
        let texts = testTranscript(result).scrubbableTexts().joined()
        for kept in [
            "jane@acme.com", "John Smith.pdf", "/Users/jane.doe/Patients", "Portrait of Priya Raman",
            "/Users/jane.doe/Notes.txt", "Ask Priya first",
        ] {
            #expect(texts.contains(kept))
        }
        #expect(!texts.contains("83392A98"))
        #expect(!texts.contains("\"output\""))
    }

    @Test func leakScanReadsAChangedTestResultFramedEvenWithoutItsCall() {
        // Only the result changed (index 1): the call it answers isn't in the scanned subset.
        let messages = testTranscript(#"{"nodes":[{"id":"ops@acme.com","output":"done"}]}"#)
        let ruleset = RegexEntityDetector.EffectiveRuleSet.build(from: PrivacyFilterConfiguration())
        #expect(PrivacyFilterPipeline.scanForLeaks(in: messages, ruleset: ruleset, dirtyIndices: [1]).isEmpty)
        // Not a test result: the same text is a leak.
        let plain = [ChatMessage(role: "tool", content: messages[1].content, tool_calls: nil, tool_call_id: "x")]
        #expect(!PrivacyFilterPipeline.scanForLeaks(in: plain, ruleset: ruleset, dirtyIndices: [0]).isEmpty)
    }

    @Test func testResultNotJSONIsScannedWhole() {
        #expect(testTranscript("Run failed for Priya").scrubbableTexts() == ["Run failed for Priya"])
    }

    @Test func testResultFoundDetailIsStillReplaced() {
        let email = "priya@example.com"
        let entity = DetectedEntity(
            category: .email, original: email, range: email.startIndex..<email.endIndex,
            placeholder: Placeholder(category: .email, index: 1))
        let scrubbed = testTranscript(testResult).applyingScrub(approved: [entity])
        #expect(scrubbed[1].content?.contains("priya@example.com") == false)
    }

    // MARK: Ids of this Desktop's own records

    @Test func unknownIdIsNotExempt() async {
        let messages = [
            ChatMessage(
                role: "user", content: "My key is 5388595A-CC0A-44C4-BFE7-72AF02521BA7", tool_calls: nil,
                tool_call_id: nil)
        ]
        #expect(await PrivacyFilterPipeline.appRecordIds(in: messages).isEmpty)
    }
}
