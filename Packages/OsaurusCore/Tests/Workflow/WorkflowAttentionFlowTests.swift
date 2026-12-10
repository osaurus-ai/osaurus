//
//  WorkflowAttentionFlowTests.swift
//  osaurusTests
//
//  Needs you / Needs Attention end to end: what settles a problem (a later
//  finished run, for the same widget or none, or Dismiss until it fails
//  again), the one list every surface counts, the words and buttons on the
//  shared card, and Answer bringing its chat forward.
//

import Foundation
import Testing

@testable import OsaurusCore

/// Wednesday, Nov 18 2026, 10:00 UTC.
private let wednesday: Date = {
    var components = DateComponents(year: 2026, month: 11, day: 18, hour: 10, minute: 0)
    components.timeZone = TimeZone(identifier: "UTC")
    return Calendar(identifier: .gregorian).date(from: components)!
}()

private let utc = AutomationSentence.Style(locale: Locale(identifier: "en_US"), timeZone: TimeZone(identifier: "UTC")!)

private func fire(
    _ status: EventRunStatus, eventID: UUID = UUID(), at date: Date = wednesday, workflowRunID: UUID? = nil,
    reason: String? = nil
) -> EventRun {
    EventRun(
        eventId: eventID, eventName: "Download schedule", sourceKind: .schedule, actionKind: .workflow, firedAt: date,
        status: status, reason: reason, workflowRunId: workflowRunID,
        error: status == .failed ? "No default model is set." : nil)
}

private func run(
    _ status: WorkflowRunStatus = .completed, workflowID: UUID, widget: UUID? = nil,
    kind: WorkflowCaller.Kind = .user, at date: Date
) -> WorkflowRun {
    var caller = WorkflowCaller(kind: kind)
    caller.widgetInstanceID = widget
    var run = WorkflowRun(
        workflowID: workflowID, workflowName: "New Download", templateID: UUID(), templateVersion: 1,
        caller: caller, input: .object([:]), nodeIDs: ["read"], startedAt: date)
    run.status = status
    return run
}

private func attention(
    remedy: WorkflowActivityRemedy? = nil, started: Bool = false, at date: Date = wednesday,
    itemID: String? = "refused:1"
) -> WorkflowAttention {
    WorkflowAttention(
        workflowID: UUID(), workflowName: "New Download", date: date,
        explanation: WorkflowFailureExplanation(sentence: "It stopped.", failedStep: nil, shortReason: nil, remedy: remedy),
        runID: nil, itemID: itemID, eventID: UUID(), started: started)
}

@MainActor
struct WorkflowAttentionResolutionTests {
    private let workflowID = UUID()
    private let widget = UUID()

    private func settles(_ runs: [WorkflowRun], widget: UUID?, dismissedAt: Date? = nil) -> Bool {
        WorkflowsOverviewModel.isSettledByLater(
            fire(.failed, at: wednesday),
            action: WorkflowEventAction(workflowID: workflowID, widgetInstanceID: widget),
            finished: WorkflowsOverviewModel.finishedRuns(runs), dismissedAt: dismissedAt)
    }

    /// Run Again on a widget's failed refresh starts a run tied to no widget.
    @Test func aRunForNoWidgetSettlesAWidgetsFailure() {
        #expect(settles([run(workflowID: workflowID, at: wednesday + 60)], widget: widget))
        #expect(settles([run(workflowID: workflowID, widget: widget, at: wednesday + 60)], widget: widget))
    }

    @Test func anotherCopysRunDoesNotSettleIt() {
        let other = UUID()
        #expect(!settles([run(workflowID: workflowID, widget: other, at: wednesday + 60)], widget: widget))
        #expect(settles([run(workflowID: workflowID, widget: other, at: wednesday + 60)], widget: nil))
    }

    @Test func onlyALaterFinishedRunCounts() {
        #expect(!settles([run(workflowID: workflowID, at: wednesday - 60)], widget: widget))
        #expect(!settles([run(.failed, workflowID: workflowID, at: wednesday + 60)], widget: widget))
        #expect(!settles([run(workflowID: workflowID, kind: .workflow, at: wednesday + 60)], widget: nil))
        #expect(!settles([], widget: nil))
    }

