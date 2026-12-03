//
//  HomeDayOne.swift
//  osaurus
//
//  Home on a fresh install: numbered steps under Needs you, from meeting
//  the team in chat to a first workflow of the person's own. The workflow
//  steps are the Get Started card's, read from the same saved state; each
//  leaves the list when it actually happens, never on a click.
//

import Combine
import SwiftUI

struct HomeDayOne: Equatable {
    /// Where the chat walkthrough stands, for the Meet your team row.
    enum MeetTeam: Equatable {
        /// Never armed (Skip setup, Keep my setup) or finished.
        case hidden
        case start
        /// Started and not finished; its chat still exists.
        case resume
    }

    enum Step: Hashable, Identifiable {
        case meetTeam(resumes: Bool)
        case tryOne(UUID)
        /// Runs the starter widgets on the board, in board order.
        case fillBoard([UUID])
        case automate(UUID)
        case create

        var id: String {
            switch self {
            case .meetTeam: return "meetTeam"
            case .tryOne: return "tryOne"
            case .fillBoard: return "fillBoard"
            case .automate: return "automate"
            case .create: return "create"
            }
        }
    }

    var steps: [Step] = []

    /// Home greets a newcomer while any step is left.
    var isActive: Bool { !steps.isEmpty }

    /// The workflow steps come from the Get Started card unless it was
    /// hidden or there is no workflow yet; the Store step never shows here.
    /// `canAutomate` says whether a workflow has an automation to offer.
    /// With starter widgets on the board, trying a first workflow becomes
    /// filling the board.
    static func make(
        meetTeam: MeetTeam,
        getStarted: WorkflowsGetStartedModel,
        hasWorkflows: Bool,
        dismissed: Bool,
        boardStarters: [UUID] = [],
        canAutomate: (UUID) -> Bool
    ) -> HomeDayOne {
        var steps: [Step] = []
        switch meetTeam {
        case .hidden: break
        case .start: steps.append(.meetTeam(resumes: false))
        case .resume: steps.append(.meetTeam(resumes: true))
        }
        if hasWorkflows, !dismissed {
            let done = getStarted.done
            if !done.contains(.tryOne) {
                if !boardStarters.isEmpty {
                    steps.append(.fillBoard(boardStarters))
                } else if let id = getStarted.tryWorkflowID {
                    steps.append(.tryOne(id))
                }
            }
            if !done.contains(.automate), let id = getStarted.automateWorkflowID, canAutomate(id) {
                steps.append(.automate(id))
            }
            if !done.contains(.create) { steps.append(.create) }
        }
        return HomeDayOne(steps: steps)
    }

    @MainActor
    static func meetTeam(_ run: OnboardingFirstRun) -> MeetTeam {
        if run.resumableSessionId != nil { return .resume }
        return run.isWaitingOnHome ? .start : .hidden
    }

    /// Replaced by "Good morning" and the like after day one.
    static var greeting: String { L("Welcome to Osaurus") }

    static func statusLine(steps: Int) -> String {
        L("Your team is set up. \(steps) things to get started.")
    }

    /// The suggested automation as a sentence: "Every weekday at 8:00 AM".
    static func automationSentence(_ kind: AutomationPresets.Kind) -> String {
        let phrase = WorkflowsGetStartedModel.phrase(kind)
        guard let first = phrase.first else { return phrase }
        return String(first).uppercased() + phrase.dropFirst()
    }
}

// MARK: - Live

@MainActor
final class HomeDayOneModel: ObservableObject {
    static let shared = HomeDayOneModel()

    @Published private(set) var dayOne = HomeDayOne()

    private let installed: InstalledWorkflowStore
    private let drafts: WorkflowDraftStore
    private let overview: WorkflowsOverviewModel
    private let onboarding: OnboardingFirstRun
    private let defaults: UserDefaults
    private let board: HomeBoardStore
    private let preferences: HomePreferences
    private var cancellables: Set<AnyCancellable> = []
    private var recomputeScheduled = false

