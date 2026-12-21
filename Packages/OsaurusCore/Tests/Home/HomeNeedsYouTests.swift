//
//  HomeNeedsYouTests.swift
//  osaurusTests
//
//  Home ▸ Needs you: which pending items show, their order, the Show all
//  threshold, the words on each row, and the header's status line.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct HomeNeedsYouTests {
    /// Local noon, so a few hours back is still today.
    private let now = Calendar.current.date(
        bySettingHour: 12, minute: 0, second: 0, of: Date(timeIntervalSince1970: 1_800_000_000))!

    private func item(
        _ kind: AttentionKind, title: String = "Title", body: String = "", age: TimeInterval = 60,
        expiresIn: TimeInterval? = nil, toolName: String? = nil, agentId: UUID? = nil, sessionId: UUID? = nil
    ) -> AttentionItem {
        AttentionItem(
            kind: kind, agentId: agentId, sessionId: sessionId, title: title, body: body, toolName: toolName,
            createdAt: now.addingTimeInterval(-age), expiresAt: expiresIn.map { now.addingTimeInterval($0) })
    }

    private func failure(
        _ name: String, age: TimeInterval, remedy: WorkflowActivityRemedy? = nil, itemID: String? = "run.1"
    ) -> WorkflowAttention {
        WorkflowAttention(
            workflowID: UUID(), workflowName: name, date: now.addingTimeInterval(-age),
            explanation: WorkflowFailureExplanation(
                sentence: "It could not read your mail.", failedStep: nil, shortReason: nil, remedy: remedy),
            runID: nil, itemID: itemID)
    }

    // MARK: Which rows

    @Test func keepsOnlyBlockingPendingItems() {
        var answered = item(.toolApproval, toolName: "send_email")
        answered.state = .retracted
        let pending = [
            item(.toolApproval, toolName: "send_email"),
            item(.clarification),
            item(.workflowDialog),
            item(.inboundMessage),
            item(.agentNotice),
            item(.inboundSharedRun),
            answered,
        ]
        let rows = HomeNeedsYouModel.rows(pending: pending, failures: [], now: now)
        let kinds = rows.compactMap { row -> AttentionKind? in
            if case .attention(let item) = row.source { return item.kind }
            return nil
        }
        #expect(Set(kinds) == [.toolApproval, .clarification, .workflowDialog])
    }

    @Test func everyBlockingKindShows() {
        let blocking = AttentionKind.allCases.filter(\.isBlocking)
        let rows = HomeNeedsYouModel.rows(pending: blocking.map { item($0) }, failures: [], now: now)
        #expect(rows.count == blocking.count)
    }

    @Test func dropsItemsPastTheirExpiry() {
        let rows = HomeNeedsYouModel.rows(
            pending: [item(.toolApproval, expiresIn: -1), item(.clarification, expiresIn: 30)], failures: [], now: now)
        #expect(rows.count == 1)
    }

    // MARK: Order

    @Test func expiringFirstThenOldestThenNewestFailure() {
        let soon = item(.toolApproval, title: "soon", age: 10, expiresIn: 30)
        let later = item(.toolApproval, title: "later", age: 500, expiresIn: 300)
        let old = item(.clarification, title: "old", age: 900)
        let fresh = item(.clarification, title: "fresh", age: 5)
        let olderFailure = failure("Older", age: 7200)
        let newerFailure = failure("Newer", age: 60)
        let rows = HomeNeedsYouModel.rows(
            pending: [fresh, later, old, soon], failures: [olderFailure, newerFailure], now: now)
        let order = rows.map { row -> String in
            switch row.source {
            case .attention(let item): return item.title
            case .workflow(let attention): return attention.workflowName
            }
        }
        #expect(order == ["soon", "later", "old", "fresh", "Newer", "Older"])
    }

    // MARK: Show all

    @Test func showsFiveThenShowAll() {
        let rows = HomeNeedsYouModel.rows(
            pending: (0..<7).map { item(.clarification, age: TimeInterval($0)) }, failures: [], now: now)
        let collapsed = HomeNeedsYouModel.visible(rows, expanded: false)
        #expect(collapsed.shown.count == 5)
        #expect(collapsed.hidden == 2)
        let expanded = HomeNeedsYouModel.visible(rows, expanded: true)
        #expect(expanded.shown.count == 7)
        #expect(expanded.hidden == 0)
    }

    @Test func exactlyFiveHasNoShowAll() {
        let rows = HomeNeedsYouModel.rows(
            pending: (0..<5).map { item(.clarification, age: TimeInterval($0)) }, failures: [], now: now)
        #expect(HomeNeedsYouModel.visible(rows, expanded: false).hidden == 0)
    }

    // MARK: Words

    @Test func approvalNamesTheAgentToolAndChat() {
        let agent = UUID()
        let session = UUID()
        let approval = item(.toolApproval, age: 12 * 60, toolName: "shell_run", agentId: agent, sessionId: session)
        let lookup = HomeNeedsYouModel.Lookup(
            agentName: { $0 == agent ? "Courier" : nil }, isLocalAgent: { $0 == agent },
            chatTitle: { $0 == session ? "Reply to Priya" : nil })
        let content = HomeNeedsYouModel.content(
            HomeNeedsYouRow(source: .attention(approval)), now: now, lookup: lookup)
        #expect(content.title == "Courier wants to run a shell command")
        #expect(content.detail.hasSuffix(", in the chat “Reply to Priya”."))
        #expect(content.detail.hasPrefix("Asked "))
        #expect(content.icon == .agent(agent))
        #expect(content.buttons.map(\.title) == ["Review"])
        #expect(content.buttons.first?.action == .open(approval))
    }

    @Test func questionShowsTheQuestionOnOneLine() {
        let question = item(.clarification, body: "Keep the old\npricing table?", age: 20)
        let content = HomeNeedsYouModel.content(
            HomeNeedsYouRow(source: .attention(question)), now: now, lookup: .init())
        #expect(content.title == "Your agent is waiting on a question")
        #expect(content.detail == "“Keep the old pricing table?” Asked just now.")
        #expect(content.buttons.map(\.title) == ["Answer"])
    }

    @Test func formNamesItsWorkflow() {
        let run = UUID()
        var form = item(.workflowDialog, body: "Pick a folder")
        form.workflowRunId = run
        let content = HomeNeedsYouModel.content(
            HomeNeedsYouRow(source: .attention(form)), now: now,
            lookup: .init(workflowName: { $0 == run ? "Morning Brief" : nil }))
        #expect(content.title == "Morning Brief needs an answer to continue")
        #expect(content.detail == "Pick a folder")
        #expect(content.buttons.map(\.title) == ["Open"])
    }

    @Test func otherKindsUseTheirOwnWords() {
        let secret = item(.secretRequest, title: "Enter the API key", body: "For the weather tool")
        let content = HomeNeedsYouModel.content(
            HomeNeedsYouRow(source: .attention(secret)), now: now, lookup: .init())
        #expect(content.title == "Enter the API key")
        #expect(content.detail == "For the weather tool")
        #expect(content.buttons.map(\.title) == ["Review"])
    }

    @Test func failedWorkflowPutsItsFixFirst() {
        let attention = failure("Morning Brief", age: 60, remedy: .signInAgain)
        let content = HomeNeedsYouModel.content(
            HomeNeedsYouRow(source: .workflow(attention)), now: now, lookup: .init())
        #expect(content.title == "Morning Brief could not start today")
        #expect(content.detail == "It could not read your mail.")
        #expect(content.buttons.map(\.title) == ["Sign In Again", "See What Happened"])
        #expect(content.buttons.last?.action == .workflow(.seeWhatHappened, attention))
        #expect(content.menu.map(\.title) == ["Try Again", "Dismiss"])
        #expect(content.menu.last?.action == .workflow(.dismiss, attention))
        #expect(content.menu.map(\.icon) == ["arrow.clockwise", "xmark.circle"])
    }

    @Test func failedWorkflowWithoutAFixOffersRunAgain() {
        let content = HomeNeedsYouModel.content(
            HomeNeedsYouRow(source: .workflow(failure("Triage", age: 60))), now: now, lookup: .init())
        #expect(content.buttons.map(\.title) == ["Try Again", "See What Happened"])
        #expect(content.menu.map(\.title) == ["Dismiss"])
    }

    @Test func requestsOfferDismissOnlyWhenTheyAllowIt() {
        var message = item(.clarification, body: "Which folder?")
        message.actions = [.reply, .dismiss, .open]
        let dismissable = HomeNeedsYouModel.content(
            HomeNeedsYouRow(source: .attention(message)), now: now, lookup: .init())
        #expect(dismissable.menu.map(\.title) == ["Dismiss"])
        #expect(dismissable.menu.first?.action == .dismissRequest(message))
        var approval = item(.toolApproval, toolName: "send_email")
        approval.actions = [.approve, .deny, .open]
        let required = HomeNeedsYouModel.content(
            HomeNeedsYouRow(source: .attention(approval)), now: now, lookup: .init())
        #expect(required.menu.isEmpty)
    }

    @Test func lowercasesOnlyAPlainFirstWord() {
        #expect(HomeNeedsYouModel.lowercasingFirst("Send an email") == "send an email")
        #expect(HomeNeedsYouModel.lowercasingFirst("PII scan") == "PII scan")
    }

    // MARK: Header

    @Test func greetingFollowsTheHour() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        func at(_ hour: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: hour))!
        }
        #expect(HomeHeader.greeting(at(8), calendar: calendar) == "Good morning")
        #expect(HomeHeader.greeting(at(14), calendar: calendar) == "Good afternoon")
        #expect(HomeHeader.greeting(at(22), calendar: calendar) == "Good evening")
    }

    @Test func lanesStackInANarrowColumn() {
        #expect(HomeLayout.stacksLanes(width: 600, gap: 32))
        #expect(!HomeLayout.stacksLanes(width: 900, gap: 32))
    }
}
