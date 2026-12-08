//
//  ConfigQuickActions.swift
//  osaurus
//
//  `agents[].quick_actions` → `AgentQuickAction`, shared by apply and plan
//  so the approval card lists exactly what apply adds.
//

import AppKit
import Foundation

extension AgentQuickActionEntry {
    /// The most starters one document adds to an agent.
    static let maxPerEntry = 8
    static let fallbackIcon = "sparkles"

    /// Starters ready to store, plus a note for each entry that was
    /// dropped or changed. An icon that does not draw on this Mac becomes
    /// the closest catalog symbol (by its name, then the label), else
    /// `sparkles`.
    static func resolved(_ entries: [AgentQuickActionEntry]) -> (actions: [AgentQuickAction], notes: [String]) {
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
            let icon = resolveIcon(entry.icon, label: label)
            if let requested = entry.icon?.trimmingCharacters(in: .whitespacesAndNewlines), !requested.isEmpty,
                requested != icon
            {
                notes.append("quick_actions `\(label)`: `\(requested)` is not an SF Symbol here; used `\(icon)`.")
            }
            actions.append(AgentQuickAction(icon: icon, text: label, prompt: prompt))
        }
        if dropped > 0 {
            notes.append("quick_actions: skipped \(dropped) without a label and prompt.")
        }
        if actions.count > maxPerEntry {
            notes.append("quick_actions: kept the first \(maxPerEntry) of \(actions.count).")
            actions = Array(actions.prefix(maxPerEntry))
        }
        return (actions, notes)
    }

    private static func resolveIcon(_ raw: String?, label: String) -> String {
        let requested = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !requested.isEmpty, NSImage(systemSymbolName: requested, accessibilityDescription: nil) != nil {
            return requested
        }
        let catalog = SymbolCatalog.shared
        return catalog.nearest(to: requested) ?? catalog.nearest(to: label) ?? fallbackIcon
    }

    /// What `entries` does to `agent`'s Action Bar: the starters it adds
    /// (never fewer kept), the plan line, and notes for anything ignored.
    static func merge(_ entries: [AgentQuickActionEntry], into agent: Agent)
        -> (added: [AgentQuickAction], summary: String?, notes: [String])
    {
        let existing = agent.ownQuickActions
        guard !entries.isEmpty else {
            let note =
                existing == nil
                ? nil
                : "quick_actions: [] removes nothing; existing starters are only removed on the Agents page. "
                    + "Use show_action_bar: false to hide the bar."
            return ([], nil, note.map { [$0] } ?? [])
        }
        let (actions, resolveNotes) = resolved(entries)
        var notes = resolveNotes
        let merged = AgentQuickAction.appending(actions, to: existing)
        let added = Array(merged.dropFirst(existing?.count ?? 0))
        let skipped = actions.count - added.count
        if skipped > 0 {
            notes.append("quick_actions: \(skipped) already on the Action Bar, skipped.")
        }
        guard !added.isEmpty else { return ([], nil, notes) }
        var summary = "quick_actions: add \(added.count) (\(added.map(\.text).joined(separator: ", ")))"
        if let existing {
            summary += "; \(existing.count) existing kept"
        } else if agent.chatQuickActions == nil {
            summary += "; replaces the default starters"
        }
        if agent.isActionBarHidden { summary += "; the Action Bar stays hidden" }
        return (added, summary, notes)
    }
}
