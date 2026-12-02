//
//  HomeLastVisitStore.swift
//  osaurus
//
//  When Home was last on screen. Written when the person leaves Home (to
//  another page, by closing the window, or by quitting), never when they
//  arrive, so "Since you were last here" does not empty while they read it.
//

import Foundation

enum HomeLastVisitStore {
    static let key = "home.lastVisitedAt"
    /// The feed never covers less than this.
    static let minimumWindow: TimeInterval = 24 * 60 * 60

    static func lastVisit(defaults: UserDefaults = .standard) -> Date? {
        defaults.object(forKey: key) as? Date
    }

    static func record(_ date: Date = Date(), defaults: UserDefaults = .standard) {
        defaults.set(date, forKey: key)
    }

    /// Where the feed starts: the last visit, or a day back when that is
    /// more recent (or there was none).
    static func windowStart(lastVisit: Date?, now: Date) -> Date {
        let dayBack = now.addingTimeInterval(-minimumWindow)
        guard let lastVisit else { return dayBack }
        return min(lastVisit, dayBack)
    }

    static func windowStart(now: Date = Date(), defaults: UserDefaults = .standard) -> Date {
        windowStart(lastVisit: lastVisit(defaults: defaults), now: now)
    }
}
