//
//  WorkflowActivityFeed.swift
//  osaurus
//
//  What Activity lists: every run of an installed workflow (test runs and
//  steps nested in another workflow left out), plus automations that could
//  not start their workflow at all, newest first. Filters, day groups, and
//  the one list of workflows that need attention, which Workflows Home's
//  Needs You, the sidebar, a workflow's page and Activity all show.
//

import Foundation

/// The outcome pills under Activity's filters; none chosen is All.
enum WorkflowActivityOutcome: String, CaseIterable, Hashable, Sendable {
    case failed, waiting, stopped, worked

    var title: String {
        switch self {
        case .failed: return L("Failed")
        case .waiting: return L("Waiting for You")
        case .stopped: return L("Stopped")
        case .worked: return L("Worked")
        }
    }
}

/// How far back Activity looks.
enum WorkflowActivityTimeFrame: String, CaseIterable, Hashable, Sendable {
    case today, week, month, all

    var title: String {
        switch self {
        case .today: return L("Today")
        case .week: return L("Last 7 Days")
        case .month: return L("Last 30 Days")
        case .all: return L("All Time")
        }
    }

    func includes(_ date: Date, now: Date, calendar: Calendar) -> Bool {
        switch self {
        case .today: return calendar.isDate(date, inSameDayAs: now)
        case .week: return date >= now.addingTimeInterval(-7 * 86_400)
        case .month: return date >= now.addingTimeInterval(-30 * 86_400)
        case .all: return true
        }
    }
}

/// Who started a run, as Activity filters it.
enum WorkflowActivityStarter: String, CaseIterable, Hashable, Sendable {
    case anyone, you, automations, orchestrator, agents

    var title: String {
        switch self {
        case .anyone: return L("Started by Anyone")
        case .you: return L("Started by You")
        case .automations: return L("Automations")
        case .orchestrator: return L("Osaurus")
        case .agents: return L("Agents")
        }
    }
}

/// Activity's collection filter.
enum WorkflowActivityCollection: Hashable, Sendable {
    case any, none
    case collection(UUID)
}

/// Everything Activity's filter bar holds. The defaults show the last 7
/// days of every run.
struct WorkflowActivityFilters: Equatable, Sendable {
    var query = ""
    var collection: WorkflowActivityCollection = .any
    var timeFrame: WorkflowActivityTimeFrame = .week
    var startedBy: WorkflowActivityStarter = .anyone
    var outcome: WorkflowActivityOutcome?

    var isDefault: Bool { self == WorkflowActivityFilters() }
}

/// How Activity was asked to open: an outcome, one workflow, an item to
/// scroll to, or Running Now.
struct WorkflowActivityRequest: Equatable, Sendable {
    var outcome: WorkflowActivityOutcome?
    var workflowID: UUID?
    var focusItemID: String?
    /// Scroll to Running Now and mark it for a moment.
    var focusRunning = false
}

extension Notification.Name {
    /// Activity is on screen and a link asked it to change its filter.
    static let workflowsActivityRequest = Notification.Name("WorkflowsActivityRequest")
}

struct WorkflowActivityItem: Identifiable, Equatable {
    enum Source: Equatable {
        case run(WorkflowRun)
        /// An automation's fire that failed before its workflow started.
        case refused(EventRun)
    }

    let source: Source
    let workflowID: UUID?
    let workflowName: String

    static func id(run: UUID) -> String { "run:" + run.uuidString }
    static func id(refused: UUID) -> String { "refused:" + refused.uuidString }

    var id: String {
        switch source {
        case .run(let run): return Self.id(run: run.id)
        case .refused(let fire): return Self.id(refused: fire.id)
        }
    }

    var date: Date {
        switch source {
        case .run(let run): return run.startedAt
        case .refused(let fire): return fire.firedAt
        }
    }

    var run: WorkflowRun? {
        if case .run(let run) = source { return run }
        return nil
    }

    var isFailed: Bool {
        switch source {
        case .run(let run): return run.status == .failed || run.status == .needsSetup
        case .refused: return true
        }
    }

