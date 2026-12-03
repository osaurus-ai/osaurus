//
//  DelegationReviewPrompt.swift
//  osaurus
//
//  The Confirm Before Delegating card (`DelegationReview`). Shows who the
//  Orchestrator picked and the task it wrote; the user can run it, pick a
//  different agent or helper, edit the task, or not run it. A workflow's
//  inputs show read-only: it can be redirected to an agent or helper, with
//  the task prefilled from the user's message, but nothing is redirected to
//  a workflow, since a workflow needs typed inputs.
//

import SwiftUI

@MainActor
public final class DelegationReviewPromptState: ObservableObject {
    let request: DelegationReview.Request
    @Published var selected: String
    @Published var task: String
    private let onAnswer: (DelegationReview.Answer) -> Void
    private var resolved = false

    init(request: DelegationReview.Request, onAnswer: @escaping (DelegationReview.Answer) -> Void) {
        self.request = request
        self.onAnswer = onAnswer
        selected = request.proposal.workflow
        task = request.proposal.task ?? request.userRequest ?? ""
    }

    /// Agents and helpers, plus the proposed workflow when that is the call.
    var choices: [DelegationReview.Target] {
        let routable = request.roster.filter { $0.kind != .workflow }
        guard request.proposedKind == .workflow else {
            return routable.contains { $0.name == request.proposal.workflow }
                ? routable
                : [proposedTarget] + routable
        }
        return [proposedTarget] + routable.filter { $0.name != request.proposal.workflow }
    }

    private var proposedTarget: DelegationReview.Target {
        request.roster.first { $0.name == request.proposal.workflow }
            ?? .init(name: request.proposal.workflow, kind: request.proposedKind, summary: "")
    }

    var selectedTarget: DelegationReview.Target? { choices.first { $0.name == selected } }

    /// The proposed workflow is selected, so its own inputs run.
    var runsProposedWorkflow: Bool {
        request.proposedKind == .workflow && selected == request.proposal.workflow
    }

    var trimmedTask: String { task.trimmingCharacters(in: .whitespacesAndNewlines) }

    var canRun: Bool { runsProposedWorkflow || !trimmedTask.isEmpty }

    /// What Run means for the current selection and task.
    var decision: DelegationReview.Decision {
        if runsProposedWorkflow { return .run }
        let proposal = request.proposal
        if selected == proposal.workflow, trimmedTask == proposal.task?.trimmingCharacters(in: .whitespacesAndNewlines) {
            return .run
        }
        return .edited(proposal.edited(task: trimmedTask, for: selected))
    }

    func run() {
        guard canRun else { return }
        resolve(.decided(decision))
    }

    func decline() { resolve(.decided(.declined)) }

    /// Torn down unanswered: nothing runs and nothing is saved.
    func abandon() { resolve(.abandoned) }

    private func resolve(_ answer: DelegationReview.Answer) {
        guard !resolved else { return }
        resolved = true
        onAnswer(answer)
    }
}

extension ChatSession {
    /// The reviewer for this session's current turn, or nil when it is not
    /// the user's own chat on this Mac (an automation, a dispatch, a
    /// channel, HTTP, a teammate's or the phone's run).
    var delegationReviewer: DelegationReview.Reviewer? {
        guard runtimeSource == .chat || runtimeSource == .imported,
            !ChatExecutionContext.isExternalSurface, !ChatExecutionContext.hasRemoteReviewer,
            !ChatExecutionContext.isUnattendedDispatch
        else { return nil }
        let box = WeakChatSessionBox(self)
        return DelegationReview.Reviewer(
            present: { request in await Self.presentDelegationReview(request, in: box) },
            history: { await Self.delegationHistory(in: box) })
    }

    private static func delegationHistory(in box: WeakChatSessionBox) -> [DelegationReview.HistoryLine] {
        DelegationDecisionLog.history(from: box.session?.turns ?? [])
    }

