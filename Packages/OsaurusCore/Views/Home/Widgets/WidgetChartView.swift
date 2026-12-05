//
//  WidgetChartView.swift
//  osaurus
//
//  A widget's `Chart`: bars, stacked bars, a line, an area, a sparkline or
//  a donut, drawn with Swift Charts in the theme's data series colors.
//  Lines and areas fit their y axis to the values so a small move shows;
//  bars start at zero. Dates along the bottom become a time axis with a
//  few labels; other labels are thinned to about four. A donut lists each
//  slice by name and share beside it, so no part is told by color alone,
//  and every chart says what it shows to a screen reader.
//

import Charts
import SwiftUI

/// The size a widget is drawn at, for components that show more at full.
private struct WidgetSizeKey: EnvironmentKey {
    static let defaultValue: WorkflowWidget.Size = .half
}

extension EnvironmentValues {
    var widgetSize: WorkflowWidget.Size {
        get { self[WidgetSizeKey.self] }
        set { self[WidgetSizeKey.self] = newValue }
    }
}

/// The axis decisions, kept apart from drawing so they can be tested.
enum WidgetChartAxis {
    /// The labels as dates, when every one is an ISO 8601 date or
    /// date-time; else nil.
    static func dates(_ labels: [String]) -> [Date]? {
        guard !labels.isEmpty else { return nil }
        var out: [Date] = []
        for label in labels {
            guard label.contains("-"), let date = WidgetResolver.date(.string(label)) else { return nil }
            out.append(date)
        }
        return out
    }

    /// The y range to draw: from zero for bars, else the values' own
    /// range with a little room above and below.
    static func yDomain(_ values: [Double], zeroBased: Bool) -> ClosedRange<Double>? {
        guard let low = values.min(), let high = values.max() else { return nil }
        if zeroBased { return min(0, low)...max(0, high) }
        let span = high - low
        let pad = span > 0 ? span * 0.1 : max(abs(high) * 0.05, 1)
        return (low - pad)...(high + pad)
    }

    /// About `target` labels spread evenly, always with the first and last.
    static func thinned(_ labels: [String], target: Int = 4) -> [String] {
        guard labels.count > target, target >= 2 else { return labels }
        let step = Double(labels.count - 1) / Double(target - 1)
        var picked: [String] = []
        for i in 0..<target {
            let label = labels[Int((Double(i) * step).rounded())]
            if !picked.contains(label) { picked.append(label) }
        }
        return picked
    }
}

struct WidgetChartView: View {
    @Environment(\.theme) private var theme
    @Environment(\.widgetSize) private var size
    let component: WidgetComponent
    let resolver: WidgetResolver

    struct Point: Identifiable, Equatable {
        let id: Int
        let x: String
        let date: Date?
        let series: String
        let seriesIndex: Int
        let y: Double
    }

    /// The order series take their colors in.
    static let inks: [DataInk] = [.blue, .orange, .green, .purple, .teal, .pink, .indigo, .cyan]

    /// The rows a chart draws, at most `limit`: the array at `data`, or the
    /// latest earlier runs, oldest first.
    static func rows(_ component: WidgetComponent, limit: Int, resolver: WidgetResolver) -> [JSONValue] {
        if component.string("over") == "runs" { return Array(resolver.runs.suffix(limit)) }
        return Array((component.string("data").flatMap(resolver.array(atPath:)) ?? []).prefix(limit))
    }

    /// Each row's value for each series; a row whose value is not a number
    /// is left out of that series. Over runs, x defaults to when each ran.
    static func points(
        rows: [JSONValue], x: String?, series: [(field: String, label: String)], resolver: WidgetResolver
    ) -> [Point] {
        var labels: [String] = []
        for (index, row) in rows.enumerated() {
            labels.append(x.map { resolver.reading(row).text(.object(["@path": .string($0)])) } ?? "\(index + 1)")
        }
        let dates = WidgetChartAxis.dates(labels)
        var out: [Point] = []
        for (index, row) in rows.enumerated() {
            let item = resolver.reading(row)
            for (s, entry) in series.enumerated() {
                guard let y = item.number(.object(["@path": .string(entry.field)])) else { continue }
                out.append(
                    Point(id: out.count, x: labels[index], date: dates?[index], series: entry.label, seriesIndex: s, y: y))
            }
        }
        return out
    }

