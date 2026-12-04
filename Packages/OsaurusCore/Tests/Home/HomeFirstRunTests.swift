//
//  HomeFirstRunTests.swift
//  osaurusTests
//
//  Home's Start card: the tasks an install offers, readiness from the setup
//  report, the steps of one try, how the card ends, and the starter widgets
//  waiting for it.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct HomeFirstRunTests {
    private func defaults() -> UserDefaults {
        let name = "home-first-run-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func workflow(templateID: UUID, widgets: [WorkflowWidget] = []) -> InstalledWorkflow {
        InstalledWorkflow(
            template: Template(id: templateID, name: "Task", payload: .workflow(WorkflowDefinition(widgets: widgets))),
            bindings: InstallBindings())
    }

    private func team(_ teammates: [Teammate] = Teammate.allCases) -> [Agent] {
        teammates.map { Agent(name: $0.rawValue.capitalized, sourceTemplateID: $0.templateID) }
    }

    private func run(_ workflow: InstalledWorkflow, _ status: WorkflowRunStatus, at date: Date = Date()) -> WorkflowRun {
        var run = WorkflowRun(
            workflowID: workflow.id, workflowName: workflow.name, templateID: workflow.templateID, templateVersion: 1,
            caller: WorkflowCaller(kind: .user), input: .object([:]), nodeIDs: [], startedAt: date)
        run.status = status
        return run
    }

    /// A model over installed copies of every task's workflow, with access
    /// and starting replaced.
    private func model(
        store: HomeFirstRunStore? = nil,
        granted: Bool = true,
        outcome: WorkflowRunStarter.Outcome = .started(UUID())
    ) -> (HomeFirstRunModel, [UUID: InstalledWorkflow], Box) {
        let box = Box()
        let installed = Dictionary(
            uniqueKeysWithValues: (FirstTask.allCases.map(\.templateID) + FirstTask.allCases.flatMap(\.tryNext).map(\.templateID))
                .map { ($0, workflow(templateID: $0)) })
        let model = HomeFirstRunModel(store: store ?? HomeFirstRunStore(defaults: defaults(), releaseStarters: { _ in }), observesRuns: false)
        let agents = team()
        model.agents = { agents }
        model.workflow = { installed[$0] }
        model.installed = { id in installed.values.first { $0.id == id } }
        model.access = FirstTaskAccess(
            requestPermission: { box.asked.append($0); return granted },
            isPermissionGranted: { _ in false },
            readDownloads: { granted },
            pickProjectFolder: { granted ? URL(fileURLWithPath: "/tmp/project") : nil },
            setBuilderFolder: { _ in true })
        model.start = { workflow, inputs, _ in
            box.started.append((workflow.templateID, inputs))
            return outcome
        }
        model.addToHome = { box.added.append($0.templateID) }
        model.currentBrain = { .local(comfortable: true) }
        model.computeReadiness = { _, _, _, _ in .ready }
        return (model, installed, box)
    }

    final class Box {
        var asked: [SystemPermission] = []
        var started: [(UUID, [String: JSONValue])] = []
        var added: [UUID] = []
    }

    // MARK: Tasks

    @Test func everyTaskRunsADefaultWorkflowOfItsOwnAgent() throws {
        for task in FirstTask.allCases {
            let template = try #require(
                TeamSeeder.loadBundled(Self.resource(task.templateID)), "\(task) runs a bundled default workflow")
            #expect(template.id == task.templateID)
            guard case .workflow(let definition) = template.payload else {
                Issue.record("\(task) is not a workflow")
                continue
            }
            #expect(!definition.widgets.isEmpty, "\(task)'s result shows as a widget")
        }
        #expect(FirstTask.primary + FirstTask.more == FirstTask.allCases)
    }

    @Test func tryNextNamesTheSameAgentsOtherDefaults() throws {
        for task in FirstTask.allCases {
            for next in task.tryNext {
                #expect(next.templateID != task.templateID)
                #expect(TeamSeeder.loadBundled(Self.resource(next.templateID)) != nil, "\(next.title) is a bundled default")
            }
        }
        #expect(FirstTask.seeMyDay.tryNext.map(\.templateID) == [FirstTask.Template.meetingPrep, FirstTask.Template.endOfDay])
    }

    @Test func aTaskWhoseAgentOrWorkflowIsMissingIsNotOffered() {
        let all = Dictionary(uniqueKeysWithValues: FirstTask.allCases.map { ($0.templateID, workflow(templateID: $0.templateID)) })
        #expect(FirstTask.available(agents: team(), workflow: { all[$0] }) == FirstTask.allCases)
        let noCourier = FirstTask.available(agents: team(Teammate.allCases.filter { $0 != .courier }), workflow: { all[$0] })
        #expect(!noCourier.contains(.catchUpOnEmail))
        let noBuilder = FirstTask.available(agents: team(Teammate.allCases.filter { $0 != .builder }), workflow: { all[$0] })
        #expect(!noBuilder.contains(.catchUpOnProject), "Code only on a developer Mac, where Builder exists")
        let noBrief = FirstTask.available(
            agents: team(), workflow: { $0 == FirstTask.Template.morningBrief ? nil : all[$0] })
        #expect(!noBrief.contains(.seeMyDay))
    }

    @Test func onlyTheWebLookupWaitsForNothingPersonal() {
        #expect(FirstTask.allCases.filter { !$0.readsPersonalData } == [.lookSomethingUp])
    }

    // MARK: Readiness

    private func item(
        _ kind: TemplateRequirement.Kind, blocking: Bool = true, noModel: Bool = false, title: String = "Thing"
    ) -> SetupItem {
        var item = SetupItem(
            kind: kind, severity: blocking ? .blocking : .advisory, title: title, detail: "", value: title)
        item.hasNoModel = noModel
        return item
    }

    @Test func readinessComesFromTheSetupReport() {
        let id = UUID()
        func readiness(_ items: [SetupItem], access: FirstTask.Access = .topic, downloading: Bool = false) -> FirstTaskReadiness {
            FirstTaskReadiness.make(SetupReport(subjectId: id, items: items), access: access, downloading: downloading)
        }
        #expect(readiness([]) == .ready)
        #expect(readiness([item(.model, noModel: true)]) == .noModel)
        #expect(readiness([item(.model)], downloading: true) == .waitsForDownload)
        #expect(readiness([item(.model, title: "Writer")]) == .needsSetup("Writer"))
        #expect(readiness([item(.secret, blocking: false)]) == .ready, "advisory items do not block")
    }

    @Test func whatTheAccessStepAsksForDoesNotBlockIt() {
        let id = UUID()
        let permission = SetupReport(subjectId: id, items: [item(.systemPermission)])
        #expect(FirstTaskReadiness.make(permission, access: FirstTask.seeMyDay.access, downloading: false) == .ready)
        let folder = SetupReport(subjectId: id, items: [item(.workingFolder, title: "Working folder")])
        #expect(FirstTaskReadiness.make(folder, access: .projectFolder, downloading: false) == .ready)
        #expect(FirstTaskReadiness.make(folder, access: .topic, downloading: false) == .needsSetup("Working folder"))
    }

    @Test func personalTasksWaitWhileTheModelDownloads_andTheLookupRuns() {
        let (model, _, _) = model()
        model.currentBrain = { .bridged }
        model.computeReadiness = { task, _, _, downloading in
            downloading && task.readsPersonalData ? .waitsForDownload : .ready
        }
        model.refresh(windowAgent: Agent.defaultId)
        #expect(model.readiness(of: .lookSomethingUp) == .ready)
        #expect(model.readiness(of: .seeMyDay) == .waitsForDownload)
        #expect(model.waitsOnSomething)
    }

    // MARK: Where it runs

    @Test func theWhereItRunsLine_andTheProviderDisclosure() {
        #expect(HomeFirstRunBrain.line(.local(comfortable: true), offline: false) == "Runs on this Mac")
        #expect(HomeFirstRunBrain.line(.bridged, offline: false) == "Uses Osaurus Cloud")
        #expect(HomeFirstRunBrain.line(.provider("OpenAI"), offline: false) == "Uses OpenAI")
        #expect(HomeFirstRunBrain.line(.none, offline: false) == nil)
        #expect(
            HomeFirstRunBrain.disclosure(.provider("OpenAI"), task: .seeMyDay)
                == "What it reads is sent to OpenAI to write the answer.")
        #expect(HomeFirstRunBrain.disclosure(.provider("OpenAI"), task: .lookSomethingUp) == nil)
        #expect(HomeFirstRunBrain.disclosure(.local(comfortable: true), task: .seeMyDay) == nil)
    }

    // MARK: Steps

    @Test func pickAllowRunFinish_addsTheWidgetAndCountsTheTry() async {
        let (model, installed, box) = model()
        model.pick(.seeMyDay)
        #expect(model.phase == .access(.seeMyDay))
        await model.allowAndStart(.seeMyDay, windowAgent: Agent.defaultId)
        #expect(box.asked == [.calendar, .reminders, .automationMail], "every dialog the run raises, before it runs")
        let brief = installed[FirstTask.Template.morningBrief]!
        #expect(box.started.map(\.0) == [FirstTask.Template.morningBrief])
        #expect(model.phase == .running(.seeMyDay, workflowID: brief.id, isNext: false))

        model.runFinished(run(brief, .completed))
        #expect(model.phase == .done(.seeMyDay, workflowID: brief.id, isNext: false))
        #expect(box.added == [FirstTask.Template.morningBrief])
        #expect(model.store.tried == [.seeMyDay])
        #expect(model.isFirstResult)
    }

    @Test func aFailedRunStaysOnTheCard_andARetryThatCompletesCounts() async {
        let (model, installed, _) = model()
        model.pick(.catchUpOnEmail)
        await model.allowAndStart(.catchUpOnEmail, windowAgent: Agent.defaultId)
        let triage = installed[FirstTask.Template.mailTriage]!
        model.runFinished(run(triage, .failed))
        #expect(model.phase == .running(.catchUpOnEmail, workflowID: triage.id, isNext: false))
        model.runFinished(run(triage, .completed))
        #expect(model.phase == .done(.catchUpOnEmail, workflowID: triage.id, isNext: false))
    }

    @Test func anOlderRunOrAnotherWorkflowDoesNotMoveTheCard() async {
        let (model, installed, _) = model()
        model.pick(.seeMyDay)
        await model.allowAndStart(.seeMyDay, windowAgent: Agent.defaultId)
        let brief = installed[FirstTask.Template.morningBrief]!
        model.runFinished(run(brief, .completed, at: Date().addingTimeInterval(-600)))
        model.runFinished(run(installed[FirstTask.Template.mailTriage]!, .completed))
        #expect(model.phase == .running(.seeMyDay, workflowID: brief.id, isNext: false))
    }

    @Test func aRefusalIsCalm_andLeadsBack() async {
        let (model, _, box) = model(granted: false)
        model.pick(.seeMyDay)
        await model.allowAndStart(.seeMyDay, windowAgent: Agent.defaultId)
        #expect(model.phase == .denied(.seeMyDay))
        #expect(box.started.isEmpty)
        #expect(!box.asked.contains(.automationMail), "a refused required permission stops before the optional one")
        model.chooseAnother()
        #expect(model.phase == .choose)
    }

    @Test func aCancelledProjectPanelStaysOnTheAccessStep() async {
        let (model, _, box) = model(granted: false)
        model.pick(.catchUpOnProject)
        await model.allowAndStart(.catchUpOnProject, windowAgent: Agent.defaultId)
        #expect(model.phase == .access(.catchUpOnProject))
        #expect(box.started.isEmpty)
    }

    @Test func theLookupNeedsATopic_andRunsWithIt() async {
        let (model, _, box) = model()
        model.pick(.lookSomethingUp)
        await model.allowAndStart(.lookSomethingUp, windowAgent: Agent.defaultId)
        #expect(box.started.isEmpty, "no topic, no run")
        model.topic = "  how heat pumps work "
        await model.allowAndStart(.lookSomethingUp, windowAgent: Agent.defaultId)
        #expect(box.started.first?.1 == ["topic": .string("how heat pumps work")])
    }

    @Test func aBlockedStartSaysSo_andStaysPut() async {
        let (model, _, _) = model(outcome: .blocked)
        model.pick(.catchUpOnEmail)
        await model.allowAndStart(.catchUpOnEmail, windowAgent: Agent.defaultId)
        #expect(model.phase == .access(.catchUpOnEmail))
        #expect(model.problem != nil)
    }

    @Test func tryNextRunsOnTheSameCard_withoutCountingAsAFirstTask() async {
        let (model, installed, box) = model()
        model.pick(.seeMyDay)
        await model.allowAndStart(.seeMyDay, windowAgent: Agent.defaultId)
        model.runFinished(run(installed[FirstTask.Template.morningBrief]!, .completed))
        let next = FirstTask.seeMyDay.tryNext[0]
        model.tryNext(next, after: .seeMyDay, windowAgent: Agent.defaultId)
        let prep = installed[next.templateID]!
        #expect(model.phase == .running(.seeMyDay, workflowID: prep.id, isNext: true))
        model.runFinished(run(prep, .completed))
        #expect(model.phase == .done(.seeMyDay, workflowID: prep.id, isNext: true))
        #expect(!model.isFirstResult)
        #expect(model.store.tried == [.seeMyDay])
        #expect(box.added == [FirstTask.Template.morningBrief, next.templateID])
    }

    // MARK: Ending

    @Test func skipBeforeATry_seedsTheStarters_andAfterATryItDoesNot() {
        var seeds: [Bool] = []
        let store = HomeFirstRunStore(defaults: defaults(), releaseStarters: { seeds.append($0) })
        store.arm()
        #expect(store.isPending)
        store.end(.skipped)
        #expect(!store.isPending && store.ending == .skipped)
        store.arm()
        store.noteTried(.lookSomethingUp)
        store.end(.finished)
        #expect(seeds == [true, false])
        store.end(.finished)
        #expect(seeds.count == 2, "ending twice does nothing")
    }

    @Test func skipAndDoneEachEndTheCard() {
        let store = HomeFirstRunStore(defaults: defaults(), releaseStarters: { _ in })
        store.arm()
        let (model, _, _) = model(store: store)
        model.skip()
        #expect(store.ending == .skipped)
        store.arm()
        model.finish()
        #expect(store.ending == .finished)
    }

    @Test func showAgainPutsTheCardAndTheStepsBack() {
        let defaults = defaults()
        let store = HomeFirstRunStore(defaults: defaults, releaseStarters: { _ in })
        store.arm()
        let (model, _, _) = model(store: store)
        model.pick(.seeMyDay)
        model.skip()
        HomeDayOne.setHidden(true, defaults)
        #expect(!store.isPending)

        model.showAgain(defaults)
        #expect(store.isPending)
        #expect(store.ending == nil)
        #expect(model.phase == .choose)
        #expect(!defaults.bool(forKey: WorkflowsGetStartedStore.dismissedKey))
    }

    /// Skip setup's Osaurus Cloud is said on the card, with the credit
    /// until the claim is refused, and only while Cloud still answers.
    @Test func skippingToCloud_isSaidOnTheCard_untilAnotherModelAnswers() {
        let defaults = defaults()
        let store = HomeFirstRunStore(defaults: defaults, releaseStarters: { _ in })
        store.arm()
        let (model, _, _) = model(store: store)
        let cloud = OnboardingBrainState.provider(OnboardingBrainState.osaurusCloudName)
        model.currentBrain = { cloud }
        model.refresh(windowAgent: Agent.defaultId)
        #expect(model.skippedToCloudNotice == nil)

        store.noteSkippedToCloud()
        #expect(HomeFirstRunStore(defaults: defaults, releaseStarters: { _ in }).skippedToCloud)
        for credit: WelcomeCreditService.Resolution? in [nil, .granted] {
            model.welcomeCredit = { credit }
            #expect(model.skippedToCloudNotice?.contains("free credit") == true)
        }
        for credit: WelcomeCreditService.Resolution? in [.hidden, .redeemed] {
            model.welcomeCredit = { credit }
            let notice = model.skippedToCloudNotice
            #expect(notice?.contains("Osaurus Cloud") == true)
            #expect(notice?.contains("credit") == false)
        }

        for brain: OnboardingBrainState in [.local(comfortable: true), .bridged, .provider("Anthropic"), .none] {
            model.currentBrain = { brain }
            model.refresh(windowAgent: Agent.defaultId)
            #expect(model.skippedToCloudNotice == nil, "\(brain)")
        }
    }

    // MARK: Upgrade from the chat walkthrough

    private func upgradeCase(
        setUp: Bool = true, armed: Bool = false, plan: OnboardingPlan? = nil
    ) -> (defaults: UserDefaults, plans: OnboardingPlanStore, card: HomeFirstRunStore) {
        let defaults = defaults()
        if setUp {
            defaults.set(true, forKey: OnboardingService.hasCompletedOnboardingKey)
            defaults.set(OnboardingService.currentOnboardingVersion, forKey: OnboardingService.onboardingVersionKey)
        }
        if armed { OnboardingFirstRun.armOpening(defaults: defaults) }
        let plans = OnboardingPlanStore(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("upgrade-plan-\(UUID().uuidString).json"))
        if let plan { plans.save(plan) }
        return (defaults, plans, HomeFirstRunStore(defaults: defaults, releaseStarters: { _ in }))
    }

    private func upgrade(_ c: (defaults: UserDefaults, plans: OnboardingPlanStore, card: HomeFirstRunStore)) -> Bool {
        HomeFirstRunUpgrade.moveWalkthroughToStartCard(defaults: c.defaults, plans: c.plans, card: c.card, planEnded: {})
    }

    @Test func anArmedWalkthrough_givesWayToTheStartCard_once() {
        let c = upgradeCase(armed: true)
        #expect(upgrade(c))
        #expect(c.card.isPending)
        #expect(!c.defaults.bool(forKey: OnboardingFirstRun.openingPendingKey))
        #expect(c.plans.load() == nil)

        c.card.end(.skipped)
        OnboardingFirstRun.armOpening(defaults: c.defaults)
        #expect(!upgrade(c), "runs once")
        #expect(!c.card.isPending)
    }

    @Test func anUnfinishedWalkthrough_endsQuietly_andTheStartCardTakesItsPlace() {
        let c = upgradeCase(plan: OnboardingPlan(sessionId: UUID()))
        #expect(upgrade(c))
        #expect(c.card.isPending)
        let plan = c.plans.load()
        #expect(plan?.finishReason == .dismissed)
        #expect(plan?.firstTaskSucceeded == false)
    }

    @Test func aFinishedWalkthrough_exploringOrNot_staysAsItIs() {
        var exploring = OnboardingPlan(sessionId: UUID())
        exploring.finish(.firstTask)
        var closed = OnboardingPlan(sessionId: UUID())
        closed.finish(.dismissed)
        for plan in [exploring, closed] {
            let c = upgradeCase(plan: plan)
            #expect(!upgrade(c))
            #expect(!c.card.isPending)
            #expect(c.plans.load()?.finishReason == plan.finishReason)
            #expect(c.plans.load()?.canExplore == plan.canExplore)
        }
    }

    @Test func beforeSetupFinishes_nothingMoves_andItWaitsForTheNextLaunch() {
        let c = upgradeCase(setUp: false, armed: true)
        #expect(!upgrade(c))
        #expect(!c.card.isPending)
        #expect(c.defaults.bool(forKey: OnboardingFirstRun.openingPendingKey))
        #expect(!c.defaults.bool(forKey: HomeFirstRunUpgrade.doneKey))
    }

    @Test func aStartCardAlreadyShown_isNotPutBack() {
        let c = upgradeCase(armed: true)
        c.card.arm()
        c.card.end(.finished)
        #expect(!upgrade(c))
        #expect(!c.card.isPending)
        #expect(!c.defaults.bool(forKey: OnboardingFirstRun.openingPendingKey))
    }

    @Test func theStoreSurvivesARelaunch() {
        let defaults = defaults()
        let store = HomeFirstRunStore(defaults: defaults, releaseStarters: { _ in })
        store.arm()
        store.noteTried(.seeMyDay)
        let relaunched = HomeFirstRunStore(defaults: defaults, releaseStarters: { _ in })
        #expect(relaunched.isPending)
        #expect(relaunched.firstTried == .seeMyDay)
    }

    // MARK: Starter widgets

    private func stat(_ id: String) -> WorkflowWidget {
        WorkflowWidget(
            id: id, title: id.capitalized, size: .half,
            components: [WidgetComponent(id: "root", component: "Stat", properties: ["value": .object(["@path": .string("/n")])])])
    }

    @Test func theStartersWaitWhileTheCardIsUp_andJoinOnSkip() {
        let defaults = defaults()
        defaults.set(true, forKey: HomeFirstRunStore.pendingKey)
        let board = SpaceBoardStore(defaults: defaults, installed: nil)
        let starters = HomeBoardStarters.templateIDs.map { workflow(templateID: $0, widgets: [stat("w")]) }
        board.workflowsChanged(starters)
        #expect(board.homeEntries.isEmpty)
        defaults.removeObject(forKey: HomeFirstRunStore.pendingKey)
        board.releaseStarters(seed: true)
        #expect(board.homeEntries.map(\.workflowID) == starters.map(\.id))
    }

    @Test func aFinishedFirstTask_keepsTheStartersAway() {
        let defaults = defaults()
        defaults.set(true, forKey: HomeFirstRunStore.pendingKey)
        let board = SpaceBoardStore(defaults: defaults, installed: nil)
        let starters = HomeBoardStarters.templateIDs.map { workflow(templateID: $0, widgets: [stat("w")]) }
        board.workflowsChanged(starters)
        let brief = starters[0]
        board.add(brief.id, widgetID: "w", size: .half, to: .home)
        defaults.removeObject(forKey: HomeFirstRunStore.pendingKey)
        board.releaseStarters(seed: false)
        board.workflowsChanged(starters)
        #expect(board.homeEntries.map(\.workflowID) == [brief.id], "only what the person tried")
    }

    // MARK: Helpers

    private static func resource(_ templateID: UUID) -> String {
        switch templateID {
        case FirstTask.Template.morningBrief: return "default-workflow-morning-brief"
        case FirstTask.Template.meetingPrep: return "default-workflow-meeting-prep"
        case FirstTask.Template.mailTriage: return "default-workflow-mail-triage"
        case FirstTask.Template.newDownload: return "default-workflow-new-download"
        case FirstTask.Template.endOfDay: return "default-workflow-end-of-day"
        case FirstTask.Template.researchBrief: return "default-workflow-research-brief"
        case FirstTask.Template.repoDigest: return "default-workflow-repo-digest"
        default: return ""
        }
    }
}
