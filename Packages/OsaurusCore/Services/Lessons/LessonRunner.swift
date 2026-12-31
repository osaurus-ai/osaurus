//
//  LessonRunner.swift
//  osaurus
//
//  Drives the Lessons window: whether it is open, which page it shows, the
//  lesson in progress and its current step, the interview, the learning
//  plan, and the milestones the person has reached. A step begins by
//  taking the person where it happens, filling any empty field it offers,
//  and holding a highlight on what to press; it finishes on its own when
//  its `completeWhen` holds, else when they press its button.
//

import Combine
import Foundation

/// Where a lesson was opened from, for telemetry.
enum LessonOpenSource: String, CaseIterable {
    case startHere = "start_here"
    case homeLessons = "home_lessons"
    case index
    case notice
    case plan
}

@MainActor
final class LessonRunner: ObservableObject {
    enum Page: Equatable {
        /// Progress, what to do next, and every lesson.
        case overview
        case lesson(String)
        case interview(Int)
        /// The lessons the interview picked.
        case plan
        case finished(String)
    }

    /// What a Start here row shows right now.
    struct QuestState: Equatable {
        var title: String
        var detail: String
        /// The person already has the thing; the row is a shortcut.
        var isShortcut: Bool
        var isDone: Bool
    }

    /// A moment worth marking when a lesson finishes.
    enum Moment: Equatable {
        case halfway
        case allDone
    }

    static let shared = LessonRunner(catalog: .bundled, store: .shared, host: LiveLessonHost())

    let catalog: LessonCatalog
    let store: LessonProgressStore
    private let host: LessonHost

    @Published private(set) var page: Page
    @Published private(set) var snapshot = LessonSnapshot()
    @Published private(set) var isWindowOpen = false
    /// The step just finished in the lesson on screen, so the next page
    /// can mark it. Cleared when the person leaves the lesson.
    @Published private(set) var justFinishedStep: LessonStep?
    /// The step the person went Back to. It waits for Next rather than
    /// checking itself off, since what it checks already happened.
    @Published private(set) var revisitingStep: String?

    private var storeChanges: AnyCancellable?
    private var timer: Timer?
    private var pendingActions: DispatchWorkItem?
    private let polls: Bool
    /// Seconds between reads while nothing is in progress.
    private static let idleInterval: TimeInterval = 5
    private var lastRead = Date.distantPast
    /// How long a step waits after taking the person somewhere before it
    /// fills a field there.
    private let actionDelay: TimeInterval

    init(
        catalog: LessonCatalog, store: LessonProgressStore, host: LessonHost, polls: Bool = true,
        actionDelay: TimeInterval = 0.4
    ) {
        self.catalog = catalog
        self.store = store
        self.host = host
        self.polls = polls
        self.actionDelay = actionDelay
        if let active = store.progress.activeLesson, catalog.lesson(active) != nil {
            page = .lesson(active)
        } else {
            page = .overview
        }
        storeChanges = store.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
    }

    // MARK: - Reading

    var progress: LessonProgress { store.progress }

    var activeLesson: Lesson? { progress.activeLesson.flatMap(catalog.lesson) }

    var currentStep: LessonStep? { activeLesson.flatMap(progress.currentStep(of:)) }

    var completedCount: Int { catalog.orderedLessons.filter { progress.isCompleted($0.id) }.count }

    var totalCount: Int { catalog.orderedLessons.count }

    var fractionComplete: Double {
        totalCount == 0 ? 0 : Double(completedCount) / Double(totalCount)
    }

    /// Finishing the lesson that took the count here was worth marking.
    var moment: Moment? {
        guard totalCount > 1, completedCount > 0 else { return nil }
        if completedCount == totalCount { return .allDone }
        if completedCount == (totalCount + 1) / 2 { return .halfway }
        return nil
    }

    /// The plan's lessons, finished ones last.
    var plan: [Lesson] {
        progress.plan.compactMap(catalog.lesson).sorted { a, b in
            !progress.isCompleted(a.id) && progress.isCompleted(b.id)
        }
    }

    /// What to do next: the first unfinished lesson of the plan, else of
    /// the index.
    var nextLesson: Lesson? {
        let order = progress.plan.compactMap(catalog.lesson) + catalog.orderedLessons
        return order.first { !progress.isCompleted($0.id) }
    }

    /// Milestones reached, the newest first.
    var reachedMilestones: [(milestone: LessonMilestone, date: Date)] {
        catalog.index.milestones
            .compactMap { milestone in progress.milestones[milestone.id].map { (milestone, $0) } }
            .sorted { $0.date > $1.date }
    }

    func notes(for step: LessonStep) -> [LessonNote] {
        (step.notes ?? []).filter { $0.when.holds(in: snapshot, completed: progress.completedLessons) }
    }

