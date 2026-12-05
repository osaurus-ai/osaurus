//
//  HomeWidgetModel.swift
//  osaurus
//
//  What each widget on Home draws from: the workflow's latest runs (tests
//  left out), the run going now, and the state the frame shows. Runs are
//  read once per workflow on the board and kept current from
//  `.workflowRunFinished`, so a widget changes when its run settles.
//

import Combine
import Foundation

/// Where a widget's workflow stands, in the order the frame checks.
enum HomeWidgetState: Equatable {
    /// The workflow is not set up.
    case needsSetup
    /// A run is going; the previous result stays on screen.
    case running(WorkflowLiveRuns.Summary, shown: WorkflowRun?)
    case upToDate(WorkflowRun)
    /// The latest run failed or stopped for setup. `lastGood` is the
    /// result still shown under the failure line.
    case failed(WorkflowRun, lastGood: WorkflowRun?)
    /// No run ever finished.
    case notRunYet

    /// `runs` newest first, already the ones the widget may show. A
    /// cancelled run changes nothing: the person stopped it, so the result
    /// before it still stands.
    static func make(needsSetup: Bool, going: WorkflowLiveRuns.Summary?, runs: [WorkflowRun]) -> HomeWidgetState {
        if needsSetup { return .needsSetup }
        let settled = HomeWidgetModel.settled(runs)
        let lastGood = settled.first { $0.status == .completed }
        if let going { return .running(going, shown: lastGood) }
        guard let latest = settled.first else { return .notRunYet }
        if latest.status == .completed { return .upToDate(latest) }
        return .failed(latest, lastGood: lastGood)
    }

    /// The run whose result the widget draws.
    var shown: WorkflowRun? {
        switch self {
        case .running(_, let shown): return shown
        case .upToDate(let run): return run
        case .failed(_, let lastGood): return lastGood
        case .needsSetup, .notRunYet: return nil
        }
    }

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    var isWaitingOnYou: Bool {
        if case .running(let going, _) = self { return going.isWaitingOnYou }
        return false
    }
}

/// The frame's words.
enum HomeWidgetWords {
    /// The line at the foot of the frame: "Updated 5 minutes ago", "Not run
    /// yet", nil when there is nothing to say.
    static func footer(_ state: HomeWidgetState, now: Date, style: AutomationSentence.Style = .current) -> String? {
        switch state {
        case .needsSetup:
            return nil
        case .notRunYet:
            return L("Not run yet")
        case .running:
            // The step and its bar sit above the result.
            return nil
        case .upToDate(let run):
            return updated(run.finishedAt ?? run.startedAt, now: now, style: style)
        case .failed(_, let lastGood):
            return lastGood.map { updated($0.finishedAt ?? $0.startedAt, now: now, style: style) }
        }
    }