    @Test func dismissHoldsUntilANewerFailure() {
        #expect(settles([], widget: nil, dismissedAt: wednesday + 1))
        #expect(!settles([], widget: nil, dismissedAt: wednesday - 1))
        #expect(WorkflowAttentionDismissals.hides(dismissedAt: wednesday, problemAt: nil))
        #expect(!WorkflowAttentionDismissals.hides(dismissedAt: nil, problemAt: wednesday))
    }

    @Test func dismissalsPersistAndForgetDeletedAutomations() throws {
        let suite = "osaurus.tests.dismissals.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let kept = UUID()
        let deleted = UUID()
        let store = WorkflowAttentionDismissals(defaults: defaults)
        store.dismiss(kept, at: wednesday)
        store.dismiss(deleted, at: wednesday)
        #expect(WorkflowAttentionDismissals(defaults: defaults).dismissed == [kept: wednesday, deleted: wednesday])
        store.prune(keeping: [kept])
        #expect(WorkflowAttentionDismissals(defaults: defaults).dismissed == [kept: wednesday])
    }
}

@MainActor
struct WorkflowAttentionListTests {
    private static func workflow(_ name: String) -> InstalledWorkflow {
        InstalledWorkflow(template: WF.template(WF.intake(), name: name), bindings: InstallBindings())
    }

    /// The sidebar's mark, Home's rows and Activity's count are one list.
    @Test func everySurfaceCountsTheSameProblems() {
        let refused = Self.workflow("Refused")
        let failed = Self.workflow("Failed")
        let broken = Self.workflow("Broken")
        let settled = Self.workflow("Settled")
        let widget = UUID()
        func event(_ workflow: InstalledWorkflow, widget: UUID? = nil) -> OsaurusEvent {
            OsaurusEvent(
                name: workflow.name, source: AutomationDefaults.schedule,
                action: .workflow(WorkflowEventAction(workflowID: workflow.id, widgetInstanceID: widget)))
        }
        let refusedEvent = event(refused, widget: widget)
        let failedEvent = event(failed)
        let brokenEvent = event(broken)
        let settledEvent = event(settled)
        let failedRun = run(.failed, workflowID: failed.id, at: wednesday)
        let fires: [UUID: EventRun] = [
            refusedEvent.id: fire(.failed, eventID: refusedEvent.id, at: wednesday - 60, reason: "workflow_missing_keys"),
            failedEvent.id: fire(.failed, eventID: failedEvent.id, at: wednesday, workflowRunID: failedRun.id),
        ]
        let facts: [UUID: [WorkflowsSidebarModel.AutomationFacts]] = [
            refused.id: [.init(event: refusedEvent, latestSettled: .failed)],
            failed.id: [.init(event: failedEvent, latestSettled: .failed)],
            broken.id: [.init(event: brokenEvent, latestSettled: nil, hasTargetProblem: true)],
            settled.id: [.init(event: settledEvent, latestSettled: nil)],
        ]
        let all = [refused, failed, broken, settled]
        let list = WorkflowActivityFeed.attention(
            workflows: all, automations: facts, latestSettled: { fires[$0] },
            run: { $0 == failedRun.id ? failedRun : nil }, targetProblem: { _ in "Its folder is gone." }, now: wednesday)
        #expect(list.count == WorkflowsSidebar.issueCount(workflows: all, automations: facts))
        #expect(Set(list.map(\.workflowName)) == ["Refused", "Failed", "Broken"])

        let byName = Dictionary(uniqueKeysWithValues: list.map { ($0.workflowName, $0) })
        #expect(byName["Refused"]?.eventID == refusedEvent.id)
        #expect(byName["Refused"]?.widgetInstanceID == widget)
        #expect(byName["Refused"]?.started == false)
        #expect(byName["Refused"]?.explanation.remedy == .addKeys)
        #expect(byName["Failed"]?.started == true)
        #expect(byName["Failed"]?.runID == failedRun.id)
        #expect(byName["Broken"]?.isTargetProblem == true)
        #expect(byName["Broken"]?.eventID == brokenEvent.id)
    }