    func modelName(_ choice: LessonModelChoice) -> String? { host.modelName(choice) }

    func questState(_ quest: LessonQuest) -> QuestState {
        if let existing = quest.existing,
            existing.when.holds(in: snapshot, completed: progress.completedLessons)
        {
            return QuestState(title: existing.title, detail: existing.detail, isShortcut: true, isDone: false)
        }
        let done: Bool
        switch quest.opens {
        case .interview: done = progress.interviewCompletedAt != nil
        case .lesson(let id): done = progress.isCompleted(id)
        }
        return QuestState(title: quest.title, detail: quest.detail, isShortcut: false, isDone: done)
    }

    // MARK: - Window

    /// Shows the window on the page it was left on.
    func openWindow(activate: Bool = true) {
        host.presentWindow(activate: activate)
        setWindowOpen(true)
    }

    /// The rail button: closes the window when it is in front, else brings
    /// it forward.
    func toggleWindow() {
        if isWindowOpen, host.isWindowInFront {
            closeWindow()
        } else {
            openWindow()
        }
    }

    /// Closes the window. Progress and the page stay for next time.
    func closeWindow() {
        host.closeWindow()
        windowDidClose()
    }

    /// The window closed, from its close button or from here.
    func windowDidClose() {
        setWindowOpen(false)
    }

    /// Opens the window again at launch when it was open when the app quit.
    func restoreWindow() {
        guard progress.windowOpen, !isWindowOpen else { return }
        openWindow(activate: false)
    }

    /// The overview, in the window.
    func openOverview() {
        showOverview()
        openWindow()
    }

    func showOverview() {
        pendingActions?.cancel()
        justFinishedStep = nil
        revisitingStep = nil
        page = .overview
        syncHighlight()
    }

    private func setWindowOpen(_ open: Bool) {
        if isWindowOpen != open { isWindowOpen = open }
        store.update { $0.windowOpen = open }
        updatePolling()
        syncHighlight()
    }

    // MARK: - Lessons

    /// Opens `id` on its current step, taking the person where it begins,
    /// with the window in front of the main window to guide them.
    func open(lesson id: String, source: LessonOpenSource) {
        guard let lesson = catalog.lesson(id) else { return }
        OnboardingTelemetry.lessonOpened(id, source: source)
        if progress.currentStep(of: lesson) == nil {
            // Every step done: take it again from the top, still counted as finished.
            store.update {
                $0.lessons[id] = LessonProgress.Record(startedAt: Date(), completedAt: $0.lessons[id]?.completedAt)
            }
        }
        store.update {
            $0.activeLesson = id
            if $0.lessons[id]?.startedAt == nil { $0.lessons[id, default: .init()].startedAt = Date() }
        }
        justFinishedStep = nil
        revisitingStep = nil
        page = .lesson(id)
        setWindowOpen(true)
        beginCurrentStep(of: lesson, navigates: true)
    }

    /// Open a quest from Start here: the interview, its lesson, or where
    /// the person keeps the thing they already have.
    func open(quest: LessonQuest) {
        let state = questState(quest)
        if state.isShortcut, let existing = quest.existing {
            host.go(existing.go)
            return
        }
        switch quest.opens {
        case .interview: openInterview()
        case .lesson(let id): open(lesson: id, source: .startHere)
        }
    }

    /// Takes the person back to where the current step happens.
    func showMe() {
        guard let step = currentStep else { return }
        if let go = step.go { host.go(go) } else { host.focusMainWindow() }
        if isWindowOpen { host.presentWindow(activate: false) }
        scheduleActions(for: step, revealing: true)
        syncHighlight()
        host.revealHighlight()
    }

    /// The step's own button.
    func completeStep() {
        guard let lesson = activeLesson, let step = currentStep else { return }
        markDone(step, of: lesson)
        advance(lesson)
    }

    /// Goes back to the step before the current one, which waits for Next.
    func previousStep() {
        guard let lesson = activeLesson, let step = currentStep,
            let index = lesson.steps.firstIndex(where: { $0.id == step.id }), index > 0
        else { return }
        let previous = lesson.steps[index - 1]
        store.update {
            $0.lessons[lesson.id]?.doneSteps.remove(previous.id)
            $0.lessons[lesson.id]?.baselineStep = nil
            $0.lessons[lesson.id]?.baseline = [:]
        }
        justFinishedStep = nil
        revisitingStep = previous.id
        beginCurrentStep(of: lesson, navigates: true)
    }

    /// Whether the current step can go Back.
    var canGoBack: Bool {
        guard let lesson = activeLesson, let step = currentStep else { return false }
        return (lesson.steps.firstIndex { $0.id == step.id } ?? 0) > 0
    }

