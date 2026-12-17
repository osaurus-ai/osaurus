//
//  WorkflowsOverviewModel.swift
//  osaurus
//
//  What the Workflows sidebar, Home and Activity know about automations,
//  joined once per window so they never disagree: every automation that
//  runs a workflow, its recent fires, whether its target has a problem, and
//  which problems the person dismissed. It watches only the event list, the
//  run ledger's revision, the installed workflows and the dismissals, so
//  chat activity never re-renders Workflows. Fires
//  load off the main thread and are cached per automation.
//

import Combine
import Foundation
import Observation

@MainActor
final class WorkflowsOverviewModel: ObservableObject {
    /// How many fires per automation the cache keeps: enough for the
    /// longest health strip with room for skipped attempts between.
    static let runsPerAutomation = 40

    /// Automations whose action runs a workflow, in the event list's order.
    @Published private(set) var workflowEvents: [OsaurusEvent] = []
    /// Recent fires per automation, newest first.
    @Published private(set) var recentRuns: [UUID: [EventRun]] = [:]
    /// Automation ids whose target is missing or can't run.
    @Published private(set) var targetProblems: Set<UUID> = []
    /// Automations that run an agent or a prompt instead of a workflow,
    /// not counting channel messages.
    @Published private(set) var otherAutomationCount = 0
    /// When each workflow last started a run that finished, from the recent
    /// runs. A failure before it is resolved.
    @Published private(set) var finished = FinishedRuns()
    /// When each workflow last started a run of any outcome, for the
    /// sidebar's Last Run order. Test runs and steps of another workflow
    /// don't count.
    @Published private(set) var lastRunAt: [UUID: Date] = [:]
    /// Automation id → when the person dismissed its problem.
    @Published private(set) var dismissedAt: [UUID: Date] = [:]

    /// When runs that finished started: any run of the workflow, one tied
    /// to no widget, and one per placed widget.
    struct FinishedRuns: Equatable {
        var byWorkflow: [UUID: Date] = [:]
        var unbound: [UUID: Date] = [:]
        var byWidget: [UUID: Date] = [:]

        /// The latest finished run that settles a failure of `action`. A
        /// widget's own schedule is settled by a run of that widget or one
        /// tied to no widget (Run Now, Run Again), never by another copy's.
        func resolving(_ action: WorkflowEventAction) -> Date? {
            guard let widget = action.widgetInstanceID else { return byWorkflow[action.workflowID] }
            return [byWidget[widget], unbound[action.workflowID]].compactMap { $0 }.max()
        }
    }

    private let events: EventManager
    private let dismissals: WorkflowAttentionDismissals
    private var cancellables: Set<AnyCancellable> = []
    private var loadTask: Task<Void, Never>?
    private var loadedRevision: Int?