    init(
        installed: InstalledWorkflowStore = .shared,
        drafts: WorkflowDraftStore = .shared,
        overview: WorkflowsOverviewModel? = nil,
        onboarding: OnboardingFirstRun = .shared,
        defaults: UserDefaults = .standard,
        board: HomeBoardStore = .shared,
        preferences: HomePreferences = .shared
    ) {
        self.installed = installed
        self.drafts = drafts
        self.overview = overview ?? HomeNeedsYouModel.shared.overview
        self.onboarding = onboarding
        self.defaults = defaults
        self.board = board
        self.preferences = preferences
        let changes: [AnyPublisher<Void, Never>] = [
            installed.$workflows.map { _ in () }.eraseToAnyPublisher(),
            drafts.$drafts.map { _ in () }.eraseToAnyPublisher(),
            board.$entries.map { _ in () }.eraseToAnyPublisher(),
            preferences.$hidden.map { _ in () }.eraseToAnyPublisher(),
            self.overview.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            // UserDefaults posts on whichever thread wrote the value.
            NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
                .receive(on: DispatchQueue.main).map { _ in () }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: OnboardingFirstRun.stateChanged)
                .receive(on: DispatchQueue.main).map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(changes)
            .sink { [weak self] in self?.scheduleRecompute() }
            .store(in: &cancellables)
        recompute()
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

    func recompute() {
        let dismissed = defaults.bool(forKey: WorkflowsGetStartedStore.dismissedKey)
        let getStarted = WorkflowsGetStartedModel.current(
            remembered: WorkflowsGetStartedStore.remembered(defaults), dismissed: dismissed,
            overview: overview, installed: installed, drafts: drafts)
        // A step done stays done, as on the card.
        if !getStarted.newlyDone.isEmpty { WorkflowsGetStartedStore.remember(getStarted.newlyDone, defaults) }
        let next = HomeDayOne.make(
            meetTeam: HomeDayOne.meetTeam(onboarding), getStarted: getStarted,
            hasWorkflows: !installed.workflows.isEmpty, dismissed: dismissed,
            boardStarters: boardStarters(),
            canAutomate: { [installed] id in
                installed.workflow(id: id).flatMap(WorkflowsGetStartedModel.suggestedPreset) != nil
            })
        if next != dayOne { dayOne = next }
    }

    /// The starter workflows on a shown board, in board order.
    private func boardStarters() -> [UUID] {
        guard preferences.isShown(.board) else { return [] }
        let starters = Set(HomeBoardStarters.templateIDs)
        return board.entries.compactMap { entry in
            installed.workflow(id: entry.workflowID).flatMap { starters.contains($0.templateID) ? $0.id : nil }
        }
    }
}

// MARK: - Acting

@MainActor
enum HomeDayOneActions {
    static func perform(_ step: HomeDayOne.Step, in windowState: ChatWindowState) {
        switch step {
        case .meetTeam:
            OnboardingFirstRun.shared.startFromHome(in: windowState)
        case .tryOne(let id):
            guard let workflow = InstalledWorkflowStore.shared.workflow(id: id) else { return }
            switch WorkflowRunStarter.runOrSetUp(workflow, windowAgent: windowState.agentId) {
            case .setUp:
                ManagementStateManager.shared.pendingSetupSubject = .workflow(.setup(workflow))
                windowState.showWorkflowsHome()
            case .played(.started(let runID)):
                windowState.workflowsSpotlightRunID = runID
                windowState.showWorkflowsHome()
            case .played(.needsInput), .played(.blocked):
                WorkflowRunLauncher.openTab(workflowID: workflow.id, agentId: windowState.agentId)
            }
        case .fillBoard(let ids):
            HomeBoardFiller.shared.fill(ids, in: windowState)
        case .automate(let id):
            guard let workflow = InstalledWorkflowStore.shared.workflow(id: id),
                let preset = WorkflowsGetStartedModel.suggestedPreset(workflow)
            else { return }
            WorkflowAutomationPresetAction.perform(
                preset.kind, for: workflow, onClose: {},
                onOpenPage: { intent in windowState.showWorkflowAutomation(workflowID: workflow.id, intent: intent) })
        case .create:
            windowState.showNewWorkflow()
        }
    }
}

/// Runs the board's starter workflows one after another, each once the
/// one before has finished, so a local model is not loaded four times at
/// once. One that needs setup or input is skipped; when every one does,
/// the first one's setup opens instead.
@MainActor
final class HomeBoardFiller {
    static let shared = HomeBoardFiller()
    private var task: Task<Void, Never>?

