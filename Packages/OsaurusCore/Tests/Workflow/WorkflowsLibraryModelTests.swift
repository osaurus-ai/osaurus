//
//  WorkflowsLibraryModelTests.swift
//  osaurusTests
//
//  The library pages' pure logic: which page a workflow is on, the chips,
//  search and sort, My Order, multi-select clicks, drag payloads, and the
//  one workflow menu.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Workflows library model")
struct WorkflowsLibraryModelTests {
    private static func item(
        _ name: String,
        id: UUID = UUID(),
        hosted: Bool = false,
        status: WorkflowsSidebarModel.Status = .manual,
        lastRunAt: Date? = nil,
        addedAt: Date = Date(timeIntervalSince1970: 0),
        collectionID: UUID? = nil,
        origin: WorkflowOrigin = .mine,
        tags: [String] = [],
        isAutomated: Bool = false,
        agentsCanStart: Bool = false,
        isPublished: Bool = false,
        summary: String = "",
        automationWords: String = ""
    ) -> WorkflowLibraryItem {
        WorkflowLibraryItem(
            kind: hosted ? .hosted(id) : .installed(id), name: name, summary: summary,
            face: WorkflowFace.derived(name: name, tags: tags, summary: nil), status: status, statusLine: "",
            lastRunAt: lastRunAt, addedAt: addedAt, collectionID: collectionID, origin: origin, tags: tags,
            isAutomated: isAutomated, agentsCanStart: agentsCanStart, isPublished: isPublished, isPinned: false,
            automationWords: automationWords)
    }

    @Test
    func scopes_putEachWorkflowOnTheRightPages() {
        let finance = UUID()
        let failing = Self.item("Failing", status: .problem, isAutomated: true)
        let unready = Self.item("Unready", status: .needsSetup, isAutomated: true)
        let manualSetup = Self.item("Manual Setup", status: .needsSetup)
        let published = Self.item("Published", isPublished: true)
        let store = Self.item("Store", collectionID: finance, origin: .store)
        let items = [failing, unready, manualSetup, published, store]

        #expect(WorkflowsLibraryModel.count(items, in: .all) == 5)
        #expect(WorkflowsLibraryModel.count(items, in: .runsOnItsOwn) == 2)
        #expect(
            items.filter { WorkflowsLibraryModel.inScope($0, .needsAttention) }.map(\.name) == ["Failing", "Unready"],
            "setup only needs attention when an automation is waiting on it")
        #expect(items.filter { WorkflowsLibraryModel.inScope($0, .sharedByMe) }.map(\.name) == ["Published"])
        #expect(items.filter { WorkflowsLibraryModel.inScope($0, .fromStore) }.map(\.name) == ["Store"])
        #expect(items.filter { WorkflowsLibraryModel.inScope($0, .collection(finance)) }.map(\.name) == ["Store"])
        #expect(WorkflowsLibraryModel.count(items, in: .collection(UUID())) == 0)
    }

    @Test
    func scopeTokens_roundTrip_andCollectionsHaveNone() {
        for scope in WorkflowLibraryScope.smartGroups {
            #expect(scope.token.flatMap(WorkflowLibraryScope.init(token:)) == scope)
        }
        #expect(WorkflowLibraryScope(token: "nowhere") == nil)
        let id = UUID()
        #expect(WorkflowLibraryScope.collection(id).token == nil)
        #expect(WorkflowLibraryScope.collection(id).subTab == "workflows.collection.\(id.uuidString)")
        #expect(WorkflowLibraryScope.needsAttention.subTab == "workflows.library.attention")
    }

    @Test
    func chips_showOnlyWhatNarrowsSomething_plusWhatIsOn_thenTags() {
        let items = [
            Self.item("A", origin: .starter, tags: ["finance", "Daily"], isAutomated: true),
            Self.item("B", lastRunAt: Date(), tags: ["daily"]),
        ]
        let chips = WorkflowsLibraryModel.availableFilters(items)
        #expect(chips == [.runsOnItsOwn, .neverRun, .madeByYou, .starters, .tag("Daily"), .tag("finance")])
        let withActive = WorkflowsLibraryModel.availableFilters(items, active: [.fromStore])
        #expect(withActive.contains(.fromStore), "a chip that's on stays, so it can be turned off")
    }

    @Test
    func shown_narrowsByEveryChip_andSearchReadsCollectionAndAutomation() {
        let finance = UUID()
        let items = [
            Self.item("Invoice Sweep", collectionID: finance, tags: ["money"], isAutomated: true),
            Self.item("Mail Triage", isAutomated: true, automationWords: "every weekday at 8:00 AM"),
            Self.item("Notes", tags: ["money"]),
        ]
        let names = { (list: [WorkflowLibraryItem]) in list.map(\.name) }
        #expect(
            names(WorkflowsLibraryModel.shown(items, scope: .all, filters: [.runsOnItsOwn, .tag("MONEY")], sort: .name))
                == ["Invoice Sweep"])
        #expect(
            names(WorkflowsLibraryModel.shown(items, scope: .all, query: "finance", collectionNames: [finance: "Finance"]))
                == ["Invoice Sweep"])
        #expect(names(WorkflowsLibraryModel.shown(items, scope: .all, query: "weekday")) == ["Mail Triage"])
        #expect(WorkflowsLibraryModel.shown(items, scope: .runsOnItsOwn, query: "notes").isEmpty)
    }

    @Test
    func order_newestFirst_neverRunLast_myOrderThenTheRestByName() {
        let now = Date()
        let old = Self.item("Old", lastRunAt: now.addingTimeInterval(-600), addedAt: now)
        let fresh = Self.item("Fresh", lastRunAt: now, addedAt: now.addingTimeInterval(-600))
        let never = Self.item("Apple")
        let names = { (sort: WorkflowsSidebarSort, manual: [String]) in
            WorkflowsLibraryModel.order([old, never, fresh], by: sort, manualOrder: manual).map(\.name)
        }
        #expect(names(.lastRun, []) == ["Fresh", "Old", "Apple"])
        #expect(names(.name, []) == ["Apple", "Fresh", "Old"])
        #expect(names(.dateAdded, []) == ["Old", "Fresh", "Apple"])
        #expect(names(.manual, [old.sortKey, fresh.sortKey]) == ["Old", "Fresh", "Apple"])
    }

    @Test
    func reorder_movesTheDraggedCardsBeforeTheTarget_orToTheEnd() {
        let a = Self.item("A"), b = Self.item("B"), c = Self.item("C"), d = Self.item("D")
        let shown = [a, b, c, d]
        #expect(
            WorkflowsLibraryModel.reorder(shown, moving: [d.sortKey, c.sortKey], before: b.sortKey)
                == [a, c, d, b].map(\.sortKey), "the moved cards keep their order on screen")
        #expect(WorkflowsLibraryModel.reorder(shown, moving: [a.sortKey], before: nil) == [b, c, d, a].map(\.sortKey))
    }

    @Test
    func clicks_plainOpens_commandToggles_shiftSelectsARange() {
        let shown = (0..<4).map { Self.item("W\($0)") }
        let kinds = shown.map(\.kind)
        #expect(
            WorkflowsLibraryModel.click(kinds[1], at: 1, in: shown, selection: [], anchor: nil, command: false, shift: false)
                == nil, "a plain click opens it")
        let first = WorkflowsLibraryModel.click(kinds[1], at: 1, in: shown, selection: [], anchor: nil, command: true, shift: false)
        #expect(first?.selection == [kinds[1]])
        #expect(first?.anchor == 1)
        let range = WorkflowsLibraryModel.click(
            kinds[3], at: 3, in: shown, selection: [kinds[1]], anchor: 1, command: false, shift: true)
        #expect(range?.selection == Set(kinds[1...3]))
        let toggledOff = WorkflowsLibraryModel.click(
            kinds[2], at: 2, in: shown, selection: Set(kinds[1...3]), anchor: 1, command: false, shift: false)
        #expect(toggledOff?.selection == [kinds[1], kinds[3]], "while anything is selected, a plain click toggles")
    }

    @Test
    func dragPayload_roundTrips_andIgnoresJunk() {
        let kinds: [WorkflowLibraryItem.Kind] = [.installed(UUID()), .hosted(UUID())]
        let payload = WorkflowsLibraryModel.dragPayload(kinds)
        #expect(WorkflowsLibraryModel.kinds(fromDragPayload: payload) == kinds)
        #expect(WorkflowsLibraryModel.kinds(fromDragPayload: "x:\(UUID().uuidString)\nnot a token\ni:nope").isEmpty)
        #expect(Self.item("A", id: kinds[0].id).dragToken == payload.split(separator: "\n").first.map(String.init))
    }
}

