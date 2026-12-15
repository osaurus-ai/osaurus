import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct ChatSessionExporterDiagnosticsTests {
    private static let callId = "call_handoff_1"

    private static func session() -> ChatSessionData {
        let assistant = ChatTurnData(
            role: .assistant,
            content: "",
            toolCalls: [
                ToolCall(
                    id: callId,
                    type: "function",
                    function: ToolCallFunction(name: "architect_handoff", arguments: #"{"brief":"track prices"}"#)
                )
            ],
            thinkingDuration: 4.2,
            thinking: "I'll route to architect_handoff.\n```json\n{\"unclosed\": true\n\n# Not a heading",
            timeToFirstToken: 0.8,
            modelLoadSeconds: 3.1,
            terminalStopReason: "tool_calls",
            inputTokenCount: 1200,
            cachedInputTokenCount: 1000,
            modelContextExcluded: true
        )
        return ChatSessionData(
            title: "Price Tracker Setup",
            turns: [
                ChatTurnData(role: .user, content: "Track prices for me."),
                assistant,
                ChatTurnData(role: .tool, content: #"{"ok":true}"#, toolCallId: callId),
                ChatTurnData(role: .assistant, content: "Set up and ready.", terminalStopReason: "stop"),
            ]
        )
    }

    @Test func defaultOptionsLeaveThinkingAndDiagnosticsOut() {
        let md = ChatSessionExporter.markdown(for: Self.session())
        #expect(!md.contains("architect_handoff."))
        #expect(!md.contains("**Thinking"))
        #expect(!md.contains("_Diagnostics:_"))
        #expect(!md.contains(Self.callId))
        #expect(!md.contains("Result for"))
    }

    @Test func thinkingIsQuotedAboveTheTurn() throws {
        let md = ChatSessionExporter.markdown(
            for: Self.session(),
            options: ChatExportOptions(includeThinking: true)
        )
        #expect(md.contains("**Thinking (4.2s)**"))
        #expect(md.contains("> I'll route to architect_handoff."))
        // Every reasoning line stays inside the quote, so an unclosed fence
        // or a heading cannot change the rest of the document.
        #expect(md.contains("> ```json"))
        #expect(md.contains("> # Not a heading"))
        #expect(!md.contains("\n```json"))
        #expect(!md.contains("\n# Not a heading"))
        let thinkingIndex = try #require(md.range(of: "**Thinking (4.2s)**")).lowerBound
        let callIndex = try #require(md.range(of: "**Tool calls**")).lowerBound
        #expect(thinkingIndex < callIndex)
        #expect(!md.contains("_Diagnostics:_"))
    }

    @Test func diagnosticsPairToolResultsWithCalls() {
        let md = ChatSessionExporter.markdown(
            for: Self.session(),
            options: ChatExportOptions(includeDiagnostics: true)
        )
        #expect(md.contains("— id `\(Self.callId)`"))
        #expect(md.contains("Result for `\(Self.callId)`"))
        #expect(md.contains("stop reason: tool_calls"))
        #expect(md.contains("stop reason: stop"))
        #expect(md.contains("thinking: 4.2s"))
        #expect(md.contains("first token: 0.8s"))
        #expect(md.contains("model load: 3.1s"))
        #expect(md.contains("input: 1200 tok"))
        #expect(md.contains("cached input: 1000 tok"))
        #expect(md.contains("excluded from model context"))
        #expect(!md.contains("> I'll route"))
    }

    @Test func pdfBodyCarriesTheSameContent() {
        let text = ChatSessionExporter.attributedMarkdown(
            for: Self.session(),
            options: ChatExportOptions(includeThinking: true, includeDiagnostics: true)
        ).string
        #expect(text.contains("Thinking (4.2s)"))
        #expect(text.contains("I'll route to architect_handoff."))
        #expect(text.contains("id=\(Self.callId)"))
        #expect(text.contains("Result for \(Self.callId)"))
        #expect(text.contains("Diagnostics: stop reason: tool_calls"))

        let plain = ChatSessionExporter.attributedMarkdown(for: Self.session(), options: ChatExportOptions()).string
        #expect(!plain.contains("I'll route"))
        #expect(!plain.contains("Diagnostics:"))
    }

    @Test func legacySavedChoiceKeepsTimingFlags() throws {
        let legacy = #"{"includeTimestamps":true,"includeDeltas":false,"includeTokenUsage":true}"#
        let decoded = try JSONDecoder().decode(ChatExportOptions.self, from: Data(legacy.utf8))
        #expect(
            decoded
                == ChatExportOptions(includeTimestamps: true, includeDeltas: false, includeTokenUsage: true)
        )
        let roundTrip = try JSONDecoder().decode(
            ChatExportOptions.self,
            from: JSONEncoder().encode(ChatExportOptions(includeThinking: true, includeDiagnostics: true))
        )
        #expect(roundTrip.includeThinking)
        #expect(roundTrip.includeDiagnostics)
        #expect(!roundTrip.hasAnyTimingFlag)
    }

    @Test func hasAnyThinkingIgnoresWhitespace() {
        #expect(Self.session().hasAnyThinking)
        let blank = ChatSessionData(
            title: "No reasoning",
            turns: [ChatTurnData(role: .assistant, content: "Hi", thinking: "  \n")]
        )
        #expect(!blank.hasAnyThinking)
    }
}
