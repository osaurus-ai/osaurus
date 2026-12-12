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

    // MARK: Icons

    @Test func iconsComeFromTheWidgetSetAndPersist() throws {
        let defaults = defaults()
        let spaces = store(defaults)
        let work = try #require(spaces.createSpace(named: "Work"))
        #expect(work.icon == nil)
        #expect(work.displayIcon == Space.defaultIcon)

        #expect(spaces.setIcon(work.id, to: "briefcase"))
        #expect(spaces.space(work.id)?.displayIcon == "briefcase")
        #expect(!spaces.setIcon(work.id, to: "not.a.symbol"), "only catalog or widget icons")
        #expect(!spaces.setIcon(UUID(), to: "briefcase"))
        #expect(spaces.space(work.id)?.icon == "briefcase")
        #expect(store(defaults).space(work.id)?.icon == "briefcase", "the icon survives a relaunch")

        #expect(spaces.setIcon(work.id, to: Space.defaultIcon))
        #expect(spaces.space(work.id)?.icon == nil, "picking the default clears it")
        #expect(spaces.setIcon(work.id, to: "leaf"))
        #expect(spaces.setIcon(work.id, to: nil))
        #expect(spaces.space(work.id)?.icon == nil)
        #expect(SpaceBoardStore.iconChoices.first == Space.defaultIcon)
        #expect(Set(SpaceBoardStore.iconChoices.dropFirst()) == WidgetCatalog.icons)
    }

    @Test func everyPickerSymbolCanBeSet() throws {
        let spaces = store(defaults())
        let work = try #require(spaces.createSpace(named: "Work"))
        let catalogOnly = try #require(SymbolCatalog.shared.all.first { !WidgetCatalog.icons.contains($0) && $0 != Space.defaultIcon })
        #expect(spaces.setIcon(work.id, to: catalogOnly))
        #expect(spaces.space(work.id)?.icon == catalogOnly)
        #expect(SymbolCatalog.shared.contains(Space.defaultIcon), "the picker can go back to the default")
    }

    @Test func spacesSavedBeforeIconsStillLoad() throws {
        let defaults = defaults()
        let id = UUID()
        let old = #"[{"id":"\#(id.uuidString)","name":"Work","entries":[]}]"#
        defaults.set(Data(old.utf8), forKey: SpaceBoardStore.spacesKey)
        let spaces = store(defaults)
        #expect(spaces.space(id)?.name == "Work")
        #expect(spaces.space(id)?.icon == nil)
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
        let home = try #require(spaces.add(w, widgetID: "a", size: .half, to: .home))
        let placed = try #require(spaces.add(w, widgetID: "a", size: .full, to: .space(work.id)))
        #expect(spaces.add(w, widgetID: "a", size: .half, to: .space(work.id)) == nil)
        #expect(spaces.contains(w, widgetID: "a", in: .home))
        #expect(home.id != placed.id, "each board's copy is its own widget")
        #expect(spaces.entries(in: .space(work.id)).map(\.size) == [.full], "once per board with the same inputs")
        spaces.remove(placed, from: .space(work.id))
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
        let entries = try ["a", "b", "c"].map { widgetID in
            let workflowID = UUID()
            spaces.add(workflowID, widgetID: widgetID, size: .half, to: .home)
            return try #require(spaces.add(workflowID, widgetID: widgetID, size: .half, to: board))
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
            #expect(spaces.entries(in: board).map { "\($0.workflowID)/\($0.widgetID)" } == ["\(kept.id)/b"])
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

    // MARK: Widget inputs

    private let quoteSchema: JSONValue = .object([
        "type": .string("object"),
        "properties": .object([
            "symbol": .object(["type": .string("string"), "title": .string("Symbol")]),
            "range": .object(["type": .string("string"), "enum": .array([.string("1d"), .string("1y")])]),
            "folder": .object(["type": .string("string"), "format": .string("folder")]),
        ]),
    ])

    private func quote() -> InstalledWorkflow {
        let widget = WorkflowWidget(
            id: "quote", title: "Quote", components: [], runInput: .object(["symbol": .string("AAPL")]))
        return InstalledWorkflow(
            template: Template(
                id: UUID(), name: "Stock Quote",
                payload: .workflow(WorkflowDefinition(inputSchema: quoteSchema, widgets: [widget]))),
            bindings: InstallBindings())
    }

    @Test func copiesOfAWidgetSitTogetherWhenTheirInputsDiffer() throws {
        let spaces = store()
        let workflow = quote()
        spaces.workflowsChanged([workflow])
        let aapl = try #require(spaces.add(workflow.id, widgetID: "quote", size: .half, to: .home))
        #expect(spaces.scope(of: aapl) == ["symbol": .string("AAPL")], "a new copy follows run_input")
        #expect(
            spaces.add(workflow.id, widgetID: "quote", size: .half, parameters: ["symbol": .string("AAPL")], to: .home)
                == nil, "the same inputs written out are still a copy")
        let nvda = try #require(
            spaces.add(workflow.id, widgetID: "quote", size: .half, parameters: ["symbol": .string("NVDA")], to: .home))
        #expect(spaces.homeEntries.map(\.id) == [aapl.id, nvda.id])
        #expect(spaces.entry(id: nvda.id)?.board == .home)
        #expect(spaces.allEntryIDs == [aapl.id, nvda.id])

        #expect(!spaces.setParameters(["symbol": .string("AAPL")], for: nvda.id), "would copy the first")
        #expect(spaces.entry(id: nvda.id)?.entry.parameters == ["symbol": .string("NVDA")])
        #expect(spaces.setParameters(["symbol": .string("TSLA")], for: nvda.id))
        #expect(spaces.entry(id: nvda.id)?.entry.parameters == ["symbol": .string("TSLA")])
        #expect(spaces.setParameters(["symbol": .string("TSLA")], for: nvda.id), "no change is fine")
        #expect(!spaces.setParameters(nil, for: UUID()))

        spaces.remove(nvda, from: .home)
        spaces.insert(nvda, at: 0, in: .home)
        spaces.insert(nvda, at: 0, in: .home)
        #expect(spaces.homeEntries.map(\.id) == [nvda.id, aapl.id], "Undo brings back the same widget once")
    }

    @Test func widgetsThatLeaveWithTheirWorkflowAreReportedByID() throws {
        let spaces = store()
        let work = try #require(spaces.createSpace(named: "Work"))
        let workflow = quote()
        spaces.workflowsChanged([workflow])
        let home = try #require(spaces.add(workflow.id, widgetID: "quote", size: .half, to: .home))
        let placed = try #require(spaces.add(workflow.id, widgetID: "quote", size: .half, to: .space(work.id)))
        var reported: [Set<UUID>] = []
        spaces.onWidgetsDropped = { reported.append(Set($0)) }
        spaces.workflowsChanged([workflow])
        #expect(reported.isEmpty, "nothing left")
        spaces.workflowsChanged([])
        #expect(reported == [[home.id, placed.id]])
    }

    @Test func inputsTheWorkflowNoLongerTakesAreDropped() throws {
        let spaces = store()
        var workflow = quote()
        spaces.workflowsChanged([workflow])
        let entry = try #require(
            spaces.add(
                workflow.id, widgetID: "quote", size: .half,
                parameters: ["symbol": .string("NVDA"), "range": .string("1y")], to: .home))
        let trimmed: JSONValue = .object([
            "type": .string("object"),
            "properties": .object(["range": .object(["type": .string("string")])]),
        ])
        let widget = WorkflowWidget(id: "quote", title: "Quote", components: [])
        workflow.template.payload = .workflow(WorkflowDefinition(inputSchema: trimmed, widgets: [widget]))
        spaces.workflowsChanged([workflow])
        #expect(spaces.entry(id: entry.id)?.entry.parameters == ["range": .string("1y")])
        workflow.template.payload = .workflow(WorkflowDefinition(widgets: [widget]))
        spaces.workflowsChanged([workflow])
        #expect(spaces.entry(id: entry.id)?.entry.parameters == nil, "none left: back to run_input")
    }

    @Test func boardsSavedBeforeIDsGetThemOnceAndKeepThem() throws {
        let defaults = defaults()
        let workflowID = UUID()
        let old = #"[{"workflow_id":"\#(workflowID.uuidString)","widget_id":"a","size":"half"}]"#
        defaults.set(Data(old.utf8), forKey: SpaceBoardStore.entriesKey)
        let first = store(defaults)
        let id = try #require(first.homeEntries.first?.id)
        #expect(store(defaults).homeEntries.first?.id == id, "the id given on upgrade is saved")
    }

    // MARK: WidgetParameters

    @Test func parametersKeepOnlyPhoneSafeFieldsTypedAndFilled() {
        #expect(WidgetParameters.fields(quoteSchema).map(\.key).sorted() == ["range", "symbol"], "no folder paths")
        let cleaned = WidgetParameters.cleaned(
            ["symbol": .string("NVDA"), "range": .string(" "), "folder": .string("/Users/me")], inputSchema: quoteSchema)
        #expect(cleaned == ["symbol": .string("NVDA")])
    }

    @Test func addAsksFirstOnlyForARequiredInputTheWidgetLacks() {
        #expect(!WidgetParameters.asksBeforeAdding(quoteSchema, runInput: [:]), "optional inputs wait for Edit Inputs")
        var required = quoteSchema.objectValue ?? [:]
        required["required"] = .array([.string("symbol")])
        let schema = JSONValue.object(required)
        #expect(WidgetParameters.asksBeforeAdding(schema, runInput: [:]))
        #expect(!WidgetParameters.asksBeforeAdding(schema, runInput: ["symbol": .string("AAPL")]), "run_input gives it")
        var folder = quoteSchema.objectValue ?? [:]
        folder["required"] = .array([.string("folder")])
        #expect(!WidgetParameters.asksBeforeAdding(.object(folder), runInput: [:]), "a path never comes from a widget")
    }

    @Test func aRunStartedByTheWidgetRepointsOnlyItsOwnInputs() {
        let scope: [String: JSONValue] = ["symbol": .string("NVDA")]
        #expect(
            WidgetParameters.repointed(scope, by: ["symbol": .string("TSLA"), "range": .string("1y")])
                == ["symbol": .string("TSLA")])
        #expect(WidgetParameters.repointed([:], by: ["symbol": .string("TSLA")]).isEmpty, "a show-every-run widget stays so")
    }

    @Test func labelsNameTheValuesInFieldOrder() {
        #expect(WidgetParameters.label(["range": .string("1y"), "symbol": .string("NVDA")], inputSchema: quoteSchema) != nil)
        #expect(WidgetParameters.label([:], inputSchema: quoteSchema) == nil)
        #expect(WidgetParameters.label(["n": .number(5)], inputSchema: .object([:])) == "5")
    }
}
