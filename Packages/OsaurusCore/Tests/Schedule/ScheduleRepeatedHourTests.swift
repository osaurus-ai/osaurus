//
//  ScheduleRepeatedHourTests.swift
//  osaurusTests
//
//  A cron schedule carried over from Classic is walked forward from its
//  last run on the first launch of 1.x. Across the hour a clock change
//  repeats, that walk has to finish and land on real slots.
//

import Foundation
import Testing

@testable import OsaurusCore

struct ScheduleRepeatedHourTests {
    /// The next instant the current zone sets its clocks back, or nil for
    /// zones without one (UTC on CI).
    static let nextFallBack: Date? = {
        let zone = TimeZone.current
        var cursor = Date()
        for _ in 0..<8 {
            guard let transition = zone.nextDaylightSavingTimeTransition(after: cursor) else { return nil }
            if zone.secondsFromGMT(for: transition) < zone.secondsFromGMT(for: transition.addingTimeInterval(-1)) {
                return transition
            }
            cursor = transition
        }
        return nil
    }()

    /// 09:00 local on the day of `date`.
    static func nineAM(on date: Date) -> Date {
        Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: date)!
    }

    @MainActor
    @Test(.enabled(if: nextFallBack != nil, "the current time zone has no clock change"))
    func catchUpFromTheDayBeforeAFallBackReturnsEverySlot() throws {
        let fallBack = try #require(Self.nextFallBack)
        let calendar = Calendar.current
        let dayBefore = try #require(calendar.date(byAdding: .day, value: -1, to: fallBack))
        let dayAfter = try #require(calendar.date(byAdding: .day, value: 1, to: fallBack))
        let timing = ScheduleTiming(
            frequency: .cron(expression: "0 9 * * *"),
            isEnabled: true,
            lastTriggeredAt: Self.nineAM(on: dayBefore),
            lastRunAt: nil
        )

        let slots = ScheduleEventSource.missedSlots(timing, through: Self.nineAM(on: dayAfter))

        #expect(slots == [Self.nineAM(on: fallBack), Self.nineAM(on: dayAfter)])
    }

    @Test(.enabled(if: nextFallBack != nil, "the current time zone has no clock change"))
    func nextRunFromInsideTheRepeatedHourIsLaterThatMorning() throws {
        let fallBack = try #require(Self.nextFallBack)
        let insideSecondOccurrence = fallBack.addingTimeInterval(30 * 60)

        let next = try #require(
            ScheduleFrequency.cron(expression: "0 9 * * *").nextRunDate(after: insideSecondOccurrence))

        #expect(next == Self.nineAM(on: fallBack))
        #expect(next > insideSecondOccurrence)
    }
}
