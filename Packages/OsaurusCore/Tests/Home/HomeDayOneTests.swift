//
//  HomeDayOneTests.swift
//  osaurusTests
//
//  Home on day one: which step rows show for each done state, that the
//  Store step never does, the status line, and the greeting switching
//  back once nothing is left.
//

import Foundation
import Testing

@testable import OsaurusCore

struct HomeDayOneTests {
    private let tryID = UUID()
    private let automateID = UUID()

    private func make(
        meetTeam: HomeDayOne.MeetTeam = .hidden,
        done: Set<WorkflowsGetStartedModel.Step> = [],
        hasWorkflows: Bool = true,
        dismissed: Bool = false,
        boardStarters: [UUID] = [],
        canAutomate: Bool = true
    ) -> HomeDayOne {
        var getStarted = WorkflowsGetStartedModel()
        getStarted.done = done
        getStarted.tryWorkflowID = tryID
        getStarted.automateWorkflowID = automateID
        return HomeDayOne.make(
            meetTeam: meetTeam, getStarted: getStarted, hasWorkflows: hasWorkflows, dismissed: dismissed,
            boardStarters: boardStarters, canAutomate: { _ in canAutomate })
    }

    @Test
    func starterWidgetsOnTheBoard_turnTheFirstRunIntoFillingTheBoard() {
        let starters = [UUID(), UUID()]
        #expect(make(boardStarters: starters).steps == [.fillBoard(starters), .automate(automateID), .create])
        #expect(make(done: [.tryOne], boardStarters: starters).steps == [.automate(automateID), .create])
        #expect(make(dismissed: true, boardStarters: starters).steps.isEmpty)
    }

    @Test
    func aFreshInstall_listsMeetYourTeam_thenTheThreeWorkflowSteps() {
        let dayOne = make(meetTeam: .start)
        #expect(dayOne.steps == [.meetTeam(resumes: false), .tryOne(tryID), .automate(automateID), .create])
        #expect(dayOne.isActive)
        #expect(make(meetTeam: .resume).steps.first == .meetTeam(resumes: true))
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
    func aHiddenCard_orNoWorkflows_leavesOnlyMeetYourTeam() {
        #expect(make(meetTeam: .start, dismissed: true).steps == [.meetTeam(resumes: false)])
        #expect(make(meetTeam: .start, hasWorkflows: false).steps == [.meetTeam(resumes: false)])
        #expect(!make(dismissed: true).isActive)
    }

    @Test
    func aWorkflowWithNothingToAutomate_hasNoAutomateRow() {
        #expect(make(canAutomate: false).steps == [.tryOne(tryID), .create])
    }

    @Test
    func theGreeting_switchesBack_onceEveryStepIsDone() {
        #expect(make(meetTeam: .start, done: [.tryOne, .automate, .create]).isActive)
        #expect(!make(meetTeam: .hidden, done: [.tryOne, .automate, .create]).isActive)
    }

    @Test
    func theStatusLine_countsTheSteps() {
        #expect(HomeDayOne.statusLine(steps: 3) == "Your team is set up. 3 things to get started.")
        #expect(HomeDayOne.statusLine(steps: 1) == "Your team is set up. 1 thing to get started.")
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
        let onlyMeetTeam = { model.dayOne.steps.allSatisfy { if case .meetTeam = $0 { true } else { false } } }
        for _ in 0 ..< 100 where !onlyMeetTeam() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(onlyMeetTeam())
    }

    @Test
    func theAutomationSentence_startsWithACapital() {
        let folder = AutomationPresets.Kind.folder(suggestedPath: "~/Downloads")
        #expect(HomeDayOne.automationSentence(folder) == AutomationPresets.title(folder))
        let sentence = HomeDayOne.automationSentence(.schedule(.daily(hour: 8, minute: 0)))
        #expect(sentence.first?.isUppercase == true)
    }
}
