//
//  SpaceBoardStore.swift
//  osaurus
//
//  The widget boards of Spaces: Home's board, plus the Spaces the person
//  makes, each a named board of its own. A board lists which widgets are on
//  it, in the person's order, at which size. An entry names a workflow and
//  one of its widgets (or its Last result card), so a workflow can have
//  several widgets on a board but never the same one twice; the same widget
//  can be on several boards. Saved on this Mac, per Instance. A workflow that
//  is uninstalled, or a widget its workflow no longer has, leaves every board.
//  Two default workflows' widgets start Home, Morning Brief and Meeting
//  Prep, joining once each the first time their workflow is installed and
//  never coming back after the person removes one. While Home's Start card
//  is up they wait; a first task that finishes puts its own widget there
//  instead. The other defaults' widgets wait in Add widget.
//

import Combine
import Foundation

struct HomeBoardEntry: Codable, Equatable, Identifiable, Hashable, Sendable {
    let workflowID: UUID
    /// One of the workflow's widgets, or `lastResultID`.
    let widgetID: String
    var size: WorkflowWidget.Size

    /// The reserved id of a workflow's Last result card.
    static let lastResultID = "_last_result"

    var id: String { "\(workflowID.uuidString)/\(widgetID)" }
    var isLastResult: Bool { widgetID == Self.lastResultID }

    func same(_ other: HomeBoardEntry) -> Bool { workflowID == other.workflowID && widgetID == other.widgetID }

    enum CodingKeys: String, CodingKey {
        case workflowID = "workflow_id"
        case widgetID = "widget_id"
        case size
    }
}

enum HomeBoardStarters {
    /// The default workflows whose widgets start the board, in order:
    /// Morning Brief and Meeting Prep, one row of two half widgets.
    static let templateIDs: [UUID] = ["201", "202"].map {
        UUID(uuidString: "0f5c1a4e-6b7d-4c1a-9a01-000000000\($0)")!
    }

    /// The board after the defaults installed in `workflows` that have not
    /// joined before join it at the end, and the defaults that have now
    /// joined.
    static func seed(
        _ entries: [HomeBoardEntry], seeded: Set<UUID>, workflows: [InstalledWorkflow]
    ) -> (entries: [HomeBoardEntry], seeded: Set<UUID>) {
        var entries = entries
        var seeded = seeded
        for templateID in templateIDs where !seeded.contains(templateID) {
            guard let workflow = workflows.first(where: { $0.templateID == templateID }) else { continue }
            seeded.insert(templateID)
            let entry = firstEntry(workflow)
            guard !entries.contains(where: { $0.same(entry) }) else { continue }
            entries.append(entry)
        }
        return (entries, seeded)
    }

    /// The entry a workflow joins the board with: its first widget at its
    /// declared size, else its Last result card.
    static func firstEntry(_ workflow: InstalledWorkflow) -> HomeBoardEntry {
        guard let widget = workflow.definition.widgets.first else {
            return HomeBoardEntry(workflowID: workflow.id, widgetID: HomeBoardEntry.lastResultID, size: .half)
        }
        return HomeBoardEntry(workflowID: workflow.id, widgetID: widget.id, size: widget.size)
    }
}

/// Which board a call means: Home's, or one of the person's Spaces.
enum SpaceBoard: Hashable, Sendable {
    case home
    case space(UUID)
}

/// A board the person made: a name, shown in the sidebar and as the page
/// title, and its widgets.
struct Space: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var name: String
    var entries: [HomeBoardEntry]
}

enum SpaceNameProblem: Equatable {
    case empty
    /// "Home" belongs to the default Space.
    case reserved
    case duplicate
}

@MainActor
final class SpaceBoardStore: ObservableObject {
    static let shared = SpaceBoardStore()

    static let entriesKey = "home.board.widgets"
    static let seededKey = "home.board.seededDefaults"
    static let spacesKey = "spaces.boards"
    static let maxNameLength = 60