    /// Finished one way or the other; a stopped run settles nothing.
    var isSettled: Bool {
        switch source {
        case .run(let run): return run.status == .completed || isFailed
        case .refused: return true
        }
    }

    var ranOnItsOwn: Bool {
        switch source {
        case .run(let run): return run.caller.kind == .event
        case .refused: return true
        }
    }

    var ranByMe: Bool { run?.caller.kind == .user }

    /// Its outcome pill; nil while it runs.
    var outcome: WorkflowActivityOutcome? {
        switch source {
        case .refused: return .failed
        case .run(let run):
            switch run.status {
            case .completed: return .worked
            case .failed, .needsSetup: return .failed
            case .cancelled: return .stopped
            case .awaitingUser: return .waiting
            case .running: return nil
            }
        }
    }

    var starter: WorkflowActivityStarter {
        switch source {
        case .refused: return .automations
        case .run(let run):
            switch run.caller.kind {
            case .user: return .you
            case .event: return .automations
            case .orchestrator: return .orchestrator
            case .agent, .workflow, .test: return .agents
            }
        }
    }

    /// The automation behind it, when one started it.
    var eventID: UUID? {
        switch source {
        case .run(let run): return run.caller.eventID
        case .refused(let fire): return fire.eventId
        }
    }
}

struct WorkflowActivityDay: Identifiable, Equatable {
    let id: Date
    /// "Today", "Yesterday", "Friday", "Nov 3".
    let title: String
    let items: [WorkflowActivityItem]
}

/// A workflow in the problem state: what every surface that says "needs
/// attention" shows (Home's Needs you, Workflows Home, the sidebar, the
/// workflow's page and Activity).
struct WorkflowAttention: Identifiable, Equatable {
    var id: UUID { workflowID }
    let workflowID: UUID
    let workflowName: String
    let date: Date
    let explanation: WorkflowFailureExplanation
    /// The failed run, when the workflow started.
    let runID: UUID?
    /// Where Activity scrolls to for it.
    let itemID: String?
    /// The automation whose fire failed or whose target is broken; what
    /// Dismiss hides.
    var eventID: UUID? = nil
    /// The placed widget that automation refreshes; Run Again runs for it.
    var widgetInstanceID: UUID? = nil
    /// The workflow started and stopped partway, rather than not starting.
    var started = false

    /// "Mail Triage could not start today", "Mail Triage did not finish yesterday".
    func title(now: Date = Date(), style: AutomationSentence.Style = .current) -> String {
        let day = WorkflowRunWords.day(date, now: now, style: style)
        return started ? L("\(workflowName) did not finish \(day)") : L("\(workflowName) could not start \(day)")
    }
}

enum WorkflowActivityFeed {
    static let pageSize = 50
    static let attentionLimit = 3

    /// Newest first. `eventWorkflows` maps each workflow-action automation
    /// to its workflow; `names` the installed workflows' names.
    static func items(
        runs: [WorkflowRun], eventRuns: [EventRun], eventWorkflows: [UUID: UUID], names: [UUID: String]
    ) -> [WorkflowActivityItem] {
        let runItems = runs.filter { !$0.isTest && !$0.isDerived && $0.caller.kind != .workflow }.map { run in
            WorkflowActivityItem(source: .run(run), workflowID: run.workflowID, workflowName: names[run.workflowID] ?? run.workflowName)
        }
        let refusedItems = eventRuns.filter { $0.actionKind == .workflow && $0.status == .failed && $0.workflowRunId == nil }
            .map { fire -> WorkflowActivityItem in
                let workflowID = eventWorkflows[fire.eventId]
                return WorkflowActivityItem(
                    source: .refused(fire), workflowID: workflowID,
                    workflowName: workflowID.flatMap { names[$0] } ?? fire.eventName)
            }
        var seen = Set<String>()
        return (runItems + refusedItems)
            .filter { seen.insert($0.id).inserted }
            .sorted { $0.date != $1.date ? $0.date > $1.date : $0.id < $1.id }
    }

