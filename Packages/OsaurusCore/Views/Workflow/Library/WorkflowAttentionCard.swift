//
//  WorkflowAttentionCard.swift
//  osaurus
//
//  A workflow that needs attention, the same card and the same buttons
//  wherever it shows: Workflows Home, the workflow's page and Activity (Home's
//  Needs you lays the same buttons out as a row). The fix comes first, else
//  Try Again; See What Happened beside it; Try Again and Dismiss in ⋯.
//  A later finished run clears the card, and so does Dismiss until the
//  automation fails again.
//

import AppKit
import SwiftUI

/// One thing a person can do about a workflow that needs attention.
enum WorkflowAttentionButton: Equatable {
    case remedy(WorkflowActivityRemedy)
    case runAgain
    case seeWhatHappened
    case dismiss

    var title: String {
        switch self {
        case .remedy(let remedy): return remedy.title
        case .runAgain: return L("Try Again")
        case .seeWhatHappened: return L("See What Happened")
        case .dismiss: return L("Dismiss")
        }
    }

    /// Its symbol in a menu.
    var icon: String {
        switch self {
        case .remedy(let remedy): return remedy.icon
        case .runAgain: return "arrow.clockwise"
        case .seeWhatHappened: return "doc.text.magnifyingglass"
        case .dismiss: return "xmark.circle"
        }
    }
}

extension WorkflowAttention {
    /// A broken target (a folder or feed gone): nothing ran, and running the
    /// workflow by hand does not mend the automation.
    var isTargetProblem: Bool { explanation.remedy == .fixAutomation && itemID == nil }

    /// Shown on the card, primary first.
    var buttons: [WorkflowAttentionButton] {
        let primary = explanation.remedy.map(WorkflowAttentionButton.remedy) ?? .runAgain
        return isTargetProblem ? [primary] : [primary, .seeWhatHappened]
    }

    /// In the card's ⋯.
    var menu: [WorkflowAttentionButton] {
        let runAgain: [WorkflowAttentionButton] = explanation.remedy != nil && !isTargetProblem ? [.runAgain] : []
        return runAgain + [.dismiss]
    }
}

/// What the buttons do, in one place for every surface.
@MainActor
struct WorkflowAttentionActions {
    let windowState: ChatWindowState
    /// Set Up and Sign In Again. Workflows passes its own setup sheet;
    /// elsewhere setup opens on Workflows.
    var onSetUp: ((InstalledWorkflow) -> Void)? = nil
    var installed: InstalledWorkflowStore = .shared
    var dismissals: WorkflowAttentionDismissals = .shared

    func perform(_ button: WorkflowAttentionButton, for attention: WorkflowAttention) {
        switch button {
        case .remedy(let remedy): perform(remedy, for: attention)
        case .runAgain: runAgain(attention)
        case .seeWhatHappened: seeWhatHappened(attention)
        case .dismiss: dismiss(attention)
        }
    }

    /// The fix; a permission turned on runs the workflow again.
    func perform(_ remedy: WorkflowActivityRemedy, for attention: WorkflowAttention) {
        switch remedy {
        case .fix(let fix): fix.perform(over: NSApp.keyWindow) { runAgain(attention) }
        case .signInAgain, .setUp:
            if let workflow = installed.workflow(id: attention.workflowID) { setUp(workflow) }
        case .replaceKey:
            if let workflow = installed.workflow(id: attention.workflowID) {
                WorkflowRunLauncher.openSetup(workflow, focus: .secrets, in: windowState)
            }
        case .addKeys:
            WorkflowRunLauncher.openKeys(
                agentId: WorkflowRunLauncher.runAgent(for: attention.workflowID, windowAgent: windowState.agentId))
        case .fixAutomation:
            guard let eventID = attention.eventID else { return }
            windowState.showWorkflowAutomation(workflowID: attention.workflowID, intent: .highlight(eventID))
        }
    }

