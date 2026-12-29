//
//  ConfigQuickActions.swift
//  osaurus
//
//  `agents[].quick_actions` → an agent's own Action Bar starters. Plan and
//  apply both call `ConfigQuickActions.resolve`, with the same mode, so the
//  approval card lists exactly what apply does.
//

import AppKit
import Foundation

/// How an apply treats `agents[].quick_actions`.
enum ConfigQuickActionsMode: Sendable, Equatable {
    /// From a chat (`osaurus_config` apply, including one approved on the
    /// paired phone): adds only. Duplicates are skipped, nothing is removed,
    /// replaced or reordered, at most `maxAddedPerApply` are added and the
    /// agent holds at most `maxStarters`.
    case addOnly
    /// Imports, template installs, the CLI and admin API, History reverts:
    /// the list is set exactly, with no cap. `[]` clears the agent's own
    /// starters, so it shows the defaults again.
    case exact
    /// Bundle imports: the document's list is ignored. The importer merges
    /// the bundle's starters by source (`AgentQuickAction.mergingImported`).
    case keepExisting
}

enum ConfigQuickActions {
    static let maxAddedPerApply = 4
    static let maxStarters = 8
    static let fallbackIcon = "sparkles"

    struct Resolution: Equatable {
        /// The agent's own starters after the apply. `nil` means it shows
        /// the defaults.
        var result: [AgentQuickAction]?
        var added: [AgentQuickAction] = []
        var removed: [AgentQuickAction] = []
        /// Plan / apply notes for anything skipped or changed.
        var notes: [String] = []

        /// Whether the apply changes the stored list (labels, prompts,
        /// icons or order).
        var changes: Bool
    }

    /// What `entries` does to `agent`'s Action Bar under `mode`. Nil when
    /// the mode leaves the starters alone.
    static func resolve(
        _ entries: [AgentQuickActionEntry], for agent: Agent, mode: ConfigQuickActionsMode
    ) -> Resolution? {
        switch mode {
        case .keepExisting:
            return nil
        case .addOnly:
            return addOnly(entries, existing: agent.ownQuickActions)
        case .exact:
            return exact(entries, existing: agent.ownQuickActions)
        }
    }

    /// Stores `resolution` on `agent`, keeping a hidden bar hidden.
    static func apply(_ resolution: Resolution, to agent: inout Agent) {
        guard resolution.changes else { return }
        let hidden = agent.isActionBarHidden
        agent.chatQuickActions = resolution.result
        if hidden { agent.chatQuickActionsHidden = true }
    }

    /// The plan line, or nil when nothing changes.
    static func summary(_ resolution: Resolution, existing: [AgentQuickAction]?, hidden: Bool) -> String? {
        guard resolution.changes else { return nil }
        var parts: [String] = []
        if !resolution.added.isEmpty {
            parts.append("add \(resolution.added.count) (\(resolution.added.map(\.text).joined(separator: ", ")))")
        }
        if !resolution.removed.isEmpty {
            parts.append(
                "remove \(resolution.removed.count) (\(resolution.removed.map(\.text).joined(separator: ", ")))")
        }
        if resolution.added.isEmpty && resolution.removed.isEmpty {
            parts.append("update icons or order")
        }
        if resolution.result == nil {
            parts.append("shows the default starters")
        } else if let existing {
            let kept = existing.count - resolution.removed.count
            if kept > 0 { parts.append("\(kept) existing kept") }
        } else {
            parts.append("replaces the default starters")
        }
        if hidden { parts.append("the Action Bar stays hidden") }
        return "quick_actions: " + parts.joined(separator: "; ")
    }

    /// The apply result's account of a chat add: what was added, what
    /// stayed, and where starters are removed. The plan card already shows
    /// this as its `summary` line; the model only sees the result.
    static func addedReport(_ resolution: Resolution, existing: [AgentQuickAction]?) -> String? {
        guard resolution.changes, !resolution.added.isEmpty else { return nil }
        let added = "added \(resolution.added.count) (\(resolution.added.map(\.text).joined(separator: ", ")))"
        let total = resolution.result?.count ?? 0
        guard let existing, !existing.isEmpty else {
            return "quick_actions: \(added); they replace the default starters, so the Action Bar now has \(total)."
        }
        return "quick_actions: \(added) and kept the \(existing.count) existing "
            + "(\(existing.map(\.text).joined(separator: ", "))); the Action Bar now has \(total). "
            + "A chat only adds starters; removing or replacing them is done on the agent's General → Action Bar."
    }

    // MARK: - Modes