    @Test func aRefusedFireOffersTheFixItsReasonNames() {
        func remedy(_ reason: String?, needsSetup: Bool) -> WorkflowActivityRemedy? {
            WorkflowFailureSentence.explain(
                refused: fire(.failed, reason: reason), workflowName: "New Download", needsSetup: needsSetup
            ).remedy
        }
        #expect(remedy("workflow_missing_keys", needsSetup: false) == .addKeys)
        #expect(remedy("workflow_needs_setup", needsSetup: true) == .setUp)
        #expect(remedy("workflow_needs_setup", needsSetup: false) == nil)
        #expect(remedy("invalid_input", needsSetup: false) == .fixAutomation)
        #expect(WorkflowActivityRemedy.addKeys.title == "Add Keys")
        #expect(WorkflowActivityRemedy.setUp.title == "Set Up")
    }

    private static let replySchema: JSONValue = .object([
        "type": .string("object"),
        "required": .array([.string("email"), .string("goal")]),
        "properties": .object([
            "email": .object(["type": .string("string"), "title": .string("Email you received")]),
            "goal": .object(["type": .string("string"), "title": .string("What you want to say")]),
            "tone": .object(["type": .string("string"), "title": .string("Tone"), "enum": .array([.string("Warm")])]),
        ]),
    ])

    @Test func inputProblemsUseTheNamesOnTheAutomation() {
        let missing = JSONSchemaValidator.validate(.object(["tone": .string("Warm")]), against: Self.replySchema)
        #expect(
            WorkflowRunWorker.inputProblem(missing, schema: Self.replySchema)
                == "The automation leaves out Email you received and What you want to say.")
        let wrong = JSONSchemaValidator.validate(
            .object(["email": .string("a"), "goal": .string("b"), "tone": .string("Cold")]), against: Self.replySchema)
        #expect(
            WorkflowRunWorker.inputProblem(wrong, schema: Self.replySchema)
                == "The automation gives Tone a value the workflow does not accept.")
        #expect(
            WorkflowRunWorker.inputProblem([SchemaIssue(path: "$", message: "expected object, got string")], schema: Self.replySchema)
                == "The automation's input does not fit the workflow.")
    }

    @Test func anInputProblemRecordedTheOldWayReadsInPlainWordsWithItsFix() {
        var refused = fire(.failed, reason: "invalid_input")
        refused.error = "The automation's input does not fit the workflow: $.email: is required; $.goal: is required"
        let explanation = WorkflowFailureSentence.explain(
            refused: refused, workflowName: "Email Reply", inputSchema: Self.replySchema)
        #expect(
            explanation.sentence
                == "Osaurus could not start Email Reply. The automation leaves out Email you received and What you want to say.")
        #expect(explanation.remedy == .fixAutomation)

        let card = WorkflowAttention(
            workflowID: UUID(), workflowName: "Email Reply", date: Date(), explanation: explanation, runID: nil,
            itemID: WorkflowActivityItem.id(refused: refused.id), eventID: refused.eventId)
        #expect(!card.isTargetProblem)
        #expect(card.buttons.map(\.title) == ["Open Automation", "See What Happened"])
        #expect(card.menu.map(\.title) == ["Run Again", "Dismiss"])
    }
}

@MainActor
struct WorkflowLaunchModelWaitTests {
    private static func workflow(slots: [ModelRequirement], bound: [String: String] = [:]) -> InstalledWorkflow {
        var installed = InstalledWorkflow(template: WF.template(WF.intake(), name: "Reply"), bindings: InstallBindings())
        installed.template.requirements.models = slots
        installed.bindings.models = bound
        return installed
    }

    @Test func waitsOnEveryModelASlotCanResolveTo() async {
        let installed = Self.workflow(
            slots: [ModelRequirement(slot: "a", preferred: "router/fast"), ModelRequirement(slot: "b")],
            bound: ["b": "openai/gpt-5"])
        var awaited: [String] = []
        await WorkflowRunWorker.awaitModelProviders(of: installed, defaultModel: "router/fast") { awaited.append($0) }
        #expect(awaited == ["router/fast", "openai/gpt-5"])
    }