    /// The Activity items the workflows needing attention point at.
    static func attentionItemIDs(_ attention: [WorkflowAttention]) -> Set<String> {
        Set(attention.compactMap(\.itemID))
    }

    /// The problems with no row of their own in `items`: a broken target
    /// that never fired, or a failure older than the runs loaded. Activity
    /// shows them as cards above the days.
    static func unlisted(_ attention: [WorkflowAttention], in items: [WorkflowActivityItem]) -> [WorkflowAttention] {
        let ids = Set(items.map(\.id))
        return attention.filter { $0.itemID.map { !ids.contains($0) } ?? true }
    }

    /// The items `filters` keep, newest first. Runs going now are left out:
    /// Running Now shows them. `collection` reads a workflow's collection;
    /// `text` is what search reads for an item.
    static func filter(
        _ items: [WorkflowActivityItem], _ filters: WorkflowActivityFilters, workflowID: UUID? = nil,
        collection: (UUID) -> UUID? = { _ in nil }, text: (WorkflowActivityItem) -> String = { $0.workflowName },
        ignoringOutcome: Bool = false, now: Date = Date(), calendar: Calendar = .current
    ) -> [WorkflowActivityItem] {
        let words = filters.query.lowercased().split(whereSeparator: \.isWhitespace)
        return items.filter { item in
            guard let outcome = item.outcome else { return false }
            if let workflowID, item.workflowID != workflowID { return false }
            if !ignoringOutcome, let wanted = filters.outcome, wanted != outcome { return false }
            guard filters.timeFrame.includes(item.date, now: now, calendar: calendar) else { return false }
            if filters.startedBy != .anyone, item.starter != filters.startedBy { return false }
            switch filters.collection {
            case .any: break
            case .none: if item.workflowID.flatMap(collection) != nil { return false }
            case .collection(let id): if item.workflowID.flatMap(collection) != id { return false }
            }
            guard !words.isEmpty else { return true }
            let haystack = text(item).lowercased()
            return words.allSatisfy { haystack.contains($0) }
        }
    }

    /// How many items each outcome pill would show under the other filters;
    /// nil is All.
    static func counts(_ kept: [WorkflowActivityItem]) -> [WorkflowActivityOutcome?: Int] {
        var counts: [WorkflowActivityOutcome?: Int] = [nil: kept.count]
        for item in kept { if let outcome = item.outcome { counts[outcome, default: 0] += 1 } }
        return counts
    }

    /// The first `pages` pages.
    static func page(_ items: [WorkflowActivityItem], pages: Int) -> [WorkflowActivityItem] {
        Array(items.prefix(max(1, pages) * pageSize))
    }

    static func days(
        _ items: [WorkflowActivityItem], now: Date = Date(), style: AutomationSentence.Style = .current
    ) -> [WorkflowActivityDay] {
        let calendar = style.calendar
        var days: [WorkflowActivityDay] = []
        for item in items {
            let start = calendar.startOfDay(for: item.date)
            if let last = days.last, last.id == start {
                days[days.count - 1] = WorkflowActivityDay(id: start, title: last.title, items: last.items + [item])
            } else {
                days.append(WorkflowActivityDay(id: start, title: dayTitle(item.date, now: now, style: style), items: [item]))
            }
        }
        return days
    }

    static func dayTitle(_ date: Date, now: Date = Date(), style: AutomationSentence.Style = .current) -> String {
        let calendar = style.calendar
        if calendar.isDate(date, inSameDayAs: now) { return L("Today") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return L("Yesterday")
        }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        if days > 0, days < 7 { return style.date(date, template: "EEEE") }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        return style.date(date, template: sameYear ? "MMMMd" : "yMMMMd")
    }