    /// Whether `step` finishes on its own; one gone Back to waits for Next.
    func checksItself(_ step: LessonStep) -> Bool {
        step.completeWhen != nil && step.id != revisitingStep
    }

    /// Moves past the step without praising it: the lesson still counts
    /// it, so it can finish.
    func skipStep() {
        guard let lesson = activeLesson, let step = currentStep else { return }
        markDone(step, of: lesson)
        justFinishedStep = nil
        advance(lesson)
    }

    func selectModel(_ choice: LessonModelChoice) {
        host.selectModel(choice)
        refresh()
    }

    /// Forgets every lesson, answer and plan. Milestones stay.
    func resetAll() {
        pendingActions?.cancel()
        store.reset()
        justFinishedStep = nil
        revisitingStep = nil
        page = .overview
        syncHighlight()
    }

    /// Takes `id` again from its first step. A lesson finished before still
    /// counts as finished.
    func restartLesson(_ id: String) {
        guard catalog.lesson(id) != nil else { return }
        store.update {
            $0.lessons[id] = LessonProgress.Record(startedAt: Date(), completedAt: $0.lessons[id]?.completedAt)
        }
        revisitingStep = nil
        open(lesson: id, source: .index)
    }

    /// The lesson a report is about: the one on screen, else the one in
    /// progress.
    var lessonForReport: Lesson? {
        switch page {
        case .lesson(let id), .finished(let id): return catalog.lesson(id)
        default: return activeLesson
        }
    }

    /// Opens Help's report form, saying which lesson and step it is about.
    func reportIssue() {
        let context: String
        if let lesson = lessonForReport {
            if lesson.id == activeLesson?.id, case .lesson = page, let step = currentStep,
                let number = lesson.steps.firstIndex(where: { $0.id == step.id }).map({ $0 + 1 })
            {
                context = L("Lesson: \(lesson.title), step \(number): \(step.title)")
            } else {
                context = L("Lesson: \(lesson.title)")
            }
        } else {
            context = L("Lessons")
        }
        host.openSupport(context: context)
    }

    private func markDone(_ step: LessonStep, of lesson: Lesson) {
        store.update {
            $0.lessons[lesson.id, default: .init()].doneSteps.insert(step.id)
            $0.lessons[lesson.id]?.baselineStep = nil
            $0.lessons[lesson.id]?.baseline = [:]
        }
        if revisitingStep == step.id { revisitingStep = nil }
        if page == .lesson(lesson.id) { justFinishedStep = step }
    }

    private func advance(_ lesson: Lesson) {
        if progress.currentStep(of: lesson) == nil {
            finish(lesson)
        } else {
            beginCurrentStep(of: lesson, navigates: true)
        }
    }

    private func finish(_ lesson: Lesson) {
        pendingActions?.cancel()
        store.update {
            $0.lessons[lesson.id, default: .init()].completedAt = Date()
            if $0.activeLesson == lesson.id { $0.activeLesson = nil }
        }
        OnboardingTelemetry.lessonCompleted(lesson.id, steps: lesson.steps.count)
        justFinishedStep = nil
        page = .finished(lesson.id)
        recordMilestones()
        if isWindowOpen { host.presentWindow(activate: false) }
        syncHighlight()
    }

    /// Records the counts the step compares against, finishes it at once
    /// when it already holds, else takes the person to it.
    private func beginCurrentStep(of lesson: Lesson, navigates: Bool) {
        pendingActions?.cancel()
        read()
        guard let step = progress.currentStep(of: lesson) else {
            finish(lesson)
            return
        }
        recordBaseline(for: step, of: lesson)
        if checksItself(step), let condition = step.completeWhen, holds(condition, for: lesson) {
            markDone(step, of: lesson)
            advance(lesson)
            return
        }
        if navigates {
            if let go = step.go { host.go(go) }
            scheduleActions(for: step)
        }
        // Going somewhere brings the main window forward; the guide stays
        // in front of it without taking the keyboard.
        if isWindowOpen { host.presentWindow(activate: false) }
        syncHighlight()
    }

    private func recordBaseline(for step: LessonStep, of lesson: Lesson) {
        guard progress.record(lesson.id).baselineStep != step.id else { return }
        let counts = step.completeWhen?.countsToBaseline ?? []
        store.update {
            $0.lessons[lesson.id, default: .init()].baselineStep = step.id
            $0.lessons[lesson.id]?.baseline = Dictionary(
                uniqueKeysWithValues: counts.map { ($0.rawValue, snapshot.count($0)) })
        }
    }

