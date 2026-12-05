//
//  HomeFirstRun.swift
//  osaurus
//
//  Home's Start card on a fresh install: whether it is up, what was tried,
//  and the steps of one try. The person picks a task, hears what it reads
//  and where the answer is written, allows it, and watches the widget fill
//  in; the agent that did it is introduced after. Nothing is scheduled,
//  sent or changed along the way.
//

import Combine
import Foundation

// MARK: - Store

/// Whether the Start card is up, saved on this Mac. Armed when setup
/// finishes on a fresh install (or Classic's Add starter team) and ended
/// by Done, Skip for now, or Ask a question. Customize Home's Show Again
/// puts it back.
@MainActor
final class HomeFirstRunStore: ObservableObject {
    static let shared = HomeFirstRunStore()

    static let pendingKey = "home.firstRun.pending"
    static let triedKey = "home.firstRun.tried"
    static let endingKey = "home.firstRun.ending"
    static let skippedToCloudKey = "home.firstRun.skippedToCloud"

    enum Ending: String, Sendable {
        /// Done, after a first task finished.
        case finished
        /// Skip for now, before any task finished.
        case skipped
        /// Ask a question, which opens a chat with Osaurus.
        case asked
        /// Setup made no agent a task needs.
        case unavailable
    }

    @Published private(set) var isPending: Bool
    /// The first tasks that finished, in order.
    @Published private(set) var tried: [FirstTask]

    private let defaults: UserDefaults
    private let releaseStarters: @MainActor (_ seed: Bool) -> Void

    init(
        defaults: UserDefaults = .standard,
        releaseStarters: (@MainActor (_ seed: Bool) -> Void)? = nil
    ) {
        self.defaults = defaults
        self.releaseStarters = releaseStarters ?? { SpaceBoardStore.shared.releaseStarters(seed: $0) }
        isPending = defaults.bool(forKey: Self.pendingKey)
        tried = (defaults.stringArray(forKey: Self.triedKey) ?? []).compactMap(FirstTask.init(rawValue:))
    }

    var ending: Ending? { defaults.string(forKey: Self.endingKey).flatMap(Ending.init(rawValue:)) }

    /// The task the person started with, for ordering suggestions.
    var firstTried: FirstTask? { tried.first }

    /// Skip setup started this Mac on Osaurus Cloud, which nothing on
    /// screen chose.
    var skippedToCloud: Bool { defaults.bool(forKey: Self.skippedToCloudKey) }

    func noteSkippedToCloud() {
        defaults.set(true, forKey: Self.skippedToCloudKey)
    }

    /// Puts the card up. Before the team is seeded, so the starter widgets
    /// wait from the start.
    func arm() {
        defaults.set(true, forKey: Self.pendingKey)
        defaults.removeObject(forKey: Self.endingKey)
        isPending = true
    }

    func noteTried(_ task: FirstTask) {
        guard !tried.contains(task) else { return }
        tried.append(task)
        defaults.set(tried.map(\.rawValue), forKey: Self.triedKey)
    }

    /// Takes the card down. With nothing tried, the starter widgets join
    /// Home as they would have.
    func end(_ ending: Ending) {
        guard isPending else { return }
        isPending = false
        defaults.removeObject(forKey: Self.pendingKey)
        defaults.set(ending.rawValue, forKey: Self.endingKey)
        releaseStarters(tried.isEmpty)
        OnboardingTelemetry.startCardEnded(via: ending, tried: tried.count)
    }
}

// MARK: - Upgrade

/// Builds before Home ran the first task as a chat walkthrough. One armed
/// and never started, or started and left unfinished, ends quietly and the
/// Start card takes its place. A finished one, exploring or not, stays.
/// Once, at launch, before Home draws, and only after setup is done.
@MainActor
enum HomeFirstRunUpgrade {
    static let doneKey = "home.firstRun.migratedWalkthrough"