    /// "Ran on schedule. Took 42 sec.", "You ran it. Could not finish."
    static func line(
        _ item: WorkflowActivityItem, event: OsaurusEvent?, agentName: (UUID) -> String? = { _ in nil }
    ) -> String {
        switch item.source {
        case .refused:
            let started = event.map(startPhrase) ?? L("Ran on its own")
            return L("\(started). Could not start.")
        case .run(let run):
            let started =
                run.caller.kind == .event
                ? (event.map(startPhrase) ?? L("Ran on its own"))
                : WorkflowRunWords.howItStarted(run.caller, event: event, agentName: agentName)
            switch run.status {
            case .completed:
                let seconds = (run.finishedAt ?? run.startedAt).timeIntervalSince(run.startedAt)
                return L("\(started). Took \(WorkflowRunWords.duration(seconds)).")
            case .failed: return L("\(started). Could not finish.")
            case .needsSetup: return L("\(started). Needs setup first.")
            case .cancelled: return L("\(started). Stopped.")
            case .running: return L("\(started). Running now.")
            case .awaitingUser: return L("\(started). Waiting for your answer.")
            }
        }
    }

    /// "Ran on schedule", "A file was added to Downloads".
    static func startPhrase(_ event: OsaurusEvent) -> String {
        if case .schedule = event.source { return L("Ran on schedule") }
        return WorkflowRunWords.automationPhrase(event)
    }

    /// The workflows in the problem state, newest failure first. `run`
    /// reads a recorded run; `targetProblem` says why an automation can't
    /// start its workflow.
    static func attention(
        workflows: [InstalledWorkflow],
        automations: [UUID: [WorkflowsSidebarModel.AutomationFacts]],
        latestSettled: (UUID) -> EventRun?,
        run: (UUID) -> WorkflowRun?,
        targetProblem: (OsaurusEvent) -> String?,
        now: Date = Date()
    ) -> [WorkflowAttention] {
        var found: [WorkflowAttention] = []
        for workflow in workflows {
            let facts = automations[workflow.id] ?? []
            guard WorkflowsSidebarModel.status(workflow, automations: facts) == .problem else { continue }
            let on = facts.filter(\.event.isEnabled)
            let latest = on.compactMap { fact -> (event: OsaurusEvent, fire: EventRun)? in
                guard fact.latestSettled == .failed, let fire = latestSettled(fact.event.id), fire.status == .failed else {
                    return nil
                }
                return (fact.event, fire)
            }.max { $0.fire.firedAt < $1.fire.firedAt }
            if let latest {
                let event = latest.event, failed = latest.fire
                let widget = event.action.workflow?.widgetInstanceID
                if let runID = failed.workflowRunId, let recorded = run(runID) {
                    found.append(
                        WorkflowAttention(
                            workflowID: workflow.id, workflowName: workflow.name, date: failed.firedAt,
                            explanation: WorkflowFailureSentence.explain(recorded, definition: workflow.definition),
                            runID: runID, itemID: WorkflowActivityItem.id(run: runID), eventID: event.id,
                            widgetInstanceID: widget, started: true))
                } else {
                    found.append(
                        WorkflowAttention(
                            workflowID: workflow.id, workflowName: workflow.name, date: failed.firedAt,
                            explanation: WorkflowFailureSentence.explain(
                                refused: failed, workflowName: workflow.name, needsSetup: workflow.needsSetup,
                                inputSchema: workflow.definition.inputSchema),
                            runID: nil, itemID: failed.workflowRunId == nil ? WorkflowActivityItem.id(refused: failed.id) : nil,
                            eventID: event.id, widgetInstanceID: widget, started: failed.workflowRunId != nil))
                }
            } else if let blocked = on.first(where: \.hasTargetProblem) {
                let sentence = targetProblem(blocked.event) ?? L("Osaurus could not start \(workflow.name).")
                found.append(
                    WorkflowAttention(
                        workflowID: workflow.id, workflowName: workflow.name, date: blocked.event.lastFiredAt ?? now,
                        explanation: WorkflowFailureExplanation(
                            sentence: sentence, failedStep: nil, shortReason: nil, remedy: .fixAutomation),
                        runID: nil, itemID: nil, eventID: blocked.event.id,
                        widgetInstanceID: blocked.event.action.workflow?.widgetInstanceID))
            }
        }
        return found.sorted { $0.date != $1.date ? $0.date > $1.date : $0.workflowName < $1.workflowName }
    }
}
