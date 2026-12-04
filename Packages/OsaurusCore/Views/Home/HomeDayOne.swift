//
//  HomeDayOne.swift
//  osaurus
//
//  Home ▸ Getting started: the Get Started card's workflow steps, read
//  from the same saved state, once the Start card has ended. Each leaves
//  the list when it actually happens, never on a click; Hide puts the
//  whole section away, and Customize Home brings it back.
//

import Combine
import SwiftUI

struct HomeDayOne: Equatable {
    enum Step: Hashable, Identifiable {
        case tryOne(UUID)
        case automate(UUID)
        case create

        var id: String {
            switch self {
            case .tryOne: return "tryOne"
            case .automate: return "automate"
            case .create: return "create"
            }
        }
    }

    var steps: [Step] = []

    var isActive: Bool { !steps.isEmpty }

    /// The steps come from the Get Started card unless it was hidden or
    /// there is no workflow yet; the Store step never shows here.
    /// `canAutomate` says whether a workflow has an automation to offer.
    static func make(
        getStarted: WorkflowsGetStartedModel,
        hasWorkflows: Bool,
        dismissed: Bool,
        canAutomate: (UUID) -> Bool
    ) -> HomeDayOne {
        guard hasWorkflows, !dismissed else { return HomeDayOne() }
        var steps: [Step] = []
        let done = getStarted.done
        if !done.contains(.tryOne), let id = getStarted.tryWorkflowID {
            steps.append(.tryOne(id))
        }
        if !done.contains(.automate), let id = getStarted.automateWorkflowID, canAutomate(id) {
            steps.append(.automate(id))
        }
        if !done.contains(.create) { steps.append(.create) }
        return HomeDayOne(steps: steps)
    }

    /// The suggested automation as a sentence: "Every weekday at 8:00 AM".
    static func automationSentence(_ kind: AutomationPresets.Kind) -> String {
        let phrase = WorkflowsGetStartedModel.phrase(kind)
        guard let first = phrase.first else { return phrase }
        return String(first).uppercased() + phrase.dropFirst()
    }

    /// Hide on the section, and Show Again in Customize Home. The same
    /// flag hides the Workflows page's Get Started card.
    static func setHidden(_ hidden: Bool, _ defaults: UserDefaults = .standard) {
        defaults.set(hidden, forKey: WorkflowsGetStartedStore.dismissedKey)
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
    private let defaults: UserDefaults
    private var cancellables: Set<AnyCancellable> = []
    private var recomputeScheduled = false

    init(
        installed: InstalledWorkflowStore = .shared,
        drafts: WorkflowDraftStore = .shared,
        overview: WorkflowsOverviewModel? = nil,
        defaults: UserDefaults = .standard
    ) {
        self.installed = installed
        self.drafts = drafts
        self.overview = overview ?? HomeNeedsYouModel.shared.overview
        self.defaults = defaults
        let changes: [AnyPublisher<Void, Never>] = [
            installed.$workflows.map { _ in () }.eraseToAnyPublisher(),
            drafts.$drafts.map { _ in () }.eraseToAnyPublisher(),
            self.overview.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            // UserDefaults posts on whichever thread wrote the value.
            NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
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
            getStarted: getStarted,
            hasWorkflows: !installed.workflows.isEmpty, dismissed: dismissed,
            canAutomate: { [installed] id in
                installed.workflow(id: id).flatMap(WorkflowsGetStartedModel.suggestedPreset) != nil
            })
        if next != dayOne { dayOne = next }
    }
}

// MARK: - Acting

@MainActor
enum HomeDayOneActions {
    static func perform(_ step: HomeDayOne.Step, in windowState: ChatWindowState) {
        switch step {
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

// MARK: - Section

/// Home ▸ Getting started, below Needs you. Hidden while empty.
struct HomeGettingStartedSection: View {
    @Environment(\.theme) private var theme
    let windowState: ChatWindowState
    @ObservedObject private var dayOne = HomeDayOneModel.shared

    var body: some View {
        let steps = dayOne.dayOne.steps
        if !steps.isEmpty {
            VStack(alignment: .leading, spacing: theme.space.s8) {
                HomeSectionHeader(title: L("Getting started")) {
                    WorkflowTextLink(title: L("Hide")) {
                        withAnimation(theme.motion.standard) { HomeDayOne.setHidden(true) }
                    }
                    .help(L("You can show it again in Customize Home."))
                }
                WorkflowRowList(items: steps) { step in
                    HomeDayOneRow(step: step, isNext: step == steps.first) {
                        HomeDayOneActions.perform(step, in: windowState)
                    }
                }
            }
            .animation(theme.motion.quick, value: steps)
        }
    }
}

// MARK: - Row

struct HomeDayOneRow: View {
    @Environment(\.theme) private var theme
    let step: HomeDayOne.Step
    let isNext: Bool
    let perform: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: theme.space.s12) {
            SettingsIconTile(icon: icon)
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
        case .create: return nil
        }
    }

    private var icon: String {
        switch step {
        case .tryOne: return "play"
        case .automate: return "clock"
        case .create: return "sparkles"
        }
    }

    private var title: String {
        switch step {
        case .tryOne: return L("Try your first workflow")
        case .automate: return L("Let \(workflow?.name ?? "") run on its own")
        case .create: return L("Describe your own")
        }
    }

    private var detail: String {
        switch step {
        case .tryOne:
            guard let workflow else { return "" }
            guard !workflow.needsSetup else {
                return workflow.summary ?? L("Run \(workflow.name) and see what it makes for you.")
            }
            return L("\(workflow.name) is ready. The first run asks for access to what it reads.")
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
        case .tryOne:
            if let workflow, workflow.needsSetup { return L("Set Up \(workflow.name)") }
            return L("Run it")
        case .automate: return L("Turn it on")
        case .create: return L("New workflow")
        }
    }
}
