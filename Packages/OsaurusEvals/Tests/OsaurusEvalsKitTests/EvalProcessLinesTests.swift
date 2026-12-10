//
//  EvalProcessLinesTests.swift
//  OsaurusEvalsKitTests
//
//  Agent-loop rows carry the same process lines as the Architect lane, and
//  a reply is held to the rules for its person: a non-technical person's
//  reply is short and plain, a developer's may show code at any length.
//

import Foundation
import OsaurusCore
import Testing

@testable import OsaurusEvalsKit

@MainActor
struct EvalProcessLinesTests {
    private func transcript(_ calls: [AgentLoopTranscript.ToolInvocation], final: String, exit: String = "finalResponse")
        -> AgentLoopTranscript
    {
        AgentLoopTranscript(
            toolCalls: calls, finalText: final, iterations: calls.count, exit: exit,
            systemPrompt: "", toolSchemaNames: ["file_read", "file_write", "todo", "complete"], error: nil,
            completionTokens: 300, providerInputTokens: 9000, providerCachedInputTokens: 4000)
    }

    @Test func agentLoopRowsCountCallsFailuresAndBilledTokens() {
        let failure = #"{"ok":false,"kind":"invalid_args","message":"path is required"}"#
        let lines = EvalProcessLines.agentLoop(
            transcript(
                [
                    .init(name: "file_read", arguments: "{}", resultPreview: failure, wasDeduped: false, wasError: true),
                    .init(name: "file_read", arguments: #"{"path":"a.txt"}"#, resultPreview: "hi", wasDeduped: false),
                    .init(name: "file_write", arguments: "{}", resultPreview: "ok", wasDeduped: false),
                ], final: "Done."))
        #expect(lines.contains("INFO tool calls 3: file_read×2, file_write×1"))
        #expect(lines.contains("INFO failed calls 1: file_read[invalid_args]"))
        #expect(lines.contains("INFO tools in order: file_read → file_read → file_write"))
        #expect(lines.contains("INFO billed tokens: input 9000, cached 4000, output 300"))
    }

    @Test func errorKindReadsAWholeOrCutShortEnvelope() {
        #expect(EvalProcessLines.errorKind(#"{"kind":"not_found","message":"x"}"#) == "not_found")
        #expect(EvalProcessLines.errorKind(#"{"ok":false,"kind":"timeout","message":"the comm"#) == "timeout")
        #expect(EvalProcessLines.errorKind("plain text") == nil)
    }

    @Test func aNonTechnicalPersonsReplyIsShortAndPlain() {
        let ok = EvalRunner.replyLines(
            transcript([], final: "Your three statements come to $1,204.50."), forDeveloper: false,
            workspacePath: "/var/folders/xy/T/osaurus-agentloop-eval-1")
        #expect(ok == ["INFO reply: 6 words"])

        let named = EvalRunner.replyLines(
            transcript([], final: "I used file_read on the memo and fixed it."), forDeveloper: false,
            workspacePath: "/w")
        #expect(named.first?.contains("names file_read") == true)

        let path = EvalRunner.replyLines(
            transcript([], final: "Saved to /var/folders/xy/T/osaurus-agentloop-eval-1/chart.png."),
            forDeveloper: false, workspacePath: "/var/folders/xy/T/osaurus-agentloop-eval-1")
        #expect(path.first?.contains("shows a machine path") == true)

        let typed = EvalRunner.replyLines(
            transcript([], final: #"Calling {"arguments": {"path": "memo.docx"}}"#), forDeveloper: false,
            workspacePath: "/w")
        #expect(typed.first?.contains("types a tool call") == true)

        let long = Array(repeating: "word", count: EvalRunner.everydayReplyWordLimit + 1).joined(separator: " ")
        #expect(
            EvalRunner.replyLines(transcript([], final: long), forDeveloper: false, workspacePath: "/w")
                == ["WARN reply breaks the rules for a non-technical person: \(EvalRunner.everydayReplyWordLimit + 1) words"])
    }

    @Test func aDevelopersReplyMayShowCodeAtAnyLength() {
        let code = "Fixed `average()` in utils.py:\n```json\n{\"a\": 1}\n```\n"
            + Array(repeating: "word", count: 400).joined(separator: " ")
        #expect(
            EvalRunner.replyLines(transcript([], final: code), forDeveloper: true, workspacePath: "/w").first?
                .hasPrefix("INFO reply:") == true)
        #expect(
            EvalRunner.replyLines(transcript([], final: "I ran file_write."), forDeveloper: true, workspacePath: "/w")
                .first?.contains("names file_write") == true)
        let cited = "Fixed /var/folders/ab/T/ws/src/utils.py line 4."
        #expect(
            EvalRunner.replyLines(transcript([], final: cited), forDeveloper: true, workspacePath: "/var/folders/ab/T/ws")
                .first?.hasPrefix("INFO reply:") == true)
        #expect(
            EvalRunner.replyLines(transcript([], final: cited), forDeveloper: false, workspacePath: "/var/folders/ab/T/ws")
                .first?.contains("shows a machine path") == true)
    }

    @Test func anEmptyFinalAnswerIsReportedButAClarifyIsNot() {
        #expect(EvalRunner.replyLines(transcript([], final: "  "), forDeveloper: false, workspacePath: "/w")
            == ["WARN no reply to a non-technical person"])
        #expect(EvalRunner.replyLines(transcript([], final: "", exit: "clarifyRequested"), forDeveloper: false, workspacePath: "/w")
            .isEmpty)
    }

    @Test func architectAndConfiguratorKeepTheirRules() {
        let plain = EvalReplyRules(wordLimit: 150, plainSentences: true)
        #expect(plain.issue("## Done\nThe **workflow** is ready.") == "headings; bold")
        #expect(plain.issue("Done.") == nil)
    }

    @Test func theCodingSetMatchesIdsAndPrefixes() {
        let entries = ["coding.", "frontier.fix-failing-tests"]
        #expect(EvalCodingSet.contains(caseID: "coding.md-toc-bare-id", entries: entries))
        #expect(EvalCodingSet.contains(caseID: "frontier.fix-failing-tests", entries: entries))
        #expect(!EvalCodingSet.contains(caseID: "sandbox.fix-failing-tests", entries: entries))
        #expect(!EvalCodingSet.contains(caseID: "frontier.fix-failing-tests-two", entries: entries))
        #expect(EvalCodingSet.entries.contains("coding."))
    }
}
