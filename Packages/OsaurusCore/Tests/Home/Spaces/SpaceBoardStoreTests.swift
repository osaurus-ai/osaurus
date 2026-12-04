//
//  SpaceBoardStoreTests.swift
//  osaurusTests
//
//  Spaces: making, naming, ordering and deleting them with Undo, the same
//  widget on several boards, starters joining Home only, and a workflow or
//  widget that goes leaving every Space.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct SpaceBoardStoreTests {
    private func stat(_ id: String) -> WorkflowWidget {
        WorkflowWidget(
            id: id, title: id.capitalized, size: .half,
            components: [WidgetComponent(id: "root", component: "Stat", properties: ["value": .object(["@path": .string("/n")])])])
    }

    private func workflow(templateID: UUID = UUID(), widgets: [WorkflowWidget] = []) -> InstalledWorkflow {
        InstalledWorkflow(
            template: Template(id: templateID, name: "Starter", payload: .workflow(WorkflowDefinition(widgets: widgets))),
            bindings: InstallBindings())
    }

    private func defaults() -> UserDefaults {
        let name = "space-boards-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func store(_ defaults: UserDefaults? = nil) -> SpaceBoardStore {
        SpaceBoardStore(defaults: defaults ?? self.defaults(), installed: nil)
    }

    // MARK: Names

    @Test func newSpacesAreUntitledThenNumbered() throws {
        let spaces = store()
        #expect(spaces.createSpace()?.name == "Untitled Space")
        #expect(spaces.createSpace()?.name == "Untitled Space 2")
        #expect(spaces.createSpace()?.name == "Untitled Space 3")
        let second = try #require(spaces.spaces.first { $0.name == "Untitled Space 2" })
        spaces.delete(second.id)
        #expect(spaces.createSpace()?.name == "Untitled Space 2", "a freed name is reused")
    }

    @Test func namesAreTrimmedCappedRequiredAndUnique() throws {
        let spaces = store()
        let work = try #require(spaces.createSpace(named: "  Work  "))
        #expect(work.name == "Work")
        #expect(spaces.createSpace(named: "work") == nil, "names are unique ignoring case")
        #expect(spaces.createSpace(named: "   ") == nil)
        #expect(spaces.createSpace(named: "home") == nil, "Home belongs to the default Space")
        #expect(spaces.nameProblem("") == .empty)
        #expect(spaces.nameProblem("HOME") == .reserved)
        #expect(spaces.nameProblem("Work") == .duplicate)
        #expect(spaces.nameProblem("Work", renaming: work.id) == nil, "a Space may keep its own name")
        let long = try #require(spaces.createSpace(named: String(repeating: "a", count: 80)))
        #expect(long.name.count == SpaceBoardStore.maxNameLength)
    }

    @Test func renameKeepsTheOldNameWhenTheNewOneIsTaken() throws {
        let spaces = store()
        let work = try #require(spaces.createSpace(named: "Work"))
        let errands = try #require(spaces.createSpace(named: "Errands"))
        #expect(!spaces.rename(errands.id, to: "Work"))
        #expect(!spaces.rename(errands.id, to: "Home"))
        #expect(!spaces.rename(errands.id, to: " "))
        #expect(spaces.space(errands.id)?.name == "Errands")
        #expect(spaces.rename(work.id, to: " WORK "))
        #expect(spaces.space(work.id)?.name == "WORK")
        #expect(spaces.name(of: .space(work.id)) == "WORK")
        #expect(spaces.name(of: .home) == "Home")
    }

    // MARK: Order, delete, persistence

    @Test func spacesReorderDeleteWithUndoAndPersist() throws {
        let defaults = defaults()
        let spaces = store(defaults)
        let a = try #require(spaces.createSpace(named: "A"))
        let b = try #require(spaces.createSpace(named: "B"))
        let c = try #require(spaces.createSpace(named: "C"))
        spaces.moveSpace(c.id, by: -1)
        #expect(spaces.spaces.map(\.name) == ["A", "C", "B"])
        spaces.moveSpace(a.id, by: -1)
        #expect(spaces.spaces.map(\.name) == ["A", "C", "B"], "the first stays first")

        let w = UUID()
        spaces.add(w, widgetID: "x", size: .full, to: .space(b.id))
        let removed = try #require(spaces.delete(b.id))
        #expect(removed.index == 2 && removed.space.entries.count == 1)
        #expect(spaces.space(b.id) == nil)
        #expect(spaces.entries(in: .space(b.id)).isEmpty)
        spaces.restore(removed.space, at: removed.index)
        spaces.restore(removed.space, at: 0)
        #expect(spaces.spaces.map(\.name) == ["A", "C", "B"], "Undo puts it back once, where it was")
        #expect(spaces.entries(in: .space(b.id)).map(\.widgetID) == ["x"])

        let reread = store(defaults)
        #expect(reread.spaces == spaces.spaces)
    }

    @Test func spacesNeverTouchHomesKey() throws {
        let defaults = defaults()
        let spaces = store(defaults)
        let w = UUID()
        spaces.add(w, widgetID: "a", size: .half, to: .home)
        let homeData = defaults.data(forKey: SpaceBoardStore.entriesKey)
        let work = try #require(spaces.createSpace(named: "Work"))
        spaces.add(w, widgetID: "b", size: .half, to: .space(work.id))
        spaces.rename(work.id, to: "Office")
        spaces.delete(work.id)
        #expect(defaults.data(forKey: SpaceBoardStore.entriesKey) == homeData)
        #expect(defaults.data(forKey: SpaceBoardStore.spacesKey) != nil)
    }

    // MARK: Boards

    @Test func theSameWidgetCanSitOnSeveralBoards() throws {
        let spaces = store()
        let work = try #require(spaces.createSpace(named: "Work"))
        let w = UUID()
        spaces.add(w, widgetID: "a", size: .half, to: .home)
        spaces.add(w, widgetID: "a", size: .full, to: .space(work.id))
        spaces.add(w, widgetID: "a", size: .half, to: .space(work.id))
        #expect(spaces.contains(w, widgetID: "a", in: .home))
        #expect(spaces.entries(in: .space(work.id)).map(\.size) == [.full], "once per board")
        spaces.remove(HomeBoardEntry(workflowID: w, widgetID: "a", size: .half), from: .space(work.id))
        #expect(spaces.entries(in: .space(work.id)).isEmpty)
        #expect(spaces.homeEntries.count == 1, "removing from a Space leaves Home alone")
    }

    @Test func boardCallsOnAMissingSpaceDoNothing() {
        let spaces = store()
        let missing = SpaceBoard.space(UUID())
        spaces.add(UUID(), widgetID: "a", size: .half, to: missing)
        #expect(spaces.entries(in: missing).isEmpty)
        #expect(spaces.spaces.isEmpty && spaces.homeEntries.isEmpty)
    }

    @Test func eachBoardKeepsItsOwnOrderAndSizes() throws {
        let spaces = store()
        let work = try #require(spaces.createSpace(named: "Work"))
        let board = SpaceBoard.space(work.id)
        let entries = ["a", "b", "c"].map { HomeBoardEntry(workflowID: UUID(), widgetID: $0, size: .half) }
        for e in entries {
            spaces.add(e.workflowID, widgetID: e.widgetID, size: e.size, to: board)
            spaces.add(e.workflowID, widgetID: e.widgetID, size: e.size, to: .home)
        }
        spaces.move(entries[2], by: -2, in: board)
        spaces.setSize(.full, for: entries[0], in: board)
        spaces.move(entries[0], onto: entries[1], in: board)
        #expect(spaces.entries(in: board).map(\.widgetID) == ["c", "b", "a"])
        #expect(spaces.entries(in: board).last?.size == .full)
        #expect(spaces.homeEntries.map(\.widgetID) == ["a", "b", "c"])
        #expect(spaces.homeEntries.allSatisfy { $0.size == .half })
    }

    // MARK: Installed workflows

    @Test func startersAndOffersJoinHomeOnly() throws {
        let spaces = store()
        let work = try #require(spaces.createSpace(named: "Work"))
        let starter = workflow(templateID: HomeBoardStarters.templateIDs[0], widgets: [stat("today")])
        spaces.workflowsChanged([starter])
        #expect(spaces.homeEntries.map(\.workflowID) == [starter.id])
        #expect(spaces.entries(in: .space(work.id)).isEmpty)
        let templateID = UUID()
        spaces.addWhenInstalled(templateID: templateID)
        let offered = workflow(templateID: templateID, widgets: [stat("main")])
        spaces.workflowsChanged([starter, offered])
        #expect(spaces.homeEntries.map(\.workflowID) == [starter.id, offered.id])
        #expect(spaces.entries(in: .space(work.id)).isEmpty)
    }

    @Test func aWorkflowOrWidgetThatGoesLeavesEverySpace() throws {
        let spaces = store()
        let work = try #require(spaces.createSpace(named: "Work"))
        let errands = try #require(spaces.createSpace(named: "Errands"))
        let kept = workflow(widgets: [stat("a"), stat("b")])
        let gone = workflow(widgets: [stat("a")])
        spaces.workflowsChanged([kept, gone])
        for board in [SpaceBoard.space(work.id), .space(errands.id)] {
            spaces.add(kept.id, widgetID: "a", size: .half, to: board)
            spaces.add(kept.id, widgetID: "b", size: .half, to: board)
            spaces.add(gone.id, widgetID: "a", size: .half, to: board)
        }
        var trimmed = kept
        trimmed.template.payload = .workflow(WorkflowDefinition(widgets: [stat("b")]))
        spaces.workflowsChanged([trimmed])
        for board in [SpaceBoard.space(work.id), .space(errands.id)] {
            #expect(spaces.entries(in: board).map(\.id) == ["\(kept.id.uuidString)/b"])
        }
    }

    @Test func undoAfterAWorkflowWentDropsItsWidgets() throws {
        let spaces = store()
        let work = try #require(spaces.createSpace(named: "Work"))
        let kept = workflow(widgets: [stat("a")]), gone = workflow(widgets: [stat("a")])
        spaces.workflowsChanged([kept, gone])
        spaces.add(kept.id, widgetID: "a", size: .half, to: .space(work.id))
        spaces.add(gone.id, widgetID: "a", size: .half, to: .space(work.id))
        let removed = try #require(spaces.delete(work.id))
        spaces.workflowsChanged([kept])
        spaces.restore(removed.space, at: removed.index)
        #expect(spaces.entries(in: .space(work.id)).map(\.workflowID) == [kept.id])
    }
}
