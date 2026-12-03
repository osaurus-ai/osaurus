//
//  HomePreferences.swift
//  osaurus
//
//  What Home shows and whether the app opens to it, saved on this Mac.
//  One shared instance, so every window's Home follows a change at once.
//

import Combine
import Foundation

@MainActor
final class HomePreferences: ObservableObject {
    static let shared = HomePreferences()

    /// The sections that can be turned off, in page order. Needs you is
    /// always on.
    enum Section: String, CaseIterable, Identifiable {
        case board, sinceLastHere, fromTeam, learn

        var id: String { rawValue }
        /// Also the section's settings search id.
        var key: String { "home.section.\(rawValue)" }
    }

    enum LaunchSurface: String, CaseIterable {
        /// The first window at launch shows Home.
        case home
        /// It shows what it would have shown before Home existed.
        case restore
    }

    static let launchSurfaceKey = "home.launchSurface"

    @Published private(set) var hidden: Set<Section>
    @Published var launchSurface: LaunchSurface {
        didSet { defaults.set(launchSurface.rawValue, forKey: Self.launchSurfaceKey) }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        hidden = Set(Section.allCases.filter { defaults.object(forKey: $0.key) as? Bool == false })
        launchSurface = defaults.string(forKey: Self.launchSurfaceKey).flatMap(LaunchSurface.init) ?? .home
    }

    func isShown(_ section: Section) -> Bool { !hidden.contains(section) }

    func setShown(_ section: Section, _ shown: Bool) {
        defaults.set(shown, forKey: section.key)
        if shown { hidden.remove(section) } else { hidden.insert(section) }
    }

    /// Every section on, and Home at launch.
    func reset() {
        for section in Section.allCases { defaults.removeObject(forKey: section.key) }
        hidden = []
        launchSurface = .home
    }

    /// Whether the first window opens on Home: only on a cold launch the
    /// person started, never one that showed onboarding (whose end lands on
    /// Home by itself), and only when the setting says so.
    static func opensHomeAtLaunch(setting: LaunchSurface, isColdStart: Bool, onboardingShown: Bool) -> Bool {
        setting == .home && isColdStart && !onboardingShown
    }
}