@Suite("Workflow menu")
struct WorkflowMenuModelTests {
    @Test
    func yourOwnWorkflow_getsEveryItem_inOneOrder() {
        let model = WorkflowMenuModel(
            .init(
                origin: .mine, latestRunFailed: true, updateVersion: 3, isPinned: true,
                isPaused: true))
        #expect(
            model.sections == [
                [.open, .run, .pause(isPaused: true), .fixIt, .edit, .designWidget, .update(version: 3)],
                [.pin(isPinned: true), .moveTo, .rename, .setUp],
                [.saveAsFile, .publishing],
                [.uninstall],
            ])
    }

    @Test @MainActor
    func someoneElsesWorkflow_canBeFixedAndGetAWidget_butNotPublishedUntilItHasARecord() {
        let store = WorkflowMenuModel(.init(origin: .store, latestRunFailed: true))
        #expect(store.items.contains(.fixIt))
        #expect(store.items.contains(.designWidget))
        #expect(!store.items.contains(.publishing))
        let mine = ArchitectLauncher.designWidgetExplainer("Brief", madeByYou: true)
        let theirs = ArchitectLauncher.designWidgetExplainer("Brief", madeByYou: false)
        #expect(!mine.contains("replaces the widget"))
        #expect(theirs.hasPrefix(mine) && theirs.contains("replaces the widget"))
        #expect(WorkflowMenuModel(.init(origin: .file, hasPublishedRecord: true)).items.contains(.publishing))
    }

    @Test
    func setUpLeadsWhileNeeded_andOpenHidesOnItsOwnPage() {
        let needs = WorkflowMenuModel(.init(onOwnPage: true, needsSetup: true))
        #expect(needs.sections[0] == [.run, .pause(isPaused: false), .setUp, .edit, .designWidget])
        #expect(needs.items.filter { $0 == .setUp }.count == 1)
        #expect(!needs.items.contains(.open))
    }
}

extension WorkflowsSidebarModel.RowKind {
    fileprivate var id: UUID {
        switch self {
        case .installed(let id), .hosted(let id): return id
        }
    }
}