    /// "Updated 5 minutes ago".
    static func updated(_ date: Date, now: Date, style: AutomationSentence.Style = .current) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = style.locale
        formatter.dateTimeStyle = .named
        formatter.unitsStyle = .full
        let relative = now.timeIntervalSince(date) < 60 ? L("just now") : formatter.localizedString(for: date, relativeTo: now)
        return L("Updated \(relative)")
    }

    /// "Ran today, 8:00 AM".
    static func ran(_ date: Date, now: Date, style: AutomationSentence.Style = .current) -> String {
        L("Ran \(WorkflowRunWords.day(date, now: now, style: style)), \(style.time(date))")
    }

    /// The absolute time, for the hover over `Updated …`.
    static func exactly(_ date: Date, now: Date, style: AutomationSentence.Style = .current) -> String {
        L("\(WorkflowRunWords.day(date, now: now, style: style)), \(style.time(date))")
    }

    /// The placeholder while a first run goes: "Read the inbox, step 2 of 4".
    static func progress(_ going: WorkflowLiveRuns.Summary, stepName: String?) -> String {
        if going.isWaitingOnYou { return L("Waiting on you") }
        guard going.stepCount > 0 else { return L("Starting") }
        guard let stepName, !stepName.isEmpty else { return L("Running, step \(going.step) of \(going.stepCount)") }
        return L("\(stepName), step \(going.step) of \(going.stepCount)")
    }

    /// The agent named by most of the steps, ties going to the first.
    /// Tool steps name an agent by id; agent steps by requirement.
    static func agentName(_ definition: WorkflowDefinition, name: (String) -> String?) -> String? {
        var counts: [String: Int] = [:]
        var order: [String] = []
        func count(_ ref: String?) {
            guard let ref, let resolved = name(ref), !resolved.isEmpty else { return }
            if counts[resolved] == nil { order.append(resolved) }
            counts[resolved, default: 0] += 1
        }
        func visit(_ node: WorkflowNode) {
            switch node.kind {
            case .tool(let spec): count(spec.tool.agent)
            case .agent(let spec): count(spec.requirement.name)
            case .map(let spec): visit(spec.body(parentID: node.id))
            default: break
            }
        }
        definition.nodes.forEach(visit)
        var best: String?
        for candidate in order where best.map({ counts[candidate, default: 0] > counts[$0, default: 0] }) ?? true {
            best = candidate
        }
        return best
    }

    /// A step's agent (teammate template id, agent id, or name) as the
    /// person knows it.
    @MainActor
    static func liveAgentName(_ ref: String) -> String? {
        if let agent = WorkflowStepAgent.resolve(ref, in: AgentManager.shared.agents) { return agent.displayName }
        return UUID(uuidString: ref) == nil ? ref : nil
    }
}

@MainActor
final class HomeWidgetModel: ObservableObject {
    static let shared = HomeWidgetModel()

    /// Enough settled runs for a widget's state and the longest chart over
    /// runs.
    nonisolated static let runLimit = WorkflowWidget.maximumRuns + 10

    /// Settled runs by workflow, newest first, tests left out: the newest
    /// `runLimit` of the workflow, plus the newest `runLimit` each tracked
    /// widget started, so a quiet widget beside busy ones keeps its own.
    @Published private(set) var runs: [UUID: [WorkflowRun]] = [:]
    private var tracked: Set<UUID> = []
    private var trackedWidgets: Set<UUID> = []
    private var cancellables: Set<AnyCancellable> = []

