//
//  ServerSubPage.swift
//  osaurus
//
//  One page pushed from the Server overview: its header, with the page's
//  tabs, over its content. The overview's drill-in rows lead here; the tabs
//  navigate within this page.
//

import SwiftUI

struct ServerSubPage: View {
    @Environment(\.theme) private var theme

    let page: ServerTab
    @Binding var searchText: String
    @Binding var settingsTab: ServerSettingsTab
    @Binding var apiCategory: APIReferenceCategoryTab
    @State private var unsavedTabs: Set<ServerSettingsTab> = []

    var body: some View {
        VStack(spacing: theme.space.s0) {
            SettingsPageHeader(
                title: page.title,
                subtitle: page.subtitle,
                toolbar: {
                    switch page {
                    case .models:
                        SettingsHeaderToolbar(searchText: $searchText, searchPlaceholder: "Search models")
                    case .apiReference:
                        SettingsTabsRow(
                            selection: $apiCategory,
                            counts: APIReferenceCategoryTab.matchCounts(query: searchText),
                            searchText: $searchText,
                            searchPlaceholder: "Search endpoints"
                        )
                    case .overview:
                        EmptyView()
                    case .network, .generation, .performance, .memoryPower, .connectApps:
                        SettingsTabsRow(selection: $settingsTab, tabs: page.settingsTabs, marked: unsavedTabs, showSearch: false)
                    }
                }
            )
            .settingsLandingAnchor(page.landingAnchor)
            switch page {
            case .overview, .network, .generation, .performance, .memoryPower, .connectApps:
                ServerSettingsTabContent(page: page, tab: settingsTab)
            case .models:
                ServerModelsTabContent(searchText: searchText)
            case .apiReference:
                APIReferenceTabContent(searchText: searchText, category: apiCategory.category)
            }
        }
        .onPreferenceChange(ServerUnsavedTabsKey.self) { unsavedTabs = $0 }
    }
}
