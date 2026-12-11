//
//  BrowserRunPresenceTests.swift
//  OsaurusCore — Native Browser Use
//
//  The run card's model: plain-language step labels, outcome lines, the
//  presence state a card and preview window read, and the step log that
//  is saved with the chat.
//

import Foundation
import Testing

@testable import OsaurusCore

struct BrowserStepLabelTests {

    private func label(_ tool: String, _ args: [String: Any] = [:], _ target: BrowserStepLabel.Target? = nil)
        -> String
    {
        BrowserStepLabel.describe(tool: "browser_" + tool, args: args, target: target)
    }

    @Test func stepsReadAsPlainSentences() {
        #expect(label("navigate", ["url": "https://github.com/login"]) == "Opening github.com")
        #expect(label("navigate", ["url": "example.com"]) == "Opening example.com")
        #expect(label("look") == "Reading the page")
        #expect(label("look", ["offset": 4000]) == "Reading further down the page")
        #expect(label("look", ["find": "refund"]) == "Looking for “refund” on the page")
        #expect(label("click", ["id": 4], .init(role: "button", name: "Send")) == "Clicking “Send”")
        #expect(label("click", ["id": 2], .init(role: "link", name: "Pricing")) == "Opening the link “Pricing”")
        #expect(label("click", ["id": 3], .init(role: "checkbox", name: "Remember me")) == "Ticking “Remember me”")
        #expect(label("click", ["id": 5], .init(role: "button", name: "")) == "Clicking a button")
        #expect(label("click", ["id": 5]) == "Clicking control 5")
        #expect(
            label("type", ["id": 1, "text": "Ada Lovelace"], .init(role: "textbox", name: "Name"))
                == "Typing “Ada Lovelace” into Name"
        )
        #expect(
            label("type", ["id": 1, "text": "shoes", "submit": true], .init(role: "searchbox", name: "Search"))
                == "Typing “shoes” into Search and submitting"
        )
        #expect(
            label("select", ["id": 6, "option": "Europe/Berlin"], .init(role: "select", name: "Timezone"))
                == "Choosing “Europe/Berlin” in Timezone"
        )
        #expect(label("press_key", ["key": "Enter"]) == "Pressing Enter")
        #expect(label("scroll", ["direction": "up"]) == "Scrolling up")
        #expect(label("back") == "Going back")
        #expect(label("wait", ["text": "Order placed"]) == "Waiting for “Order placed” to appear")
        #expect(label("ask_user", ["reason": "Sign in to github.com"]) == "Waiting for you: Sign in to github.com")
        #expect(label("done", ["summary": "x"]) == "Finishing up")
    }

    @Test func longTypedTextIsShortened() {
        let text = String(repeating: "a", count: 100)
        let line = label("type", ["id": 1, "text": text], .init(role: "textbox", name: "Notes"))
        #expect(line.count < 70)
        #expect(line.contains("…"))
    }

    @Test func outcomesSayWhatHappened() {
        let ok = BrowserStepLabel.outcome(
            "[ok] click [4] button \"A -> B\" -> navigated to https://x.test/\n[page] X | https://x.test/ | screen 1 of 1"
        )
        #expect(ok.success)
        #expect(ok.detail == "Navigated to https://x.test/")
        #expect(
            BrowserStepLabel.outcome("[ok] type [1] textbox \"Name\" = \"Ada\" -> page changed").detail
                == "Page changed"
        )
        #expect(BrowserStepLabel.outcome("[ok] done") == (true, "Done"))
        #expect(BrowserStepLabel.outcome("[page] Docs | https://d.test | screen 1 of 2\n## Docs") == (true, nil))
        #expect(BrowserStepLabel.outcome("[denied] the user declined: Click \"Delete\"") == (false, "Declined"))
        #expect(BrowserStepLabel.outcome("[blocked] click x: policy") == (false, "Blocked by the approval policy"))
        let failed = BrowserStepLabel.outcome("click [9] button \"Send\" failed: disabled. Fill in the form first.")
        #expect(failed == (false, "Disabled"))
    }
}

@MainActor
struct BrowserRunPresenceTests {

    @Test func aStepCountsAndClearsAWait() {
        let presence = BrowserRunPresence(id: "run", hostToolCallId: "row", agentId: UUID())
        presence.setState(.waitingForUser(reason: "Sign in"))
        presence.beginStep("Clicking “Send”")
        #expect(presence.stepCount == 1)
        #expect(presence.step == "Clicking “Send”")
        #expect(presence.state == .running)
    }

