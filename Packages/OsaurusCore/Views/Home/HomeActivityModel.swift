//
//  HomeActivityModel.swift
//  osaurus
//
//  Home ▸ Since you were last here: what workflows did while the person was
//  away. Runs going now, runs that settled since the last visit (never less
//  than a day), notices that block nothing, and the next scheduled run.
//  The facts come from the same places Workflows Activity reads; the rows
//  are worked out from them for the minute on screen.
//

import Combine
import Foundation

/// What the feed is made from, read when one of its sources changes.
struct HomeActivityInputs: Equatable {
    /// Runs going now, newest first.
    var live: [WorkflowLiveRuns.Summary] = []
    /// The step each live run is on, by run id.
    var stepNames: [UUID: String] = [:]
    /// Activity's items for installed workflows, newest first.
    var items: [WorkflowActivityItem] = []
    /// Pending items that block nothing.
    var notices: [AttentionItem] = []
    /// Enabled automations that run a workflow.
    var automations: [OsaurusEvent] = []
    /// Installed workflows' names.
    var names: [UUID: String] = [:]
}

struct HomeActivityRow: Identifiable, Equatable {
    enum Kind: Equatable {
        case running, done, failed, notice, upNext
    }

    enum Action: Equatable {
        case openRun(workflowID: UUID, runID: UUID)
        /// An automation that could not start has no run to open.
        case openActivity(itemID: String)
        case open(AttentionItem)
        case runNow(eventID: UUID)
    }

    let id: String
    let kind: Kind
    /// The time shown; nil for a run going now.
    let date: Date?
    /// The bold name the sentence starts with; empty when it has none.
    let name: String
    /// Already localized, the name included.
    let sentence: String
    let action: Action
}

@MainActor
final class HomeActivityModel: ObservableObject {
    static let shared = HomeActivityModel()

    static let rowLimit = 8

    @Published private(set) var inputs = HomeActivityInputs()

    private let overview: WorkflowsOverviewModel
    private var cancellables: Set<AnyCancellable> = []
    private var recomputeScheduled = false

    init(overview: WorkflowsOverviewModel? = nil) {
        self.overview = overview ?? HomeNeedsYouModel.shared.overview
        let runs = WorkflowRunStore.shared
        let changes: [AnyPublisher<Void, Never>] = [
            WorkflowLiveRuns.shared.$byRun.map { _ in () }.eraseToAnyPublisher(),
            runs.$recentPersisted.map { _ in () }.eraseToAnyPublisher(),
            AttentionCenter.shared.$pending.map { _ in () }.eraseToAnyPublisher(),
            InstalledWorkflowStore.shared.$workflows.map { _ in () }.eraseToAnyPublisher(),
            self.overview.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: .workflowRunFinished)
                .receive(on: DispatchQueue.main).map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(changes)
            .sink { [weak self] in self?.scheduleRecompute() }
            .store(in: &cancellables)
        recompute()
        Task { [weak self] in
            await runs.loadRecentRunsIfNeeded()
            self?.scheduleRecompute()
        }
    }