    /// Whether the Start card went up.
    @discardableResult
    static func moveWalkthroughToStartCard(
        defaults: UserDefaults = .standard, plans: OnboardingPlanStore = .shared, card: HomeFirstRunStore = .shared,
        planEnded: () -> Void = { OnboardingFirstRun.shared.forgetCachedPlan() }
    ) -> Bool {
        guard !defaults.bool(forKey: doneKey), !OnboardingService.shouldShowOnboarding(in: defaults) else { return false }
        defaults.set(true, forKey: doneKey)
        let armed = defaults.bool(forKey: OnboardingFirstRun.openingPendingKey)
        let unfinished = plans.load().flatMap { $0.isFinished ? nil : $0 }
        guard armed || unfinished != nil else { return false }
        defaults.removeObject(forKey: OnboardingFirstRun.openingPendingKey)
        if var plan = unfinished {
            plan.finish(.dismissed)
            plans.save(plan)
            planEnded()
        }
        guard !card.isPending, card.ending == nil else { return false }
        card.arm()
        return true
    }
}

// MARK: - Where it runs

/// Where Home's runs write their answers, from the default model: the
/// same states the chat's first run reads, without a chat.
@MainActor
enum HomeFirstRunBrain {
    static func current() -> OnboardingBrainState {
        let model = ChatConfigurationStore.load().defaultModel ?? DefaultAgentConfigurationStore.load().defaultModel
        let items = ModelPickerItemCache.shared.items
        let pending = LocalSetupBridge.isPending(model, availableIds: items.map(\.id))
        let source: OnboardingBrainState.Inputs.Source
        if pending {
            source =
                LocalSetupBridge.standIn(for: model, items: items) != nil
                ? .remote(providerName: OnboardingBrainState.osaurusCloudName, isOsaurusRouter: true) : .none
        } else if let model, !model.isEmpty {
            switch items.first(where: { $0.id == model })?.source {
            case .local: source = .local(modelName: model)
            case .foundation: source = .foundation
            case .remote(let name, let providerId):
                source = .remote(
                    providerName: name, isOsaurusRouter: providerId == RemoteProviderManager.osaurusRouterProviderId)
            case .imageGeneration: source = .none
            case nil:
                // The picker has not loaded yet; the catalog still knows a
                // model on this Mac.
                source =
                    SetupChecker.isLocalModel(model, catalog: ConfigModelReference.liveCatalog())
                    ? .local(modelName: model) : .none
            }
        } else {
            source = .none
        }
        let memory = SystemMonitorService.shared.totalMemoryGB
        return OnboardingBrainState.resolve(
            .init(
                pendingLocalDownload: pending, source: source, cloudPending: OnboardingBrainPin.cloudPending,
                isCompatible: { name in
                    ModelManager.findInstalledMLXModelFromCache(named: name)?.compatibility(totalMemoryGB: memory)
                        == .compatible
                }))
    }

    /// "Runs on this Mac", "Uses Osaurus Cloud"; nil while nothing answers.
    static func line(_ brain: OnboardingBrainState, offline: Bool) -> String? {
        switch brain.runLocation(offline: offline) {
        case .thisMac, .thisMacOffline: return L("Runs on this Mac")
        case .provider(let name): return L("Uses \(name)")
        case nil: return nil
        }
    }

    /// Said on the card after Skip setup put the person on Osaurus Cloud,
    /// so the cloud and its credit are never a surprise. The credit is
    /// named only while the claim has not been refused.
    static func skippedToCloudNotice(
        _ brain: OnboardingBrainState, skippedToCloud: Bool, credit: WelcomeCreditService.Resolution?
    ) -> String? {
        guard skippedToCloud, brain == .provider(OnboardingBrainState.osaurusCloudName) else { return nil }
        if credit == nil || credit == .granted {
            return L(
                "You're on Osaurus Cloud, with free credit to start. What you ask is sent there to be answered, or you can keep everything on this Mac."
            )
        }
        return L("You're on Osaurus Cloud. What you ask is sent there to be answered, or you can keep everything on this Mac.")
    }

    /// Said before the access step of a task that reads personal data on
    /// a provider.
    static func disclosure(_ brain: OnboardingBrainState, task: FirstTask) -> String? {
        guard task.readsPersonalData, let provider = brain.disclosedProvider else { return nil }
        return String(format: L("What it reads is sent to %@ to write the answer."), provider)
    }
}

// MARK: - One try

@MainActor
final class HomeFirstRunModel: ObservableObject {
    static let shared = HomeFirstRunModel()

