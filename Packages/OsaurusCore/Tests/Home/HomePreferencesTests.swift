//
//  HomePreferencesTests.swift
//  osaurusTests
//
//  Customize Home: every section on and Home at launch by default, choices
//  that survive a relaunch, Reset to default, and when the first window
//  opens on Home.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct HomePreferencesTests {
    private func defaults() -> UserDefaults {
        UserDefaults(suiteName: "home-preferences-\(UUID().uuidString)")!
    }

    @Test
    func everySectionIsOn_andHomeOpensAtLaunch_byDefault() {
        let preferences = HomePreferences(defaults: defaults())
        for section in HomePreferences.Section.allCases { #expect(preferences.isShown(section)) }
        #expect(preferences.launchSurface == .home)
    }

    @Test
    func choices_surviveARelaunch() {
        let store = defaults()
        let preferences = HomePreferences(defaults: store)
        preferences.setShown(.learn, false)
        preferences.setShown(.sinceLastHere, false)
        preferences.launchSurface = .restore

        let relaunched = HomePreferences(defaults: store)
        #expect(!relaunched.isShown(.learn))
        #expect(!relaunched.isShown(.sinceLastHere))
        #expect(relaunched.isShown(.fromTeam))
        #expect(relaunched.launchSurface == .restore)
        #expect(store.object(forKey: "home.section.learn") as? Bool == false)
        #expect(store.string(forKey: "home.launchSurface") == "restore")
    }

    @Test
    func resetToDefault_turnsEverySectionOn_andPicksShowHome() {
        let store = defaults()
        let preferences = HomePreferences(defaults: store)
        for section in HomePreferences.Section.allCases { preferences.setShown(section, false) }
        preferences.launchSurface = .restore

        preferences.reset()

        for section in HomePreferences.Section.allCases { #expect(preferences.isShown(section)) }
        #expect(preferences.launchSurface == .home)
        let relaunched = HomePreferences(defaults: store)
        #expect(relaunched.hidden.isEmpty)
        #expect(relaunched.launchSurface == .home)
    }

    @Test
    func theFirstWindowOpensOnHome_onlyOnAColdStart_withoutOnboarding_whenSetToHome() {
        #expect(HomePreferences.opensHomeAtLaunch(setting: .home, isColdStart: true, onboardingShown: false))
        #expect(!HomePreferences.opensHomeAtLaunch(setting: .restore, isColdStart: true, onboardingShown: false))
        #expect(!HomePreferences.opensHomeAtLaunch(setting: .home, isColdStart: false, onboardingShown: false))
        #expect(!HomePreferences.opensHomeAtLaunch(setting: .home, isColdStart: true, onboardingShown: true))
    }

    @Test
    func eachSwitch_isItsSettingsSearchRow() {
        let ids = Set(SettingsSearchIndex.entries.map(\.id))
        for section in HomePreferences.Section.allCases { #expect(ids.contains(section.key)) }
        #expect(ids.isSuperset(of: ["home.overview", "home.customize", "home.launch"]))
    }

    @Test
    func theHomeTab_routesToTheMainWindow() {
        #expect(ManagementTab.resolved(from: "home") == .home)
        #expect(ManagementTab.mainWindowCases.contains(.home))
        #expect(!ManagementTab.visibleCases.contains(.home))
        #expect(FeatureTelemetry.settingsTabToken(.home) == "home")
    }
}
