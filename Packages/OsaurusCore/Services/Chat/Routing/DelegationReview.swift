//
//  DelegationReview.swift
//  osaurus
//
//  Confirm Before Delegating. When the setting is on, the Orchestrator's
//  `run_workflow` call waits on a card in the chat window that made it: the
//  user runs it as proposed, changes who runs it or the task, or declines.
//  Only a chat open in a Mac window offers a reviewer, so background tasks,
//  dispatches, channels, HTTP, harness chats, and the paired phone delegate
//  as before. The Orchestrator's prompt never mentions the card, so its
//  prefix is the same with the setting on or off.
//

import Foundation

enum DelegationReview {

    enum TargetKind: String, Sendable, Codable {
        case agent, helper, workflow
    }

    /// One entry on the roster the card offers, as the Orchestrator saw it.
    struct Target: Sendable, Equatable, Codable, Identifiable {
        let name: String
        let kind: TargetKind
        let summary: String
        var id: String { name }
    }

    /// A `run_workflow` call: who runs it and with what input.
    struct Proposal: Sendable, Equatable {
        var workflow: String
        var input: JSONValue

        /// The `task` an agent or helper takes; nil for a workflow's inputs.
        var task: String? { input.objectValue?[AgentWrapperCatalog.taskInput]?.stringValue }

        /// The follow-up session the call reattaches to, if any.
        var continueSession: String? { input.objectValue?[AgentWrapperCatalog.continueInput]?.stringValue }

        static func task(_ task: String, for workflow: String, continuing session: String? = nil) -> Proposal {
            var input: [String: JSONValue] = [AgentWrapperCatalog.taskInput: .string(task)]
            if let session { input[AgentWrapperCatalog.continueInput] = .string(session) }
            return Proposal(workflow: workflow, input: .object(input))
        }

        /// This call with `task` handed to `workflow`. A follow-up session
        /// belongs to the agent that produced it, so it stays only while the
        /// same agent runs.
        func edited(task: String, for workflow: String) -> Proposal {
            .task(task, for: workflow, continuing: workflow == self.workflow ? continueSession : nil)
        }
    }

    struct HistoryLine: Sendable, Equatable, Codable {
        let role: String
        let text: String
    }

    /// What the card shows.
    struct Request: Sendable {
        let proposal: Proposal
        let proposedKind: TargetKind
        let roster: [Target]
        /// The user's message this turn answers.
        let userRequest: String?
    }

    enum Decision: Sendable, Equatable {
        case run
        case edited(Proposal)
        case declined

        var logValue: String {
            switch self {
            case .run: return "run"
            case .edited: return "edited"
            case .declined: return "declined"
            }
        }
    }

    enum Answer: Sendable, Equatable {
        case decided(Decision)
        /// Stop, a chat reset, or the window closing took the card down.
        case abandoned
        /// No window shows this chat now, so the call runs as proposed.
        case noWindow
    }

    /// The chat window's side: shows the card and returns the answer, and
    /// gives the prior turns the decision log keeps. A struct, not a bare
    /// function, so the task-local can be bound safely (see
    /// `ChatExecutionContext.ApprovalWaitObserver`).
    struct Reviewer: Sendable {
        let present: @Sendable (Request) async -> Answer
        let history: @Sendable () async -> [HistoryLine]
    }

    /// Overrides the chat session's reviewer (tests bind one).
    @TaskLocal static var reviewer: Reviewer?

    /// The bound reviewer, else the one the turn's chat session offers
    /// (`ChatSession.delegationReviewer`): nil off a user's own chat.
    static func activeReviewer() async -> Reviewer? {
        if let reviewer { return reviewer }
        guard let box = ChatExecutionContext.currentChatSessionBox else { return nil }
        return await MainActor.run { box.session?.delegationReviewer }
    }

    enum Gate: Sendable {
        /// Run `proposal`; `note` is the line the result carries when the
        /// user changed it.
        case proceed(Proposal, note: String?)
        /// Return this envelope; nothing ran.
        case stop(String)
    }

    /// Ask the user about `proposal` when a reviewer is bound and the
    /// setting is on; otherwise let it run.
    static func gate(_ proposal: Proposal, kind: TargetKind, tool: String) async -> Gate {
        let config = SubagentConfigurationStore.snapshot()
        guard config.reviewDelegations, ChatExecutionContext.currentAgentId == Agent.defaultId,
            let reviewer = await activeReviewer()
        else { return .proceed(proposal, note: nil) }
        let roster = await MainActor.run { currentRoster() }
        let request = Request(
            proposal: proposal, proposedKind: kind, roster: roster,
            userRequest: ChatExecutionContext.currentUserRequest)
        let started = Date()
        let observer = ChatExecutionContext.approvalWaitObserver
        await observer?(true)
        let answer = await reviewer.present(request)
        await observer?(false)
        let decision: Decision
        switch answer {
        case .noWindow: return .proceed(proposal, note: nil)
        case .abandoned:
            return .stop(
                ToolEnvelope.failure(
                    kind: .userDenied, message: "The confirmation card closed without an answer, so nothing ran.",
                    tool: tool))
        case .decided(let value): decision = value
        }
        if config.saveDelegationDecisions {
            let entry = DelegationDecisionLog.Entry(
                request: request, decision: decision, history: await reviewer.history(),
                model: ChatExecutionContext.currentModelName,
                decisionMilliseconds: Int(Date().timeIntervalSince(started) * 1000))
            await DelegationDecisionLog.shared.append(entry)
        }
        return outcome(of: decision, proposal: proposal, tool: tool)
    }

    /// The gate's result for an answered card.
    static func outcome(of decision: Decision, proposal: Proposal, tool: String) -> Gate {
        switch decision {
        case .run:
            return .proceed(proposal, note: nil)
        case .edited(let final) where final == proposal:
            return .proceed(proposal, note: nil)
        case .edited(let final):
            return .proceed(final, note: editNote(from: proposal, to: final))
        case .declined:
            // Shown verbatim to the user and kept for the model's next turn,
            // so it reads for both.
            return .stop(
                ToolEnvelope.failure(
                    kind: .userDenied,
                    message: "\(proposal.workflow) didn't run: the hand-off was declined on the confirmation "
                        + "card. Ask again to run it, or say what to do instead.",
                    tool: tool))
        }
    }

    /// One line saying what the user changed, so the history matches what ran.
    static func editNote(from proposal: Proposal, to final: Proposal) -> String {
        let task = final.task.map { " with the task \"\($0)\"" } ?? ""
        return final.workflow == proposal.workflow
            ? "The user edited this before it ran: \(final.workflow) ran\(task)."
            : "The user changed this before it ran: \(final.workflow) ran instead of \(proposal.workflow)\(task)."
    }

    /// `envelope` with the edit note added under `user_edit`.
    static func annotate(_ envelope: String, note: String?) -> String {
        guard let note, let data = envelope.data(using: .utf8),
            var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return envelope }
        object["user_edit"] = note
        guard let out = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
            let text = String(data: out, encoding: .utf8)
        else { return envelope }
        return text
    }

    /// The agents, helpers, and workflows the Orchestrator can run now, in
    /// the Team section's order.
    @MainActor
    static func currentRoster() -> [Target] {
        let team = RoutableWorkflowCatalog.team()
        func targets(_ docs: [RoutableWorkflowDoc], _ kind: TargetKind) -> [Target] {
            docs.map { Target(name: $0.name, kind: kind, summary: $0.summary) }
        }
        return targets(team.agents, .agent) + targets(team.workers, .helper) + targets(team.workflows, .workflow)
    }
}