    enum Phase: Equatable {
        case choose
        /// What it reads, never does, and where it runs; then Allow.
        case access(FirstTask)
        /// macOS did not allow it.
        case denied(FirstTask)
        /// A run of `workflowID` is going or failed; `task` is the first
        /// task it belongs to (a Try next run belongs to the task before).
        case running(FirstTask, workflowID: UUID, isNext: Bool)
        /// It finished: the result, the agent, and what to try next.
        case done(FirstTask, workflowID: UUID, isNext: Bool)
    }

    @Published private(set) var phase: Phase = .choose
    @Published private(set) var isRequesting = false
    @Published var showsMore = false
    @Published var topic = ""
    /// Why the last start did not happen. Already localized.
    @Published private(set) var problem: String?
    @Published private(set) var readiness: [FirstTask: FirstTaskReadiness] = [:]
    @Published private(set) var brain: OnboardingBrainState = .none
    @Published private(set) var available: [FirstTask] = []

    let store: HomeFirstRunStore
    var access: FirstTaskAccess = .live
    var agents: () -> [Agent] = { AgentManager.shared.agents }
    /// By template id, and by the installed copy's own id.
    var workflow: (UUID) -> InstalledWorkflow? = { InstalledWorkflowStore.shared.workflow(templateID: $0) }
    var installed: (UUID) -> InstalledWorkflow? = { InstalledWorkflowStore.shared.workflow(id: $0) }
    var start: (InstalledWorkflow, [String: JSONValue], UUID) -> WorkflowRunStarter.Outcome = {
        HomeWidgetRunner.run($0, inputs: $1, windowAgent: $2)
    }
    var addToHome: (InstalledWorkflow) -> Void = { workflow in
        let entry = HomeBoardStarters.firstEntry(workflow)
        SpaceBoardStore.shared.add(entry.workflowID, widgetID: entry.widgetID, size: entry.size, to: .home)
    }
    var lookupRun: (UUID) -> WorkflowRun? = { WorkflowRunStore.shared.run(id: $0) }
    /// (task, its workflow, the window's agent, the model is downloading).
    var computeReadiness: (FirstTask, InstalledWorkflow, UUID, Bool) -> FirstTaskReadiness = {
        task, workflow, agent, downloading in
        FirstTaskReadiness.make(
            WorkflowRunStarter.setupReport(workflow, windowAgent: agent), access: task.access, downloading: downloading)
    }
    var currentBrain: () -> OnboardingBrainState = { HomeFirstRunBrain.current() }
    var welcomeCredit: () -> WelcomeCreditService.Resolution? = { WelcomeCreditService.shared.resolution }

    /// Skip setup chose Osaurus Cloud; nil otherwise.
    var skippedToCloudNotice: String? {
        HomeFirstRunBrain.skippedToCloudNotice(brain, skippedToCloud: store.skippedToCloud, credit: welcomeCredit())
    }

    /// The run the card follows, and when it started: a Retry inside the
    /// widget starts a new run of the same workflow, which counts too.
    private var startedAt: Date?
    private var shownThisLaunch = false
    private var cancellables: Set<AnyCancellable> = []

