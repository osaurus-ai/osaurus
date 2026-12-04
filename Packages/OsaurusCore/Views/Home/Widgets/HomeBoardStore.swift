//
//  HomeBoardStore.swift
//  osaurus
//
//  Home ▸ Your board: which widgets are on it, in the person's order, at
//  which size. An entry names a workflow and one of its widgets (or its
//  Last result card), so a workflow can have several widgets on the board
//  but never the same one twice. Saved on this Mac. A workflow that is
//  uninstalled, or a widget its workflow no longer has, leaves the board.
//  Two default workflows' widgets start it, Morning Brief and Meeting
//  Prep, joining once each the first time their workflow is installed and
//  never coming back after the person removes one. The other defaults'
//  widgets wait in Add widget.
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

@MainActor
final class HomeBoardStore: ObservableObject {
    static let shared = HomeBoardStore()

    static let entriesKey = "home.board.widgets"
    static let seededKey = "home.board.seededDefaults"

    @Published private(set) var entries: [HomeBoardEntry]

    private let defaults: UserDefaults
    private var seeded: Set<UUID>
    /// The workflow ids in the last snapshot of the installed list; nil
    /// before the first.
    private var known: Set<UUID>?
    /// Templates installed with Add its widget to your board, whose
    /// workflow joins the board once it is installed.
    private var waiting: Set<UUID> = []
    private var latestWorkflows: [InstalledWorkflow] = []
    private var cancellables: Set<AnyCancellable> = []

    init(defaults: UserDefaults = .standard, installed: InstalledWorkflowStore? = .shared) {
        self.defaults = defaults
        entries =
            defaults.data(forKey: Self.entriesKey).flatMap { try? JSONDecoder().decode([HomeBoardEntry].self, from: $0) }
            ?? []
        seeded = Set((defaults.stringArray(forKey: Self.seededKey) ?? []).compactMap(UUID.init(uuidString:)))
        guard let installed else { return }
        installed.$workflows
            .receive(on: DispatchQueue.main)
            .sink { [weak self] workflows in self?.workflowsChanged(workflows) }
            .store(in: &cancellables)
    }

    func contains(_ workflowID: UUID, widgetID: String) -> Bool {
        entries.contains { $0.workflowID == workflowID && $0.widgetID == widgetID }
    }

    func contains(_ workflowID: UUID) -> Bool { entries.contains { $0.workflowID == workflowID } }

    /// Appends the widget; one already on the board stays where it is.
    func add(_ workflowID: UUID, widgetID: String, size: WorkflowWidget.Size) {
        guard !contains(workflowID, widgetID: widgetID) else { return }
        entries.append(HomeBoardEntry(workflowID: workflowID, widgetID: widgetID, size: size))
        save()
    }

    /// Puts the first widget of the workflow installed from `templateID` on
    /// the board, now or when setup installs it.
    func addWhenInstalled(templateID: UUID) {
        if let workflow = latestWorkflows.first(where: { $0.templateID == templateID }) {
            let entry = HomeBoardStarters.firstEntry(workflow)
            add(entry.workflowID, widgetID: entry.widgetID, size: entry.size)
        } else {
            waiting.insert(templateID)
        }
    }

    func remove(_ entry: HomeBoardEntry) {
        entries.removeAll { $0.same(entry) }
        save()
    }

    /// Puts a removed widget back at `index` (Undo); one already on the
    /// board stays where it is.
    func insert(_ entry: HomeBoardEntry, at index: Int) {
        guard !contains(entry.workflowID, widgetID: entry.widgetID) else { return }
        entries.insert(entry, at: min(max(index, 0), entries.count))
        save()
    }

    func setSize(_ size: WorkflowWidget.Size, for entry: HomeBoardEntry) {
        guard let index = entries.firstIndex(where: { $0.same(entry) }), entries[index].size != size else { return }
        entries[index].size = size
        save()
    }

    /// Moves a widget one place earlier (`by: -1`) or later (`by: 1`).
    func move(_ entry: HomeBoardEntry, by offset: Int) {
        guard let index = entries.firstIndex(where: { $0.same(entry) }) else { return }
        let target = min(max(index + offset, 0), entries.count - 1)
        guard target != index else { return }
        let moved = entries.remove(at: index)
        entries.insert(moved, at: target)
        save()
    }

    /// Puts `entry` where `other` is, for drag and drop: dragged forward it
    /// lands after `other`, dragged back before it.
    func move(_ entry: HomeBoardEntry, onto other: HomeBoardEntry) {
        guard !entry.same(other),
            let from = entries.firstIndex(where: { $0.same(entry) }),
            let to = entries.firstIndex(where: { $0.same(other) })
        else { return }
        entries.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        save()
    }

    func workflowsChanged(_ workflows: [InstalledWorkflow]) {
        let byID = Dictionary(workflows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var next = entries
        if let known {
            let gone = known.subtracting(byID.keys)
            next.removeAll { gone.contains($0.workflowID) }
        }
        // A widget the workflow no longer has leaves; its workflow's other
        // widgets stay.
        next.removeAll { entry in
            guard !entry.isLastResult, let workflow = byID[entry.workflowID] else { return false }
            return !workflow.definition.widgets.contains { $0.id == entry.widgetID }
        }
        known = Set(byID.keys)
        latestWorkflows = workflows
        for workflow in workflows where waiting.contains(workflow.templateID) {
            waiting.remove(workflow.templateID)
            let entry = HomeBoardStarters.firstEntry(workflow)
            if !next.contains(where: { $0.same(entry) }) { next.append(entry) }
        }
        let seeding = HomeBoardStarters.seed(next, seeded: seeded, workflows: workflows)
        if seeding.seeded != seeded {
            seeded = seeding.seeded
            defaults.set(seeded.map(\.uuidString).sorted(), forKey: Self.seededKey)
        }
        if seeding.entries != entries {
            entries = seeding.entries
            save()
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: Self.entriesKey) }
    }
}
