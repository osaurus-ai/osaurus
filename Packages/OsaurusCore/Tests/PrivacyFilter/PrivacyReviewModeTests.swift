//
//  PrivacyReviewModeTests.swift
//  osaurus / PrivacyFilter Tests
//
//  Delegated loops (Computer Use) send with `.autoScrub`:
//  fresh detections are redacted without opening the review sheet, which
//  would otherwise sit unanswered in the chat window until the loop's
//  per-step timeout failed the run. Also pins the multimodal diff: text
//  inside `contentParts` (screenshot messages) counts as a change, so a
//  redaction found only there doesn't fail the send as `scrubNoOp`.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Privacy review mode")
struct PrivacyReviewModeTests {

    private static func reviewRequiredConfig() -> PrivacyFilterConfiguration {
        var config = PrivacyFilterConfiguration()
        config.enabled = true
        config.aiDetectionEnabled = false
        config.defaultReviewPolicy = .ask
        return config
    }

    @MainActor
    @Test func autoScrub_redactsWithoutPresentingReview() async throws {
        let guard_ = await acquirePrivacyStoreSandbox("PrivacyReviewMode-autoScrub")
        defer { guard_.release() }
        PrivacyFilterStore.save(Self.reviewRequiredConfig())

        var presentations = 0
        let token = PrivacyReviewService.shared.registerPresenter { _ in presentations += 1 }
        defer { PrivacyReviewService.shared.unregisterPresenter(token) }

        let phone = "949-238-0232"
        let messages = [ChatMessage(role: "user", content: "Downloads has a file from \(phone).")]
        let (scrubbed, map) = try await PrivacyFilterPipeline.applyOutbound(
            messages: messages,
            sessionId: "review-mode-\(UUID().uuidString)",
            providerId: UUID(),
            requestSource: .chatUI,
            reviewMode: .autoScrub
        )
        #expect(presentations == 0, "auto-scrub must never open the review sheet")
        #expect(map != nil)
        #expect(scrubbed.first?.content?.contains(phone) == false)
        #expect(scrubbed.first?.content?.contains("[PHONE_1]") == true)
    }

    @MainActor
    @Test func autoScrub_redactionOnlyInContentParts_doesNotFailAsNoOp() async throws {
        let guard_ = await acquirePrivacyStoreSandbox("PrivacyReviewMode-parts")
        defer { guard_.release() }
        PrivacyFilterStore.save(Self.reviewRequiredConfig())

        let phone = "949-238-0232"
        let messages = [
            ChatMessage(
                role: "user",
                content: nil,
                contentParts: [.text("Screenshot of Finder. Visible file: invoice-\(phone).pdf")]
            )
        ]
        let (scrubbed, _) = try await PrivacyFilterPipeline.applyOutbound(
            messages: messages,
            sessionId: "review-mode-parts-\(UUID().uuidString)",
            providerId: UUID(),
            requestSource: .chatUI,
            reviewMode: .autoScrub
        )
        let text = scrubbed.first?.contentParts?.compactMap { part -> String? in
            if case .text(let t) = part { return t }
            return nil
        }.joined() ?? ""
        #expect(!text.contains(phone))
        #expect(text.contains("[PHONE_1]"))
    }

    /// A workflow inference step on a cloud model sends as `.httpAPI` with
    /// nobody to show a sheet to. Under `.interactive` the default "Require
    /// Review for Background Requests" blocks it; `.autoScrub` redacts it.
    @MainActor
    @Test func aBackgroundRequest_blocksUnderInteractive_andIsRedactedUnderAutoScrub() async throws {
        let guard_ = await acquirePrivacyStoreSandbox("PrivacyReviewMode-background")
        defer { guard_.release() }
        PrivacyFilterStore.save(Self.reviewRequiredConfig())

        let email = "dana.reyes@example.com"
        let messages = [ChatMessage(role: "user", content: "Summarize: a note from \(email) about Friday.")]
        await #expect(throws: PrivacyFilterPipelineError.self) {
            _ = try await PrivacyFilterPipeline.applyOutbound(
                messages: messages, sessionId: "review-mode-bg-\(UUID().uuidString)", providerId: UUID(),
                requestSource: .httpAPI, reviewMode: .interactive)
        }
        let (scrubbed, map) = try await PrivacyFilterPipeline.applyOutbound(
            messages: messages, sessionId: "review-mode-bg-\(UUID().uuidString)", providerId: UUID(),
            requestSource: .httpAPI, reviewMode: .autoScrub)
        #expect(map != nil)
        #expect(scrubbed.first?.content?.contains(email) == false)
    }

    @Test func workflowModelSteps_sendWithAutoScrub() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        }
        let inference = try source("Services/Workflow/WorkflowNodeExecutor.swift")
        #expect(inference.components(separatedBy: "privacyReviewMode: .autoScrub").count - 1 == 2)
        let agentic = try source("Services/Workflow/AgenticNodeExecutor.swift")
        #expect(agentic.components(separatedBy: "privacyReviewMode: .autoScrub").count - 1 == 3)
        let core = try source("Services/Inference/CoreModelService.swift")
        #expect(core.components(separatedBy: "privacyReviewMode: privacyReviewMode,").count - 1 == 2)
    }
}