    init(store: HomeFirstRunStore = .shared, observesRuns: Bool = true) {
        self.store = store
        guard observesRuns else { return }
        NotificationCenter.default.publisher(for: .workflowRunFinished)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self, let runID = note.userInfo?["runID"] as? UUID, let run = lookupRun(runID) else { return }
                runFinished(run)
            }
            .store(in: &cancellables)
    }

    var isShown: Bool { store.isPending }

    /// The first result, the one the card marks.
    var isFirstResult: Bool {
        guard case .done(let task, _, let isNext) = phase else { return false }
        return !isNext && store.tried == [task]
    }

    // MARK: State

    /// Reads what each task needs now. Cheap enough to call when the card
    /// appears and while something it waits on is changing.
    func refresh(windowAgent: UUID) {
        let tasks = FirstTask.available(agents: agents(), workflow: workflow)
        if tasks != available { available = tasks }
        let nextBrain = currentBrain()
        if nextBrain != brain { brain = nextBrain }
        let downloading = nextBrain == .bridged || nextBrain == .downloadingLocked
        var next: [FirstTask: FirstTaskReadiness] = [:]
        for task in tasks {
            guard let installed = workflow(task.templateID) else { continue }
            next[task] = computeReadiness(task, installed, windowAgent, downloading)
        }
        if next != readiness { readiness = next }
    }

    /// Whether `refresh` should keep running: a task waits on a download,
    /// a model, or setup that may change without the card knowing.
    var waitsOnSomething: Bool { readiness.values.contains { $0 != .ready } }

    func readiness(of task: FirstTask) -> FirstTaskReadiness { readiness[task] ?? .ready }

    /// The rows arrive in a stagger the first time the card shows this
    /// launch, never again. Not published: flipping it must not redraw.
    private(set) var revealsRows = true

    func markRevealed() {
        guard revealsRows else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            self?.revealsRows = false
        }
    }

    func noteShown() {
        guard !shownThisLaunch else { return }
        shownThisLaunch = true
        OnboardingTelemetry.startCardShown(brain: brain)
    }

    // MARK: Steps

    func pick(_ task: FirstTask) {
        problem = nil
        OnboardingTelemetry.firstTaskPicked(task)
        phase = .access(task)
    }

    /// Back to the choices, from access, a refusal, or a result.
    func chooseAnother() {
        problem = nil
        startedAt = nil
        phase = .choose
    }

    /// The access step's button: asks macOS, then starts the run.
    func allowAndStart(_ task: FirstTask, windowAgent: UUID) async {
        guard !isRequesting, phase == .access(task) else { return }
        if task.access == .topic, cleanedTopic.isEmpty { return }
        problem = nil
        isRequesting = true
        let granted = await access.request(task.access)
        isRequesting = false
        guard phase == .access(task) else { return }
        OnboardingTelemetry.firstTaskAccess(task, granted: granted)
        guard granted else {
            // A cancelled project panel is not a refusal: the step stays.
            if task.refusal != nil { phase = .denied(task) }
            return
        }
        begin(task, templateID: task.templateID, isNext: false, windowAgent: windowAgent)
    }

    /// One of the result's Try next items, on the same card.
    func tryNext(_ next: FirstTask.Next, after task: FirstTask, windowAgent: UUID) {
        begin(task, templateID: next.templateID, isNext: true, windowAgent: windowAgent)
    }

    private func begin(_ task: FirstTask, templateID: UUID, isNext: Bool, windowAgent: UUID) {
        guard let installed = workflow(templateID) else {
            problem = L("This isn't installed anymore.")
            return
        }
        let inputs: [String: JSONValue] = task.access == .topic && !isNext ? ["topic": .string(cleanedTopic)] : [:]
        let started = Date()
        switch start(installed, inputs, windowAgent) {
        case .started:
            startedAt = started
            phase = .running(task, workflowID: installed.id, isNext: isNext)
        case .blocked:
            problem = L("\(installed.name) needs setting up first.")
        case .needsInput:
            problem = L("\(installed.name) needs something filled in first.")
        }
    }

    /// A run finished somewhere; the card moves on when it is the one it
    /// follows. A failed run stays on the card, where the widget explains
    /// it and offers Retry.
    func runFinished(_ run: WorkflowRun) {
        guard case .running(let task, let workflowID, let isNext) = phase, run.workflowID == workflowID,
            let startedAt, run.startedAt >= startedAt.addingTimeInterval(-1), run.status.isTerminal,
            run.status != .cancelled
        else { return }
        let completed = run.status == .completed
        OnboardingTelemetry.firstTaskFinished(task, next: isNext, completed: completed)
        guard completed else { return }
        if let installed = installed(workflowID) { addToHome(installed) }
        if !isNext { store.noteTried(task) }
        phase = .done(task, workflowID: workflowID, isNext: isNext)
    }

    var cleanedTopic: String { topic.trimmingCharacters(in: .whitespacesAndNewlines) }

    // MARK: Ending

    func skip() {
        store.end(store.tried.isEmpty ? .skipped : .finished)
        reset()
    }

    func finish() {
        store.end(.finished)
        reset()
    }

    func ask(in windowState: ChatWindowState) {
        store.end(.asked)
        reset()
        windowState.showMainSurface(.chat)
        windowState.startNewChat(with: Agent.defaultId)
    }

    /// Customize Home ▸ Getting started ▸ Show Again: the card and the
    /// Getting started steps come back.
    func showAgain(_ defaults: UserDefaults = .standard) {
        HomeDayOne.setHidden(false, defaults)
        reset()
        store.arm()
    }

    private func reset() {
        phase = .choose
        problem = nil
        topic = ""
        showsMore = false
        startedAt = nil
    }
}