    /// Home's board.
    @Published private(set) var homeEntries: [HomeBoardEntry]
    /// The person's Spaces, in sidebar order.
    @Published private(set) var spaces: [Space]

    private let defaults: UserDefaults
    private var seeded: Set<UUID>
    /// The workflow ids in the last snapshot of the installed list; nil
    /// before the first.
    private var known: Set<UUID>?
    /// Templates installed with Add its widget to Home, whose
    /// workflow joins Home once it is installed.
    private var waiting: Set<UUID> = []
    private var latestWorkflows: [InstalledWorkflow] = []
    private var cancellables: Set<AnyCancellable> = []

    init(defaults: UserDefaults = .standard, installed: InstalledWorkflowStore? = .shared) {
        self.defaults = defaults
        homeEntries =
            defaults.data(forKey: Self.entriesKey).flatMap { try? JSONDecoder().decode([HomeBoardEntry].self, from: $0) }
            ?? []
        spaces =
            defaults.data(forKey: Self.spacesKey).flatMap { try? JSONDecoder().decode([Space].self, from: $0) } ?? []
        seeded = Set((defaults.stringArray(forKey: Self.seededKey) ?? []).compactMap(UUID.init(uuidString:)))
        guard let installed else { return }
        installed.$workflows
            .receive(on: DispatchQueue.main)
            .sink { [weak self] workflows in self?.workflowsChanged(workflows) }
            .store(in: &cancellables)
    }

    // MARK: - Spaces

    func space(_ id: UUID) -> Space? { spaces.first { $0.id == id } }

    /// The board's entries; empty for a Space that no longer exists.
    func entries(in board: SpaceBoard) -> [HomeBoardEntry] {
        switch board {
        case .home: homeEntries
        case .space(let id): space(id)?.entries ?? []
        }
    }

    /// The name a board shows: "Home", or the Space's name.
    func name(of board: SpaceBoard) -> String {
        switch board {
        case .home: L("Home")
        case .space(let id): space(id)?.name ?? L("Home")
        }
    }

