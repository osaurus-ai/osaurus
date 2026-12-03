//
//  DelegationReviewTests.swift
//  OsaurusCoreTests
//
//  Confirm Before Delegating: the card's decision, the gate's outcome, the
//  local decision log, and the declarative keys.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Delegation review")
struct DelegationReviewTests {

    private static let roster: [DelegationReview.Target] = [
        .init(name: "Planner", kind: .agent, summary: "Calendar and Reminders."),
        .init(name: "Research", kind: .helper, summary: "The web."),
        .init(name: "Morning Brief", kind: .workflow, summary: "Your day."),
    ]

    private static func request(
        _ proposal: DelegationReview.Proposal, kind: DelegationReview.TargetKind = .helper
    ) -> DelegationReview.Request {
        DelegationReview.Request(proposal: proposal, proposedKind: kind, roster: roster, userRequest: "find solar output")
    }

    // MARK: - Card

    @Test @MainActor func anUnchangedCardRunsAsProposed() {
        var answers: [DelegationReview.Answer] = []
        let proposal = DelegationReview.Proposal(
            workflow: "Research", input: .object(["task": .string("Solar output 2025"), "mode": .string("code")]))
        let state = DelegationReviewPromptState(request: Self.request(proposal)) { answers.append($0) }
        #expect(state.task == "Solar output 2025")
        #expect(state.choices.map(\.name) == ["Planner", "Research"])
        #expect(state.decision == .run)
        state.run()
        state.decline()
        state.abandon()
        #expect(answers == [.decided(.run)])
    }

    @Test @MainActor func pickingAnotherAgentOrEditingTheTaskIsAnEdit() {
        let proposal = DelegationReview.Proposal.task("Solar output", for: "Research")
        let state = DelegationReviewPromptState(request: Self.request(proposal)) { _ in }
        state.task = "  Solar output in Spain "
        #expect(state.decision == .edited(.task("Solar output in Spain", for: "Research")))
        state.selected = "Planner"
        #expect(state.decision == .edited(.task("Solar output in Spain", for: "Planner")))
        state.task = "   "
        #expect(!state.canRun)
    }

    @Test @MainActor func aFollowUpKeepsItsSessionOnATaskEditButNotOnAnotherAgent() {
        let session = UUID().uuidString
        let proposal = DelegationReview.Proposal.task("Add Friday", for: "Planner", continuing: session)
        let state = DelegationReviewPromptState(request: Self.request(proposal, kind: .agent)) { _ in }
        #expect(state.decision == .run)
        state.task = "Add Friday and Saturday"
        #expect(state.decision == .edited(.task("Add Friday and Saturday", for: "Planner", continuing: session)))
        state.selected = "Research"
        #expect(state.decision == .edited(.task("Add Friday and Saturday", for: "Research")))
        state.selected = "Planner"
        #expect(state.decision == .edited(.task("Add Friday and Saturday", for: "Planner", continuing: session)))
    }

    @Test @MainActor func aWorkflowRunsItsOwnInputsOrMovesToAnAgentWithTheRequest() {
        let proposal = DelegationReview.Proposal(workflow: "Morning Brief", input: .object(["day": .string("today")]))
        let state = DelegationReviewPromptState(request: Self.request(proposal, kind: .workflow)) { _ in }
        #expect(state.choices.map(\.name) == ["Morning Brief", "Planner", "Research"])
        #expect(state.runsProposedWorkflow && state.decision == .run)
        #expect(state.task == "find solar output")
        state.selected = "Planner"
        #expect(state.decision == .edited(.task("find solar output", for: "Planner")))
    }

    @Test @MainActor func aCancelledCardDeclines_aTornDownOneAbandons() {
        var answers: [DelegationReview.Answer] = []
        let proposal = DelegationReview.Proposal.task("x", for: "Research")
        let cancelled = DelegationReviewPromptState(request: Self.request(proposal)) { answers.append($0) }
        PromptItem.delegationReview(cancelled).cancelByUser()
        let torn = DelegationReviewPromptState(request: Self.request(proposal)) { answers.append($0) }
        PromptItem.delegationReview(torn).cancel()
        #expect(answers == [.decided(.declined), .abandoned])
        #expect(!PromptItem.delegationReview(torn).obscuresConversation)
    }