    init(
        events: EventManager = .shared, installed: InstalledWorkflowStore = .shared,
        dismissals: WorkflowAttentionDismissals = .shared
    ) {
        self.events = events
        self.dismissals = dismissals
        dismissedAt = dismissals.dismissed
        dismissals.$dismissed
            .dropFirst()
            .sink { [weak self] in if self?.dismissedAt != $0 { self?.dismissedAt = $0 } }
            .store(in: &cancellables)
        observeEvents()
        installed.$workflows
            .dropFirst()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.refreshTargets() } }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .workflowRunFinished)
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.refreshFinishedRuns()
                    self?.reloadRuns(force: true)
                }
            }
            .store(in: &cancellables)
        WorkflowRunStore.shared.$recentPersisted
            .dropFirst()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.refreshFinishedRuns() } }
            .store(in: &cancellables)
        refresh()
        Task { [weak self] in
            await WorkflowRunStore.shared.loadRecentRunsIfNeeded()
            self?.refreshFinishedRuns()
        }
    }

    deinit { loadTask?.cancel() }

    // MARK: Reading

    /// The workflow's automations, oldest first.
    func automations(forWorkflowID id: UUID) -> [OsaurusEvent] {
        workflowEvents.filter { $0.action.workflow?.workflowID == id }
            .sorted { $0.createdAt < $1.createdAt }
    }

    /// The latest fire that settled (succeeded or failed). A failure the
    /// workflow has since finished a run after, or that the person
    /// dismissed, is resolved: nil.
    func latestSettled(_ eventID: UUID) -> EventRun? {
        guard let fire = recentRuns[eventID]?.first(where: { $0.status == .succeeded || $0.status == .failed }) else {
            return nil
        }
        let action = workflowEvents.first(where: { $0.id == eventID })?.action.workflow
        if Self.isSettledByLater(fire, action: action, finished: finished, dismissedAt: dismissedAt[eventID]) {
            return nil
        }
        return fire
    }

    /// A failed fire a later finished run, or a dismissal since, settles.
    static func isSettledByLater(
        _ fire: EventRun, action: WorkflowEventAction?, finished: FinishedRuns, dismissedAt: Date?
    ) -> Bool {
        guard fire.status == .failed else { return false }
        if WorkflowAttentionDismissals.hides(dismissedAt: dismissedAt, problemAt: fire.firedAt) { return true }
        return isResolved(fire, lastFinishedRun: action.flatMap(finished.resolving))
    }

    static func isResolved(_ fire: EventRun, lastFinishedRun: Date?) -> Bool {
        guard fire.status == .failed, let lastFinishedRun else { return false }
        return lastFinishedRun > fire.firedAt
    }

    /// The automation's target is broken and the person has not dismissed
    /// it since it last fired.
    func hasTargetProblem(_ event: OsaurusEvent) -> Bool {
        targetProblems.contains(event.id)
            && !WorkflowAttentionDismissals.hides(dismissedAt: dismissedAt[event.id], problemAt: event.lastFiredAt)
    }

    /// The workflows among `workflows` that need attention, newest first.
    func attention(_ workflows: [InstalledWorkflow]) -> [WorkflowAttention] {
        let runs = WorkflowRunStore.shared
        return WorkflowActivityFeed.attention(
            workflows: workflows, automations: automationFacts, latestSettled: latestSettled,
            run: { runs.run(id: $0) },
            targetProblem: { EventInspection.targetProblem($0, includingSetup: false)?.message })
    }

    func dismiss(_ eventID: UUID) {
        dismissals.dismiss(eventID)
    }

    /// What the sidebar model needs, by workflow.
    var automationFacts: [UUID: [WorkflowsSidebarModel.AutomationFacts]] {
        var byWorkflow: [UUID: [WorkflowsSidebarModel.AutomationFacts]] = [:]
        for event in workflowEvents.sorted(by: { $0.createdAt < $1.createdAt }) {
            guard let workflowID = event.action.workflow?.workflowID else { continue }
            byWorkflow[workflowID, default: []].append(
                .init(
                    event: event, latestSettled: latestSettled(event.id)?.status,
                    hasTargetProblem: hasTargetProblem(event)))
        }
        return byWorkflow
    }

    /// The fires of the workflow's automations that failed before the
    /// workflow started, newest first.
    func refusedFires(ofWorkflow id: UUID) -> [EventRun] {
        let fires: [EventRun] = automations(forWorkflowID: id).flatMap { (event: OsaurusEvent) -> [EventRun] in
            recentRuns[event.id] ?? []
        }
        let refused = fires.filter { (run: EventRun) -> Bool in
            run.status == .failed && run.workflowRunId == nil
        }
        return refused.sorted { (a: EventRun, b: EventRun) -> Bool in a.firedAt > b.firedAt }
    }

    // MARK: Watching

    private func observeEvents() {
        withObservationTracking {
            _ = events.events
            _ = events.ledgerRevision
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.refresh()
                self.observeEvents()
            }
        }
    }

    private func refresh() {
        let all = events.events
        let workflow = all.filter { $0.action.workflow != nil }
        if workflow != workflowEvents { workflowEvents = workflow }
        if events.hasLoadedEvents { dismissals.prune(keeping: Set(all.map(\.id))) }
        let others = all.filter { $0.action.workflow == nil && $0.sourceKind != .channelMessage }.count
        if others != otherAutomationCount { otherAutomationCount = others }
        refreshTargets()
        reloadRuns(force: false)
    }

    private func refreshFinishedRuns() {
        let runs = WorkflowRunStore.shared.recentRuns()
        let latest = Self.finishedRuns(runs)
        var anyLatest: [UUID: Date] = [:]
        for run in runs where run.caller.kind != .workflow && !run.isTest {
            if run.startedAt > anyLatest[run.workflowID] ?? .distantPast { anyLatest[run.workflowID] = run.startedAt }
        }
        if latest != finished { finished = latest }
        if anyLatest != lastRunAt { lastRunAt = anyLatest }
    }

    /// The finished runs among `runs`; steps of another workflow don't count.
    static func finishedRuns(_ runs: [WorkflowRun]) -> FinishedRuns {
        var finished = FinishedRuns()
        func later(_ date: Date, than other: Date?) -> Bool { date > other ?? .distantPast }
        for run in runs where run.caller.kind != .workflow && run.status == .completed {
            if later(run.startedAt, than: finished.byWorkflow[run.workflowID]) {
                finished.byWorkflow[run.workflowID] = run.startedAt
            }
            if let widget = run.caller.widgetInstanceID {
                if later(run.startedAt, than: finished.byWidget[widget]) { finished.byWidget[widget] = run.startedAt }
            } else if later(run.startedAt, than: finished.unbound[run.workflowID]) {
                finished.unbound[run.workflowID] = run.startedAt
            }
        }
        return finished
    }

    private func refreshTargets() {
        let problems = Set(
            workflowEvents.filter { EventInspection.targetProblem($0, includingSetup: false) != nil }.map(\.id))
        if problems != targetProblems { targetProblems = problems }
    }

    /// Reloads every automation's fires once the ledger moved (or always,
    /// when `force`). Off the main thread; a newer reload cancels this one.
    private func reloadRuns(force: Bool) {
        let revision = events.ledgerRevision
        let ids = workflowEvents.map(\.id)
        guard force || loadedRevision != revision || Set(recentRuns.keys) != Set(ids) else { return }
        loadedRevision = revision
        loadTask?.cancel()
        loadTask = Task { [weak self, events] in
            var loaded: [UUID: [EventRun]] = [:]
            for id in ids {
                guard !Task.isCancelled else { return }
                loaded[id] = await events.runs(eventId: id, limit: Self.runsPerAutomation)
            }
            guard !Task.isCancelled, let self else { return }
            if loaded != self.recentRuns { self.recentRuns = loaded }
        }
    }
}
