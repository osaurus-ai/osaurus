//
//  WidgetChartView.swift
//  osaurus
//
//  A widget's `Chart`: bars, stacked bars, a line, an area, a sparkline or
//  a donut, drawn with Swift Charts in the theme's data series colors. A
//  donut lists each slice by name and share beside it, so no part is told
//  by color alone.
//

import Charts
import SwiftUI

struct WidgetChartView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver

    struct Point: Identifiable, Equatable {
        let id: Int
        let x: String
        let series: String
        let seriesIndex: Int
        let y: Double
    }

    /// The order series take their colors in.
    static let inks: [DataInk] = [.blue, .orange, .green, .purple, .teal, .pink, .indigo, .cyan]

    /// The rows a chart draws, at most `limit`. `/history` is newest first,
    /// so a chart over it takes the newest and draws them oldest first.
    static func rows(_ data: String?, limit: Int, resolver: WidgetResolver) -> [JSONValue] {
        let rows = Array((data.flatMap(resolver.array(atPath:)) ?? []).prefix(limit))
        return data.flatMap(WidgetPointer.root) == "history" ? rows.reversed() : rows
    }

    /// Each row's value for each series; a row whose value is not a number
    /// is left out of that series.
    static func points(rows: [JSONValue], x: String?, series: [(field: String, label: String)], resolver: WidgetResolver) -> [Point] {
        var out: [Point] = []
        for (index, row) in rows.enumerated() {
            let item = resolver.reading(row)
            let label = x.map { item.text(.object(["@path": .string($0)])) } ?? "\(index + 1)"
            for (s, entry) in series.enumerated() {
                guard let y = item.number(.object(["@path": .string(entry.field)])) else { continue }
                out.append(Point(id: out.count, x: label, series: entry.label, seriesIndex: s, y: y))
            }
        }
        return out
    }

    private var series: [(field: String, label: String)] {
        (component["series"]?.arrayValue ?? []).prefix(6).compactMap { entry in
            guard let field = entry.objectValue?["value"]?.stringValue else { return nil }
            return (field, entry.objectValue?["label"]?.stringValue ?? field)
        }
    }

    var body: some View {
        let limit = min(component.int("max_points") ?? WorkflowWidget.maximumPoints, WorkflowWidget.maximumPoints)
        let rows = Self.rows(component.string("data"), limit: limit, resolver: resolver)
        let series = series
        let points = Self.points(rows: rows, x: component.string("x"), series: series, resolver: resolver)
        if !points.isEmpty {
            let first = points.filter { $0.seriesIndex == 0 }.enumerated().map {
                Point(id: $0.offset, x: $0.element.x, series: $0.element.series, seriesIndex: 0, y: $0.element.y)
            }
            switch component.string("kind") {
            case "donut": donut(first)
            case "sparkline": sparkline(first)
            default: chart(points, names: series.map(\.label))
            }
        }
    }

    private func color(_ index: Int) -> Color { theme.dataInk(Self.inks[index % Self.inks.count]) }

    private func chart(_ points: [Point], names: [String]) -> some View {
        let kind = component.string("kind") ?? "bar"
        return Chart(points) { point in
            switch kind {
            case "line":
                LineMark(x: .value("x", point.x), y: .value(point.series, point.y))
                    .foregroundStyle(by: .value("series", point.series))
                    .interpolationMethod(.monotone)
            case "area":
                AreaMark(x: .value("x", point.x), y: .value(point.series, point.y))
                    .foregroundStyle(by: .value("series", point.series))
                    .interpolationMethod(.monotone)
            default:
                BarMark(x: .value("x", point.x), y: .value(point.series, point.y))
                    .foregroundStyle(by: .value("series", point.series))
            }
        }
        .chartForegroundStyleScale(domain: names, range: names.indices.map(color))
        .chartLegend(names.count > 1 ? .visible : .hidden)
        .chartYAxis(.hidden)
        .chartXAxis {
            AxisMarks { value in
                AxisValueLabel {
                    Text(verbatim: value.as(String.self) ?? "")
                        .textStyle(.caption)
                        .foregroundStyle(theme.text.secondary)
                }
            }
        }
        .frame(height: theme.space.s64 + theme.space.s32)
    }

    private func sparkline(_ points: [Point]) -> some View {
        Chart(points) { point in
            LineMark(x: .value("x", point.id), y: .value(point.series, point.y))
                .foregroundStyle(color(0))
                .interpolationMethod(.monotone)
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
        .frame(height: theme.space.s24)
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
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: theme.space.s2) {
                ForEach(points) { point in
                    let share = total > 0 ? max(point.y, 0) / total : 0
                    Text(verbatim: L("\(point.x) \(share.formatted(.percent.precision(.fractionLength(0))))"))
                        .textStyle(.caption)
                        .foregroundStyle(theme.text.secondary)
                        .lineLimit(1)
                }
            }
        }
    }
}