    /// Queue the card and wait for the answer. A session no window shows
    /// right now runs the call as proposed; a cancelled turn takes the card
    /// down and runs nothing.
    private static func presentDelegationReview(
        _ request: DelegationReview.Request, in box: WeakChatSessionBox
    ) async -> DelegationReview.Answer {
        guard let session = box.session else { return .abandoned }
        guard session.windowState != nil else { return .noWindow }
        let card = DelegationReviewCardRef()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let state = DelegationReviewPromptState(request: request) { continuation.resume(returning: $0) }
                card.state = state
                session.promptQueue.enqueue(.delegationReview(state))
            }
        } onCancel: {
            Task { @MainActor in
                guard let state = card.state else { return }
                if let queue = box.session?.promptQueue { queue.dismiss([ObjectIdentifier(state)]) }
                state.abandon()
            }
        }
    }
}

/// The card a waiting review shows, for the cancellation handler.
private final class DelegationReviewCardRef: @unchecked Sendable {
    @MainActor weak var state: DelegationReviewPromptState?
}

struct DelegationReviewPromptOverlay: View {
    @ObservedObject var state: DelegationReviewPromptState
    let onDismiss: () -> Void

    @Environment(\.theme) private var environmentTheme
    private var theme: any ThemeProtocol { environmentTheme.catalogFamily(36) }

    var body: some View {
        PromptOverlayHost(onCancelDismiss: decline) {
            PromptCard(
                pillIcon: "arrow.triangle.branch",
                pillLabel: "Confirm",
                title: L("Hand this to \(state.selected)?"),
                descriptionMarkdown: L("Nothing runs until you choose. Pick who runs it or change the task first."),
                footnote: nil,
                onCancel: decline
            ) {
                content
            } inputRow: {
                HStack(spacing: theme.space.s8) {
                    Button(action: decline) {
                        Text(localized: "Don't Run")
                    }
                    .buttonStyle(.settings(.secondary))
                    Spacer()
                    Button(action: run) {
                        Text(localized: "Run")
                    }
                    .buttonStyle(.settings(.primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(!state.canRun)
                }
            }
        }
        .onDisappear { state.abandon() }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: theme.space.s12) {
            label("Who runs it")
            ChipFlowLayout(spacing: theme.space.s8, lineSpacing: theme.space.s8) {
                ForEach(state.choices) { target in
                    FilterChip(
                        target.name, icon: Self.icon(for: target.kind), isSelected: state.selected == target.name,
                        help: target.summary.isEmpty ? nil : target.summary
                    ) { state.selected = target.name }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let summary = state.selectedTarget?.summary, !summary.isEmpty {
                Text(verbatim: summary)
                    .promptText(.caption, fallback: .caption, theme: theme)
                    .foregroundColor(theme.text.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if state.runsProposedWorkflow {
                label("Inputs")
                Text(verbatim: Self.inputsText(state.request.proposal.input))
                    .promptText(.body, fallback: .body, theme: theme)
                    .foregroundColor(theme.text.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                label("Task")
                TextField(text: $state.task, axis: .vertical) {
                    Text("What to do", bundle: .module)
                }
                .textFieldStyle(.plain)
                .lineLimit(2...8)
                .promptText(.body, fallback: .body, theme: theme)
                .padding(theme.space.s8)
                .background(
                    RoundedRectangle(cornerRadius: theme.radius.medium, style: .continuous)
                        .fill(theme.surface.raised)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: theme.radius.medium, style: .continuous)
                        .strokeBorder(theme.border.default, lineWidth: theme.stroke.default)
                )
                .accessibilityLabel(Text("Task", bundle: .module))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func label(_ text: LocalizedStringKey) -> some View {
        Text(text, bundle: .module)
            .promptText(.caption, fallback: .caption, weight: 500, theme: theme)
            .foregroundColor(theme.text.secondary)
    }

    private func run() {
        state.run()
        onDismiss()
    }

    private func decline() {
        state.decline()
        onDismiss()
    }

    static func icon(for kind: DelegationReview.TargetKind) -> String {
        switch kind {
        case .agent: return "person.crop.circle"
        case .helper: return "wrench.and.screwdriver"
        case .workflow: return "point.3.connected.trianglepath.dotted"
        }
    }

    /// A workflow's inputs as `name: value` lines.
    static func inputsText(_ input: JSONValue) -> String {
        guard let object = input.objectValue, !object.isEmpty else { return L("No inputs") }
        return object.keys.sorted().map { key in
            let value = object[key].map { $0.stringValue ?? $0.compactJSONString } ?? ""
            return "\(key): \(value)"
        }.joined(separator: "\n")
    }
}
