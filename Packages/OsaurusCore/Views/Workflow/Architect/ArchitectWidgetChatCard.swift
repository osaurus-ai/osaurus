//
//  ArchitectWidgetChatCard.swift
//  osaurus
//
//  The Home widget in the Architect's chat, under the turn that proposed
//  the save: the offer to design one while there is none, the widget as it
//  will look with Add to Home once the workflow is saved, and On your Home
//  with View Home once it is there. Reads the same draft state as the
//  preview and the save card, so turning it down in one place turns it
//  down everywhere.
//

import SwiftUI

struct ArchitectWidgetChatCard: View {
    let draftID: UUID
    var onSend: ((String) -> Void)?

    @ObservedObject private var drafts = WorkflowDraftStore.shared
    @ObservedObject private var installed = InstalledWorkflowStore.shared
    @ObservedObject private var board = SpaceBoardStore.shared
    @Environment(\.theme) private var theme

    enum Mode: Equatable {
        case offer
        /// Saved with a widget that is not on Home.
        case addable(workflowID: UUID)
        case placed(workflowID: UUID)
    }

    /// What the card shows, or nil for nothing: no draft, a widget still
    /// being designed, or an unsaved draft whose save card already shows
    /// its widget.
    static func mode(
        _ draft: WorkflowDraft?, workflow: InstalledWorkflow?, isOnBoard: (UUID, String) -> Bool
    ) -> Mode? {
        guard let draft else { return nil }
        guard let widget = draft.definition.widgets.first else {
            return !draft.widgetRequested && !draft.widgetOfferDismissed ? .offer : nil
        }
        guard let workflow, workflow.definition.widgets.contains(where: { $0.id == widget.id }) else { return nil }
        return isOnBoard(workflow.id, widget.id) ? .placed(workflowID: workflow.id) : .addable(workflowID: workflow.id)
    }

    private var draft: WorkflowDraft? { drafts.draft(id: draftID) }

    private var workflow: InstalledWorkflow? {
        draft?.templateID.flatMap { installed.workflow(templateID: $0) }
    }

    var body: some View {
        let draft = draft
        let mode = Self.mode(draft, workflow: workflow, isOnBoard: { board.contains($0, widgetID: $1, in: .home) })
        Group {
            switch mode {
            case .offer?:
                if let draft, let onSend {
                    ArchitectWidgetOffer(
                        name: draft.name, chrome: .card,
                        onDismiss: { drafts.dismissWidgetOffer(draftID) },
                        onDesign: { ArchitectWidgetOffer.design(draftID, onSend: onSend) })
                }
            case .addable(let workflowID)?:
                if let draft, let widget = draft.definition.widgets.first {
                    widgetCard(draft, widget: widget, placed: false, workflowID: workflowID)
                }
            case .placed(let workflowID)?:
                if let draft, let widget = draft.definition.widgets.first {
                    widgetCard(draft, widget: widget, placed: true, workflowID: workflowID)
                }
            case nil:
                EmptyView()
            }
        }
        .frame(maxWidth: ArchitectPreviewPanel.columnWidth, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(theme.motion.standard, value: mode)
    }

    private func widgetCard(_ draft: WorkflowDraft, widget: WorkflowWidget, placed: Bool, workflowID: UUID) -> some View {
        let source = WidgetPreviewCard.source(draft, widget: widget)
        return VStack(alignment: .leading, spacing: theme.space.s12) {
            HStack(spacing: theme.space.s12) {
                LibraryIcon(
                    symbol: placed ? "checkmark" : "square.grid.2x2",
                    tint: placed ? theme.statusInk(.success) : theme.statusInk(.info), size: theme.space.s32
                )
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: theme.space.s2) {
                    Text(verbatim: placed ? L("On your Home") : L("Show it on Home"))
                        .textStyle(.label, weight: 600)
                        .foregroundStyle(theme.text.primary)
                    Text(
                        verbatim: placed
                            ? L("It updates each time \(draft.name) runs.")
                            : L("See its latest result on your Home without opening it.")
                    )
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if placed {
                    SettingsButton(.secondary, L("View Home"), icon: "house", size: .compact, verbatim: true) {
                        ChatWindowManager.shared.lastFocusedWindowId
                            .flatMap { ChatWindowManager.shared.windowState(id: $0) }?
                            .selectSpace(.home)
                    }
                    .fixedSize()
                } else {
                    SettingsButton(.primary, L("Add to Home"), icon: "plus", size: .compact, verbatim: true) {
                        board.add(workflowID, widgetID: widget.id, size: widget.size, to: .home)
                    }
                    .fixedSize()
                }
            }
            WidgetPreviewCard(
                widget: widget, workflowName: draft.name, lastTest: source.0, data: source.1,
                inputSchema: draft.definition.inputSchema
            )
            .frame(width: widget.size == .half ? 300 : nil)
            .allowsHitTesting(false)
        }
        .padding(theme.space.s16)
        .settingsChrome(.card)
        .accessibilityElement(children: .contain)
    }
}
