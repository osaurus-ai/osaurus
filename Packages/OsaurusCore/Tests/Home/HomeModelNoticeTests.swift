//
//  HomeModelNoticeTests.swift
//  osaurusTests
//
//  Home's model notice, and retiring the Start card's saved state from
//  earlier builds.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct HomeModelNoticeTests {
    private func defaults() -> UserDefaults {
        let name = "home-notice-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    /// Skip setup's Osaurus Cloud is said on Home, with the credit until
    /// the claim is refused, and only while Cloud still answers.
    @Test func skippingToCloud_isSaid_untilAnotherModelAnswers() {
        let cloud = OnboardingBrainState.provider(OnboardingBrainState.osaurusCloudName)
        #expect(HomeCloudNotice.skippedToCloudNotice(cloud, skippedToCloud: false, credit: nil) == nil)
        for credit: WelcomeCreditService.Resolution? in [nil, .granted] {
            let notice = HomeCloudNotice.skippedToCloudNotice(cloud, skippedToCloud: true, credit: credit)
            #expect(notice?.contains("free credit") == true)
        }
        for credit: WelcomeCreditService.Resolution? in [.hidden, .redeemed] {
            let notice = HomeCloudNotice.skippedToCloudNotice(cloud, skippedToCloud: true, credit: credit)
            #expect(notice?.contains("Osaurus Cloud") == true)
            #expect(notice?.contains("credit") == false)
        }
        for brain: OnboardingBrainState in [.local(comfortable: true), .provider("Anthropic")] {
            #expect(HomeCloudNotice.kind(brain, skippedToCloud: true, credit: nil) == nil, "\(brain)")
        }
        #expect(HomeCloudNotice.kind(.none, skippedToCloud: false, credit: nil) == .noModel)
        #expect(HomeCloudNotice.kind(.bridged, skippedToCloud: false, credit: nil) == .downloading)

        let defaults = defaults()
        #expect(!HomeCloudNotice.skippedToCloud(defaults))
        HomeCloudNotice.noteSkippedToCloud(defaults)
        #expect(HomeCloudNotice.skippedToCloud(defaults))
    }

    // MARK: Retiring the Start card

    private func retirementCase(
        setUp: Bool = true, armed: Bool = false, cardPending: Bool = false, plan: OnboardingPlan? = nil
    ) -> (defaults: UserDefaults, plans: OnboardingPlanStore, lessons: LessonProgressStore) {
        let defaults = defaults()
        if setUp {
            defaults.set(true, forKey: OnboardingService.hasCompletedOnboardingKey)
            defaults.set(OnboardingService.currentOnboardingVersion, forKey: OnboardingService.onboardingVersionKey)
        }
        if armed { OnboardingFirstRun.armOpening(defaults: defaults) }
        if cardPending { defaults.set(true, forKey: "home.firstRun.pending") }
        let plans = OnboardingPlanStore(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("retire-plan-\(UUID().uuidString).json"))
        if let plan { plans.save(plan) }
        return (defaults, plans, LessonProgressStore(defaults: defaults))
    }

    private func retire(_ c: (defaults: UserDefaults, plans: OnboardingPlanStore, lessons: LessonProgressStore)) -> Bool {
        HomeStartCardRetirement.run(defaults: c.defaults, plans: c.plans, lessons: c.lessons, planEnded: {})
    }

    @Test func aStartCardStillUp_givesWayToLessons_once() {
        let c = retirementCase(cardPending: true)
        #expect(retire(c))
        #expect(c.defaults.object(forKey: "home.firstRun.pending") == nil)
        #expect(c.lessons.isNewcomer, "the person never got past setup's end")

        c.defaults.set(true, forKey: "home.firstRun.pending")
        #expect(!retire(c), "runs once")
    }

    @Test func anArmedOrUnfinishedWalkthrough_endsQuietly() {
        let armed = retirementCase(armed: true)
        #expect(retire(armed))
        #expect(!armed.defaults.bool(forKey: OnboardingFirstRun.openingPendingKey))

        let unfinished = retirementCase(plan: OnboardingPlan(sessionId: UUID()))
        #expect(retire(unfinished))
        #expect(unfinished.plans.load()?.finishReason == .dismissed)
        #expect(!unfinished.lessons.isNewcomer)
    }

    @Test func aFinishedWalkthrough_staysAsItIs() {
        var done = OnboardingPlan(sessionId: UUID())
        done.finish(.firstTask)
        let c = retirementCase(plan: done)
        #expect(!retire(c))
        #expect(c.plans.load()?.finishReason == .firstTask)
    }

    @Test func beforeSetupFinishes_nothingMoves() {
        let c = retirementCase(setUp: false, armed: true)
        #expect(!retire(c))
        #expect(c.defaults.bool(forKey: OnboardingFirstRun.openingPendingKey))
        #expect(!c.defaults.bool(forKey: HomeStartCardRetirement.doneKey))
    }
}