    func fill(_ ids: [UUID], in windowState: ChatWindowState) {
        guard task == nil else { return }
        let workflows = ids.compactMap(InstalledWorkflowStore.shared.workflow(id:))
        let ready = workflows.filter { !$0.needsSetup }
        guard !ready.isEmpty else {
            if let first = workflows.first { HomeWidgetRunner.run(first, in: windowState) }
            return
        }
        let agent = windowState.agentId
        task = Task { [weak self] in
            for workflow in ready {
                guard !Task.isCancelled,
                    case .started(let runID) = WorkflowRunStarter.play(workflow, windowAgent: agent)
                else { continue }
                await Self.finish(of: runID)
            }
            self?.task = nil
        }
    }

    private static func finish(of runID: UUID) async {
        let finished = NotificationCenter.default.notifications(named: .workflowRunFinished)
        if WorkflowRunStore.shared.run(id: runID)?.status.isTerminal == true { return }
        for await note in finished where note.userInfo?["runID"] as? UUID == runID { return }
    }
}

// MARK: - Row

struct HomeDayOneRow: View {
    @Environment(\.theme) private var theme
    let step: HomeDayOne.Step
    let number: Int
    let isNext: Bool
    let perform: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: theme.space.s12) {
            Text(verbatim: "\(number)")
                .font(SettingsFont.chip.monospacedDigit())
                .foregroundStyle(theme.text.inverse)
                .frame(width: theme.space.s24, height: theme.space.s24)
                .background(Circle().fill(theme.text.primary))
                .accessibilityLabel(Text(verbatim: L("Step \(number)")))
            SettingsRowText(compact: true) {
                Text(verbatim: title)
            } description: {
                Text(verbatim: detail)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            SettingsButton(isNext ? .primary : .secondary, buttonTitle, size: .compact, verbatim: true) { perform() }
                .fixedSize()
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s12)
        .accessibilityElement(children: .contain)
    }

    private var workflow: InstalledWorkflow? {
        switch step {
        case .tryOne(let id), .automate(let id): return InstalledWorkflowStore.shared.workflow(id: id)
        case .meetTeam, .fillBoard, .create: return nil
        }
    }

    private var title: String {
        switch step {
        case .meetTeam: return L("Meet your team")
        case .tryOne: return L("Try your first workflow")
        case .fillBoard: return L("Fill your board")
        case .automate: return L("Let \(workflow?.name ?? "") run on its own")
        case .create: return L("Describe your own")
        }
    }

    private var detail: String {
        switch step {
        case .meetTeam:
            return L("Say hello to Osaurus and pick a teammate to start with.")
        case .tryOne:
            guard let workflow else { return "" }
            guard !workflow.needsSetup else {
                return workflow.summary ?? L("Run \(workflow.name) and see what it makes for you.")
            }
            return L("\(workflow.name) is ready. The first run asks for access to what it reads.")
        case .fillBoard:
            return L("Run your starter widgets once. The first run asks for access to what each one reads.")
        case .automate:
            guard let preset = workflow.flatMap(WorkflowsGetStartedModel.suggestedPreset) else { return "" }
            let when = HomeDayOne.automationSentence(preset.kind)
            return L("\(when). You can change it or turn it off anytime.")
        case .create:
            return L("Say what you want done and Osaurus builds the workflow.")
        }
    }

    private var buttonTitle: String {
        switch step {
        case .meetTeam(let resumes): return resumes ? L("Continue") : L("Start")
        case .tryOne:
            if let workflow, workflow.needsSetup { return L("Set Up \(workflow.name)") }
            return L("Run it")
        case .fillBoard: return L("Fill my board")
        case .automate: return L("Turn it on")
        case .create: return L("New workflow")
        }
    }
}