    init() {
        NotificationCenter.default.publisher(for: .workflowRunFinished)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self, let runID = note.userInfo?["runID"] as? UUID,
                    let run = WorkflowRunStore.shared.run(id: runID)
                else { return }
                take(run)
            }
            .store(in: &cancellables)
    }

    /// Starts keeping `ids` current; ids already kept are left alone.
    func track(_ ids: [UUID]) {
        let fresh = ids.filter { !tracked.contains($0) }
        guard !fresh.isEmpty else { return }
        tracked.formUnion(fresh)
        for id in fresh {
            Task { [weak self] in
                let loaded = await WorkflowRunStore.shared.loadRuns(
                    workflowID: id, limit: Self.runLimit, includeTests: false)
                self?.merge(loaded, into: id)
            }
        }
    }

    /// Starts keeping the placed widgets' own runs too, and their workflows'.
    func track(_ entries: [HomeBoardEntry]) {
        track(entries.map(\.workflowID))
        let fresh = entries.filter { !trackedWidgets.contains($0.id) }
        guard !fresh.isEmpty else { return }
        trackedWidgets.formUnion(fresh.map(\.id))
        for entry in fresh {
            Task { [weak self] in
                let loaded = await WorkflowRunStore.shared.loadRuns(
                    widgetInstanceID: entry.id, workflowID: entry.workflowID, limit: Self.runLimit)
                self?.merge(loaded, into: entry.workflowID)
            }
        }
    }

    /// Whether a widget scoped to `scope` may show `run`: not a test, not a
    /// step of another workflow, not one a teammate or guest asked for
    /// through a shared agent, and made with every value in `scope`.
    nonisolated static func shows(_ run: WorkflowRun, scope: [String: JSONValue]) -> Bool {
        matches(caller: run.caller, input: run.input, scope: scope)
    }

    nonisolated static func matches(caller: WorkflowCaller, input: JSONValue, scope: [String: JSONValue]) -> Bool {
        guard caller.kind != .test, caller.kind != .workflow, caller.onBehalfOf == nil else { return false }
        guard !scope.isEmpty else { return true }
        let given = input.objectValue ?? [:]
        return scope.allSatisfy { given[$0.key] == $0.value }
    }

    /// The runs a widget scoped to `scope` shows, newest first.
    func runs(for workflowID: UUID, scope: [String: JSONValue]) -> [WorkflowRun] {
        (runs[workflowID] ?? []).filter { Self.shows($0, scope: scope) }
    }

    /// The state of a widget of `workflow` scoped to `scope`, with its run
    /// going now when there is one.
    func state(for workflow: InstalledWorkflow, scope: [String: JSONValue], live: WorkflowLiveRuns) -> HomeWidgetState {
        HomeWidgetState.make(
            needsSetup: workflow.needsSetup,
            going: live.going(of: workflow.id).first { Self.matches(caller: $0.caller, input: $0.input, scope: scope) },
            runs: runs(for: workflow.id, scope: scope))
    }

    private var shapeChecked: [(widget: WorkflowWidget, drawable: Bool)] = []

    /// Whether a stored widget may be drawn: this build's catalog and a
    /// shape that holds. One that fails gets the Last result card.
    func isDrawable(_ widget: WorkflowWidget) -> Bool {
        if let known = shapeChecked.first(where: { $0.widget == widget }) { return known.drawable }
        let drawable = widget.isDrawable && WidgetValidator.shapeIssues(widget).isEmpty
        shapeChecked.append((widget, drawable))
        if shapeChecked.count > 64 { shapeChecked.removeFirst() }
        return drawable
    }

    /// The earlier good results a chart over runs reads, oldest first,
    /// ending with `shown`.
    func earlierRuns(
        for workflowID: UUID, scope: [String: JSONValue], count: Int, upTo shown: WorkflowRun?
    ) -> [WorkflowRun] {
        guard count > 0 else { return [] }
        let good = Self.settled(runs(for: workflowID, scope: scope)).filter { $0.status == .completed }
        let start = shown.flatMap { run in good.firstIndex { $0.id == run.id } } ?? 0
        return Array(good.dropFirst(start).prefix(count)).reversed()
    }

    private func take(_ run: WorkflowRun) {
        guard tracked.contains(run.workflowID), !run.isTest else { return }
        merge([run], into: run.workflowID)
    }

    func merge(_ incoming: [WorkflowRun], into workflowID: UUID) {
        var byID = Dictionary((runs[workflowID] ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for run in incoming where !run.isTest { byID[run.id] = run }
        let merged = Self.kept(byID.values.sorted { $0.startedAt > $1.startedAt }, widgets: trackedWidgets)
        if merged != runs[workflowID] { runs[workflowID] = merged }
    }

    /// `newestFirst` cut to the newest `runLimit`, keeping as well the
    /// newest `runLimit` started by each of `widgets`.
    nonisolated static func kept(_ newestFirst: [WorkflowRun], widgets: Set<UUID>) -> [WorkflowRun] {
        var perWidget: [UUID: Int] = [:]
        return newestFirst.enumerated().compactMap { index, run in
            var ownedByWidget = false
            if let widget = run.caller.widgetInstanceID, widgets.contains(widget) {
                let count = perWidget[widget, default: 0]
                perWidget[widget] = count + 1
                ownedByWidget = count < runLimit
            }
            return index < runLimit || ownedByWidget ? run : nil
        }
    }

    /// Runs that ended in a result or a failure, newest first.
    nonisolated static func settled(_ runs: [WorkflowRun]) -> [WorkflowRun] {
        runs.filter { !$0.isTest && $0.status.isTerminal && $0.status != .cancelled }
            .sorted { ($0.finishedAt ?? $0.startedAt) > ($1.finishedAt ?? $1.startedAt) }
    }
}
