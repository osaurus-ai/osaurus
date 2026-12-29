//
//  PhoneLegacyCrossSurfaceTests.swift
//  OsaurusCoreTests
//
//  A run from the 6-digit-paired iPhone parks its cards in `AttentionCenter`,
//  where the owner's other devices (Sync's attention feed, the Mac) answer
//  them. That iPhone has no route to answer them itself any more.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
private func waitUntil(_ predicate: () -> Bool) async {
    for _ in 0 ..< 400 where !predicate() {
        try? await Task.sleep(for: .milliseconds(5))
    }
}

@MainActor
private func syncAnswer(_ id: UUID, action: String) {
    var applied: Set<String> = []
    SyncAttentionFeed.apply(
        [
            .init(
                id: id.uuidString,
                answer: .init(action: action, answeredMs: SyncHostedRunContract.nowMs()),
                deviceLabel: "iPhone"
            )
        ],
        applied: &applied
    )
}

@MainActor
private func surface(of id: UUID) -> AttentionSurface? {
    if case .resolved(let resolution)? = AttentionCenter.shared.item(id: id)?.state { return resolution.surface }
    return nil
}

@Suite("Paired-phone cards settle across surfaces", .serialized, .toolPermissionPromptQueue)
@MainActor
struct PhoneLegacyCrossSurfaceTests {
    private func preview() -> ActionPreview {
        ActionPreview(appName: "Notes", actionLabel: "Type", targetLabel: "Body", effect: .edit, note: nil)
    }

    private func parkComputerUse(_ toolCallId: String) async -> (Task<Bool, Never>, UUID?) {
        let queue = ComputerUsePromptQueue.shared
        let preview = preview()
        let task = ChatExecutionContext.$hasRemoteReviewer.withValue(true) {
            Task { @MainActor in await queue.requestConfirmation(preview, toolCallId: toolCallId) }
        }
        await waitUntil { queue.pending.contains { $0.toolCallId == toolCallId } }
        return (task, queue.pending.first { $0.toolCallId == toolCallId }?.id)
    }

    @Test func computerUseAnsweredOverSyncSettlesTheCard() async throws {
        let queue = ComputerUsePromptQueue.shared
        let (task, parked) = await parkComputerUse("cu-sync-\(UUID().uuidString)")
        let id = try #require(parked)

        syncAnswer(id, action: "deny")
        #expect(await task.value == false)
        #expect(surface(of: id) == .phone)
        #expect(!queue.pending.contains { $0.id == id })
    }

    @Test func secretDismissedOnTheMacEndsThePrompt() async throws {
        let queue = RemoteSecretPromptQueue.shared
        let key = "KEY_\(UUID().uuidString.prefix(6))"
        let task = Task { @MainActor in await queue.request(key: key, description: "d", instructions: "i") }
        await waitUntil { queue.pending.contains { $0.key == key } }
        let id = try #require(queue.pending.first { $0.key == key }?.id)

        AttentionCenter.shared.resolve(id: id, with: AttentionResolution(outcome: .dismissed, surface: .desktop))
        #expect(await task.value == nil)
        #expect(!queue.pending.contains { $0.id == id })
    }
}

@MainActor
private final class PresentedPromptIds {
    var ids: [UUID] = []
}

// These drive the process-wide tool prompt queue, so they join its
// serialized suite rather than running concurrently against it.
extension ToolPermissionPromptQueueTests {
    @MainActor
    private func parkPhoneApproval() async -> (Task<ToolPermissionPromptService.ApprovalOutcome, Never>, UUID?) {
        let presented = PresentedPromptIds()
        let presenter: ToolPermissionPromptService.TestPresenter = { id, _, _ in
            Task { @MainActor in presented.ids.append(id) }
        }
        let task = ToolPermissionPromptService.$presentationOverrideForTests.withValue(presenter) {
            ChatExecutionContext.$hasRemoteReviewer.withValue(true) {
                Task { @MainActor in
                    await ToolPermissionPromptService.requestApprovalOutcome(
                        toolName: "web_fetch", description: "Fetch", argumentsJSON: #"{"url":"https://example.com"}"#)
                }
            }
        }
        await waitUntil { !presented.ids.isEmpty }
        return (task, presented.ids.first)
    }

    @Test("a paired-phone approval answered over Sync settles the card")
    @MainActor
    func phoneApprovalOverSync() async throws {
        ToolPermissionPromptService.resetForTesting()
        defer { ToolPermissionPromptService.resetForTesting() }
        let (task, parked) = await parkPhoneApproval()
        let id = try #require(parked)

        syncAnswer(id, action: "deny")
        #expect(await task.value == .denied)
        #expect(surface(of: id) == .phone)
        #expect(ToolPermissionPromptService.offersRunLeaseForTesting(id: id) == nil)
    }
}