    @Test func aWorkflowWithoutModelsWaitsOnNothing() async {
        let installed = Self.workflow(slots: [])
        var awaited: [String] = []
        await WorkflowRunWorker.awaitModelProviders(of: installed, defaultModel: "openai/gpt-5") { awaited.append($0) }
        #expect(awaited.isEmpty)
    }
}

struct WorkflowAttentionWordsTests {
    @Test func theTitleSaysWhetherItStarted() {
        #expect(attention().title(now: wednesday, style: utc) == "New Download could not start today")
        #expect(
            attention(started: true, at: wednesday - 86_400).title(now: wednesday, style: utc)
                == "New Download did not finish yesterday")
    }

    @Test func theCardPutsTheFixFirstAndKeepsRunAgainAndDismissInMore() {
        let withFix = attention(remedy: .fix(.chooseModel))
        #expect(withFix.buttons == [.remedy(.fix(.chooseModel)), .seeWhatHappened])
        #expect(withFix.menu == [.runAgain, .dismiss])
        let plain = attention()
        #expect(plain.buttons == [.runAgain, .seeWhatHappened])
        #expect(plain.menu == [.dismiss])
        let broken = attention(remedy: .fixAutomation, itemID: nil)
        #expect(broken.buttons == [.remedy(.fixAutomation)])
        #expect(broken.menu == [.dismiss])
        let badInput = attention(remedy: .fixAutomation)
        #expect(badInput.buttons == [.remedy(.fixAutomation), .seeWhatHappened])
        #expect(badInput.menu == [.runAgain, .dismiss])
    }

    @Test func theWorkflowsPageSaysItNeedsAttention() {
        let line = WorkflowStatusLine.line(needsSetup: false, needsAttention: true, automations: [], lastRun: nil)
        #expect(line.text == "Needs attention.")
        #expect(line.tone == .error)
        #expect(WorkflowStatusLine.line(needsSetup: true, needsAttention: true, automations: [], lastRun: nil).tone == .warning)
    }

    @Test func anAutomationThatCouldNotStartSaysSo() {
        let event = OsaurusEvent(
            name: "D", source: AutomationDefaults.schedule, action: .workflow(WorkflowEventAction(workflowID: UUID())))
        let refused = WorkflowAutomationState.line(event, latestSettled: fire(.failed), now: wednesday, style: utc)
        #expect(refused.text == "Could not start today")
        let failed = WorkflowAutomationState.line(
            event, latestSettled: fire(.failed, workflowRunID: UUID()), now: wednesday, style: utc)
        #expect(failed.text == "Last run failed today")
    }

    @Test func recentRunsCountRefusedFiresAsFailures() {
        let id = UUID()
        let outcomes = WorkflowHealth.outcomes(
            [run(workflowID: id, at: wednesday - 120), run(workflowID: id, at: wednesday)],
            refused: [fire(.failed, at: wednesday - 60)])
        #expect(outcomes == [true, false, true])
    }
}

@MainActor
struct AttentionOpenerTests {
    /// Answer on Home: the chat's tab comes forward and the window shows Chat.
    @Test func answerBringsTheChatsTabForwardOnChat() async throws {
        try await ChatHistoryTestStorage.run {
            let stored = ChatSessionData(
                id: UUID(), title: "Waiting on you",
                turns: [ChatTurnData(role: .user, content: "Sort my downloads")], agentId: Agent.defaultId)
            ChatSessionStore.save(stored)
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId, sessionData: stored)
            window.newTab()
            window.showMainSurface(.home)
            #expect(window.session.sessionId != stored.id)
            let question = AttentionItem(
                kind: .clarification, agentId: Agent.defaultId, sessionId: stored.id, title: "Which folder?", body: "")
            ChatWindowManager.shared.withRegisteredWindowStateForTesting(window) {
                AttentionOpener.openSession(stored.id, item: question)
                #expect(window.session.sessionId == stored.id)
                #expect(window.mainSurface == .chat)
                window.cleanup()
            }
        }
    }
}
