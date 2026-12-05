//
//  HomeActivityTests.swift
//  osaurusTests
//
//  Home's status line: the time window, the count of runs automations
//  started, and the sentence it makes.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct HomeActivityTests {
    /// Wednesday, Nov 18 2026, 12:00 UTC.
    private let now: Date = {
        var components = DateComponents(year: 2026, month: 11, day: 18, hour: 12)
        components.timeZone = TimeZone(identifier: "UTC")
        return Calendar(identifier: .gregorian).date(from: components)!
    }()
    private let hour: TimeInterval = 3600
    private let workflowID = UUID()

    private func run(
        _ status: WorkflowRunStatus, ago: TimeInterval, kind: WorkflowCaller.Kind = .user, eventID: UUID? = nil,
        workflowID: UUID? = nil, took: TimeInterval = 42
    ) -> WorkflowRun {
        let started = now.addingTimeInterval(-ago - took)
        var run = WorkflowRun(
            workflowID: workflowID ?? self.workflowID, workflowName: "Mail Triage", templateID: UUID(),
            templateVersion: 1, caller: WorkflowCaller(kind: kind, eventID: eventID), input: .object([:]),
            nodeIDs: ["read", "sort"], startedAt: started)
        run.status = status
        if status.isTerminal { run.finishedAt = started.addingTimeInterval(took) }
        return run
    }

    private func inputs(runs: [WorkflowRun]) -> HomeActivityInputs {
        let names = [workflowID: "Mail Triage"]
        let items = WorkflowActivityFeed.items(runs: runs, eventRuns: [], eventWorkflows: [:], names: names)
        return HomeActivityInputs(items: items, names: names)
    }

    // MARK: Window

    @Test func windowCoversAtLeastADay() {
        let lastVisit = now.addingTimeInterval(-2 * hour)
        #expect(HomeLastVisitStore.windowStart(lastVisit: lastVisit, now: now) == now.addingTimeInterval(-24 * hour))
        let longAgo = now.addingTimeInterval(-72 * hour)
        #expect(HomeLastVisitStore.windowStart(lastVisit: longAgo, now: now) == longAgo)
        #expect(HomeLastVisitStore.windowStart(lastVisit: nil, now: now) == now.addingTimeInterval(-24 * hour))
    }

    @Test func lastVisitRoundTrips() {
        let defaults = UserDefaults(suiteName: "HomeActivityTests.\(UUID().uuidString)")!
        #expect(HomeLastVisitStore.lastVisit(defaults: defaults) == nil)
        HomeLastVisitStore.record(now, defaults: defaults)
        #expect(HomeLastVisitStore.lastVisit(defaults: defaults) == now)
    }

    // MARK: Count

    @Test func countsFinishedRunsAutomationsStarted() {
        let since = now.addingTimeInterval(-24 * hour)
        let event = UUID()
        let input = inputs(runs: [
            run(.completed, ago: hour, kind: .event, eventID: event),
            run(.completed, ago: 2 * hour, kind: .event, eventID: event),
            run(.failed, ago: hour, kind: .event, eventID: event),
            run(.completed, ago: hour, kind: .user),
            run(.completed, ago: 30 * hour, kind: .event, eventID: event),
            run(.completed, ago: hour, kind: .event, eventID: event, workflowID: UUID()),
        ])
        #expect(HomeActivityModel.ranOnTheirOwn(input, since: since, now: now) == 2)
    }

    @Test func statusLineJoinsBothSentences() {
        #expect(HomeStatusLine.make(needsYou: 0, ranOnTheirOwn: 0).text == "All quiet. Nothing needs you.")
        #expect(HomeStatusLine.make(needsYou: 1, ranOnTheirOwn: 0).text == "1 thing needs you.")
        #expect(HomeStatusLine.make(needsYou: 3, ranOnTheirOwn: 0).text == "3 things need you.")
        #expect(HomeStatusLine.make(needsYou: 0, ranOnTheirOwn: 1).text == "1 workflow ran on its own since yesterday.")
        #expect(
            HomeStatusLine.make(needsYou: 3, ranOnTheirOwn: 4).text
                == "4 workflows ran on their own since yesterday. 3 things need you.")
    }
}