    @Test func pagesAreListedOnceWithTheirLatestTitle() {
        let presence = BrowserRunPresence(id: "run", hostToolCallId: "row", agentId: UUID())
        presence.showPage(url: "https://a.test/", title: "Loading", thumbnail: nil)
        presence.showPage(url: "about:blank", title: "", thumbnail: nil)
        presence.showPage(url: "https://a.test/", title: "Home", thumbnail: nil)
        presence.showPage(url: "https://a.test/pricing", title: "Pricing", thumbnail: nil)
        #expect(
            presence.visited == [
                .init(url: "https://a.test/", title: "Home"), .init(url: "https://a.test/pricing", title: "Pricing"),
            ]
        )
        #expect(presence.host == "a.test")
        #expect(presence.title == "Pricing")
    }

    @Test func aFinishedRunStopsChanging() {
        let presence = BrowserRunPresence(id: "run", hostToolCallId: "row", agentId: UUID())
        presence.beginStep("Reading the page")
        presence.finish()
        presence.beginStep("Clicking “Send”")
        presence.setState(.waitingForApproval)
        presence.showPage(url: "https://late.test/", title: "Late", thumbnail: nil)
        #expect(presence.state == .finished)
        #expect(presence.step == "Reading the page")
        #expect(presence.visited.isEmpty)
    }

    @Test func theRegistryTracksLiveRowsAndTheLatestRunPerRow() {
        let registry = BrowserRunPresenceRegistry()
        let agent = UUID()
        let first = registry.begin(id: "run-1", hostToolCallId: "workflow-row", agentId: agent)
        #expect(registry.liveHostToolCallIds == ["workflow-row"])
        #expect(registry.livePresence(agentId: agent) === first)
        registry.end(first)
        #expect(registry.liveHostToolCallIds.isEmpty)
        #expect(registry.presence(hostedBy: "workflow-row") === first, "a finished run keeps its card")

        let second = registry.begin(id: "run-2", hostToolCallId: "workflow-row", agentId: agent)
        #expect(registry.presence(hostedBy: "workflow-row") === second)
        registry.end(second)
    }

    @Test func theWindowFollowsTheRunThatHasTheBrowserNotOneQueuedBehindIt() async throws {
        let registry = BrowserRunPresenceRegistry()
        let agent = UUID()
        let first = registry.begin(id: "run-1", hostToolCallId: "row-1", agentId: agent)
        try await Task.sleep(nanoseconds: 2_000_000)
        let second = registry.begin(id: "run-2", hostToolCallId: "row-2", agentId: agent)
        registry.markQueued(second)
        #expect(second.state == .queued)
        #expect(second.isLive)
        #expect(registry.liveHostToolCallIds == ["row-1", "row-2"], "a queued run still shows its card")
        #expect(registry.livePresence(agentId: agent) === first)

        registry.end(first)
        #expect(registry.livePresence(agentId: agent) == nil, "nothing has the browser while the next one waits")
        registry.activate(second)
        #expect(second.state == .running)
        #expect(registry.livePresence(agentId: agent) === second)
        registry.end(second)
    }

    @Test func withSeveralLiveRunsTheNewestHasTheWindow() async throws {
        let registry = BrowserRunPresenceRegistry()
        let agent = UUID()
        let older = registry.begin(id: "run-a", hostToolCallId: "row-a", agentId: agent)
        try await Task.sleep(nanoseconds: 2_000_000)
        let newer = registry.begin(id: "run-b", hostToolCallId: "row-b", agentId: agent)
        for _ in 0 ..< 20 { #expect(registry.livePresence(agentId: agent) === newer) }
        registry.end(older)
        registry.end(newer)
    }

    @Test func aTaskRowFindsTheRunOfItsOwnTaskOrOneBelowIt() {
        let registry = BrowserRunPresenceRegistry()
        let workflowTask = UUID()
        let browserTask = UUID()
        let presence = registry.begin(
            id: "run-t",
            hostToolCallId: "row-t",
            agentId: UUID(),
            taskIds: [browserTask, workflowTask]
        )
        #expect(registry.livePresence(taskId: browserTask) === presence)
        #expect(registry.livePresence(taskId: workflowTask) === presence)
        #expect(registry.livePresence(taskId: UUID()) == nil)
        registry.end(presence)
        #expect(registry.livePresence(taskId: workflowTask) == nil, "only a live run offers Watch Live")
    }

    @Test func aTasksLineageWalksUpItsParents() {
        let store = TaskStore(database: nil)
        let root = TaskStoreTests.task(title: "Root")
        let child = TaskStoreTests.task(title: "Child", parentId: root.id)
        store.record(root)
        store.record(child)
        #expect(BrowserRunPresenceRegistry.taskLineage(of: child.id, in: store) == [child.id, root.id])
        #expect(BrowserRunPresenceRegistry.taskLineage(of: nil, in: store).isEmpty)
    }

    @Test func onlyRecentFinishedRunsAreKept() {
        let registry = BrowserRunPresenceRegistry()
        for index in 0 ..< BrowserRunPresenceRegistry.maxFinished + 3 {
            registry.end(registry.begin(id: "run-\(index)", hostToolCallId: "row-\(index)", agentId: UUID()))
        }
        #expect(registry.presence(id: "run-0") == nil)
        #expect(registry.presence(id: "run-\(BrowserRunPresenceRegistry.maxFinished + 2)") != nil)
    }

    @Test func aLiveRunOpensItsRowAndTheActivityGroupAroundIt() async throws {
        try await ChatHistoryTestStorage.run {
            let session = ChatSession()
            let assistant = ChatTurn(role: .assistant, content: "")
            assistant.thinking = "I will open the page first."
            assistant.toolCalls = [
                ToolCall(
                    id: "call_browser",
                    type: "function",
                    function: ToolCallFunction(name: "browser_use", arguments: #"{"goal":"Read the page"}"#)
                )
            ]
            session.turns = [ChatTurn(role: .user, content: "Read the page"), assistant]
            session.rebuildVisibleBlocks()
            let group = try #require(
                session.visibleBlocks.first {
                    if case .activityGroup = $0.kind { return $0.rendersToggleId("call_browser") }
                    return false
                }
            )
            #expect(!session.expandedBlocksStore.isExpanded(group.id))

            let presence = BrowserRunPresenceRegistry.shared.begin(
                id: "call_browser", hostToolCallId: "call_browser", agentId: UUID())
            defer { BrowserRunPresenceRegistry.shared.end(presence) }
            let deadline = ContinuousClock.now + .seconds(5)
            while !session.expandedBlocksStore.isExpanded(group.id), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(session.expandedBlocksStore.isExpanded(group.id))
            #expect(session.expandedBlocksStore.isExpanded("call_browser"))
        }
    }
}

