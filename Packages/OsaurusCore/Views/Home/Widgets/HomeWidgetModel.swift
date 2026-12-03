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

    /// `runs` newest first. A cancelled run changes nothing: the person
    /// stopped it, so the result before it still stands.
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
}

/// The frame's words.
enum HomeWidgetWords {
    /// "Ran today, 8:00 AM", "Running, step 2 of 4", "Failed today".
    static func status(_ state: HomeWidgetState, now: Date, style: AutomationSentence.Style = .current) -> String {
        switch state {
        case .needsSetup:
            return L("Needs setup")
        case .running(let going, _):
            if going.isWaitingOnYou { return L("Waiting for you") }
            guard going.stepCount > 0 else { return L("Starting") }
            return L("Running, step \(going.step) of \(going.stepCount)")
        case .upToDate(let run):
            return ran(run.finishedAt ?? run.startedAt, now: now, style: style)
        case .failed(let run, _):
            return L("Failed \(WorkflowRunWords.day(run.finishedAt ?? run.startedAt, now: now, style: style))")
        case .notRunYet:
            return L("Not run yet")
        }
    }

    /// "Ran today, 8:00 AM", "Ran yesterday, 8:00 AM", "Ran Friday, 4:00 PM".
    static func ran(_ date: Date, now: Date, style: AutomationSentence.Style = .current) -> String {
        L("Ran \(WorkflowRunWords.day(date, now: now, style: style)), \(style.time(date))")
    }

    /// The line under the title: the agent most of the steps run as, else
    /// the workflow when the widget's title is not its name, else nothing
    /// more than that it is a workflow.
    static func source(title: String, workflowName: String, agentName: String?) -> String {
        if let agentName, !agentName.isEmpty { return L("From \(agentName)") }
        if title != workflowName { return L("From \(workflowName)") }
        return L("Workflow")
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

    /// Enough settled runs for a widget's state and the longest history.
    static let runLimit = WorkflowWidget.maximumHistory + 10

    /// Settled runs by workflow, newest first, tests left out.
    @Published private(set) var runs: [UUID: [WorkflowRun]] = [:]
    private var tracked: Set<UUID> = []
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

    /// The state of `workflow`'s widget, with the run going now when there is one.
    func state(for workflow: InstalledWorkflow, live: WorkflowLiveRuns) -> HomeWidgetState {
        HomeWidgetState.make(
            needsSetup: workflow.needsSetup, going: live.going(of: workflow.id).first,
            runs: runs[workflow.id] ?? [])
    }

    private var shapeChecked: [(widget: WorkflowWidget, drawable: Bool)] = []

    /// Whether a stored block may be drawn: this build's catalog and a
    /// shape that holds. A block that fails gets the default card.
    func isDrawable(_ widget: WorkflowWidget) -> Bool {
        if let known = shapeChecked.first(where: { $0.widget == widget }) { return known.drawable }
        let drawable = widget.isDrawable && WidgetValidator.shapeIssues(widget).isEmpty
        shapeChecked.append((widget, drawable))
        if shapeChecked.count > 64 { shapeChecked.removeFirst() }
        return drawable
    }

    private var fitChecked: [String: Bool] = [:]

    /// Whether `run`'s output has the shape `schema` asks for now. A result
    /// from before the workflow's output changed would draw as empty.
    func fits(_ run: WorkflowRun, schema: JSONValue) -> Bool {
        let key = run.id.uuidString + schema.compactJSONString
        if let known = fitChecked[key] { return known }
        let fits = Self.fits(run.output, schema: schema)
        if fitChecked.count > 256 { fitChecked.removeAll() }
        fitChecked[key] = fits
        return fits
    }

    nonisolated static func fits(_ output: JSONValue?, schema: JSONValue) -> Bool {
        guard let output else { return false }
        return JSONSchemaValidator.validate(output, against: schema).isEmpty
    }

    /// The earlier good results a widget with `history` reads, newest first.
    func history(for workflowID: UUID, count: Int, after shown: WorkflowRun?) -> [WorkflowRun] {
        guard count > 0 else { return [] }
        let good = Self.settled(runs[workflowID] ?? []).filter { $0.status == .completed }
        let start = shown.flatMap { run in good.firstIndex { $0.id == run.id } }.map { $0 + 1 } ?? 0
        return Array(good.dropFirst(start).prefix(count))
    }

    private func take(_ run: WorkflowRun) {
        guard tracked.contains(run.workflowID), !run.isTest else { return }
        merge([run], into: run.workflowID)
    }

    private func merge(_ incoming: [WorkflowRun], into workflowID: UUID) {
        var byID = Dictionary((runs[workflowID] ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for run in incoming where !run.isTest { byID[run.id] = run }
        let merged = Array(byID.values.sorted { $0.startedAt > $1.startedAt }.prefix(Self.runLimit))
        if merged != runs[workflowID] { runs[workflowID] = merged }
    }

    /// Runs that ended in a result or a failure, newest first.
    nonisolated static func settled(_ runs: [WorkflowRun]) -> [WorkflowRun] {
        runs.filter { !$0.isTest && $0.status.isTerminal && $0.status != .cancelled }
            .sorted { ($0.finishedAt ?? $0.startedAt) > ($1.finishedAt ?? $1.startedAt) }
    }
}
