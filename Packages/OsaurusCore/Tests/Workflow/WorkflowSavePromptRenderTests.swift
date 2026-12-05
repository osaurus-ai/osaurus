//
//  WorkflowSavePromptRenderTests.swift
//  osaurusTests
//
//  The save card with a widget, without one, and saved: each draws, and
//  the offer and Show on Home follow the draft. Set WIDGET_RENDER_DIR to
//  keep the pictures.
//

import AppKit
import Foundation
import SwiftUI
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct WorkflowSavePromptRenderTests {
    private func draw(_ state: WorkflowSavePromptState, name: String) throws {
        let theme: ThemeProtocol = CustomizableTheme.light()
        let view = WorkflowSavePromptOverlay(state: state, onSend: { _ in }, onShowHome: {}, onDismiss: {})
            .frame(width: 640, height: 900)
            .background(theme.surface.canvas)
            .environment(\.theme, theme)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try #require(renderer.cgImage, "\(name) draws")
        if let directory = ProcessInfo.processInfo.environment["WIDGET_RENDER_DIR"] {
            let rep = NSBitmapImageRep(cgImage: image)
            try rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: directory).appendingPathComponent("save-\(name).png"))
        }
    }

    @Test func withWidget_showsItsPreview_andSizeEditsTheDraft() throws {
        let store = WorkflowDraftStore.shared
        let draft = store.create(sessionID: UUID().uuidString)
        defer { store.delete(draft.id) }
        var definition = try WidgetFixtures.definition("stock-ticker")
        definition.widgets = [try WidgetFixtures.widget("stock-ticker")]
        store.applyUserEdit(draft.id) {
            $0.name = "Stock Trend Check"
            $0.summary = "One stock's closing prices over time."
            $0.definition = definition
        }
        store.requestWidget(draft.id)
        let state = WorkflowSavePromptState(
            draftID: draft.id, name: "Stock Trend Check", version: 4, changelog: "Updated", evidence: .empty)
        #expect(state.hasWidget)
        #expect(state.includeWidget)
        #expect(!state.offersWidget)
        try draw(state, name: "widget")

        let other: WorkflowWidget.Size = state.widget?.size == .half ? .full : .half
        state.setWidgetSize(other)
        #expect(store.draft(id: draft.id)?.definition.widgets.first?.size == other)
    }

    @Test func chatCard_offers_thenWaits_thenAdds_thenSaysPlaced() throws {
        let store = WorkflowDraftStore.shared
        let draft = store.create(sessionID: UUID().uuidString)
        defer { store.delete(draft.id) }
        var fresh = try #require(store.draft(id: draft.id))
        #expect(ArchitectWidgetChatCard.mode(fresh, workflow: nil, isOnBoard: { _, _ in false }) == .offer)

        store.requestWidget(draft.id)
        fresh = try #require(store.draft(id: draft.id))
        #expect(ArchitectWidgetChatCard.mode(fresh, workflow: nil, isOnBoard: { _, _ in false }) == nil)

        let widget = try WidgetFixtures.widget("stock-ticker")
        store.applyUserEdit(draft.id) { $0.definition.widgets = [widget] }
        fresh = try #require(store.draft(id: draft.id))
        #expect(ArchitectWidgetChatCard.mode(fresh, workflow: nil, isOnBoard: { _, _ in false }) == nil)

        let saved = InstalledWorkflow(template: WF.template(fresh.definition), bindings: InstallBindings())
        let workflowID = saved.id
        #expect(ArchitectWidgetChatCard.mode(fresh, workflow: saved, isOnBoard: { _, _ in false }) == .addable(workflowID: workflowID))
        #expect(ArchitectWidgetChatCard.mode(fresh, workflow: saved, isOnBoard: { _, _ in true }) == .placed(workflowID: workflowID))

        #expect(ArchitectPreviewPanel.widgetLeads(fresh, phase: .worked))
        #expect(!ArchitectPreviewPanel.widgetLeads(fresh, phase: .trying))
    }

    @Test func withoutWidget_offersOne_untilDismissed() throws {
        let store = WorkflowDraftStore.shared
        let draft = store.create(sessionID: UUID().uuidString)
        defer { store.delete(draft.id) }
        store.applyUserEdit(draft.id) {
            $0.name = "Mail Digest"
            $0.summary = "Sorts new mail into what needs you."
        }
        let state = WorkflowSavePromptState(draftID: draft.id, name: "Mail Digest", version: 1, changelog: "First", evidence: .empty)
        #expect(!state.hasWidget)
        #expect(state.offersWidget)
        try draw(state, name: "offer")
        state.dismissWidgetOffer()
        #expect(!state.offersWidget)
    }
}