    private static func addOnly(_ entries: [AgentQuickActionEntry], existing: [AgentQuickAction]?) -> Resolution {
        var notes: [String] = []
        let (incoming, resolveNotes) = resolved(entries, keepsAnyDrawableIcon: false)
        notes.append(contentsOf: resolveNotes)
        let current = existing ?? []

        if entries.isEmpty {
            if !current.isEmpty {
                notes.append(
                    "quick_actions: [] removes nothing from a chat. Starters are removed on the agent's "
                        + "General → Action Bar.")
            }
            return Resolution(result: existing, notes: notes, changes: false)
        }

        var fresh: [AgentQuickAction] = []
        var duplicates: [String] = []
        for action in incoming {
            if current.contains(where: { $0.duplicates(action) }) || fresh.contains(where: { $0.duplicates(action) }) {
                duplicates.append(action.text)
            } else {
                fresh.append(action)
            }
        }
        if !duplicates.isEmpty {
            notes.append("quick_actions: skipped \(duplicates.joined(separator: ", ")) (already on the Action Bar).")
        }

        let room = max(0, maxStarters - current.count)
        if room == 0, !fresh.isEmpty {
            notes.append(
                "quick_actions: the Action Bar is full (\(maxStarters) starters); added nothing. "
                    + "Remove starters on the agent's General → Action Bar first.")
            return Resolution(result: existing, notes: notes, changes: false)
        }
        let allowed = min(maxAddedPerApply, room)
        if fresh.count > allowed {
            let skipped = fresh.dropFirst(allowed).map(\.text)
            let reason =
                allowed < maxAddedPerApply
                ? "the Action Bar holds at most \(maxStarters)"
                : "one apply adds at most \(maxAddedPerApply)"
            notes.append("quick_actions: skipped \(skipped.joined(separator: ", ")) (\(reason)).")
            fresh = Array(fresh.prefix(allowed))
        }
        guard !fresh.isEmpty else {
            return Resolution(result: existing, notes: notes, changes: false)
        }
        return Resolution(result: current + fresh, added: fresh, notes: notes, changes: true)
    }

    private static func exact(_ entries: [AgentQuickActionEntry], existing: [AgentQuickAction]?) -> Resolution {
        let (incoming, notes) = resolved(entries, keepsAnyDrawableIcon: true)
        let iconNamed = entries.compactMap { entry -> Bool? in
            let label = entry.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let prompt = entry.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty, !prompt.isEmpty else { return nil }
            return entry.icon?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
        let current = existing ?? []
        var result: [AgentQuickAction] = []
        for (action, named) in zip(incoming, iconNamed) where !result.contains(where: { $0.duplicates(action) }) {
            // A starter the agent already has keeps its id and source, and
            // its icon when the entry names none.
            if let match = current.first(where: { $0.duplicates(action) }) {
                var kept = match
                if named { kept.icon = action.icon }
                result.append(kept)
            } else {
                result.append(action)
            }
        }
        let added = result.filter { action in !current.contains { $0.id == action.id } }
        let removed = current.filter { action in !result.contains { $0.id == action.id } }
        let changes =
            result.map { [$0.text, $0.prompt, $0.icon] } != current.map { [$0.text, $0.prompt, $0.icon] }
        return Resolution(
            result: result.isEmpty ? nil : result, added: added, removed: removed, notes: notes, changes: changes)
    }

    // MARK: - Entries

    /// Starters ready to store, plus a note for each entry dropped or
    /// changed. From a chat an icon is kept only when it's in
    /// `SymbolCatalog` (every entry draws on macOS 15); otherwise it becomes
    /// `sparkles`. Other callers also keep any icon that draws on this Mac,
    /// so an exported document re-applies unchanged.
    static func resolved(
        _ entries: [AgentQuickActionEntry], keepsAnyDrawableIcon: Bool
    ) -> (actions: [AgentQuickAction], notes: [String]) {
        var actions: [AgentQuickAction] = []
        var notes: [String] = []
        var dropped = 0
        for entry in entries {
            let label = entry.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let prompt = entry.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty, !prompt.isEmpty else {
                dropped += 1
                continue
            }
            let requested = entry.icon?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let icon = resolveIcon(requested, keepsAnyDrawableIcon: keepsAnyDrawableIcon)
            if !requested.isEmpty, requested != icon {
                notes.append("quick_actions `\(label)`: `\(requested)` is not in the symbol catalog; used `\(icon)`.")
            }
            actions.append(AgentQuickAction(icon: icon, text: label, prompt: prompt))
        }
        if dropped > 0 {
            notes.append("quick_actions: skipped \(dropped) without a label and prompt.")
        }
        return (actions, notes)
    }

    static func resolveIcon(_ requested: String, keepsAnyDrawableIcon: Bool) -> String {
        guard !requested.isEmpty else { return fallbackIcon }
        if SymbolCatalog.shared.contains(requested) { return requested }
        if keepsAnyDrawableIcon, NSImage(systemSymbolName: requested, accessibilityDescription: nil) != nil {
            return requested
        }
        return fallbackIcon
    }

    /// Export form of an agent's own starters; nil while it shows the
    /// defaults.
    static func entries(for agent: Agent) -> [AgentQuickActionEntry]? {
        agent.ownQuickActions?.map {
            AgentQuickActionEntry(label: $0.text, prompt: $0.prompt, icon: $0.icon.isEmpty ? nil : $0.icon)
        }
    }
}
