//
//  HomeBoardTests.swift
//  osaurusTests
//
//  Home ▸ Widgets: the rows, the starter widgets joining once, entries
//  keyed by workflow and widget, a widget or workflow that goes leaving,
//  and the order and sizes the person sets.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct HomeBoardTests {
    private func entry(_ size: WorkflowWidget.Size, widget: String = "main") -> HomeBoardEntry {
        HomeBoardEntry(workflowID: UUID(), widgetID: widget, size: size)
    }

    private func stat(_ id: String, size: WorkflowWidget.Size = .half) -> WorkflowWidget {
        WorkflowWidget(
            id: id, title: id.capitalized, size: size,
            components: [WidgetComponent(id: "root", component: "Stat", properties: ["value": .object(["@path": .string("/n")])])])
    }

    private func workflow(templateID: UUID = UUID(), widgets: [WorkflowWidget] = []) -> InstalledWorkflow {
        InstalledWorkflow(
            template: Template(id: templateID, name: "Starter", payload: .workflow(WorkflowDefinition(widgets: widgets))),
            bindings: InstallBindings())
    }

    private func defaults() -> UserDefaults {
        let name = "home-board-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func store(_ defaults: UserDefaults? = nil) -> SpaceBoardStore {
        SpaceBoardStore(defaults: defaults ?? self.defaults(), installed: nil)
    }

    // MARK: Entries

    @Test func entriesAreKeyedByWorkflowAndWidget() throws {
        let id = UUID()
        let a = HomeBoardEntry(workflowID: id, widgetID: "inbox", size: .half)
        let b = HomeBoardEntry(workflowID: id, widgetID: "today", size: .half)
        #expect(a.id == "\(id.uuidString)/inbox")
        #expect(!a.same(b))
        #expect(a.same(HomeBoardEntry(workflowID: id, widgetID: "inbox", size: .full)), "size is not identity")
        #expect(HomeBoardEntry(workflowID: id, widgetID: HomeBoardEntry.lastResultID, size: .half).isLastResult)
        let text = String(decoding: try JSONEncoder().encode(a), as: UTF8.self)
        #expect(text.contains("\"workflow_id\"") && text.contains("\"widget_id\":\"inbox\"") && text.contains("\"size\":\"half\""))
    }

    // MARK: Rows

    @Test func halfWidgetsPairAndFullTakesARow() {
        let a = entry(.half), b = entry(.half), w = entry(.full), c = entry(.half), d = entry(.half)
        #expect(HomeBoardLayout.rows([a, b, w, c, d], columns: 2) == [[a, b], [w], [c, d]])
    }

    @Test func halfBeforeFullSitsAlone() {
        let a = entry(.half), w = entry(.full), b = entry(.half)
        #expect(HomeBoardLayout.rows([a, w, b], columns: 2) == [[a], [w], [b]])
    }

    @Test func oneColumnStacksEverything() {
        let a = entry(.half), w = entry(.full)
        #expect(HomeBoardLayout.rows([a, w], columns: 1) == [[a], [w]])
        #expect(HomeBoardLayout.columns(width: 400) == 1)
        #expect(HomeBoardLayout.columns(width: 640) == 2)
    }

    // MARK: Defaults

    @Test func aNewBoardStartsWithTodayAndNextMeeting_inOneFullRow() throws {
        let names = [
            "morning-brief", "mail-triage", "meeting-prep", "new-download", "end-of-day", "research-brief", "repo-digest",
        ]
        let all = try names.map { name in
            InstalledWorkflow(
                template: try #require(TeamSeeder.loadBundled("default-workflow-\(name)")), bindings: InstallBindings())
        }
        let entries = HomeBoardStarters.seed([], seeded: [], workflows: all).entries
        let titles = entries.map { entry in
            all.first { $0.id == entry.workflowID }?.definition.widgets.first { $0.id == entry.widgetID }?.title
        }
        #expect(titles == ["Today", "Next meeting"])
        let rows = HomeBoardLayout.rows(entries, columns: 2)
        #expect(rows.count == 1 && rows[0].count == 2, "one row, no half widget alone")
    }

    @Test func theStartersJoinOnceInOrder() throws {
        let ids = HomeBoardStarters.templateIDs
        #expect(ids.count == 2)
        let all = ids.reversed().map { workflow(templateID: $0, widgets: [stat("w")]) }
        let other = workflow(widgets: [stat("x")])
        let first = HomeBoardStarters.seed([], seeded: [], workflows: all + [other])
        #expect(first.entries.map(\.workflowID) == ids.map { id in all.first { $0.templateID == id }!.id })
        #expect(first.seeded == Set(ids))

        let meeting = all.first { $0.templateID == ids[1] }!
        let removed = first.entries.filter { $0.workflowID != meeting.id }
        let again = HomeBoardStarters.seed(removed, seeded: first.seeded, workflows: all)
        #expect(again.entries == removed, "a removed default does not come back")
    }

    @Test func aDefaultJoinsWithItsFirstWidgetAtItsSize() {
        let starter = workflow(templateID: HomeBoardStarters.templateIDs[1], widgets: [stat("wide", size: .full), stat("b")])
        let entries = HomeBoardStarters.seed([], seeded: [], workflows: [starter]).entries
        #expect(entries == [HomeBoardEntry(workflowID: starter.id, widgetID: "wide", size: .full)])
    }

    @Test func aDefaultWithoutWidgetsJoinsAsItsLastResult() {
        let plain = workflow(templateID: HomeBoardStarters.templateIDs[0])
        let entry = HomeBoardStarters.firstEntry(plain)
        #expect(entry.isLastResult && entry.size == .half)
    }

    // MARK: Store

    @Test func severalWidgetsOfOneWorkflowButEachOnce() {
        let board = store()
        let id = UUID()
        board.add(id, widgetID: "a", size: .half, to: .home)
        board.add(id, widgetID: "b", size: .full, to: .home)
        board.add(id, widgetID: "a", size: .full, to: .home)
        #expect(board.homeEntries.map(\.widgetID) == ["a", "b"])
        #expect(board.homeEntries.first?.size == .half, "adding again leaves it as it was")
        #expect(board.contains(id, widgetID: "b", in: .home))
        #expect(board.contains(id, in: .home))
        #expect(!board.contains(id, widgetID: "c", in: .home))
    }

    @Test func uninstalledWorkflowLeavesTheBoard() {
        let board = store()
        let kept = workflow(widgets: [stat("a")]), gone = workflow(widgets: [stat("a")])
        board.workflowsChanged([kept, gone])
        board.add(kept.id, widgetID: "a", size: .half, to: .home)
        board.add(gone.id, widgetID: "a", size: .full, to: .home)
        board.workflowsChanged([kept])
        #expect(board.homeEntries.map(\.workflowID) == [kept.id])
    }

    @Test func aWidgetTheWorkflowNoLongerHasLeavesItsSiblingsStay() {
        let board = store()
        let before = workflow(widgets: [stat("a"), stat("b")])
        board.workflowsChanged([before])
        board.add(before.id, widgetID: "a", size: .half, to: .home)
        board.add(before.id, widgetID: "b", size: .half, to: .home)
        board.add(before.id, widgetID: HomeBoardEntry.lastResultID, size: .half, to: .home)
        var after = before
        after.template.payload = .workflow(WorkflowDefinition(widgets: [stat("b")]))
        board.workflowsChanged([after])
        #expect(board.homeEntries.map(\.widgetID) == ["b", HomeBoardEntry.lastResultID])
    }

    @Test func firstSnapshotNeverPrunesAWorkflow() {
        let defaults = defaults()
        let id = UUID()
        store(defaults).add(id, widgetID: "a", size: .half, to: .home)
        let board = store(defaults)
        board.workflowsChanged([])
        #expect(board.homeEntries.map(\.workflowID) == [id], "the list may not have loaded yet")
    }

    @Test func orderAndSizePersist() {
        let defaults = defaults()
        let board = store(defaults)
        let a = entry(.half), b = entry(.half), c = entry(.half)
        for e in [a, b, c] { board.add(e.workflowID, widgetID: e.widgetID, size: e.size, to: .home) }
        board.move(c, by: -1, in: .home)
        #expect(board.homeEntries.map(\.workflowID) == [a.workflowID, c.workflowID, b.workflowID])
        board.move(a, by: -1, in: .home)
        #expect(board.homeEntries.first?.workflowID == a.workflowID, "the first stays first")
        board.setSize(.full, for: a, in: .home)
        board.move(b, onto: a, in: .home)
        #expect(board.homeEntries.map(\.workflowID) == [b.workflowID, a.workflowID, c.workflowID])
        let reread = store(defaults)
        #expect(reread.homeEntries == board.homeEntries)
        #expect(reread.homeEntries.first { $0.same(a) }?.size == .full)
    }

    @Test func draggingForwardLandsAfterTheTarget() {
        let board = store()
        let a = entry(.half), b = entry(.half), c = entry(.half), d = entry(.half)
        for e in [a, b, c, d] { board.add(e.workflowID, widgetID: e.widgetID, size: e.size, to: .home) }
        func order() -> [UUID] { board.homeEntries.map(\.workflowID) }
        board.move(a, onto: b, in: .home)
        #expect(order() == [b, a, c, d].map(\.workflowID), "over the next one it swaps")
        board.move(b, onto: d, in: .home)
        #expect(order() == [a, c, d, b].map(\.workflowID))
        board.move(b, onto: a, in: .home)
        #expect(order() == [b, a, c, d].map(\.workflowID))
        board.move(b, onto: b, in: .home)
        board.move(entry(.half), onto: a, in: .home)
        #expect(order() == [b, a, c, d].map(\.workflowID))
    }

    @Test func removingAWidgetSurvivesAReloadAndCanBeAddedBack() {
        let defaults = defaults()
        let board = store(defaults)
        let w = workflow(widgets: [stat("a"), stat("b")])
        board.workflowsChanged([w])
        board.add(w.id, widgetID: "a", size: .half, to: .home)
        board.add(w.id, widgetID: "b", size: .half, to: .home)
        board.remove(HomeBoardEntry(workflowID: w.id, widgetID: "a", size: .half), from: .home)
        let reread = store(defaults)
        reread.workflowsChanged([w])
        #expect(reread.homeEntries.map(\.widgetID) == ["b"])
        reread.add(w.id, widgetID: "a", size: .half, to: .home)
        #expect(reread.homeEntries.map(\.widgetID) == ["b", "a"], "it can be added back by hand")
    }

    @Test func addWhenInstalledWaitsForSetup() {
        let board = store()
        board.workflowsChanged([])
        let templateID = UUID()
        board.addWhenInstalled(templateID: templateID)
        #expect(board.homeEntries.isEmpty, "waits until setup installs it")
        let installed = workflow(templateID: templateID, widgets: [stat("main", size: .full)])
        board.workflowsChanged([installed])
        #expect(board.homeEntries == [HomeBoardEntry(workflowID: installed.id, widgetID: "main", size: .full)])
        board.remove(board.homeEntries[0], from: .home)
        board.workflowsChanged([installed])
        #expect(board.homeEntries.isEmpty, "joins once")

        board.addWhenInstalled(templateID: templateID)
        #expect(board.homeEntries.count == 1, "already installed, it joins now")
    }

    // MARK: Edit tiles

    @Test func tileNameAndLine() {
        let w = workflow(widgets: [stat("inbox")])
        #expect(HomeBoardEditWords.name(HomeBoardEntry(workflowID: w.id, widgetID: "inbox", size: .half), workflow: w) == "Inbox")
        #expect(
            HomeBoardEditWords.name(HomeBoardEntry(workflowID: w.id, widgetID: HomeBoardEntry.lastResultID, size: .half), workflow: w)
                == "Starter")
        #expect(HomeBoardEditWords.line(agentName: nil, automation: nil) == "Run by hand.")
        #expect(HomeBoardEditWords.line(agentName: "Courier", automation: nil) == "From Courier. Run by hand.")
    }

    @Test func undoPutsARemovedWidgetBackWhereItWas() {
        let board = store()
        let w = workflow(widgets: [stat("a"), stat("b"), stat("c")])
        let entries = ["a", "b", "c"].map { HomeBoardEntry(workflowID: w.id, widgetID: $0, size: .half) }
        entries.forEach { board.add($0.workflowID, widgetID: $0.widgetID, size: $0.size, to: .home) }
        board.remove(entries[1], from: .home)
        board.insert(entries[1], at: 1, in: .home)
        #expect(board.homeEntries.map(\.widgetID) == ["a", "b", "c"])
        board.insert(entries[1], at: 0, in: .home)
        #expect(board.homeEntries.map(\.widgetID) == ["a", "b", "c"], "already on the board, it stays put")
    }

    @Test func editBoardTitleRowPinsInsideTheBoard() {
        #expect(HomeBoardLayout.pinOffset(sectionMinY: 40, sectionHeight: 600, headerHeight: 40) == 0)
        #expect(HomeBoardLayout.pinOffset(sectionMinY: -120, sectionHeight: 600, headerHeight: 40) == 120)
        #expect(HomeBoardLayout.pinOffset(sectionMinY: -900, sectionHeight: 600, headerHeight: 40) == 560)
    }

    @Test func aDraggedWidgetLandsAfterWhenMovedForward() {
        #expect(HomeBoardLayout.landsAfter(from: 0, target: 2))
        #expect(!HomeBoardLayout.landsAfter(from: 3, target: 1))
        #expect(!HomeBoardLayout.landsAfter(from: nil, target: 1))
    }
}
