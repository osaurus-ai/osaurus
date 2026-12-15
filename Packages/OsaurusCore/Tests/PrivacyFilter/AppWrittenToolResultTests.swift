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

    // MARK: Reused tool-call ids

    private func call(_ id: String, _ name: String, _ arguments: String) -> ToolCall {
        ToolCall(id: id, type: "function", function: ToolCallFunction(name: name, arguments: arguments))
    }

    private func assistant(_ calls: [ToolCall]) -> ChatMessage {
        ChatMessage(role: "assistant", content: nil, tool_calls: calls, tool_call_id: nil)
    }

    private func result(_ id: String, _ content: String) -> ChatMessage {
        ChatMessage(role: "tool", content: content, tool_calls: nil, tool_call_id: id)
    }

    @Test func aLaterResultReusingAModelsCallsIdIsScanned() {
        let messages = [
            assistant([call("call_1", WorkflowDiscoverTool.toolName, #"{"action":"models"}"#)]),
            result("call_1", "Qwen, Kling, Wan"),
            assistant([call("call_1", "read_file", #"{"path":"contacts.txt"}"#)]),
            result("call_1", "Write to alice@example.com"),
        ]
        let texts = messages.scrubbableTexts()
        #expect(!texts.contains { $0.contains("Qwen") })
        #expect(texts.contains("Write to alice@example.com"))
        #expect(messages.originSegments().contains { $0.text == "Write to alice@example.com" })
        let ruleset = RegexEntityDetector.EffectiveRuleSet.build(from: PrivacyFilterConfiguration())
        #expect(!PrivacyFilterPipeline.scanForLeaks(in: messages, ruleset: ruleset, dirtyIndices: [3]).isEmpty)
    }

    @Test func aSecondResultForTheSameCallIsScannedAndSoIsTheFirst() {
        let messages = [
            assistant([call("call_1", WorkflowDiscoverTool.toolName, #"{"action":"models"}"#)]),
            result("call_1", "Qwen"),
            result("call_1", "Write to alice@example.com"),
        ]
        let texts = messages.scrubbableTexts()
        #expect(texts.contains("Qwen"))
        #expect(texts.contains("Write to alice@example.com"))
    }

    @Test func anIdTwiceInOneMessageIsNotExempt() {
        let messages = [
            assistant([
                call("call_1", WorkflowDiscoverTool.toolName, #"{"action":"models"}"#),
                call("call_1", "read_file", #"{"path":"contacts.txt"}"#),
            ]),
            result("call_1", "Write to alice@example.com"),
        ]
        #expect(messages.scrubbableTexts().contains("Write to alice@example.com"))
    }

    @Test func aResultReusingATestCallsIdIsReadRaw() {
        let raw = #"{"run_id":"83392A98-1585-40C5-8AE2-F079B58BD272","nodes":[{"id":"fetch","status":"done"}]}"#
        let messages = [
            assistant([call("t", WorkflowTestTool.toolName, #"{"input":{}}"#)]),
            result("t", raw),
            assistant([call("t", "read_file", #"{"path":"run.json"}"#)]),
            result("t", raw),
        ]
        let texts = messages.scrubbableTexts()
        #expect(!texts[0].contains("83392A98"))
        #expect(texts.contains(raw))
    }

    @Test func eachCallsOwnResultIsStillPaired() {
        let messages = [
            assistant([
                call("call_1", WorkflowDiscoverTool.toolName, #"{"action":"models"}"#),
                call("call_2", "read_file", #"{"path":"contacts.txt"}"#),
            ]),
            result("call_2", "Write to alice@example.com"),
            result("call_1", "Qwen"),
        ]
        let texts = messages.scrubbableTexts()
        #expect(texts.contains("Write to alice@example.com"))
        #expect(!texts.contains("Qwen"))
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
        // Only the result changed (index 1): the call it answers isn't in the scanned subset. A step slug in the
        // frame's `nodes[].id` that the card pattern matches is the frame's own and blanked.
        let messages = testTranscript(#"{"nodes":[{"id":"4111111111111111","status":"done"}]}"#)
        let ruleset = RegexEntityDetector.EffectiveRuleSet.build(from: PrivacyFilterConfiguration())
        #expect(PrivacyFilterPipeline.scanForLeaks(in: messages, ruleset: ruleset, dirtyIndices: [1]).isEmpty)
        // Not a test result: the same text is a leak.
        let plain = [ChatMessage(role: "tool", content: messages[1].content, tool_calls: nil, tool_call_id: "x")]
        #expect(!PrivacyFilterPipeline.scanForLeaks(in: plain, ruleset: ruleset, dirtyIndices: [0]).isEmpty)
    }

    @Test func aFrameKeysValueThatIsntTheFramesShapeIsScanned() {
        // `nodes[].id` is a step slug; an address there is not something Osaurus wrote, so it's scanned.
        let messages = testTranscript(#"{"nodes":[{"id":"ops@acme.com","status":"done"}]}"#)
        #expect(messages.scrubbableTexts().joined().contains("ops@acme.com"))
        let ruleset = RegexEntityDetector.EffectiveRuleSet.build(from: PrivacyFilterConfiguration())
        #expect(!PrivacyFilterPipeline.scanForLeaks(in: messages, ruleset: ruleset, dirtyIndices: [1]).isEmpty)
    }

    @Test func frameKeysNestedInStepOutputsAreScanned() {
        // Step outputs are embedded as JSON: a fetched record's own `id`, `source`, `status`… are outside text.
        let record =
            #"{"id":"jane@acme.com","source":"John Smith 212-555-0147","status":"jane@acme.com","#
            + #""model":"jane@acme.com","field":"jane@acme.com","example":"jane@acme.com","node":"jane@acme.com","#
            + #""media":"jane@acme.com","run_id":"jane@acme.com"}"#
        for key in ["output", "input", "logs", "fetches", "tool_calls", "error", "failure"] {
            let result =
                #"{"ok":true,"result":{"run_id":"83392A98-1585-40C5-8AE2-F079B58BD272","status":"completed","#
                + #""nodes":[{"id":"fetch","status":"done","model":"anthropic/claude-haiku-5-5","#
                + #""\#(key)":\#(record)}]}}"#
            let messages = testTranscript(result)
            let texts = messages.scrubbableTexts().joined()
            #expect(texts.contains("jane@acme.com"), "\(key)")
            #expect(texts.contains("John Smith 212-555-0147"), "\(key)")
            #expect(!texts.contains("claude-haiku"), "\(key)")
            let ruleset = RegexEntityDetector.EffectiveRuleSet.build(from: PrivacyFilterConfiguration())
            let leaks = PrivacyFilterPipeline.scanForLeaks(in: messages, ruleset: ruleset, dirtyIndices: [1])
            #expect(leaks[.email] != nil, "\(key)")
        }
    }

    @Test func frameKeysInARunsOutputAndFileSettingsAreScanned() {
        let result =
            #"{"ok":true,"result":{"run_id":"83392A98-1585-40C5-8AE2-F079B58BD272","#
            + #""output":{"id":"jane@acme.com","status":"ops@acme.com"},"#
            + #""error":{"node":"fetch","reason":"bad","source":"ops@acme.com"},"#
            + #""files":[{"filename":"a.png","source":"generated","media":"image","#
            + #""settings":{"model":"priya@example.com","source":"output"}}]}}"#
        let texts = testTranscript(result).scrubbableTexts().joined()
        for kept in ["jane@acme.com", "ops@acme.com", "priya@example.com"] {
            #expect(texts.contains(kept))
        }
        #expect(!texts.contains("83392A98"))
        #expect(!texts.contains("\"generated\""))
    }

    @Test func aFrameValueAlsoInAnOutputIsScanned() {
        // The step's id is `fetch`, and its output names `fetch` too: the output's is kept.
        let result = #"{"nodes":[{"id":"fetch","status":"done","output":{"id":"fetch"}}]}"#
        #expect(testTranscript(result).scrubbableTexts().joined().contains("\"fetch\""))
    }

    @Test func aFrameValueAlsoAnOutputsKeyIsScanned() {
        // `jdoe` is the step's id and a key in its output: both stay, as the key is outside text.
        let result = #"{"nodes":[{"id":"jdoe","status":"done","output":{"jdoe":"x"}}]}"#
        let texts = testTranscript(result).scrubbableTexts().joined()
        #expect(texts.components(separatedBy: "\"jdoe\"").count - 1 == 2)
    }

    @Test func aFrameValueEndingAnEscapedQuoteInAnOutputIsScanned() {
        // The output `say "fetch` is written `"say \"fetch"`, which holds `"fetch"`: nothing of it is blanked.
        let result = #"{"nodes":[{"id":"fetch","status":"done","output":"say \"fetch"}]}"#
        let texts = testTranscript(result).scrubbableTexts().joined()
        #expect(texts.contains(#"say \"fetch""#))
    }

    @Test func aModelIdWithEscapedSlashesIsBlanked() {
        let result = #"{"nodes":[{"id":"draft","status":"done","model":"anthropic\/claude-haiku-5-5"}]}"#
        #expect(!testTranscript(result).scrubbableTexts().joined().contains("claude-haiku"))
    }

    @Test func examplesModeFailuresAreFramedAsRuns() {
        let result =
            #"{"ok":true,"result":{"status":"failed","examples":[{"example":"Priya's order","#
            + #""run_id":"83392A98-1585-40C5-8AE2-F079B58BD272","status":"failed","error":"No ops@acme.com"}],"#
            + #""failures":[{"run_id":"83392A98-1585-40C5-8AE2-F079B58BD272","example":"Priya's order","#
            + #""nodes":[{"id":"fetch","model":"anthropic/claude-haiku-5-5","output":{"id":"jane@acme.com"}}]}]}}"#
        let texts = testTranscript(result).scrubbableTexts().joined()
        #expect(!texts.contains("83392A98"))
        #expect(!texts.contains("claude-haiku"))
        for kept in ["Priya's order", "ops@acme.com", "jane@acme.com"] {
            #expect(texts.contains(kept))
        }
    }

    // MARK: This chat's draft step ids

    @Test func stepIdsAreBlankedInToolArgumentsAndResultsOnly() {
        let messages = [
            ChatMessage(role: "user", content: "Ask priya about it", tool_calls: nil, tool_call_id: nil),
            ChatMessage(
                role: "assistant",
                content: "I'll rename priya.",
                tool_calls: [
                    ToolCall(
                        id: "d",
                        type: "function",
                        function: ToolCallFunction(
                            name: WorkflowDraftTool.toolName,
                            arguments: #"{"node":"priya","note":"for priya_2"}"#
                        )
                    )
                ],
                tool_call_id: nil
            ),
            ChatMessage(role: "tool", content: "Step priya updated", tool_calls: nil, tool_call_id: "d"),
        ]
        let texts = messages.scrubbableTexts(stepIds: ["priya"])
        #expect(texts.contains("Ask priya about it"))
        #expect(texts.contains("I'll rename priya."))
        #expect(texts.contains("     "))
        #expect(texts.contains("for priya_2"))
        #expect(texts.contains("Step       updated"))
        #expect(!messages.originSegments(stepIds: ["priya"]).contains { $0.text == "Step priya updated" })
    }

    @Test func stepIdsAreBlankedAsWholeWordsAsWritten() {
        let blanked = ChatMessage.blankingStepIds("fetch prefetch fetch_all Fetch \"fetch\"", ["fetch"])
        #expect(blanked == "      prefetch fetch_all Fetch \"     \"")
    }

    @Test(arguments: [
        "jane@acme.com", "bob@jane.acme.com", #""jane"@acme.com"#, #""jane smith"@acme.com"#, #""jane."@acme.com"#, "`jane`@acme.com", "o'brien@acme.com", "jane+tag@x.io", "jane%40acme.com", "{jane}@x.com",
        "mail.jane", "acme.com/fetch", "fetch.example.com", "bob@café.jane", "janeé@acme.com",
        #"{"path":"\/Users\/jane\/Documents\/tax.pdf"}"#, #""https:\/\/acme.com\/fetch""#, #"C:\Users\jane\notes.txt"#,
        "?q=jane&x=1", "/#jane", "/~jane", "http://jane/", "smb://jane", "mailto:jane", "~/jane",
        "(555) 123-4567", "+1 555 123 4567",
    ])
    func stepIdsInAddressesDomainsPathsAndNumbersAreLeftToDetection(text: String) {
        #expect(ChatMessage.blankingStepIds(text, ["jane", "fetch", "brien", "555"]) == text)
    }

    @Test func stepIdsStandingAloneOrInAReferenceAreBlanked() {
        let ids: Set<String> = ["jane", "fetch"]
        #expect(
            ChatMessage.blankingStepIds("jane. (fetch), [fetch]; fetch: done!", ids)
                == "    . (     ), [     ];      : done!")
        #expect(ChatMessage.blankingStepIds(#"["fetch","jane"]"#, ids) == #"["     ","    "]"#)
        #expect(ChatMessage.blankingStepIds("edge from unknown node `fetch`.", ids) == "edge from unknown node `     `.")
        #expect(
            ChatMessage.blankingStepIds(#"{"a":"{{nodes.fetch.output.y}}","b":"{{ nodes.fetch }}"}"#, ids)
                == #"{"a":"{{nodes.     .output.y}}","b":"{{ nodes.      }}"}"#)
    }

    @MainActor
    @Test func stepIdsComeFromThisChatsDraftOnly() async {
        let mine = "architect-\(UUID().uuidString)"
        let other = "architect-\(UUID().uuidString)"
        let store = WorkflowDraftStore.shared
        let myDraft = store.create(sessionID: mine)
        let otherDraft = store.create(sessionID: other)
        defer {
            store.delete(myDraft.id)
            store.delete(otherDraft.id)
        }
        store.applyUserEdit(myDraft.id) { $0.definition.nodes = [WF.code("fetch")] }
        store.applyUserEdit(otherDraft.id) { $0.definition.nodes = [WF.code("priya")] }
        #expect(await PrivacyFilterPipeline.draftStepIds(sessionIds: [nil, mine]) == ["fetch"])
        #expect(await PrivacyFilterPipeline.draftStepIds(sessionIds: ["architect-none"]).isEmpty)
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
