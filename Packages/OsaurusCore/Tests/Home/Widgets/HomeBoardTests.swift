//
//  HomeBoardTests.swift
//  osaurusTests
//
//  Home ▸ Your board: the rows, the starters joining once, an uninstalled
//  workflow leaving, and the order and sizes the person sets.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct HomeBoardTests {
    private func entry(_ size: WorkflowWidget.Size) -> HomeBoardEntry { HomeBoardEntry(workflowID: UUID(), size: size) }

    private func workflow(templateID: UUID = UUID(), widget: WorkflowWidget? = nil) -> InstalledWorkflow {
        InstalledWorkflow(
            template: Template(id: templateID, name: "Starter", payload: .workflow(WorkflowDefinition(widget: widget))),
            bindings: InstallBindings())
    }

    private func defaults() -> UserDefaults {
        let name = "home-board-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    // MARK: Rows

    @Test func smallWidgetsPairAndWideTakesARow() {
        let a = entry(.small), b = entry(.small), w = entry(.wide), c = entry(.small), d = entry(.small)
        let rows = HomeBoardLayout.rows([a, b, w, c, d], columns: 2)
        #expect(rows == [[a, b], [w], [c, d]])
    }

    @Test func smallBeforeWideSitsAlone() {
        let a = entry(.small), w = entry(.wide), b = entry(.small)
        #expect(HomeBoardLayout.rows([a, w, b], columns: 2) == [[a], [w], [b]])
    }

    @Test func oneColumnStacksEverything() {
        let a = entry(.small), w = entry(.wide)
        #expect(HomeBoardLayout.rows([a, w], columns: 1) == [[a], [w]])
        #expect(HomeBoardLayout.columns(width: 400) == 1)
        #expect(HomeBoardLayout.columns(width: 640) == 2)
    }

    // MARK: Starters

    @Test func startersJoinOnceInOrder() throws {
        let ids = HomeBoardStarters.templateIDs
        let mail = workflow(templateID: ids[1])
        let brief = workflow(templateID: ids[0])
        let other = workflow()
        let first = HomeBoardStarters.seed([], seeded: [], workflows: [mail, other, brief])
        #expect(first.entries.map(\.workflowID) == [brief.id, mail.id])
        #expect(first.seeded == [ids[0], ids[1]])

        let removed = first.entries.filter { $0.workflowID != mail.id }
        let again = HomeBoardStarters.seed(removed, seeded: first.seeded, workflows: [mail, other, brief])
        #expect(again.entries == removed, "a removed starter does not come back")
    }

    @Test func starterJoinsAtItsWidgetsSize() throws {
        let raw = try JSONDecoder().decode(
            JSONValue.self,
            from: Data(
                #"{"version":1,"catalog":"osaurus.widget/1","sizes":["small","wide"],"default_size":"wide","roots":{"small":"r","wide":"r"},"components":[{"id":"r","component":"Divider"}]}"#
                    .utf8))
        let widget = try WorkflowWidget.decode(raw)
        let download = workflow(templateID: HomeBoardStarters.templateIDs[2], widget: widget)
        #expect(HomeBoardStarters.seed([], seeded: [], workflows: [download]).entries.first?.size == .wide)
    }

    // MARK: Store

    @Test func uninstalledWorkflowLeavesTheBoard() {
        let store = HomeBoardStore(defaults: defaults(), installed: nil)
        let kept = workflow(), gone = workflow()
        store.workflowsChanged([kept, gone])
        store.add(kept.id, size: .small)
        store.add(gone.id, size: .wide)
        store.workflowsChanged([kept])
        #expect(store.entries.map(\.workflowID) == [kept.id])
    }

    @Test func firstSnapshotNeverPrunes() {
        let defaults = defaults()
        let id = UUID()
        let earlier = HomeBoardStore(defaults: defaults, installed: nil)
        earlier.add(id, size: .small)
        let store = HomeBoardStore(defaults: defaults, installed: nil)
        store.workflowsChanged([])
        #expect(store.entries.map(\.workflowID) == [id], "the list may not have loaded yet")
    }

    @Test func orderAndSizePersist() {
        let defaults = defaults()
        let store = HomeBoardStore(defaults: defaults, installed: nil)
        let a = UUID(), b = UUID(), c = UUID()
        for id in [a, b, c] { store.add(id, size: .small) }
        store.move(c, by: -1)
        #expect(store.entries.map(\.workflowID) == [a, c, b])
        store.setSize(.wide, for: a)
        store.move(b, onto: a)
        #expect(store.entries.map(\.workflowID) == [b, a, c])
        let reread = HomeBoardStore(defaults: defaults, installed: nil)
        #expect(reread.entries == store.entries)
        #expect(reread.entries.first { $0.workflowID == a }?.size == .wide)
    }

    @Test func draggingForwardLandsAfterTheTarget() {
        let store = HomeBoardStore(defaults: defaults(), installed: nil)
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        for id in [a, b, c, d] { store.add(id, size: .small) }
        store.move(a, onto: b)
        #expect(store.entries.map(\.workflowID) == [b, a, c, d], "over the next one it swaps")
        store.move(b, onto: d)
        #expect(store.entries.map(\.workflowID) == [a, c, d, b])
        store.move(b, onto: a)
        #expect(store.entries.map(\.workflowID) == [b, a, c, d])
        store.move(b, onto: b)
        store.move(UUID(), onto: a)
        #expect(store.entries.map(\.workflowID) == [b, a, c, d])
    }

    @Test func removingAWidgetSurvivesAReloadAndLeavesTheWorkflow() {
        let defaults = defaults()
        let store = HomeBoardStore(defaults: defaults, installed: nil)
        let kept = workflow(), removed = workflow()
        store.workflowsChanged([kept, removed])
        store.add(kept.id, size: .small)
        store.add(removed.id, size: .wide)
        store.remove(removed.id)
        let reread = HomeBoardStore(defaults: defaults, installed: nil)
        reread.workflowsChanged([kept, removed])
        #expect(reread.entries.map(\.workflowID) == [kept.id])
        reread.add(removed.id, size: .small)
        #expect(reread.entries.map(\.workflowID) == [kept.id, removed.id], "it can be added back by hand")
    }

    @Test func aTeammatesWorkflowStaysUntilItsLinkGoes() {
        let store = HomeBoardStore(defaults: defaults(), installed: nil)
        let link = UUID()
        store.workflowsChanged([], hostedIDs: [link])
        store.add(link, size: .small)
        store.workflowsChanged([], hostedIDs: [link])
        #expect(store.entries.map(\.workflowID) == [link])
        store.workflowsChanged([], hostedIDs: [])
        #expect(store.entries.isEmpty)
    }

    @Test func addingTwiceKeepsOne() {
        let store = HomeBoardStore(defaults: defaults(), installed: nil)
        let id = UUID()
        store.add(id, size: .small)
        store.add(id, size: .wide)
        #expect(store.entries.count == 1)
    }
}
