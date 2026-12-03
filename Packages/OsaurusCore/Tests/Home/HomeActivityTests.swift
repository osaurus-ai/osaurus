//
//  HomeActivityTests.swift
//  osaurusTests
//
//  Home ▸ Since you were last here: the time window, the order of rows,
//  the eight-row cap, what is left out, the sentences, and the count of
//  runs automations started.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct HomeActivityTests {
    private let utc = AutomationSentence.Style(
        locale: Locale(identifier: "en_US"), timeZone: TimeZone(identifier: "UTC")!)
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

    private func inputs(
        runs: [WorkflowRun] = [], live: [WorkflowRun] = [], notices: [AttentionItem] = [],
        automations: [OsaurusEvent] = []
    ) -> HomeActivityInputs {
        let names = [workflowID: "Mail Triage"]
        let items = WorkflowActivityFeed.items(runs: runs, eventRuns: [], eventWorkflows: [:], names: names)
        return HomeActivityInputs(
            live: live.map(WorkflowLiveRuns.Summary.init), stepNames: [:], items: items, notices: notices,
            automations: automations, names: names)
    }

    private func schedule() -> OsaurusEvent {
        OsaurusEvent(
            name: "Every morning", source: AutomationDefaults.schedule,
            action: .workflow(WorkflowEventAction(workflowID: workflowID)))
    }

    // MARK: Window

    @Test func feedCoversAtLeastADay() {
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

    @Test func leavesOutRunsBeforeTheWindow() {
        let since = now.addingTimeInterval(-24 * hour)
        let rows = HomeActivityModel.rows(
            inputs(runs: [run(.completed, ago: 2 * hour), run(.completed, ago: 30 * hour)]), since: since, now: now,
            style: utc)
        #expect(rows.count == 1)
    }

    // MARK: Order and cap

    @Test func runningFirstNewestFirstUpNextLast() {
        let since = now.addingTimeInterval(-24 * hour)
        let notice = AttentionItem(
            kind: .agentNotice, title: "Scout finished the report", createdAt: now.addingTimeInterval(-hour))
        let rows = HomeActivityModel.rows(
            inputs(
                runs: [run(.completed, ago: 3 * hour), run(.failed, ago: 30 * 60)],
                live: [run(.running, ago: 0)], notices: [notice], automations: [schedule()]),
            since: since, now: now, style: utc)
        #expect(rows.map(\.kind) == [.running, .failed, .notice, .done, .upNext])
    }

    @Test func capsAtEightKeepingUpNext() {
        let since = now.addingTimeInterval(-24 * hour)
        let runs = (1...12).map { run(.completed, ago: TimeInterval($0) * 60) }
        let rows = HomeActivityModel.rows(inputs(runs: runs, automations: [schedule()]), since: since, now: now, style: utc)
        #expect(rows.count == 8)
        #expect(rows.last?.kind == .upNext)
        let noSchedule = HomeActivityModel.rows(inputs(runs: runs), since: since, now: now, style: utc)
        #expect(noSchedule.count == 8)
        #expect(noSchedule.allSatisfy { $0.kind == .done })
    }

    @Test func leavesOutTestNestedAndUninstalledRuns() {
        let since = now.addingTimeInterval(-24 * hour)
        let runs = [
            run(.completed, ago: hour, kind: .test),
            run(.completed, ago: hour, kind: .workflow),
            run(.completed, ago: hour, workflowID: UUID()),
            run(.cancelled, ago: hour),
        ]
        #expect(HomeActivityModel.rows(inputs(runs: runs), since: since, now: now, style: utc).isEmpty)
    }

    @Test func aLiveRunIsNotAlsoListedAsSettled() {
        let since = now.addingTimeInterval(-24 * hour)
        var going = run(.running, ago: 0)
        let rows = HomeActivityModel.rows(inputs(runs: [going], live: [going]), since: since, now: now, style: utc)
        #expect(rows.map(\.kind) == [.running])
        going.status = .completed
        going.finishedAt = now
        let after = HomeActivityModel.rows(inputs(runs: [going]), since: since, now: now, style: utc)
        #expect(after.map(\.kind) == [.done])
    }

    // MARK: Words

    @Test func sentencesSayHowItStartedAndEnded() {
        let since = now.addingTimeInterval(-24 * hour)
        let event = schedule()
        let rows = HomeActivityModel.rows(
            inputs(
                runs: [
                    run(.completed, ago: hour, kind: .event, eventID: event.id, took: 180),
                    run(.failed, ago: 2 * hour),
                ], automations: [event]),
            since: since, now: now, style: utc)
        #expect(rows[0].sentence == "Mail Triage ran on schedule and finished in 3 min.")
        #expect(rows[1].sentence == "Mail Triage ran when you started it and could not finish.")
        #expect(rows[0].name == "Mail Triage")
        #expect(rows[2].sentence == "Mail Triage runs next.")
    }

    @Test func runningSentenceNamesTheStep() {
        let going = run(.running, ago: 0)
        var input = inputs(live: [going])
        input.stepNames[going.id] = "Read"
        let rows = HomeActivityModel.rows(input, since: now.addingTimeInterval(-hour), now: now, style: utc)
        #expect(rows.first?.sentence == "Mail Triage is on “Read”, step 1 of 2.")
        #expect(rows.first?.action == .openRun(workflowID: workflowID, runID: going.id))
    }

    @Test func aFinishedOrFailedRunOpensThatRun() {
        let done = run(.completed, ago: hour)
        let failed = run(.failed, ago: 2 * hour)
        let rows = HomeActivityModel.rows(
            inputs(runs: [done, failed]), since: now.addingTimeInterval(-24 * hour), now: now, style: utc)
        #expect(rows.map(\.action) == [
            .openRun(workflowID: workflowID, runID: done.id), .openRun(workflowID: workflowID, runID: failed.id),
        ])
    }

    @Test func timeLabelsFollowTheClock() {
        #expect(HomeActivityModel.timeLabel(nil, now: now, style: utc) == "Now")
        let today = HomeActivityModel.timeLabel(now.addingTimeInterval(-2.5 * hour), now: now, style: utc)
        #expect(today.hasPrefix("9:30") && today.hasSuffix("AM"))
        let earlier = HomeActivityModel.timeLabel(now.addingTimeInterval(-26 * hour), now: now, style: utc)
        #expect(earlier.hasPrefix("Tue"))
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