    private func scheduleRecompute() {
        guard !recomputeScheduled else { return }
        recomputeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            recomputeScheduled = false
            recompute()
        }
    }

    private func recompute() {
        let installed = InstalledWorkflowStore.shared
        let names = Dictionary(installed.workflows.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let eventWorkflows = Dictionary(
            overview.workflowEvents.compactMap { event in event.action.workflow.map { (event.id, $0.workflowID) } },
            uniquingKeysWith: { first, _ in first })
        let items = WorkflowActivityFeed.items(
            runs: WorkflowRunStore.shared.recentRuns().filter { names[$0.workflowID] != nil },
            eventRuns: overview.recentRuns.values.flatMap { $0 },
            eventWorkflows: eventWorkflows, names: names)
        let live = WorkflowLiveRuns.shared.going.filter { names[$0.workflowID] != nil && $0.caller.kind != .workflow }
        var stepNames: [UUID: String] = [:]
        for run in live {
            if let name = run.stepName(in: installed.workflow(id: run.workflowID)?.definition) { stepNames[run.id] = name }
        }
        let next = HomeActivityInputs(
            live: live, stepNames: stepNames, items: items,
            notices: AttentionCenter.shared.pending.filter { !$0.kind.isBlocking && $0.isPending },
            automations: overview.workflowEvents.filter(\.isEnabled), names: names)
        if next != inputs { inputs = next }
    }

    // MARK: - Rows

    /// Running first, then what settled or arrived since `since`, newest
    /// first, then the next scheduled run; at most `limit` in all.
    static func rows(
        _ inputs: HomeActivityInputs, since: Date, now: Date, limit: Int = rowLimit,
        style: AutomationSentence.Style = .current
    ) -> [HomeActivityRow] {
        let events = Dictionary(inputs.automations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let running = inputs.live.map { run -> HomeActivityRow in
            let name = inputs.names[run.workflowID] ?? run.workflowName
            return HomeActivityRow(
                id: "running." + run.id.uuidString, kind: .running, date: nil, name: name,
                sentence: runningSentence(run, name: name, stepName: inputs.stepNames[run.id]),
                action: .openRun(workflowID: run.workflowID, runID: run.id))
        }
        let liveIDs = Set(inputs.live.map(\.id))
        let settled = inputs.items.compactMap { item -> HomeActivityRow? in
            guard item.isSettled, let workflowID = item.workflowID, inputs.names[workflowID] != nil else { return nil }
            if let run = item.run, liveIDs.contains(run.id) { return nil }
            let date = item.run.map { $0.finishedAt ?? $0.startedAt } ?? item.date
            guard date >= since, date <= now else { return nil }
            return settledRow(item, date: date, event: item.eventID.flatMap { events[$0] })
        }
        let notices = inputs.notices.filter { $0.createdAt >= since }.map { notice in
            HomeActivityRow(
                id: "notice." + notice.id.uuidString, kind: .notice, date: notice.createdAt, name: "",
                sentence: noticeSentence(notice), action: .open(notice))
        }
        let middle = (settled + notices).sorted { ($0.date ?? now) > ($1.date ?? now) }
        let upNext = upNextRow(inputs, now: now)
        let room = max(0, limit - (upNext == nil ? 0 : 1))
        return Array((running + middle).prefix(room)) + (upNext.map { [$0] } ?? [])
    }

    /// Finished runs an automation started, in the feed's window.
    static func ranOnTheirOwn(_ inputs: HomeActivityInputs, since: Date, now: Date) -> Int {
        inputs.items.filter { item in
            guard let run = item.run, run.status == .completed, run.caller.kind == .event,
                let workflowID = item.workflowID, inputs.names[workflowID] != nil
            else { return false }
            let date = run.finishedAt ?? run.startedAt
            return date >= since && date <= now
        }.count
    }

    // MARK: Words

    private static func runningSentence(_ run: WorkflowLiveRuns.Summary, name: String, stepName: String?) -> String {
        if run.isWaitingOnYou { return L("\(name) is waiting for your answer.") }
        guard run.stepCount > 0 else { return L("\(name) is starting.") }
        if let stepName {
            return L("\(name) is on “\(stepName)”, step \(run.step) of \(run.stepCount).")
        }
        return L("\(name) is on step \(run.step) of \(run.stepCount).")
    }

    private static func settledRow(_ item: WorkflowActivityItem, date: Date, event: OsaurusEvent?) -> HomeActivityRow {
        let name = item.workflowName
        let how: String
        let sentence: String
        let kind: HomeActivityRow.Kind
        switch item.source {
        case .refused:
            how = event.map(howItRan) ?? L("ran on its own")
            sentence = L("\(name) \(how) and could not start.")
            kind = .failed
        case .run(let run):
            how = run.caller.kind == .event ? (event.map(howItRan) ?? L("ran on its own")) : howItRan(run.caller)
            if run.status == .completed {
                let seconds = (run.finishedAt ?? run.startedAt).timeIntervalSince(run.startedAt)
                sentence = L("\(name) \(how) and finished in \(WorkflowRunWords.duration(seconds)).")
                kind = .done
            } else {
                sentence = L("\(name) \(how) and could not finish.")
                kind = .failed
            }
        }
        return HomeActivityRow(
            id: "settled." + item.id, kind: kind, date: date, name: name, sentence: sentence,
            action: item.run.map { .openRun(workflowID: $0.workflowID, runID: $0.id) }
                ?? .openActivity(itemID: item.id))
    }

    /// "ran on schedule", "ran when a file was added to Downloads".
    static func howItRan(_ event: OsaurusEvent) -> String {
        switch event.source {
        case .schedule: return L("ran on schedule")
        case .folder(let folder): return L("ran when a file was added to \(AutomationSentence.folderName(folder))")
        case .rss(let rss): return L("ran when \(AutomationSentence.siteName(rss)) posted something new")
        case .runFailed: return L("ran when another workflow failed")
        case .app: return L("ran when Osaurus opened")
        case .macApp(let mac): return L("ran when \(mac.pastPhrase)")
        case .webhook(let webhook):
            guard let provider = AutomationSentence.providerName(webhook.provider) else { return L("ran on its own") }
            return L("ran when \(provider) had news")
        case .sse: return L("ran on its own")
        case .email: return L("ran when new mail arrived")
        case .channelMessage: return L("ran when a message arrived")
        }
    }

    /// "ran when you started it", "ran when Scout started it".
    static func howItRan(_ caller: WorkflowCaller) -> String {
        switch caller.kind {
        case .user:
            if let person = caller.onBehalfOf?.displayName { return L("ran when \(person) started it") }
            return L("ran when you started it")
        case .agent, .orchestrator:
            if let name = caller.agentName, !name.isEmpty { return L("ran when \(name) started it") }
            return caller.kind == .orchestrator ? L("ran when Osaurus started it") : L("ran when an agent started it")
        case .event: return L("ran on its own")
        case .workflow: return L("ran when another workflow started it")
        case .test: return L("ran as a test")
        }
    }

    private static func noticeSentence(_ notice: AttentionItem) -> String {
        let title = notice.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = notice.body.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        if title.isEmpty { return body }
        return body.isEmpty ? title : L("\(title): \(body)")
    }

    private static func upNextRow(_ inputs: HomeActivityInputs, now: Date) -> HomeActivityRow? {
        let next = inputs.automations.compactMap { event -> (OsaurusEvent, UUID, Date)? in
            guard let workflowID = event.action.workflow?.workflowID, inputs.names[workflowID] != nil,
                let date = event.nextFireDate(asOf: now)
            else { return nil }
            return (event, workflowID, date)
        }.min { $0.2 < $1.2 }
        guard let (event, workflowID, date) = next, let name = inputs.names[workflowID] else { return nil }
        return HomeActivityRow(
            id: "upNext." + event.id.uuidString, kind: .upNext, date: date, name: name,
            sentence: L("\(name) runs next."), action: .runNow(eventID: event.id))
    }

    /// "9:30 AM" today, "Tue 9:30 AM" on another day; the person's clock.
    static func timeLabel(_ date: Date?, now: Date, style: AutomationSentence.Style = .current) -> String {
        guard let date else { return L("Now") }
        if style.calendar.isDate(date, inSameDayAs: now) { return style.time(date) }
        return style.date(date, template: "Ejm")
    }
}

@MainActor
enum HomeActivityActions {
    static func perform(_ action: HomeActivityRow.Action, in windowState: ChatWindowState) {
        switch action {
        case .openRun(let workflowID, let runID):
            windowState.showWorkflowRun(workflowID: workflowID, runID: runID, agentId: windowState.agentId)
        case .openActivity(let itemID):
            windowState.showWorkflowsActivity(.init(focusItemID: itemID))
        case .open(let item):
            AttentionOpener.open(item)
        case .runNow(let eventID):
            Task { _ = await EventManager.shared.fireNow(eventID) }
        }
    }
}
