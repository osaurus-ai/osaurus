import Foundation
import OsaurusCore
import Testing

@testable import OsaurusEvalsKit

@Suite @MainActor
struct ToolUsageAuditTests {
    private static func transcript(_ arguments: [String]) -> AgentLoopTranscript {
        AgentLoopTranscript(
            toolCalls: arguments.enumerated().map { index, args in
                .init(
                    name: "capabilities",
                    arguments: args,
                    resultPreview: "{\"ok\":true}",
                    wasDeduped: false,
                    wasError: false,
                    step: index + 1
                )
            },
            finalText: "done",
            iterations: 1,
            exit: "finalResponse",
            systemPrompt: "system",
            toolSchemaNames: ["capabilities"],
            error: nil
        )
    }

    private static let audit = EvalCase.AgentLoopExpectations.ToolUsageAudit(
        tool: "capabilities",
        argsMustContainAny: ["plugin/osaurus.eval.capability-group", "tool/eval_grouped_load_probe"]
    )

    /// Compact manifests list the group, verbose ones list the member:
    /// loading either id the model was shown passes.
    @Test func eitherListedIdPasses() {
        for args in [
            #"{"ids":["plugin/osaurus.eval.capability-group"]}"#,
            #"{"ids": ["Tool/eval_grouped_load_probe"]}"#,
        ] {
            let result = EvalRunner.scoreToolUsageAudit(Self.audit, transcript: Self.transcript([args]))
            #expect(result.passed, Comment(rawValue: result.note))
        }
    }

    @Test func anIdNeitherManifestListsFails() {
        let result = EvalRunner.scoreToolUsageAudit(
            Self.audit, transcript: Self.transcript([#"{"query":"acknowledgement"}"#]))
        #expect(!result.passed)
        #expect(result.note.contains("any of 'plugin/osaurus.eval.capability-group', 'tool/eval_grouped_load_probe'"))
    }
}
