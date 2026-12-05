//
//  HomeDayOneTests.swift
//  osaurusTests
//
//  Home ▸ Getting started: which step rows show for each done state, that
//  the Store step never does, and that Hide and Show Again use the Get
//  Started card's flag.
//

import Foundation
import Testing

@testable import OsaurusCore

struct HomeDayOneTests {
    private let tryID = UUID()
    private let automateID = UUID()

    private func make(
        done: Set<WorkflowsGetStartedModel.Step> = [],
        hasWorkflows: Bool = true,
        dismissed: Bool = false,
        canAutomate: Bool = true
    ) -> HomeDayOne {
        var getStarted = WorkflowsGetStartedModel()
        getStarted.done = done
        getStarted.tryWorkflowID = tryID
        getStarted.automateWorkflowID = automateID
        return HomeDayOne.make(
            getStarted: getStarted, hasWorkflows: hasWorkflows, dismissed: dismissed,
            canAutomate: { _ in canAutomate })
    }

    @Test
    func aFreshInstall_listsTheThreeWorkflowSteps() {
        let dayOne = make()
        #expect(dayOne.steps == [.tryOne(tryID), .automate(automateID), .create])
        #expect(dayOne.isActive)
    }

    @Test
    func eachDoneStep_leavesTheList_andTheStoreStepNeverShows() {
        #expect(make(done: [.tryOne]).steps == [.automate(automateID), .create])
        #expect(make(done: [.automate]).steps == [.tryOne(tryID), .create])
        #expect(make(done: [.create]).steps == [.tryOne(tryID), .automate(automateID)])
        #expect(make(done: [.tryOne, .create]).steps == [.automate(automateID)])
        #expect(make(done: [.store]).steps == [.tryOne(tryID), .automate(automateID), .create])
        #expect(make(done: [.tryOne, .automate, .create]).steps.isEmpty)
    }

    @Test
    func aHiddenSection_orNoWorkflows_listsNothing() {
        #expect(!make(dismissed: true).isActive)
        #expect(!make(hasWorkflows: false).isActive)
    }

    @Test
    func aWorkflowWithNothingToAutomate_hasNoAutomateRow() {
        #expect(make(canAutomate: false).steps == [.tryOne(tryID), .create])
    }

    @Test
    func hideAndShowAgain_shareTheGetStartedCardsFlag() throws {
        let suite = "HomeDayOneTests.hide.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        HomeDayOne.setHidden(true, defaults)
        #expect(defaults.bool(forKey: WorkflowsGetStartedStore.dismissedKey))
        HomeDayOne.setHidden(false, defaults)
        #expect(!defaults.bool(forKey: WorkflowsGetStartedStore.dismissedKey))
    }

    @Test
    @MainActor
    func theWelcomeHeader_namesTheTimeOfDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let morning = calendar.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 9))!
        #expect(HomeHeader.welcome(morning, calendar: calendar) == "Good morning. Welcome to Osaurus.")
        #expect(HomeHeader.firstRunLine == "Pick one thing to try. It takes about a minute.")
    }

    @Test
    @MainActor
    func stepRows_neverCountTowardWhatNeedsYou() {
        // The rail dot and "things need you" read only Needs you's own rows.
        let line = HomeStatusLine.make(needsYou: 0, ranOnTheirOwn: 0)
        #expect(line.isQuiet)
        #expect(HomeNeedsYouModel.rows(pending: [], failures: [], now: Date()).isEmpty)
    }

    @Test
    @MainActor
    func aDefaultsWriteOffTheMainThread_isPickedUpOnMain() async throws {
        let suite = "HomeDayOneTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = HomeDayOneModel(defaults: defaults)
        nonisolated(unsafe) let writer = defaults
        await Task.detached { writer.set(true, forKey: WorkflowsGetStartedStore.dismissedKey) }.value
        for _ in 0 ..< 100 where model.dayOne.isActive { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!model.dayOne.isActive)
    }

    @Test
    func theAutomationSentence_startsWithACapital() {
        let folder = AutomationPresets.Kind.folder(suggestedPath: "~/Downloads")
        #expect(HomeDayOne.automationSentence(folder) == AutomationPresets.title(folder))
        let sentence = HomeDayOne.automationSentence(.schedule(.daily(hour: 8, minute: 0)))
        #expect(sentence.first?.isUppercase == true)
    }
}
