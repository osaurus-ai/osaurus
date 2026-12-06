//
//  HomeStartCardRetirement.swift
//  osaurus
//
//  Builds that ended setup on Home's Start card, or on the chat walkthrough
//  before it. Once, at launch, before Home draws, and only after setup is
//  done: the card's saved state goes, so the starter widgets seed as they
//  would have, and a walkthrough armed and never started, or started and
//  left unfinished, ends quietly. Home's Start here takes their place, and
//  someone whose card was still up is greeted as a newcomer.
//

import Foundation

@MainActor
enum HomeStartCardRetirement {
    static let doneKey = "home.firstRun.retired"
    static let retiredKeys = [
        "home.firstRun.pending", "home.firstRun.tried", "home.firstRun.ending", "home.firstRun.migratedWalkthrough",
    ]

    /// Whether anything was left to retire.
    @discardableResult
    static func run(
        defaults: UserDefaults = .standard, plans: OnboardingPlanStore = .shared,
        lessons: LessonProgressStore = .shared,
        planEnded: () -> Void = { OnboardingFirstRun.shared.forgetCachedPlan() }
    ) -> Bool {
        guard !defaults.bool(forKey: doneKey), !OnboardingService.shouldShowOnboarding(in: defaults) else { return false }
        defaults.set(true, forKey: doneKey)
        var retired = false
        if defaults.bool(forKey: "home.firstRun.pending") { lessons.noteFreshInstall() }
        for key in retiredKeys where defaults.object(forKey: key) != nil {
            defaults.removeObject(forKey: key)
            retired = true
        }
        if defaults.bool(forKey: OnboardingFirstRun.openingPendingKey) {
            defaults.removeObject(forKey: OnboardingFirstRun.openingPendingKey)
            retired = true
        }
        if var plan = plans.load(), !plan.isFinished {
            plan.finish(.dismissed)
            plans.save(plan)
            planEnded()
            retired = true
        }
        return retired
    }
}
