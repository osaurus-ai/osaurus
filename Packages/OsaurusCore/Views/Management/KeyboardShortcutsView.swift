//
//  KeyboardShortcutsView.swift
//  osaurus
//
//  Help ▸ Keyboard Shortcuts and /help: every app command with its keys,
//  read from `AppShortcut`, plus the keys a field or the window handles.
//

import AppKit
import SwiftUI

struct KeyboardShortcutsView: View {
    @ObservedObject private var themeManager = ThemeManager.shared
    private var theme: ThemeProtocol { themeManager.currentTheme }

    @AppStorage(NewChatShortcutSetting.defaultsKey)
    private var cmdNStartsNewChat: Bool = NewChatShortcutSetting.defaultValue
    @State private var query = ""

    private struct Row: Identifiable {
        let id: String
        let title: String
        let keys: String
    }

    private struct Group: Identifiable {
        let id: String
        let title: String
        let rows: [Row]
    }

    private var groups: [Group] {
        var groups: [Group] = []
        let reference = KeyboardShortcutReference.all
        for section in KeyboardShortcutReference.Section.allCases where section != .tabs {
            let rows = reference.filter { $0.section == section }
                .map { Row(id: $0.id, title: $0.title, keys: $0.keys) }
            groups.append(Group(id: section.rawValue, title: section.title, rows: rows))
        }
        for category in AppShortcut.Category.allCases {
            var rows = AppShortcut.allCases
                .filter { $0.category == category }
                .compactMap { command -> Row? in
                    guard let keys = command.displayString(cmdNStartsNewChat: cmdNStartsNewChat) else {
                        return nil
                    }
                    let aliases = command == .selectTabByNumber ? [] : command.aliases.map(\.displayString)
                    let title = switch command {
                    case .newWorkflow: LCached("New Workflow (Library)")
                    case .runWorkflow: LCached("Run Workflow (Run Page)")
                    default: command.title
                    }
                    return Row(id: command.id, title: title, keys: ([keys] + aliases).joined(separator: " / "))
                }
            if category == .tabs {
                rows += reference
                    .filter { $0.section == .tabs }
                    .map { Row(id: $0.id, title: $0.title, keys: $0.keys) }
            }
            groups.append(Group(id: category.id, title: category.title, rows: rows))
        }
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return groups }
        return groups.compactMap { group in
            let rows = group.rows.filter {
                $0.title.localizedCaseInsensitiveContains(needle) || $0.keys.contains(needle)
            }
            return rows.isEmpty ? nil : Group(id: group.id, title: group.title, rows: rows)
        }
    }

    var body: some View {
        let groups = groups
        VStack(spacing: theme.space.s0) {
            SettingsPageHeader(
                title: AppShortcut.keyboardShortcuts.title,
                verbatimTitle: true,
                subtitle: "Menu commands and shortcuts for the active window or field.",
                utilities: {
                    SearchField(text: $query, placeholder: "Search shortcuts", autofocus: true)
                }
            )

            if groups.isEmpty {
                SettingsEmptyState(inline: "keyboard", title: "No matching shortcuts", hint: "")
                    .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    SettingsPageContent {
                        ForEach(groups) { group in
                            SettingsSection(title: group.title, verbatimTitle: true) {
                                ForEach(group.rows) { row in
                                    SettingsValueRow(
                                        title: row.title, value: row.keys, verbatimTitle: true
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
        .frame(minWidth: 560, idealWidth: 600, minHeight: 420, idealHeight: 640)
        .background(theme.surface.canvas)
        .environment(\.theme, themeManager.currentTheme)
    }
}

#if DEBUG && canImport(PreviewsMacros)
    #Preview {
        KeyboardShortcutsView()
    }
#endif