    private var series: [(field: String, label: String)] {
        (component["series"]?.arrayValue ?? []).prefix(6).compactMap { entry in
            guard let field = entry.objectValue?["value"]?.stringValue else { return nil }
            let fallback = field.split(separator: "/").last.map(String.init) ?? field
            return (field, entry.objectValue?["label"]?.stringValue ?? WidgetRunField.heading(fallback))
        }
    }

    private var kind: String { component.string("kind") ?? "bar" }

    var body: some View {
        let limit = min(component.int("limit") ?? WorkflowWidget.maximumPoints, WorkflowWidget.maximumPoints)
        let rows = Self.rows(component, limit: limit, resolver: resolver)
        let series = series
        let x = component.string("x") ?? (component.string("over") == "runs" ? "ran_at" : nil)
        let points = Self.points(rows: rows, x: x, series: series, resolver: resolver)
        if !points.isEmpty {
            let first = points.filter { $0.seriesIndex == 0 }.enumerated().map {
                Point(id: $0.offset, x: $0.element.x, date: $0.element.date, series: $0.element.series, seriesIndex: 0, y: $0.element.y)
            }
            Group {
                switch kind {
                case "donut": donut(first)
                case "sparkline": sparkline(first)
                default: chart(points, names: series.map(\.label))
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: summary(points, names: series.map(\.label))))
        }
    }

    private func color(_ index: Int) -> Color { theme.dataInk(Self.inks[index % Self.inks.count]) }

    private var zeroBased: Bool { ["bar", "stacked_bar"].contains(kind) }

