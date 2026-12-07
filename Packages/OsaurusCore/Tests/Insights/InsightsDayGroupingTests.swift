//
//  InsightsDayGroupingTests.swift
//  osaurusTests
//

import Foundation
import Testing

@testable import OsaurusCore

/// Day bucketing runs for every row on each Insights list render on the main
/// thread. APPLE-MACOS-4F4: a `DateFormatter` built per row hung the app, so
/// `dayKey` is now derived from calendar components. These pin its format.
@MainActor
struct InsightsDayGroupingTests {
    private func row() -> RequestLog {
        RequestLog(
            source: .chatUI,
            turnId: UUID(),
            requestId: UUID().uuidString,
            method: "POST",
            path: "/chat/completions",
            statusCode: 200,
            durationMs: 1
        )
    }

    @Test func dayKeyIsZeroPaddedLocalDate() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let date = try #require(cal.date(from: DateComponents(year: 2026, month: 3, day: 5, hour: 23)))
        #expect(RequestLog.dayKey(for: date, calendar: cal) == "2026-03-05")
    }

    @Test func dayKeyMatchesFormatterOutput() {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        let now = Date()
        #expect(RequestLog.dayKey(for: now) == f.string(from: now))
    }

    @Test func groupByDayBucketsRowsInOrder() {
        let rows = (0..<5).map { _ in row() }
        let groups = InsightsView.groupByDay(rows)
        #expect(groups.count == 1)
        #expect(groups.first?.rows.map(\.id) == rows.map(\.id))
        #expect(groups.first?.key == rows[0].dayKey)
    }

    @Test func dayLabelResolvesTodayAndYesterday() throws {
        let today = Date()
        let yesterday = try #require(Calendar.current.date(byAdding: .day, value: -1, to: today))
        #expect(InsightsView.dayLabel(RequestLog.dayKey(for: today)) == L("Today"))
        #expect(InsightsView.dayLabel(RequestLog.dayKey(for: yesterday)) == L("Yesterday"))
        #expect(InsightsView.dayLabel("not-a-date") == "not-a-date")
    }
}
