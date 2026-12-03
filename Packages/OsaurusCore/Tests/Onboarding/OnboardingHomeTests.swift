//
//  OnboardingHomeTests.swift
//  OsaurusCoreTests
//
//  The walkthrough waits on Home: a window shown on Home leaves the opening
//  armed, Meet your team starts it in a fresh Orchestrator chat or resumes
//  it, and the row shows only while there is a walkthrough to do.
//

import Foundation
import Testing

@testable import OsaurusCore

/// Shares `OnboardingFirstRun.shared` with the agent-turn suite, so it runs
/// inside that serialized suite.
extension OnboardingAgentTurnTests {
    private func isolatedRun() -> (OnboardingFirstRun, OnboardingPlanStore, UserDefaults) {
        let run = OnboardingFirstRun.shared
        let store = OnboardingPlanStore(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(
                "onboarding-home-\(UUID().uuidString).json"))
        let defaults = UserDefaults(suiteName: "onboarding-home-\(UUID().uuidString)")!
        run.resetForTesting(store: store, defaults: defaults)
        run.brainOverride = .local(comfortable: true)
        return (run, store, defaults)
    }

    @Test
    func aWindowShownOnHome_leavesTheOpeningArmed() {
        let (run, _, defaults) = isolatedRun()
        defer { run.resetForTesting(store: .shared, defaults: .standard) }
        defaults.set(true, forKey: OnboardingFirstRun.openingPendingKey)

        run.windowShown(ChatSession(), surface: .home)

        #expect(defaults.bool(forKey: OnboardingFirstRun.openingPendingKey))
        #expect(run.plan == nil)
        #expect(HomeDayOne.meetTeam(run) == .start)
    }

    @Test
    func meetYourTeam_isHidden_withoutTheOpeningOrAPlan_andOnceThePlanFinished() {
        let (run, store, defaults) = isolatedRun()
        defer { run.resetForTesting(store: .shared, defaults: .standard) }
        #expect(HomeDayOne.meetTeam(run) == .hidden)

        var plan = OnboardingPlan(sessionId: UUID())
        plan.finishReason = .dismissed
        store.save(plan)
        defaults.set(true, forKey: OnboardingFirstRun.openingPendingKey)
        run.resetForTesting(store: store, defaults: defaults)
        #expect(HomeDayOne.meetTeam(run) == .hidden)
    }

    @Test
    func anUnfinishedPlanWhoseChatIsGone_startsAgain() {
        let (run, store, defaults) = isolatedRun()
        defer { run.resetForTesting(store: .shared, defaults: .standard) }
        store.save(OnboardingPlan(sessionId: UUID()))
        run.resetForTesting(store: store, defaults: defaults)

        #expect(run.resumableSessionId == nil)
        #expect(HomeDayOne.meetTeam(run) == .start)
    }

    @Test
    func startFromHome_startsTheWalkthrough_inAFreshOrchestratorChat_thenResumesIt() async throws {
        try await ChatHistoryTestStorage.run {
            let (run, _, defaults) = isolatedRun()
            defer { run.resetForTesting(store: .shared, defaults: .standard) }
            defaults.set(true, forKey: OnboardingFirstRun.openingPendingKey)
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }
            window.showMainSurfaceFromRail(.home)

            await run.startFromHome(in: window)?.value

            #expect(window.mainSurface == .chat)
            #expect(!defaults.bool(forKey: OnboardingFirstRun.openingPendingKey))
            #expect((window.session.agentId ?? Agent.defaultId) == Agent.defaultId)
            #expect(window.session.turns.count == 1, "the authored opening")
            let plan = try #require(run.plan)
            #expect(!plan.isFinished)
            let sessionId = try #require(window.session.sessionId)
            #expect(plan.sessionId == sessionId)

            // Back on Home in a new chat, Continue returns to the walkthrough's chat.
            window.showMainSurfaceFromRail(.home)
            window.startNewChat(with: Agent.defaultId)
            #expect(run.resumableSessionId == sessionId)
            #expect(HomeDayOne.meetTeam(run) == .resume)
            #expect(run.startFromHome(in: window) == nil, "resuming starts nothing new")
            #expect(window.mainSurface == .chat)
            #expect(window.session.sessionId == sessionId)
        }
    }
}