    // MARK: - Gate

    @Test func outcomesMapToRunEditOrRefusal() throws {
        let proposal = DelegationReview.Proposal.task("Solar output", for: "Research")
        guard case .proceed(let same, let none) = DelegationReview.outcome(of: .run, proposal: proposal, tool: "run_workflow")
        else { Issue.record("run proceeds"); return }
        #expect(same == proposal && none == nil)

        guard case .proceed(_, let noNote) = DelegationReview.outcome(
            of: .edited(proposal), proposal: proposal, tool: "run_workflow")
        else { Issue.record("an edit equal to the proposal proceeds"); return }
        #expect(noNote == nil)

        let moved = DelegationReview.Proposal.task("Solar output in Spain", for: "Planner")
        guard case .proceed(let final, let note) = DelegationReview.outcome(
            of: .edited(moved), proposal: proposal, tool: "run_workflow")
        else { Issue.record("an edit proceeds"); return }
        #expect(final == moved)
        #expect(note == "The user changed this before it ran: Planner ran instead of Research with the task \"Solar output in Spain\".")

        guard case .stop(let envelope) = DelegationReview.outcome(of: .declined, proposal: proposal, tool: "run_workflow")
        else { Issue.record("declined stops"); return }
        #expect(EnvelopeAssertions.failureKind(envelope) == "user_denied")
        #expect(EnvelopeAssertions.failureMessage(envelope)?.hasPrefix("Research didn't run") == true)
        #expect(EnvelopeAssertions.failureMessage(envelope)?.contains("The user") == false, "shown to the user verbatim")
    }

