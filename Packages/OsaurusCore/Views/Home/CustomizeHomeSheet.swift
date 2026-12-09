//
//  CustomizeHomeSheet.swift
//  osaurus
//
//  Home ▸ Customize: which sections Home shows. Each change applies at
//  once; Done only closes the sheet.
//

import SwiftUI

struct CustomizeHomeSheet: View {
    @ObservedObject private var preferences = HomePreferences.shared
    let onClose: () -> Void

    var body: some View {
        SettingsSheet(
            icon: "house",
            title: "Customize Home",
            subtitle: "Choose what shows on Home.",
            width: SettingsSheetWidth.regular,
            primary: .init(label: "Done", handler: onClose),
            secondary: .init(label: "Reset to default") { preferences.reset() },
            onClose: onClose
        ) {
            SettingsSection {
                SettingsRow(title: "Needs you", description: "Always first, so nothing waits on you unseen.") {
                    StatusChip(L("Always on"), tone: .neutral)
                }
                ForEach(HomePreferences.Section.allCases) { section in
                    SettingsToggle(
                        title: Self.title(section), description: Self.description(section), anchorId: section.key,
                        isOn: Binding(
                            get: { preferences.isShown(section) },
                            set: { preferences.setShown(section, $0) }))
                }
            }
        }
    }

    /// Catalog keys, as on the page.
    static func title(_ section: HomePreferences.Section) -> String {
        switch section {
        case .startHere: "Start here"
        case .lessons: "Lessons"
        case .board: "Widgets"
        case .fromTeam: "From the Osaurus team"
        }
    }

    static func description(_ section: HomePreferences.Section) -> String {
        switch section {
        case .startHere: "Set up an agent, a workflow and a space, or take the interview."
        case .lessons: "Short lessons that walk you through Osaurus, with your progress."
        case .board: "Widgets with the latest results of the workflows you pick."
        case .fromTeam: "Release notes and announcements."
        }
    }
}
