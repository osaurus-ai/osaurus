//
//  LessonRunnerTests.swift
//  osaurusTests
//
//  Driving a lesson: where a step takes the person, what it fills, when
//  it finishes on its own, what it holds glowing, the interview and its
//  plan, and progress that survives a relaunch and a changed catalog.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct LessonRunnerTests {
    private func defaults() -> UserDefaults {
        let name = "lessons-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func runner(
        _ host: FakeLessonHost = FakeLessonHost(), defaults: UserDefaults? = nil,
        catalog: LessonCatalog = .bundled
    ) -> LessonRunner {
        LessonRunner(
            catalog: catalog, store: LessonProgressStore(defaults: defaults ?? self.defaults()), host: host,
            polls: false, actionDelay: 0)
    }

    /// Lets the step's deferred field fill run.
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(50))
    }

    @Test func openingALesson_takesThePersonToItsFirstStep_andFillsTheBox() async {
        let host = FakeLessonHost()
        let runner = runner(host)
        runner.open(lesson: "start-a-chat", source: .homeLessons)
        await settle()
        #expect(runner.page == .lesson("start-a-chat"))
        #expect(runner.currentStep?.id == "open")
        #expect(host.visited == [.newChat])
        #expect(host.offered[.chatInput] == "What can you help me with on this Mac?")
        #expect(runner.isWindowOpen)
        #expect(host.presented == [false], "the guide comes forward without taking the keyboard")
        #expect(host.heldAnchor == "lessons.composer")
    }

    @Test func aLessonOnAStepWithNowhereToGo_stillShowsTheWindow() {
        let host = FakeLessonHost()
        let runner = runner(host)
        runner.open(lesson: "start-a-chat", source: .index)
        runner.completeStep()
        #expect(runner.currentStep?.id == "reply")
        runner.closeWindow()
        host.presented = []
        runner.open(lesson: "start-a-chat", source: .homeLessons)
        #expect(host.presented == [false])
        #expect(runner.isWindowOpen)
    }

    @Test func aFilledBoxIsNeverReplaced() async {
        let host = FakeLessonHost()
        host.current.fields[.chatInput] = "my own words"
        let runner = runner(host)
        runner.open(lesson: "start-a-chat", source: .index)
        await settle()
        #expect(host.current.fields[.chatInput] == "my own words")
        #expect(host.offered.isEmpty)
    }

    @Test func aStepFinishesOnItsOwn_whenItsCountGoesUp() {
        let host = FakeLessonHost()
        host.current.counts[.chats] = 4
        let runner = runner(host)
        runner.open(lesson: "start-a-chat", source: .index)
        runner.refresh()
        #expect(runner.currentStep?.id == "open", "nothing changed yet")
        host.current.counts[.chats] = 5
        runner.refresh()
        #expect(runner.currentStep?.id == "reply")
        #expect(runner.progress.record("start-a-chat").doneSteps == ["open"])
    }

    @Test func theBaselineSurvivesARelaunch() {
        let host = FakeLessonHost()
        host.current.counts[.chats] = 4
        let defaults = defaults()
        runner(host, defaults: defaults).open(lesson: "start-a-chat", source: .index)
        host.current.counts[.chats] = 5
        let relaunched = runner(host, defaults: defaults)
        #expect(relaunched.page == .lesson("start-a-chat"))
        relaunched.refresh()
        #expect(relaunched.currentStep?.id == "reply")
    }

    @Test func aStepAlreadyDone_isSkippedWithoutGoingThere() {
        let host = FakeLessonHost()
        host.current.grantedPermissions = [.calendar]
        host.current.counts[.calendarAgents] = 1
        let runner = runner(host)
        runner.open(lesson: "connect-to-calendar", source: .index)
        #expect(runner.currentStep?.id == "ask")
        #expect(host.visited == [.newChat], "only the step left is visited")
    }

    @Test func manualStepsFinishOnTheirButton_andTheLastFinishesTheLesson() {
        let host = FakeLessonHost()
        let runner = runner(host)
        runner.open(lesson: "customizing-home", source: .index)
        #expect(runner.currentStep?.id == "edit")
        runner.completeStep()
        #expect(runner.currentStep?.id == "add")
        runner.completeStep()
        runner.completeStep()
        #expect(runner.page == .finished("customizing-home"))
        #expect(runner.progress.isCompleted("customizing-home"))
        #expect(runner.progress.activeLesson == nil)
        #expect(runner.completedCount == 1)
        #expect(host.heldAnchor == nil, "nothing glows once it is done")
        #expect(runner.nextLesson?.id == "start-a-chat")
    }

    @Test func takingAFinishedLessonAgain_keepsItFinished() {
        let runner = runner()
        runner.open(lesson: "customizing-home", source: .index)
        for _ in 0 ..< 3 { runner.completeStep() }
        runner.open(lesson: "customizing-home", source: .index)
        #expect(runner.currentStep?.id == "edit")
        #expect(runner.progress.isCompleted("customizing-home"))
    }

    @Test func theHighlightIsHeldOnlyWhileTheWindowShowsTheStep() {
        let host = FakeLessonHost()
        let runner = runner(host)
        runner.open(lesson: "customizing-home", source: .index)
        #expect(host.heldAnchor == "home.board.edit")
        runner.closeWindow()
        #expect(host.heldAnchor == nil, "a closed guide points at nothing")
        runner.openWindow()
        #expect(host.heldAnchor == "home.board.edit", "it reopens on the step")
        runner.showOverview()
        #expect(host.heldAnchor == nil, "the overview is not the step")
        #expect(runner.progress.activeLesson == "customizing-home", "leaving the page keeps the lesson")
    }

    // MARK: Window

    @Test func theRailButtonTogglesTheWindow() {
        let host = FakeLessonHost()
        let runner = runner(host)
        runner.toggleWindow()
        #expect(runner.isWindowOpen && host.presented == [true])
        runner.toggleWindow()
        #expect(!runner.isWindowOpen && host.closed == 1)
    }

    @Test func aWindowBehindAnotherComesForward_insteadOfClosing() {
        let host = FakeLessonHost()
        let runner = runner(host)
        runner.openWindow()
        host.isWindowInFront = false
        runner.toggleWindow()
        #expect(runner.isWindowOpen)
        #expect(host.closed == 0)
        #expect(host.presented == [true, true])
    }

    @Test func closingTheWindowItself_isRemembered_andAnOpenWindowComesBackAtLaunch() {
        let host = FakeLessonHost()
        let defaults = defaults()
        let first = runner(host, defaults: defaults)
        first.openOverview()
        #expect(first.page == .overview)
        let relaunched = runner(host, defaults: defaults)
        relaunched.restoreWindow()
        #expect(relaunched.isWindowOpen)
        #expect(host.presented.last == false, "it comes back without taking focus")

        relaunched.windowDidClose()
        let again = runner(FakeLessonHost(), defaults: defaults)
        again.restoreWindow()
        #expect(!again.isWindowOpen)
    }

    @Test func showMe_revealsTheHighlight_orBringsTheMainWindowBack() {
        let host = FakeLessonHost()
        let runner = runner(host)
        runner.open(lesson: "start-a-chat", source: .index)
        runner.completeStep()
        #expect(runner.currentStep?.go == nil)
        host.presented = []
        runner.showMe()
        #expect(host.focusedMain == 1, "a step with nowhere to go brings the main window back")
        #expect(host.presented == [false], "the guide stays over it")
        #expect(host.revealed == 1)
        #expect(host.heldAnchor == "lessons.composer")
    }

    // MARK: Progress moments

    @Test func aFinishedStepIsMarked_untilThePersonLeavesTheLesson() {
        let runner = runner()
        runner.open(lesson: "customizing-home", source: .index)
        #expect(runner.justFinishedStep == nil)
        runner.completeStep()
        #expect(runner.justFinishedStep?.id == "edit")
        runner.showOverview()
        #expect(runner.justFinishedStep == nil)
    }

    @Test func aSkippedStepMovesOn_withoutPraise() {
        let runner = runner()
        runner.open(lesson: "customizing-home", source: .index)
        let skipped = runner.currentStep?.id
        runner.skipStep()
        #expect(runner.justFinishedStep == nil)
        #expect(runner.currentStep?.id != skipped)
    }

    @Test func milestonesAreRecordedOnce_withTheFirstDate() throws {
        let host = FakeLessonHost()
        let runner = runner(host)
        runner.refresh()
        #expect(runner.reachedMilestones.isEmpty)
        host.current.counts[.chats] = 1
        runner.refresh()
        let first = try #require(runner.reachedMilestones.first)
        #expect(first.milestone.id == "first-chat")
        host.current.counts[.chats] = 0
        runner.refresh()
        #expect(runner.reachedMilestones.map(\.milestone.id) == ["first-chat"], "a milestone stays reached")
        #expect(runner.reachedMilestones.first?.date == first.date)
        runner.startOver()
        #expect(runner.reachedMilestones.count == 1, "starting over keeps what the person did")
    }

    @Test func halfwayAndEveryLessonAreMoments() {
        let runner = runner()
        #expect(runner.moment == nil)
        let lessons = runner.catalog.orderedLessons
        let half = (lessons.count + 1) / 2
        runner.store.update { progress in
            for lesson in lessons.prefix(half) { progress.lessons[lesson.id] = .init(completedAt: Date()) }
        }
        #expect(runner.moment == .halfway)
        runner.store.update { progress in
            for lesson in lessons { progress.lessons[lesson.id] = .init(completedAt: Date()) }
        }
        #expect(runner.moment == .allDone)
    }

    @Test func everyLessonSaysWhatThePersonAccomplished() {
        for lesson in LessonCatalog.bundled.orderedLessons {
            #expect(lesson.accomplishment?.isEmpty == false, "\(lesson.id)")
        }
    }

    @Test func aHeldAnchorStaysUntilReleased_andASearchLandingOutlivesIt() {
        let coordinator = SettingsHighlightCoordinator.shared
        coordinator.hold("spaces.new")
        #expect(coordinator.held == "spaces.new")
        #expect(coordinator.pending == "spaces.new")
        coordinator.release("models.kind")
        #expect(coordinator.held == "spaces.new", "only its own id lets it go")
        coordinator.release("spaces.new")
        #expect(coordinator.held == nil)
        #expect(coordinator.pending == nil)

        coordinator.hold("spaces.new")
        coordinator.request("models.kind")
        coordinator.release("spaces.new")
        #expect(coordinator.held == nil)
        #expect(coordinator.pending == "models.kind")
        coordinator.pending = nil
    }

    @Test func aModelNoteShowsOnlyWhileItHolds_andItsOfferSwitchesOnlyWhenPressed() throws {
        let host = FakeLessonHost()
        host.models = [.osaurusCloud: "Cloud"]
        host.current.model = .init(id: "s", displayName: "S", kinds: [.local, .smallLocal])
        let runner = runner(host)
        runner.open(lesson: "creating-a-workflow", source: .index)
        let step = try #require(runner.currentStep)
        #expect(runner.notes(for: step).map(\.offer) == [.osaurusCloud])
        #expect(host.selected.isEmpty)
        runner.selectModel(.osaurusCloud)
        #expect(host.selected == [.osaurusCloud])

        host.current.model = .init(id: "big", displayName: "Big", kinds: [.remote, .osaurusCloud])
        runner.refresh()
        #expect(runner.notes(for: step).isEmpty)
    }

    @Test func showMe_goesBackToTheStep() {
        let host = FakeLessonHost()
        let runner = runner(host)
        runner.open(lesson: "picking-a-model", source: .index)
        runner.showMe()
        #expect(host.visited == [.chat, .chat])
    }

    // MARK: Interview

    @Test func theInterviewMakesAPlan_strongestFirst() throws {
        let runner = runner()
        runner.openInterview()
        #expect(runner.page == .interview(0))
        let questions = runner.catalog.interview.questions
        let goal = questions[0]
        runner.choose(goal.options.first { $0.id == "automate" }!, in: goal)
        runner.nextQuestion()
        let experience = questions[1]
        runner.choose(experience.options[0], in: experience)
        runner.choose(experience.options[2], in: experience)
        #expect(runner.progress.answers[experience.id] == [experience.options[2].id], "one answer")
        runner.nextQuestion()
        runner.nextQuestion()
        runner.nextQuestion()
        #expect(runner.page == .plan)
        #expect(runner.progress.interviewCompletedAt != nil)
        #expect(runner.progress.plan.first == "creating-a-workflow")
        #expect(runner.progress.plan.contains("scheduling-work"))
        #expect(runner.nextLesson?.id == "creating-a-workflow")
    }

    @Test func thePlanPutsFinishedLessonsLast() {
        let catalog = LessonCatalog.bundled
        let answers = ["goal": ["answers", "automate"]]
        let plan = LessonPlan.recommend(answers: answers, catalog: catalog, completed: ["start-a-chat"])
        #expect(plan.last == "start-a-chat")
        #expect(plan.first == "creating-a-workflow")
    }

    // MARK: Start here

    @Test func startHereTurnsIntoShortcuts_forPeopleWhoHaveTheThing() {
        let host = FakeLessonHost()
        let runner = runner(host)
        let agent = runner.catalog.index.startHere.first { $0.id == "agent" }!
        runner.refresh()
        #expect(runner.questState(agent).title == "Set Up an Agent")
        runner.open(quest: agent)
        #expect(runner.page == .lesson("create-an-agent"))

        host.current.counts[.customAgents] = 2
        runner.refresh()
        let state = runner.questState(agent)
        #expect(state.isShortcut && state.title == "Go to Your Agents")
        host.visited = []
        runner.open(quest: agent)
        #expect(host.visited == [.agents])
    }

    // MARK: Progress

    @Test func progressKeepsIdsTheCatalogDropped_andIgnoresThem() throws {
        let defaults = defaults()
        let saved = #"""
            {"lessons":{"gone-lesson":{"doneSteps":["x"]},"start-a-chat":{"doneSteps":["open","retired-step"]}},
             "plan":["gone-lesson","start-a-chat"],"freshInstall":true,"someFutureKey":42}
            """#
        defaults.set(Data(saved.utf8), forKey: LessonProgressStore.stateKey)
        let runner = runner(defaults: defaults)
        let chat = try #require(runner.catalog.lesson("start-a-chat"))
        #expect(runner.progress.doneCount(of: chat) == 1)
        #expect(runner.progress.currentStep(of: chat)?.id == "reply")
        #expect(runner.plan.map(\.id) == ["start-a-chat"])
        #expect(runner.progress.lessons["gone-lesson"] != nil)
    }

    @Test func unreadableProgressStartsFresh() {
        let defaults = defaults()
        defaults.set(Data("not json".utf8), forKey: LessonProgressStore.stateKey)
        #expect(LessonProgressStore(defaults: defaults).progress == LessonProgress())
    }

    @Test func aNewcomerIsWelcomed_untilTheyStart() {
        let store = LessonProgressStore(defaults: defaults())
        #expect(!store.isNewcomer, "an upgrade is never welcomed")
        store.noteFreshInstall()
        #expect(store.isNewcomer)
        let runner = LessonRunner(catalog: .bundled, store: store, host: FakeLessonHost(), polls: false, actionDelay: 0)
        #expect(!runner.isWindowOpen, "Home welcomes them; the window waits until they ask")
        runner.open(lesson: "start-a-chat", source: .startHere)
        #expect(!store.isNewcomer)
    }

    @Test func startOver_forgetsEverything() {
        let runner = runner()
        runner.open(lesson: "customizing-home", source: .index)
        runner.completeStep()
        runner.startOver()
        #expect(runner.progress.lessons.isEmpty)
        #expect(runner.progress.activeLesson == nil)
        #expect(runner.page == .overview)
    }

    @Test func homeListsStartedLessonsFirst_thenThePlan() {
        let catalog = LessonCatalog.bundled
        var progress = LessonProgress()
        progress.plan = ["scheduling-work"]
        progress.lessons["connect-to-data"] = .init(doneSteps: ["folder"], startedAt: Date())
        progress.lessons["start-a-chat"] = .init(completedAt: Date())
        let shown = HomeLessons.shown(catalog: catalog, progress: progress).map(\.id)
        #expect(shown == ["connect-to-data", "scheduling-work", "picking-a-model"])
    }
}