    @Test func annotateAddsTheEditNote() throws {
        let envelope = ToolEnvelope.success(tool: "run_workflow", result: ["text": "Done."])
        #expect(DelegationReview.annotate(envelope, note: nil) == envelope)
        let annotated = DelegationReview.annotate(envelope, note: "The user edited this before it ran.")
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(annotated.utf8)) as? [String: Any])
        #expect(object["user_edit"] as? String == "The user edited this before it ran.")
        #expect(ToolEnvelope.isSuccess(annotated))
    }

    @Test func noReviewerOrNotTheOrchestratorRunsWithoutAsking() async {
        let proposal = DelegationReview.Proposal.task("x", for: "Research")
        guard case .proceed(let final, nil) = await DelegationReview.gate(proposal, kind: .helper, tool: "run_workflow")
        else { Issue.record("no reviewer proceeds"); return }
        #expect(final == proposal)

        let asked = Counter()
        let reviewer = DelegationReview.Reviewer(
            present: { _ in await asked.bump(); return .decided(.declined) }, history: { [] })
        let gate = await DelegationReview.$reviewer.withValue(reviewer) {
            await ChatExecutionContext.$currentAgentId.withValue(UUID()) {
                await DelegationReview.gate(proposal, kind: .helper, tool: "run_workflow")
            }
        }
        guard case .proceed = gate else { Issue.record("a custom agent's call proceeds"); return }
        #expect(await asked.value == 0)
    }

    // MARK: - Decision log

    @Test func theLogAppendsOneLinePerDecision() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("osaurus-decisions-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("training/delegation-decisions.jsonl")
        let log = DelegationDecisionLog(file: { file })
        let proposal = DelegationReview.Proposal.task("Solar output", for: "Research")
        let history = [DelegationReview.HistoryLine(role: "user", text: "hi")]
        await log.append(
            .init(request: Self.request(proposal), decision: .run, history: history, model: "raptor", decisionMilliseconds: 900))
        await log.append(
            .init(request: Self.request(proposal), decision: .declined, history: [], model: nil, decisionMilliseconds: 40))
        #expect(DelegationDecisionLog.count(in: file) == 2)

        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        let first = try #require(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        #expect(first["v"] as? Int == DelegationDecisionLog.schemaVersion)
        #expect(first["decision"] as? String == "run")
        #expect(first["decision_ms"] as? Int == 900)
        #expect(first["model"] as? String == "raptor")
        #expect(first["request"] as? String == "find solar output")
        #expect((first["roster"] as? [[String: Any]])?.count == Self.roster.count)
        #expect((first["final"] as? [String: Any])?["workflow"] as? String == "Research")
        let second = try #require(JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any])
        #expect(second["decision"] as? String == "declined")
        #expect(second["final"] == nil)

        await log.deleteAll()
        #expect(DelegationDecisionLog.count(in: file) == 0)
    }

    @Test @MainActor func historyKeepsPriorTurnsAsText() {
        var turns = [ChatTurn(role: .system, content: "rules")]
        for i in 0 ..< 5 {
            turns.append(ChatTurn(role: .user, content: "ask \(i)"))
            turns.append(ChatTurn(role: .assistant, content: i == 2 ? "  " : "answer \(i)"))
        }
        turns.append(ChatTurn(role: .user, content: "the request"))
        turns.append(ChatTurn(role: .assistant, content: ""))
        let history = DelegationDecisionLog.history(from: turns)
        #expect(history.count == DelegationDecisionLog.historyTurnLimit)
        #expect(history.last == .init(role: "assistant", text: "answer 4"))
        #expect(!history.contains { $0.text == "the request" || $0.text == "rules" || $0.text.isEmpty })
    }

    // MARK: - Declarative

    @Test func theDelegationKeysRoundTrip() throws {
        var section = DelegationSection()
        section.helpers = ["computer": true]
        section.confirmBeforeDelegating = true
        section.saveDecisions = false
        let data = try JSONEncoder().encode(section)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((json["helpers"] as? [String: Bool]) == ["computer": true])
        #expect(json["confirm_before_delegating"] as? Bool == true)
        #expect(json["save_decisions"] as? Bool == false)
        #expect(try JSONDecoder().decode(DelegationSection.self, from: data) == section)
    }

    @Test @MainActor func anUnknownHelperFailsValidation() throws {
        var document = OsaurusConfigDocument()
        var section = DelegationSection()
        section.helpers = ["painter": true]
        document.delegation = section
        #expect(throws: ConfigPlanIssues.self) { try ConfigPlanner.plan(document: document, prune: false) }
        do {
            _ = try ConfigPlanner.plan(document: document, prune: false)
        } catch let issues as ConfigPlanIssues {
            #expect(issues.issues.contains { $0.hasPrefix("delegation.helpers[painter]: unknown helper") })
        }
    }

    actor Counter {
        var value = 0
        func bump() { value += 1 }
    }
}

@Suite(.serialized)
@MainActor
struct DelegationReviewConfigTests {
    @Test func applyAndExportCarryHelpersAndReview() async throws {
        let lease = await acquireSubagentStoreSandbox("delegation-review-config")
        defer { lease.release() }
        var document = OsaurusConfigDocument()
        var section = DelegationSection()
        section.helpers = ["computer": true, "Research": false]
        section.confirmBeforeDelegating = true
        section.saveDecisions = false
        document.delegation = section
        let plan = try ConfigPlanner.plan(document: document, prune: false)
        let changes = plan.actions.filter { $0.section == "delegation" }.flatMap(\.changes)
        #expect(changes.contains("helpers[computer]: false → true"))
        #expect(changes.contains("helpers[research]: true → false"))
        #expect(changes.contains { $0.hasPrefix("confirm_before_delegating") })

        let results = await ConfigApplier.apply(document: document, prune: false)
        #expect(results.allSatisfy { $0.status != .failed }, "\(results)")
        let config = SubagentConfigurationStore.snapshot()
        #expect(config.isWorkerEnabled(.computer) && !config.isWorkerEnabled(.research))
        #expect(config.reviewDelegations && !config.saveDelegationDecisions)

        let exported = try #require(ConfigExporter.export(sections: [.delegation]).delegation)
        #expect(exported.helpers?["computer"] == true && exported.helpers?["research"] == false)
        #expect(exported.confirmBeforeDelegating == true && exported.saveDecisions == false)
    }
}
