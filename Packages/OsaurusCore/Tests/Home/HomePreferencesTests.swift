//
//  HomePreferencesTests.swift
//  osaurusTests
//
//  Customize Home: every section on by default, choices that survive a
//  relaunch, Reset to default, and when the first window opens on Home.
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
    func everySectionIsOn_byDefault() {
        let preferences = HomePreferences(defaults: defaults())
        for section in HomePreferences.Section.allCases { #expect(preferences.isShown(section)) }
    }

    @Test
    func choices_surviveARelaunch() {
        let store = defaults()
        let preferences = HomePreferences(defaults: store)
        preferences.setShown(.lessons, false)
        preferences.setShown(.board, false)

        let relaunched = HomePreferences(defaults: store)
        #expect(!relaunched.isShown(.lessons))
        #expect(!relaunched.isShown(.board))
        #expect(relaunched.isShown(.fromTeam))
        #expect(store.object(forKey: "home.section.lessons") as? Bool == false)
    }

    @Test
    func resetToDefault_turnsEverySectionOn() {
        let store = defaults()
        let preferences = HomePreferences(defaults: store)
        for section in HomePreferences.Section.allCases { preferences.setShown(section, false) }

        preferences.reset()

        for section in HomePreferences.Section.allCases { #expect(preferences.isShown(section)) }
        let relaunched = HomePreferences(defaults: store)
        #expect(relaunched.hidden.isEmpty)
    }

    @Test
    func theRetiredLaunchChoice_isClearedAndNeverRead() {
        let store = defaults()
        store.set("restore", forKey: "home.launchSurface")

        _ = HomePreferences(defaults: store)

        #expect(store.object(forKey: "home.launchSurface") == nil)
        #expect(HomePreferences.opensHomeAtLaunch(isColdStart: true, onboardingShown: false))
    }

    @Test
    func theFirstWindowOpensOnHome_onlyOnAColdStart_withoutOnboarding() {
        #expect(HomePreferences.opensHomeAtLaunch(isColdStart: true, onboardingShown: false))
        #expect(!HomePreferences.opensHomeAtLaunch(isColdStart: false, onboardingShown: false))
        #expect(!HomePreferences.opensHomeAtLaunch(isColdStart: true, onboardingShown: true))
    }

    @Test
    func eachSwitch_isItsSettingsSearchRow() {
        let ids = Set(SettingsSearchIndex.entries.map(\.id))
        for section in HomePreferences.Section.allCases { #expect(ids.contains(section.key)) }
        #expect(ids.isSuperset(of: ["home.overview", "home.customize"]))
        #expect(!ids.contains("home.launch"))
    }

    @Test
    func theHomeTab_routesToTheMainWindow() {
        #expect(ManagementTab.resolved(from: "home") == .home)
        #expect(ManagementTab.mainWindowCases.contains(.home))
        #expect(!ManagementTab.visibleCases.contains(.home))
        #expect(FeatureTelemetry.settingsTabToken(.home) == "home")
    }
}