    @ViewBuilder
    private func chart(_ points: [Point], names: [String]) -> some View {
        let domain = WidgetChartAxis.yDomain(points.map(\.y), zeroBased: zeroBased) ?? 0...1
        let byDate = points.allSatisfy { $0.date != nil } && kind != "bar" && kind != "stacked_bar"
        let categories = Array(NSOrderedSet(array: points.map(\.x))) as? [String] ?? []
        VStack(alignment: .leading, spacing: theme.space.s4) {
            Chart(points) { point in
                switch kind {
                case "line":
                    if byDate, let date = point.date {
                        LineMark(x: .value("x", date), y: .value(point.series, point.y))
                            .foregroundStyle(by: .value("series", point.series))
                            .interpolationMethod(.monotone)
                    } else {
                        LineMark(x: .value("x", point.x), y: .value(point.series, point.y))
                            .foregroundStyle(by: .value("series", point.series))
                            .interpolationMethod(.monotone)
                    }
                case "area":
                    if byDate, let date = point.date {
                        AreaMark(x: .value("x", date), yStart: .value("low", domain.lowerBound), yEnd: .value(point.series, point.y))
                            .foregroundStyle(by: .value("series", point.series))
                            .interpolationMethod(.monotone)
                    } else {
                        AreaMark(x: .value("x", point.x), yStart: .value("low", domain.lowerBound), yEnd: .value(point.series, point.y))
                            .foregroundStyle(by: .value("series", point.series))
                            .interpolationMethod(.monotone)
                    }
                case "stacked_bar":
                    BarMark(x: .value("x", point.x), y: .value(point.series, point.y))
                        .foregroundStyle(by: .value("series", point.series))
                default:
                    BarMark(x: .value("x", point.x), y: .value(point.series, point.y))
                        .foregroundStyle(by: .value("series", point.series))
                        .position(by: .value("series", point.series))
                }
            }
            .chartForegroundStyleScale(domain: names, range: names.indices.map(color))
            .chartLegend(names.count > 1 ? .visible : .hidden)
            .chartYScale(domain: domain)
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                    AxisGridLine().foregroundStyle(theme.border.subtle)
                    AxisValueLabel {
                        Text(verbatim: value.as(Double.self).map { resolver.formatNumber($0, style: "compact", digits: nil) } ?? "")
                            .textStyle(.caption, monospacedDigit: true)
                            .foregroundStyle(theme.text.secondary)
                    }
                }
            }
            .chartXAxis {
                if byDate {
                    AxisMarks(values: .automatic(desiredCount: 4)) { value in
                        AxisValueLabel {
                            Text(verbatim: value.as(Date.self).map { resolver.formatDate($0, style: "date") } ?? "")
                                .textStyle(.caption)
                                .foregroundStyle(theme.text.secondary)
                        }
                    }
                } else {
                    AxisMarks(values: WidgetChartAxis.thinned(categories)) { value in
                        AxisValueLabel {
                            Text(verbatim: value.as(String.self) ?? "")
                                .textStyle(.caption)
                                .foregroundStyle(theme.text.secondary)
                        }
                    }
                }
            }
            .frame(height: theme.space.s64 + theme.space.s32)
            if size == .full, let low = points.map(\.y).min(), let high = points.map(\.y).max(), low != high {
                Text(verbatim: L("Low \(resolver.display(.number(low))) · High \(resolver.display(.number(high)))"))
                    .textStyle(.caption, monospacedDigit: true)
                    .foregroundStyle(theme.text.secondary)
            }
        }
    }

    private func sparkline(_ points: [Point]) -> some View {
        let domain = WidgetChartAxis.yDomain(points.map(\.y), zeroBased: false) ?? 0...1
        return Chart(points) { point in
            LineMark(x: .value("x", point.id), y: .value(point.series, point.y))
                .foregroundStyle(color(0))
                .interpolationMethod(.monotone)
        }
        .chartYScale(domain: domain)
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
        .frame(height: theme.space.s32)
    }

    private func donut(_ points: [Point]) -> some View {
        let total = points.reduce(0) { $0 + max($1.y, 0) }
        return HStack(alignment: .center, spacing: theme.space.s16) {
            Chart(points) { point in
                SectorMark(angle: .value(point.x, max(point.y, 0)), innerRadius: .ratio(0.62), angularInset: 1)
                    .foregroundStyle(color(point.id))
            }
            .chartLegend(.hidden)
            .frame(width: theme.space.s64, height: theme.space.s64)
            VStack(alignment: .leading, spacing: theme.space.s2) {
                ForEach(points) { point in
                    let share = total > 0 ? max(point.y, 0) / total : 0
                    HStack(spacing: theme.space.s6) {
                        Circle().fill(color(point.id)).frame(width: theme.space.s6, height: theme.space.s6)
                        Text(verbatim: L("\(point.x) \(share.formatted(.percent.precision(.fractionLength(0))))"))
                            .textStyle(.caption)
                            .foregroundStyle(theme.text.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    /// What a screen reader says: the kind, how many points, the first
    /// and last labels, and each series' low and high.
    private func summary(_ points: [Point], names: [String]) -> String {
        let kindName: String
        switch kind {
        case "line", "sparkline": kindName = L("Line chart")
        case "area": kindName = L("Area chart")
        case "donut": kindName = L("Donut chart")
        default: kindName = L("Bar chart")
        }
        var parts = [kindName]
        func label(_ point: Point?) -> String {
            guard let point else { return "" }
            return point.date.map { resolver.formatDate($0, style: "date") } ?? point.x
        }
        let first = label(points.first), last = label(points.last)
        let count = Set(points.map(\.x)).count
        parts.append(first == last ? L("\(count) points") : L("\(count) points, \(first) to \(last)"))
        for (index, name) in names.enumerated() {
            let values = points.filter { $0.seriesIndex == index }.map(\.y)
            guard let low = values.min(), let high = values.max() else { continue }
            parts.append(L("\(name) from \(resolver.display(.number(low))) to \(resolver.display(.number(high)))"))
        }
        return parts.joined(separator: ", ")
    }
}