    private func holds(_ condition: LessonCondition, for lesson: Lesson) -> Bool {
        let saved = progress.record(lesson.id).baseline
        let baseline = Dictionary(uniqueKeysWithValues: saved.compactMap { key, value in
            LessonCount(rawValue: key).map { ($0, value) }
        })
        return condition.holds(in: snapshot, baseline: baseline, completed: progress.completedLessons)
    }

    /// Fills the step's fields, and for Show Me opens what it reveals, once
    /// the destination has had a moment to show its composer.
    private func scheduleActions(for step: LessonStep, revealing: Bool = false) {
        pendingActions?.cancel()
        let actions = step.actions ?? []
        let reveal = revealing ? step.reveal : nil
        guard !actions.isEmpty || reveal != nil else { return }
        let stepId = step.id
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.currentStep?.id == stepId else { return }
            for action in actions {
                switch action {
                case .setText(let field, let text): self.host.offerText(text, in: field)
                }
            }
            switch reveal {
            case .modelPicker?: self.host.openModelPicker()
            case nil: break
            }
            self.refresh()
        }
        pendingActions = work
        DispatchQueue.main.asyncAfter(deadline: .now() + actionDelay, execute: work)
    }

    // MARK: - Interview

    /// Opens the interview. `keepingAnswers: false` clears the earlier
    /// answers first; the plan stays until the new one is made.
    func openInterview(keepingAnswers: Bool = true) {
        if !keepingAnswers { store.update { $0.answers = [:] } }
        pendingActions?.cancel()
        justFinishedStep = nil
        page = .interview(0)
        openWindow()
    }

    func isChosen(_ option: LessonOption, in question: LessonQuestion) -> Bool {
        progress.answers[question.id]?.contains(option.id) ?? false
    }

    func choose(_ option: LessonOption, in question: LessonQuestion) {
        store.update {
            var chosen = $0.answers[question.id] ?? []
            if question.multiple {
                if let at = chosen.firstIndex(of: option.id) { chosen.remove(at: at) } else { chosen.append(option.id) }
            } else {
                chosen = [option.id]
            }
            $0.answers[question.id] = chosen
        }
    }

    func nextQuestion() {
        guard case .interview(let index) = page else { return }
        if index + 1 < catalog.interview.questions.count {
            page = .interview(index + 1)
        } else {
            finishInterview()
        }
    }

    func previousQuestion() {
        guard case .interview(let index) = page, index > 0 else { return }
        page = .interview(index - 1)
    }

    func finishInterview() {
        let plan = LessonPlan.recommend(
            answers: progress.answers, catalog: catalog, completed: progress.completedLessons)
        store.update {
            $0.plan = plan
            $0.interviewCompletedAt = Date()
        }
        let answered = catalog.interview.questions.filter { !(progress.answers[$0.id] ?? []).isEmpty }.count
        OnboardingTelemetry.lessonInterviewCompleted(answered: answered, recommended: plan.count)
        page = plan.isEmpty ? .overview : .plan
        syncHighlight()
    }

    // MARK: - Reading the app

    /// Reads the app now, finishing the current step if it holds.
    func refresh() {
        read()
        guard let lesson = activeLesson, let step = currentStep, checksItself(step), let condition = step.completeWhen
        else { return }
        recordBaseline(for: step, of: lesson)
        if holds(condition, for: lesson) {
            markDone(step, of: lesson)
            advance(lesson)
        }
    }

    private func read() {
        let next = host.snapshot()
        lastRead = Date()
        if next != snapshot { snapshot = next }
        recordMilestones()
    }

    private func recordMilestones() {
        let completed = progress.completedLessons
        let reached = catalog.index.milestones.filter {
            progress.milestones[$0.id] == nil && $0.when.holds(in: snapshot, completed: completed)
        }
        guard !reached.isEmpty else { return }
        let now = Date()
        store.update { progress in
            for milestone in reached { progress.milestones[milestone.id] = now }
        }
    }

    /// The app is only read on a timer while the window is on screen to show
    /// what changed. The read walks agents, models, chats and workflows on the
    /// main thread, and with the window closed it hung Macs short on memory.
    /// Opening the window or Home reads once, which catches up on steps and
    /// milestones reached meanwhile.
    private func updatePolling() {
        guard polls, isWindowOpen else {
            timer?.invalidate()
            timer = nil
            return
        }
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    var isPolling: Bool { timer != nil }

    private func tick() {
        if activeLesson == nil, Date().timeIntervalSince(lastRead) < Self.idleInterval { return }
        refresh()
    }

    private func syncHighlight() {
        var anchor: String?
        if isWindowOpen, case .lesson(let id) = page, id == progress.activeLesson {
            anchor = currentStep?.highlight
        }
        host.highlight(anchor)
    }
}