    func cleanedName(_ raw: String) -> String {
        String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxNameLength))
    }

    /// Why `raw` can't name a Space (`renaming` it may keep its own name),
    /// or nil when it can.
    func nameProblem(_ raw: String, renaming id: UUID? = nil) -> SpaceNameProblem? {
        let name = cleanedName(raw)
        guard !name.isEmpty else { return .empty }
        if [L("Home"), "Home"].contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            return .reserved
        }
        let taken = spaces.contains { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }
        return taken ? .duplicate : nil
    }

    /// "Untitled Space", then "Untitled Space 2", and so on.
    func nextUntitledName() -> String {
        let base = L("Untitled Space")
        if nameProblem(base) == nil { return base }
        var n = 2
        while nameProblem(L("Untitled Space \(n)")) != nil { n += 1 }
        return L("Untitled Space \(n)")
    }

    /// Adds an empty Space at the end, named `raw` or the next untitled
    /// name; nil when `raw` can't name a Space.
    @discardableResult
    func createSpace(named raw: String? = nil) -> Space? {
        let name: String
        if let raw {
            guard nameProblem(raw) == nil else { return nil }
            name = cleanedName(raw)
        } else {
            name = nextUntitledName()
        }
        let created = Space(id: UUID(), name: name, entries: [])
        spaces.append(created)
        saveSpaces()
        return created
    }

    /// False, leaving the name as it was, when `raw` can't name it.
    @discardableResult
    func rename(_ id: UUID, to raw: String) -> Bool {
        guard let index = spaces.firstIndex(where: { $0.id == id }), nameProblem(raw, renaming: id) == nil else {
            return false
        }
        let name = cleanedName(raw)
        guard spaces[index].name != name else { return true }
        spaces[index].name = name
        saveSpaces()
        return true
    }

    /// Removes the Space, returning it and where it was so Undo can put it
    /// back with `restore`.
    @discardableResult
    func delete(_ id: UUID) -> (space: Space, index: Int)? {
        guard let index = spaces.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = spaces.remove(at: index)
        saveSpaces()
        return (removed, index)
    }

    /// Puts a deleted Space back at `index` (Undo); its widgets whose
    /// workflow or widget went away meanwhile stay gone.
    func restore(_ space: Space, at index: Int) {
        guard self.space(space.id) == nil else { return }
        var space = space
        space.entries = cleaned(space.entries, byID: latestByID)
        spaces.insert(space, at: min(max(index, 0), spaces.count))
        saveSpaces()
    }

    /// Moves a Space one place earlier (`by: -1`) or later (`by: 1`).
    func moveSpace(_ id: UUID, by offset: Int) {
        guard let index = spaces.firstIndex(where: { $0.id == id }) else { return }
        let target = min(max(index + offset, 0), spaces.count - 1)
        guard target != index else { return }
        spaces.insert(spaces.remove(at: index), at: target)
        saveSpaces()
    }

    // MARK: - Boards

    func contains(_ workflowID: UUID, widgetID: String, in board: SpaceBoard) -> Bool {
        entries(in: board).contains { $0.workflowID == workflowID && $0.widgetID == widgetID }
    }

    func contains(_ workflowID: UUID, in board: SpaceBoard) -> Bool {
        entries(in: board).contains { $0.workflowID == workflowID }
    }

    /// Appends the widget; one already on the board stays where it is.
    func add(_ workflowID: UUID, widgetID: String, size: WorkflowWidget.Size, to board: SpaceBoard) {
        guard !contains(workflowID, widgetID: widgetID, in: board) else { return }
        update(board) { $0.append(HomeBoardEntry(workflowID: workflowID, widgetID: widgetID, size: size)) }
    }

    /// Puts the first widget of the workflow installed from `templateID` on
    /// Home, now or when setup installs it.
    func addWhenInstalled(templateID: UUID) {
        if let workflow = latestWorkflows.first(where: { $0.templateID == templateID }) {
            let entry = HomeBoardStarters.firstEntry(workflow)
            add(entry.workflowID, widgetID: entry.widgetID, size: entry.size, to: .home)
        } else {
            waiting.insert(templateID)
        }
    }

    func remove(_ entry: HomeBoardEntry, from board: SpaceBoard) {
        update(board) { $0.removeAll { $0.same(entry) } }
    }

    /// Puts a removed widget back at `index` (Undo); one already on the
    /// board stays where it is.
    func insert(_ entry: HomeBoardEntry, at index: Int, in board: SpaceBoard) {
        guard !contains(entry.workflowID, widgetID: entry.widgetID, in: board) else { return }
        update(board) { $0.insert(entry, at: min(max(index, 0), $0.count)) }
    }

    func setSize(_ size: WorkflowWidget.Size, for entry: HomeBoardEntry, in board: SpaceBoard) {
        update(board) { entries in
            guard let index = entries.firstIndex(where: { $0.same(entry) }) else { return }
            entries[index].size = size
        }
    }

    /// Moves a widget one place earlier (`by: -1`) or later (`by: 1`).
    func move(_ entry: HomeBoardEntry, by offset: Int, in board: SpaceBoard) {
        update(board) { entries in
            guard let index = entries.firstIndex(where: { $0.same(entry) }) else { return }
            let target = min(max(index + offset, 0), entries.count - 1)
            guard target != index else { return }
            entries.insert(entries.remove(at: index), at: target)
        }
    }

    /// Puts `entry` where `other` is, for drag and drop: dragged forward it
    /// lands after `other`, dragged back before it.
    func move(_ entry: HomeBoardEntry, onto other: HomeBoardEntry, in board: SpaceBoard) {
        update(board) { entries in
            guard !entry.same(other),
                let from = entries.firstIndex(where: { $0.same(entry) }),
                let to = entries.firstIndex(where: { $0.same(other) })
            else { return }
            entries.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        }
    }

    // MARK: - Installed workflows

    /// The starter widgets wait while Home's Start card is up, so a
    /// newcomer is not greeted by results that have not run yet.
    private var holdsStarters: Bool { defaults.bool(forKey: HomeFirstRunStore.pendingKey) }

    /// The Start card ended. `seed`: the starters join as they would have;
    /// otherwise the person's first task put its own widget on Home and the
    /// starters never join.
    func releaseStarters(seed: Bool) {
        if seed {
            // Before the first snapshot, that snapshot seeds them.
            if known != nil { workflowsChanged(latestWorkflows) }
            return
        }
        let all = seeded.union(HomeBoardStarters.templateIDs)
        guard all != seeded else { return }
        seeded = all
        defaults.set(seeded.map(\.uuidString).sorted(), forKey: Self.seededKey)
    }

    func workflowsChanged(_ workflows: [InstalledWorkflow]) {
        let byID = Dictionary(workflows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let gone = known.map { $0.subtracting(byID.keys) } ?? []
        known = Set(byID.keys)
        latestWorkflows = workflows

        var next = cleaned(homeEntries, byID: byID, gone: gone)
        for workflow in workflows where waiting.contains(workflow.templateID) {
            waiting.remove(workflow.templateID)
            let entry = HomeBoardStarters.firstEntry(workflow)
            if !next.contains(where: { $0.same(entry) }) { next.append(entry) }
        }
        let seeding =
            holdsStarters ? (entries: next, seeded: seeded) : HomeBoardStarters.seed(next, seeded: seeded, workflows: workflows)
        if seeding.seeded != seeded {
            seeded = seeding.seeded
            defaults.set(seeded.map(\.uuidString).sorted(), forKey: Self.seededKey)
        }
        if seeding.entries != homeEntries {
            homeEntries = seeding.entries
            saveHome()
        }

        let nextSpaces = spaces.map { space in
            var space = space
            space.entries = cleaned(space.entries, byID: byID, gone: gone)
            return space
        }
        if nextSpaces != spaces {
            spaces = nextSpaces
            saveSpaces()
        }
    }

    private var latestByID: [UUID: InstalledWorkflow]? {
        known == nil ? nil : Dictionary(latestWorkflows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// `entries` without the workflows in `gone` (or, given the whole
    /// installed list, any workflow not in it) and without widgets their
    /// workflow no longer has; its other widgets stay.
    private func cleaned(
        _ entries: [HomeBoardEntry], byID: [UUID: InstalledWorkflow]?, gone: Set<UUID>? = nil
    ) -> [HomeBoardEntry] {
        guard let byID else { return entries }
        return entries.filter { entry in
            if let gone {
                if gone.contains(entry.workflowID) { return false }
            } else if byID[entry.workflowID] == nil {
                return false
            }
            guard !entry.isLastResult, let workflow = byID[entry.workflowID] else { return true }
            return workflow.definition.widgets.contains { $0.id == entry.widgetID }
        }
    }

    private func update(_ board: SpaceBoard, _ change: (inout [HomeBoardEntry]) -> Void) {
        switch board {
        case .home:
            var entries = homeEntries
            change(&entries)
            guard entries != homeEntries else { return }
            homeEntries = entries
            saveHome()
        case .space(let id):
            guard let index = spaces.firstIndex(where: { $0.id == id }) else { return }
            var entries = spaces[index].entries
            change(&entries)
            guard entries != spaces[index].entries else { return }
            spaces[index].entries = entries
            saveSpaces()
        }
    }

    private func saveHome() {
        if let data = try? JSONEncoder().encode(homeEntries) { defaults.set(data, forKey: Self.entriesKey) }
    }

    private func saveSpaces() {
        if let data = try? JSONEncoder().encode(spaces) { defaults.set(data, forKey: Self.spacesKey) }
    }
}
