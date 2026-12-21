//
//  WorkflowCollectionStore.swift
//  osaurus
//
//  The collections the person makes to organize the Workflows library.
//  A collection is only a place: filing a workflow in one never changes
//  who can start it. Membership lives on each workflow, hosted link, and
//  draft (`collectionID`); this store keeps the collections themselves.
//

import Combine
import Foundation

@MainActor
final class WorkflowCollectionStore: ObservableObject {
    static let shared = WorkflowCollectionStore(
        fileURL: OsaurusPaths.workflows().appendingPathComponent("collections.json"),
        releaseMembers: { collectionID in
            let installed = InstalledWorkflowStore.shared
            installed.setCollection(nil, ids: Set(installed.workflows.filter { $0.collectionID == collectionID }.map(\.id)))
            let hosted = HostedWorkflowLinkStore.shared
            hosted.setCollection(nil, ids: Set(hosted.links.filter { $0.collectionID == collectionID }.map(\.id)))
            let drafts = WorkflowDraftStore.shared
            drafts.setCollection(nil, ids: Set(drafts.drafts.values.filter { $0.collectionID == collectionID }.map(\.id)))
        })

    /// In sidebar order.
    @Published private(set) var collections: [WorkflowCollection] = []
    private let fileURL: URL?
    private let releaseMembers: (UUID) -> Void

    init(fileURL: URL?, releaseMembers: @escaping (UUID) -> Void = { _ in }) {
        self.fileURL = fileURL
        self.releaseMembers = releaseMembers
        reload()
    }

    func reload() {
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = (try? decoder.decode([WorkflowCollection].self, from: data)) ?? []
        collections = Self.sorted(decoded)
    }

    func collection(id: UUID) -> WorkflowCollection? { collections.first { $0.id == id } }

    /// A name no other collection uses: "Finance", "Finance 2", ….
    func uniqueName(_ raw: String, excluding id: UUID? = nil) -> String {
        let base = WorkflowCollection.cleanedName(raw) ?? L("New Collection")
        let taken = Set(collections.filter { $0.id != id }.map { $0.name.lowercased() })
        guard taken.contains(base.lowercased()) else { return base }
        var suffix = 2
        while taken.contains("\(base) \(suffix)".lowercased()) { suffix += 1 }
        return "\(base) \(suffix)"
    }

    /// Adds a collection at the end of the sidebar. Without a color, it
    /// takes the next one in the palette so neighbors differ.
    @discardableResult
    func create(name: String, glyph: String = WorkflowCollection.defaultGlyph, color: WorkflowColor? = nil)
        -> WorkflowCollection
    {
        let palette = WorkflowColor.allCases.filter { $0 != .gray }
        let collection = WorkflowCollection(
            name: uniqueName(name), glyph: glyph,
            color: color ?? palette[collections.count % palette.count],
            order: (collections.map(\.order).max() ?? -1) + 1)
        collections.append(collection)
        persist()
        return collection
    }

    func rename(_ id: UUID, to raw: String) {
        guard let index = collections.firstIndex(where: { $0.id == id }),
            WorkflowCollection.cleanedName(raw) != nil
        else { return }
        let name = uniqueName(raw, excluding: id)
        guard collections[index].name != name else { return }
        collections[index].name = name
        persist()
    }

    func setLook(_ id: UUID, glyph: String, color: WorkflowColor) {
        guard let index = collections.firstIndex(where: { $0.id == id }),
            collections[index].glyph != glyph || collections[index].color != color
        else { return }
        collections[index].glyph = glyph
        collections[index].color = color
        persist()
    }

    /// Removes the collection; what was in it goes back to No collection.
    func delete(_ id: UUID) {
        guard collections.contains(where: { $0.id == id }) else { return }
        collections.removeAll { $0.id == id }
        persist()
        releaseMembers(id)
    }

    /// Moves the collection to `index` in the sidebar.
    func move(_ id: UUID, to index: Int) {
        guard let from = collections.firstIndex(where: { $0.id == id }) else { return }
        var reordered = collections
        let moved = reordered.remove(at: from)
        reordered.insert(moved, at: max(0, min(index, reordered.count)))
        for i in reordered.indices { reordered[i].order = i }
        guard reordered != collections else { return }
        collections = reordered
        persist()
    }

    private static func sorted(_ list: [WorkflowCollection]) -> [WorkflowCollection] {
        list.sorted { ($0.order, $0.createdAt) < ($1.order, $1.createdAt) }
    }

    private func persist() {
        guard let fileURL else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(collections) else { return }
        try? OsaurusPaths.ensureExists(fileURL.deletingLastPathComponent())
        try? data.write(to: fileURL, options: .atomic)
    }
}
