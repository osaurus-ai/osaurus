//
//  LessonProgressStore.swift
//  osaurus
//
//  What the person has done in Lessons: finished steps by lesson and step
//  id, finished lessons, the interview's answers and the plan it made, the
//  lesson in progress, milestones reached, and whether the Lessons window
//  was open. Ids the catalog no longer has are kept but
//  ignored, so editing a lesson never resets anyone's progress.
//

import Combine
import Foundation

struct LessonProgress: Codable, Equatable {
    struct Record: Codable, Equatable {
        var doneSteps: Set<String> = []
        var startedAt: Date?
        var completedAt: Date?
        /// Counts taken when `baselineStep` began, for `increased`.
        var baselineStep: String?
        var baseline: [String: Int] = [:]

        init(
            doneSteps: Set<String> = [], startedAt: Date? = nil, completedAt: Date? = nil,
            baselineStep: String? = nil, baseline: [String: Int] = [:]
        ) {
            self.doneSteps = doneSteps
            self.startedAt = startedAt
            self.completedAt = completedAt
            self.baselineStep = baselineStep
            self.baseline = baseline
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            doneSteps = (try? c.decodeIfPresent(Set<String>.self, forKey: .doneSteps)) ?? []
            startedAt = try? c.decodeIfPresent(Date.self, forKey: .startedAt)
            completedAt = try? c.decodeIfPresent(Date.self, forKey: .completedAt)
            baselineStep = try? c.decodeIfPresent(String.self, forKey: .baselineStep)
            baseline = (try? c.decodeIfPresent([String: Int].self, forKey: .baseline)) ?? [:]
        }
    }

    var lessons: [String: Record] = [:]
    /// Question id to the chosen option ids.
    var answers: [String: [String]] = [:]
    var interviewCompletedAt: Date?
    /// Lessons in the order the interview recommends them.
    var plan: [String] = []
    var activeLesson: String?
    /// Set when onboarding finished in this install, so Home greets a
    /// newcomer; people upgrading never see the welcome.
    var freshInstall = false
    /// The Lessons window was open when last seen, so it opens again.
    var windowOpen = false
    /// Milestone id to when it was first reached.
    var milestones: [String: Date] = [:]
    /// The last of `milestoneRechecks` applied. Saved progress without it
    /// predates them all.
    var milestonesRevision = Self.latestMilestoneRevision

    /// Milestones once reached too easily, by the revision that stopped
    /// it: they're forgotten once, then come back only if they hold. 1:
    /// the default team arrives with Calendar, Mail and folders set.
    static let milestoneRechecks: [(revision: Int, ids: Set<String>)] = [
        (1, ["calendar", "mail", "folder"])
    ]
    static var latestMilestoneRevision: Int { milestoneRechecks.map(\.revision).max() ?? 0 }

    /// Forgets the milestones rechecked since `milestonesRevision`.
    mutating func applyMilestoneRechecks() {
        let from = milestonesRevision
        for recheck in Self.milestoneRechecks where recheck.revision > from {
            for id in recheck.ids { milestones[id] = nil }
        }
        milestonesRevision = Self.latestMilestoneRevision
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        lessons = (try? c.decodeIfPresent([String: Record].self, forKey: .lessons)) ?? [:]
        answers = (try? c.decodeIfPresent([String: [String]].self, forKey: .answers)) ?? [:]
        interviewCompletedAt = try? c.decodeIfPresent(Date.self, forKey: .interviewCompletedAt)
        plan = (try? c.decodeIfPresent([String].self, forKey: .plan)) ?? []
        activeLesson = try? c.decodeIfPresent(String.self, forKey: .activeLesson)
        freshInstall = (try? c.decodeIfPresent(Bool.self, forKey: .freshInstall)) ?? false
        windowOpen = (try? c.decodeIfPresent(Bool.self, forKey: .windowOpen)) ?? false
        milestones = (try? c.decodeIfPresent([String: Date].self, forKey: .milestones)) ?? [:]
        milestonesRevision = (try? c.decodeIfPresent(Int.self, forKey: .milestonesRevision)) ?? 0
    }

    func record(_ lesson: String) -> Record { lessons[lesson] ?? Record() }

    func isCompleted(_ lesson: String) -> Bool { lessons[lesson]?.completedAt != nil }

    var completedLessons: Set<String> {
        Set(lessons.compactMap { $0.value.completedAt == nil ? nil : $0.key })
    }

    func isStarted(_ lesson: String) -> Bool {
        guard let record = lessons[lesson] else { return false }
        return record.startedAt != nil || !record.doneSteps.isEmpty
    }

    /// The first step of `lesson` not done yet.
    func currentStep(of lesson: Lesson) -> LessonStep? {
        let done = record(lesson.id).doneSteps
        return lesson.steps.first { !done.contains($0.id) }
    }

    /// Finished steps of `lesson` that the lesson still has.
    func doneCount(of lesson: Lesson) -> Int {
        let done = record(lesson.id).doneSteps
        return lesson.steps.filter { done.contains($0.id) }.count
    }
}

@MainActor
final class LessonProgressStore: ObservableObject {
    static let shared = LessonProgressStore()
    static let stateKey = "lessons.progress"

    @Published private(set) var progress: LessonProgress

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.stateKey),
            let saved = try? JSONDecoder().decode(LessonProgress.self, from: data)
        {
            progress = saved
        } else {
            progress = LessonProgress()
        }
        if progress.milestonesRevision < LessonProgress.latestMilestoneRevision {
            update { $0.applyMilestoneRechecks() }
        }
    }

    /// A newcomer: onboarding finished in this install, and they have not
    /// opened the interview or a lesson yet.
    var isNewcomer: Bool {
        progress.freshInstall && progress.interviewCompletedAt == nil && progress.answers.isEmpty
            && !progress.lessons.values.contains { $0.startedAt != nil || !$0.doneSteps.isEmpty }
    }

    /// Onboarding just finished: welcome the person on Home.
    func noteFreshInstall() {
        update { $0.freshInstall = true }
    }

    func update(_ change: (inout LessonProgress) -> Void) {
        var next = progress
        change(&next)
        guard next != progress else { return }
        progress = next
        if let data = try? JSONEncoder().encode(next) { defaults.set(data, forKey: Self.stateKey) }
    }

    /// Forgets every lesson, answer and plan, for Start Over. Milestones
    /// stay: they record what the person did in the app, not in Lessons.
    func reset() {
        let kept = progress
        update {
            $0 = LessonProgress()
            $0.freshInstall = kept.freshInstall
            $0.windowOpen = kept.windowOpen
            $0.milestones = kept.milestones
            $0.milestonesRevision = kept.milestonesRevision
        }
    }
}
