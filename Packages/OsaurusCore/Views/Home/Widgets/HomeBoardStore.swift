//
//  HomeBoardStore.swift
//  osaurus
//
//  Home ▸ Your board: which workflows are on it, in the person's order, at
//  which size. Saved on this Mac. A workflow that is uninstalled leaves the
//  board. The four starter widgets join once each, the first time their
//  workflow is installed, and never come back after the person removes one.
//

import Combine
import Foundation

struct HomeBoardEntry: Codable, Equatable, Identifiable, Sendable {
    let workflowID: UUID
    var size: WorkflowWidget.Size

    var id: UUID { workflowID }

    enum CodingKeys: String, CodingKey {
        case workflowID = "workflow_id"
        case size
    }
}

enum HomeBoardStarters {
    /// Morning Brief, Mail Triage, New Download and Meeting Prep, in the
    /// order they join the board.
    static let templateIDs: [UUID] = ["201", "203", "204", "202"].map {
        UUID(uuidString: "0f5c1a4e-6b7d-4c1a-9a01-000000000\($0)")!
    }

    /// The board after the starters installed in `workflows` that have not
    /// joined before join it at the end, and the starters that have now
    /// joined.
    static func seed(
        _ entries: [HomeBoardEntry], seeded: Set<UUID>, workflows: [InstalledWorkflow]
    ) -> (entries: [HomeBoardEntry], seeded: Set<UUID>) {
        var entries = entries
        var seeded = seeded
        for templateID in templateIDs where !seeded.contains(templateID) {
            guard let workflow = workflows.first(where: { $0.templateID == templateID }) else { continue }
            seeded.insert(templateID)
            guard !entries.contains(where: { $0.workflowID == workflow.id }) else { continue }
            entries.append(HomeBoardEntry(workflowID: workflow.id, size: defaultSize(workflow)))
        }
        return (entries, seeded)
    }

    /// The size a workflow joins the board at.
    static func defaultSize(_ workflow: InstalledWorkflow) -> WorkflowWidget.Size {
        workflow.definition.widget?.initialSize ?? .small
    }
}

@MainActor
final class HomeBoardStore: ObservableObject {
    static let shared = HomeBoardStore()

    static let entriesKey = "home.board.entries"
    static let seededKey = "home.board.seededStarters"

    @Published private(set) var entries: [HomeBoardEntry]

    private let defaults: UserDefaults
    private var seeded: Set<UUID>
    /// The workflow ids in the last snapshot of the installed list; nil
    /// before the first.
    private var known: Set<UUID>?
    /// Templates imported with Add its widget to my Home, whose workflow
    /// joins the board once it is installed.
    private var waiting: Set<UUID> = []
    private var latestWorkflows: [InstalledWorkflow] = []
    private var cancellables: Set<AnyCancellable> = []

    init(
        defaults: UserDefaults = .standard, installed: InstalledWorkflowStore? = .shared,
        hosted: HostedWorkflowLinkStore? = .shared
    ) {
        self.defaults = defaults
        entries =
            defaults.data(forKey: Self.entriesKey).flatMap { try? JSONDecoder().decode([HomeBoardEntry].self, from: $0) }
            ?? []
        seeded = Set((defaults.stringArray(forKey: Self.seededKey) ?? []).compactMap(UUID.init(uuidString:)))
        guard let installed else { return }
        let links = hosted?.$links.eraseToAnyPublisher() ?? Just([]).eraseToAnyPublisher()
        installed.$workflows.combineLatest(links)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] workflows, links in self?.workflowsChanged(workflows, hostedIDs: Set(links.map(\.id))) }
            .store(in: &cancellables)
    }

    func contains(_ workflowID: UUID) -> Bool { entries.contains { $0.workflowID == workflowID } }

    func add(_ workflowID: UUID, size: WorkflowWidget.Size) {
        guard !contains(workflowID) else { return }
        entries.append(HomeBoardEntry(workflowID: workflowID, size: size))
        save()
    }

    /// Puts the workflow installed from `templateID` on the board, now or
    /// when setup installs it.
    func addWhenInstalled(templateID: UUID) {
        if let workflow = latestWorkflows.first(where: { $0.templateID == templateID }) {
            add(workflow.id, size: HomeBoardStarters.defaultSize(workflow))
        } else {
            waiting.insert(templateID)
        }
    }

    func remove(_ workflowID: UUID) {
        entries.removeAll { $0.workflowID == workflowID }
        save()
    }

    func setSize(_ size: WorkflowWidget.Size, for workflowID: UUID) {
        guard let index = entries.firstIndex(where: { $0.workflowID == workflowID }), entries[index].size != size else {
            return
        }
        entries[index].size = size
        save()
    }

    /// Moves a widget one place earlier (`by: -1`) or later (`by: 1`).
    func move(_ workflowID: UUID, by offset: Int) {
        guard let index = entries.firstIndex(where: { $0.workflowID == workflowID }) else { return }
        let target = min(max(index + offset, 0), entries.count - 1)
        guard target != index else { return }
        let entry = entries.remove(at: index)
        entries.insert(entry, at: target)
        save()
    }

    /// Puts `workflowID` where `other` is, for drag and drop: dragged
    /// forward it lands after `other`, dragged back before it.
    func move(_ workflowID: UUID, onto other: UUID) {
        guard workflowID != other,
            let from = entries.firstIndex(where: { $0.workflowID == workflowID }),
            let to = entries.firstIndex(where: { $0.workflowID == other })
        else { return }
        entries.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        save()
    }

    /// `hostedIDs` are the teammates' workflows kept on this Mac, which can
    /// sit on the board too.
    func workflowsChanged(_ workflows: [InstalledWorkflow], hostedIDs: Set<UUID> = []) {
        let ids = Set(workflows.map(\.id)).union(hostedIDs)
        var next = entries
        if let known {
            let gone = known.subtracting(ids)
            next.removeAll { gone.contains($0.workflowID) }
        }
        known = ids
        latestWorkflows = workflows
        for workflow in workflows where waiting.contains(workflow.templateID) {
            waiting.remove(workflow.templateID)
            if !next.contains(where: { $0.workflowID == workflow.id }) {
                next.append(HomeBoardEntry(workflowID: workflow.id, size: HomeBoardStarters.defaultSize(workflow)))
            }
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
