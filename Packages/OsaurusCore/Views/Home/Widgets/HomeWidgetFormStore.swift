//
//  HomeWidgetFormStore.swift
//  osaurus
//
//  What the person typed into each widget's own inputs, by workflow. Saved
//  on this Mac and never exported. A workflow that is uninstalled takes
//  its values with it.
//

import Combine
import Foundation

@MainActor
final class HomeWidgetFormStore: ObservableObject {
    static let shared = HomeWidgetFormStore()

    static let key = "home.widget.forms"

    @Published private(set) var typed: [UUID: [String: JSONValue]]

    private let defaults: UserDefaults
    /// The workflow ids in the last snapshot of the installed list; nil
    /// before the first.
    private var known: Set<UUID>?
    private var cancellables: Set<AnyCancellable> = []

    init(defaults: UserDefaults = .standard, installed: InstalledWorkflowStore? = .shared) {
        self.defaults = defaults
        let stored =
            defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: [String: JSONValue]].self, from: $0) }
            ?? [:]
        typed = Dictionary(
            stored.compactMap { key, values in UUID(uuidString: key).map { ($0, values) } }, uniquingKeysWith: { a, _ in a })
        installed?.$workflows
            .receive(on: DispatchQueue.main)
            .sink { [weak self] workflows in self?.workflowsChanged(Set(workflows.map(\.id))) }
            .store(in: &cancellables)
    }

    /// `/form` for `workflowID`'s widget.
    func values(for workflowID: UUID, widget: WorkflowWidget) -> [String: JSONValue] {
        WidgetForm.values(widget, typed: typed[workflowID] ?? [:])
    }

    func set(_ value: JSONValue, name: String, for workflowID: UUID) {
        guard typed[workflowID]?[name] != value else { return }
        typed[workflowID, default: [:]][name] = value
        save()
    }

    func workflowsChanged(_ ids: Set<UUID>) {
        defer { known = ids }
        guard let known else { return }
        let gone = known.subtracting(ids).filter { typed[$0] != nil }
        guard !gone.isEmpty else { return }
        for id in gone { typed[id] = nil }
        save()
    }

    private func save() {
        let stored = Dictionary(uniqueKeysWithValues: typed.map { ($0.key.uuidString, $0.value) })
        if let data = try? JSONEncoder().encode(stored) { defaults.set(data, forKey: Self.key) }
    }
}