    /// From the failed step when the run can be retried, else a new run for
    /// the same widget with its inputs, then its run page.
    func runAgain(_ attention: WorkflowAttention) {
        guard let workflow = installed.workflow(id: attention.workflowID) else { return }
        if let runID = attention.runID, let run = WorkflowRunStore.shared.run(id: runID),
            WorkflowRunService.reasonNotToRetry(run) == nil
        {
            WorkflowAccessPrompt.runWhenReady(workflow) {
                if let newID = WorkflowRunService.shared.retry(runID: runID) {
                    show(newID, of: workflow)
                } else {
                    start(workflow, for: attention, checkAccess: false)
                }
            }
            return
        }
        start(workflow, for: attention)
    }

    private func start(_ workflow: InstalledWorkflow, for attention: WorkflowAttention, checkAccess: Bool = true) {
        let widget = attention.widgetInstanceID
        let inputs = widget.flatMap(WorkflowRunWorker.liveWidgetScope) ?? [:]
        switch HomeWidgetRunner.run(
            workflow, inputs: inputs, windowAgent: windowState.agentId, widget: widget, checkAccess: checkAccess)
        {
        case .started(let runID): show(runID, of: workflow)
        case .needsAccess: WorkflowAccessPrompt.runWhenReady(workflow) { start(workflow, for: attention, checkAccess: false) }
        case .needsInput: windowState.showWorkflowRun(workflowID: workflow.id, runID: nil, agentId: windowState.agentId)
        case .blocked: setUp(workflow)
        }
    }

    private func show(_ runID: UUID, of workflow: InstalledWorkflow) {
        windowState.showWorkflowRun(workflowID: workflow.id, runID: runID, agentId: windowState.agentId)
    }

    /// Its row in Activity, opened; a broken target, on the workflow's page.
    func seeWhatHappened(_ attention: WorkflowAttention) {
        if let itemID = attention.itemID {
            windowState.showWorkflowsActivity(.init(focusItemID: itemID))
        } else if let eventID = attention.eventID {
            windowState.showWorkflowAutomation(workflowID: attention.workflowID, intent: .highlight(eventID))
        } else {
            windowState.showWorkflowsActivity(.init(workflowID: attention.workflowID))
        }
    }

    /// Hidden until the automation fails again.
    func dismiss(_ attention: WorkflowAttention) {
        guard let eventID = attention.eventID else { return }
        dismissals.dismiss(eventID)
    }

    private func setUp(_ workflow: InstalledWorkflow) {
        if let onSetUp { onSetUp(workflow) } else { HomeWidgetRunner.openSetup(workflow, in: windowState) }
    }
}

/// "Mail Triage could not start yesterday", what happened, and what to do.
struct WorkflowAttentionCard: View {
    @Environment(\.theme) private var theme
    let item: WorkflowAttention
    let actions: WorkflowAttentionActions
    /// Leaves out See What Happened where the card already sits on it.
    var showsSeeWhatHappened = true

    var body: some View {
        HStack(alignment: .top, spacing: theme.space.s12) {
            Image(systemName: "exclamationmark.triangle")
                .glyphSize(.body, weight: .semibold)
                .foregroundStyle(theme.statusInk(.error))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: theme.space.s8) {
                Text(verbatim: item.title())
                    .textStyle(.body, weight: 600)
                    .foregroundStyle(theme.text.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: item.explanation.sentence)
                    .font(SettingsFont.footnote)
                    .foregroundStyle(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: theme.space.s8) {
                    let buttons = item.buttons.filter { showsSeeWhatHappened || $0 != .seeWhatHappened }
                    ForEach(Array(buttons.enumerated()), id: \.offset) { index, button in
                        SettingsButton(index == 0 ? .primary : .secondary, button.title, size: .small, verbatim: true) {
                            actions.perform(button, for: item)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            WorkflowAttentionMenu(item: item, actions: actions)
        }
        .padding(theme.space.s16)
        .settingsChrome(.status(.error))
        .accessibilityElement(children: .contain)
    }
}

/// The card's ⋯: Try Again when the fix took its place, and Dismiss.
struct WorkflowAttentionMenu: View {
    let item: WorkflowAttention
    let actions: WorkflowAttentionActions
    var size: SettingsButtonSize = .small

    var body: some View {
        SettingsOverflowMenu(help: "More", size: size) {
            ForEach(Array(item.menu.enumerated()), id: \.offset) { _, button in
                Button { actions.perform(button, for: item) } label: {
                    Label(button.title, systemImage: button.icon)
                }
            }
        }
    }
}
