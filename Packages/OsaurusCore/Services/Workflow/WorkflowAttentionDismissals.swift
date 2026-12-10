//
//  WorkflowAttentionDismissals.swift
//  osaurus
//
//  Automations whose problem the person waved away (Dismiss on Needs you,
//  Needs Attention or Activity), and when. A dismissal hides the problem
//  everywhere until the automation fails again after it. Kept across
//  launches; an automation that is deleted takes its dismissal with it.
//

import Combine
import Foundation

@MainActor
final class WorkflowAttentionDismissals: ObservableObject {
    static let shared = WorkflowAttentionDismissals()

    static let key = "workflows.attention.dismissed"

    /// Automation id → when its problem was dismissed.
    @Published private(set) var dismissed: [UUID: Date]

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.dictionary(forKey: Self.key) as? [String: Date] ?? [:]
        dismissed = Dictionary(
            stored.compactMap { key, date in UUID(uuidString: key).map { ($0, date) } },
            uniquingKeysWith: { first, _ in first })
    }

    func dismiss(_ eventID: UUID, at date: Date = Date()) {
        dismissed[eventID] = date
        save()
    }

    /// Forgets dismissals of automations not in `eventIDs`.
    func prune(keeping eventIDs: Set<UUID>) {
        let kept = dismissed.filter { eventIDs.contains($0.key) }
        guard kept.count != dismissed.count else { return }
        dismissed = kept
        save()
    }

    /// Whether a problem seen at `date` (nil: it has no date, like a broken
    /// target) was dismissed since.
    static func hides(dismissedAt: Date?, problemAt date: Date?) -> Bool {
        guard let dismissedAt else { return false }
        guard let date else { return true }
        return dismissedAt >= date
    }

    private func save() {
        defaults.set(Dictionary(uniqueKeysWithValues: dismissed.map { ($0.key.uuidString, $0.value) }), forKey: Self.key)
    }
}
