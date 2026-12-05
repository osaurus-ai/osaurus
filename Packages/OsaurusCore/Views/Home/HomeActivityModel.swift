//
//  HomeActivityModel.swift
//  osaurus
//
//  The count in Home's status line: how many workflows finished a run an
//  automation started since the last visit (never less than a day). The
//  facts come from the same places Workflows Activity reads.
//

import Combine
import Foundation

/// What the count is made from, read when one of its sources changes.
struct HomeActivityInputs: Equatable {
    /// Activity's items for installed workflows, newest first.
    var items: [WorkflowActivityItem] = []
    /// Installed workflows' names.
    var names: [UUID: String] = [:]
}

@MainActor
final class HomeActivityModel: ObservableObject {
    static let shared = HomeActivityModel()

    @Published private(set) var inputs = HomeActivityInputs()

    private let overview: WorkflowsOverviewModel
    private var cancellables: Set<AnyCancellable> = []
    private var recomputeScheduled = false

    init(overview: WorkflowsOverviewModel? = nil) {
        self.overview = overview ?? HomeNeedsYouModel.shared.overview
        let runs = WorkflowRunStore.shared
        let changes: [AnyPublisher<Void, Never>] = [
            runs.$recentPersisted.map { _ in () }.eraseToAnyPublisher(),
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
        let next = HomeActivityInputs(items: items, names: names)
        if next != inputs { inputs = next }
    }

    /// Finished runs an automation started, in the window.
    static func ranOnTheirOwn(_ inputs: HomeActivityInputs, since: Date, now: Date) -> Int {
        inputs.items.filter { item in
            guard let run = item.run, run.status == .completed, run.caller.kind == .event,
                let workflowID = item.workflowID, inputs.names[workflowID] != nil
            else { return false }
            let date = run.finishedAt ?? run.startedAt
            return date >= since && date <= now
        }.count
    }
}