@MainActor
struct BrowserRunLogTests {

    @Test func browserRunsKeepTheirStepLog() throws {
        let feed = SubagentFeed(
            toolCallId: "call-1",
            kindId: SubagentCapabilityRegistry.browserUse.id,
            title: "Find the price"
        )
        feed.emit(SubagentActivityEvent(step: 1, kind: .act, title: "Opening example.com", success: true))
        feed.emit(
            SubagentActivityEvent(
                kind: .outcome,
                title: BrowserUseKind.visitedEventTitle,
                detail: "https://example.com/\nhttps://example.com/pricing\tPricing"
            )
        )
        #expect(feed.finishedRunLog() == nil, "nothing is saved while the run is going")
        feed.finish(success: true, summary: "It costs $9")
        let log = try #require(feed.finishedRunLog())
        #expect(log.events.map(\.title) == ["Opening example.com", BrowserUseKind.visitedEventTitle])

        let restored = SubagentFeed.restored(toolCallId: "call-1", log: log)
        #expect(
            BrowserRunCard.savedVisited(restored.currentEvents())
                == [
                    .init(url: "https://example.com/", title: ""),
                    .init(url: "https://example.com/pricing", title: "Pricing"),
                ]
        )
    }

    @Test func aStepRowShowsTheStepThenItsOutcome() async {
        let feed = SubagentFeed(toolCallId: "call-3", kindId: SubagentCapabilityRegistry.browserUse.id, title: "x")
        let result = await BrowserUseKind.logStep(2, label: "Clicking “Send”", in: feed) {
            let row = feed.currentEvents().last
            #expect(row?.title == "Clicking “Send”")
            #expect(row?.success == nil, "no outcome while the step runs")
            return "[ok] click [4] button \"Send\" -> navigated to https://x.test/done\n[page] Done"
        }
        #expect(result.hasPrefix("[ok] click"))
        let rows = feed.currentEvents()
        #expect(rows.count == 1, "the outcome updates the same row")
        #expect(rows.first?.step == 2)
        #expect(rows.first?.detail == "Navigated to https://x.test/done")
        #expect(rows.first?.success == true)
    }

    @Test func otherKindsStillDoNotSaveALog() {
        let feed = SubagentFeed(toolCallId: "call-2", kindId: "spawn", title: "x")
        feed.finish(success: true, summary: "done")
        #expect(feed.finishedRunLog() == nil)
    }
}
