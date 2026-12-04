//
//  WorkflowValueView.swift
//  osaurus
//
//  Structured workflow data as a person reads it, wherever a run's output
//  or a step's value is shown: a dated series of numbers as a line with
//  where it started and ended, a list of records as a short table, a list
//  of words as bullets, an object as labelled fields. Raw JSON is behind
//  Show Raw Data, at a capped height. Values are shown as written, never
//  localized.
//

import Charts
import SwiftUI

/// What a value is drawn as, decided apart from drawing so it can be tested.
indirect enum WorkflowValueShape: Equatable {
    struct Point: Equatable {
        let label: String
        let date: Date?
        let value: Double
    }

    struct Field: Equatable {
        let label: String
        let shape: WorkflowValueShape
    }

    case text(String)
    case bullets([String], more: Int)
    case table(headers: [String], rows: [[String]], more: Int)
    /// `name` is the number's field, `points` oldest first as given.
    case series(name: String, points: [Point])
    case fields([Field])
    case empty

    static let rowLimit = 5
    static let columnLimit = 4
    static let fieldLimit = 8
    /// A series needs a few points to read as a trend.
    static let seriesMinimum = 3
    static let cellLength = 60

    static func make(_ value: JSONValue, depth: Int = 0) -> WorkflowValueShape {
        switch value {
        case .null: return .empty
        case .string(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? .empty : .text(trimmed)
        case .number, .bool: return .text(scalar(value))
        case .array(let items): return array(items, depth: depth)
        case .object(let fields): return object(fields, depth: depth)
        }
    }

    /// A one-line stand-in for a value too deep to lay out.
    static func summary(_ value: JSONValue) -> String {
        switch value {
        case .array(let items): return items.count == 1 ? L("1 item") : L("\(items.count) items")
        case .object(let fields): return fields.count == 1 ? L("1 field") : L("\(fields.count) fields")
        default: return scalar(value)
        }
    }

    private static func array(_ items: [JSONValue], depth: Int) -> WorkflowValueShape {
        guard !items.isEmpty else { return .empty }
        if depth >= 2 { return .text(summary(.array(items))) }
        if items.allSatisfy(isScalar) {
            let shown = items.prefix(rowLimit).map(scalar)
            return .bullets(Array(shown), more: items.count - shown.count)
        }
        let records = items.compactMap(\.objectValue)
        if records.count == items.count, records.allSatisfy({ $0.values.allSatisfy(isScalar) }) {
            if let series = series(records) { return series }
            return table(records)
        }
        let shown = items.prefix(rowLimit).map { WidgetDefaultShape.title($0) ?? summary($0) }
        return .bullets(Array(shown), more: items.count - shown.count)
    }

    private static func object(_ fields: [String: JSONValue], depth: Int) -> WorkflowValueShape {
        if depth >= 2 { return .text(summary(.object(fields))) }
        let keys = ordered(Array(fields.keys))
        let shown = keys.prefix(fieldLimit).compactMap { key -> Field? in
            guard let value = fields[key] else { return nil }
            let shape = make(value, depth: depth + 1)
            return shape == .empty ? nil : Field(label: WorkflowOutputLayout.humanize(key), shape: shape)
        }
        // Single values read as a header above the lists and tables.
        let simple = shown.filter { if case .text = $0.shape { true } else { false } }
        let rest = shown.filter { if case .text = $0.shape { false } else { true } }
        return shown.isEmpty ? .empty : .fields(simple + rest)
    }

    /// Records with exactly one date field and a number field: the first
    /// number field by name, else the first by order.
    private static func series(_ records: [[String: JSONValue]]) -> WorkflowValueShape? {
        guard records.count >= seriesMinimum else { return nil }
        let common = records.dropFirst().reduce(Set(records[0].keys)) { $0.intersection($1.keys) }
        let dateKeys = common.filter { key in
            records.allSatisfy { record in
                guard case .string(let text)? = record[key], text.contains("-") else { return false }
                return WidgetResolver.date(.string(text)) != nil
            }
        }
        let numberKeys = common.filter { key in records.allSatisfy { $0[key]?.numberValue != nil } }
        guard dateKeys.count == 1, let dateKey = dateKeys.first, !numberKeys.isEmpty else { return nil }
        let preferred = ["close", "value", "price", "amount", "total", "count"]
        let numberKey = preferred.first(where: numberKeys.contains) ?? numberKeys.sorted().first!
        let points = records.map { record in
            let label = record[dateKey]?.stringValue ?? ""
            return Point(label: label, date: WidgetResolver.date(.string(label)), value: record[numberKey]?.numberValue ?? 0)
        }
        return .series(name: WorkflowOutputLayout.humanize(numberKey), points: points)
    }

    private static func table(_ records: [[String: JSONValue]]) -> WorkflowValueShape {
        var keys: [String] = []
        for record in records {
            for key in ordered(Array(record.keys)) where !keys.contains(key) { keys.append(key) }
        }
        let columns = Array(keys.prefix(columnLimit))
        let rows = records.prefix(rowLimit).map { record in
            columns.map { key in record[key].map { cell(scalar($0)) } ?? "" }
        }
        return .table(headers: columns.map(WorkflowOutputLayout.humanize), rows: Array(rows), more: records.count - rows.count)
    }

    /// Name-like keys first, in `WidgetDefaultShape.titleFields` order, then
    /// the rest alphabetically.
    static func ordered(_ keys: [String]) -> [String] {
        let titles = WidgetDefaultShape.titleFields.filter(keys.contains)
        return titles + keys.filter { !titles.contains($0) }.sorted()
    }

    static func scalar(_ value: JSONValue) -> String {
        switch value {
        case .string(let text):
            if text.count >= 20, text.contains("T"), let date = WidgetResolver.date(value) {
                return date.formatted(date: .abbreviated, time: .shortened)
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        case .number(let n): return n.formatted(.number)
        case .bool(let b): return b ? L("Yes") : L("No")
        case .null: return "—"
        default: return summary(value)
        }
    }

    private static func cell(_ text: String) -> String {
        let line = text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text
        return line.count > cellLength ? String(line.prefix(cellLength - 1)) + "…" : line
    }

    private static func isScalar(_ value: JSONValue) -> Bool {
        switch value {
        case .array, .object: return false
        default: return true
        }
    }
}

/// A value drawn by its `WorkflowValueShape`, with Show Raw Data for
/// anything structured.
struct WorkflowValueView: View {
    let value: JSONValue
    /// The raw JSON's height before it scrolls; a long string's too.
    var maxHeight: CGFloat = 280

    @State private var showsRaw = false
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            if showsRaw {
                WorkflowJSONText(text: value.prettyJSONString, maxHeight: maxHeight)
            } else if case .string(let text) = value {
                ScrollView {
                    WorkflowValueText(text: text.trimmingCharacters(in: .whitespacesAndNewlines))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: maxHeight)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                WorkflowValueShapeView(shape: WorkflowValueShape.make(value))
            }
            if isStructured {
                Button(showsRaw ? L("Show as Text") : L("Show Raw Data")) { showsRaw.toggle() }
                    .buttonStyle(.link)
                    .textStyle(.footnote)
            }
        }
    }

    private var isStructured: Bool {
        switch value {
        case .array, .object: return true
        default: return false
        }
    }
}

struct WorkflowValueShapeView: View {
    let shape: WorkflowValueShape
    @Environment(\.theme) private var theme

    var body: some View {
        switch shape {
        case .empty:
            Text(verbatim: L("None"))
                .textStyle(.caption)
                .foregroundStyle(theme.text.tertiary)
        case .text(let text):
            WorkflowValueText(text: text, lineLimit: 6)
        case .bullets(let items, let more):
            VStack(alignment: .leading, spacing: theme.space.s4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: theme.space.s6) {
                        Text(verbatim: "•").foregroundStyle(theme.text.tertiary)
                        WorkflowValueText(text: item, lineLimit: 2)
                    }
                }
                moreLine(more)
            }
        case .table(let headers, let rows, let more):
            WorkflowValueTable(headers: headers, rows: rows, more: more)
        case .series(let name, let points):
            WorkflowValueSeries(name: name, points: points)
        case .fields(let fields):
            VStack(alignment: .leading, spacing: theme.space.s10) {
                ForEach(Array(fields.enumerated()), id: \.offset) { _, field in
                    fieldView(field)
                }
            }
        }
    }

    @ViewBuilder
    private func fieldView(_ field: WorkflowValueShape.Field) -> some View {
        if case .text(let text) = field.shape, text.count <= 40, !text.contains("\n") {
            HStack(alignment: .firstTextBaseline, spacing: theme.space.s8) {
                Text(verbatim: field.label)
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                Spacer(minLength: theme.space.s8)
                Text(verbatim: text)
                    .textStyle(.caption, monospacedDigit: true, weight: 500)
                    .foregroundStyle(theme.text.primary)
                    .lineLimit(1)
                    .textSelection(.enabled)
            }
            .accessibilityElement(children: .combine)
        } else {
            VStack(alignment: .leading, spacing: theme.space.s4) {
                Text(verbatim: field.label)
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                WorkflowValueShapeView(shape: field.shape)
            }
        }
    }

    @ViewBuilder
    private func moreLine(_ more: Int) -> some View {
        if more > 0 {
            Text(verbatim: L("and \(more) more"))
                .textStyle(.caption)
                .foregroundStyle(theme.text.tertiary)
        }
    }
}

private struct WorkflowValueText: View {
    let text: String
    var lineLimit: Int?
    @Environment(\.theme) private var theme

    var body: some View {
        Text(verbatim: text)
            .textStyle(.caption)
            .foregroundStyle(theme.text.primary)
            .lineLimit(lineLimit)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Records as rows, the first column taking the room the rest leave.
private struct WorkflowValueTable: View {
    let headers: [String]
    let rows: [[String]]
    let more: Int
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s4) {
            // Rows align on their centres: an empty cell has no baseline.
            Grid(alignment: .leading, horizontalSpacing: theme.space.s12, verticalSpacing: theme.space.s6) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { index, header in
                        Text(verbatim: header)
                            .textStyle(.micro, weight: 600)
                            .foregroundStyle(theme.text.tertiary)
                            .lineLimit(1)
                            .frame(maxWidth: index == 0 ? .infinity : nil, alignment: .leading)
                    }
                }
                Divider().gridCellUnsizedAxes(.horizontal)
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { index, cell in
                            Text(verbatim: cell.isEmpty ? "—" : cell)
                                .textStyle(.caption, monospacedDigit: true)
                                .foregroundStyle(
                                    cell.isEmpty ? theme.text.tertiary : index == 0 ? theme.text.primary : theme.text.secondary)
                                .lineLimit(1)
                                .textSelection(.enabled)
                                .frame(maxWidth: index == 0 ? .infinity : nil, alignment: .leading)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            if more > 0 {
                Text(verbatim: L("and \(more) more"))
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.tertiary)
            }
        }
    }
}

/// A dated series: the latest value, how far it moved since the first,
/// and the line between them.
private struct WorkflowValueSeries: View {
    let name: String
    let points: [WorkflowValueShape.Point]
    @Environment(\.theme) private var theme

    private struct Plotted: Identifiable {
        let id: Int
        let date: Date
        let value: Double
    }

    var body: some View {
        let first = points.first?.value ?? 0
        let last = points.last?.value ?? 0
        let change = last - first
        let percent = first != 0 ? change / abs(first) : nil
        VStack(alignment: .leading, spacing: theme.space.s8) {
            HStack(alignment: .firstTextBaseline, spacing: theme.space.s8) {
                Text(verbatim: last.formatted(.number.precision(.fractionLength(0...2))))
                    .textStyle(.title, monospacedDigit: true, weight: 600)
                    .foregroundStyle(theme.text.primary)
                StatusChip(
                    chipText(change, percent: percent),
                    tone: change > 0 ? .success : change < 0 ? .error : .neutral,
                    icon: change > 0 ? "arrow.up.right" : change < 0 ? "arrow.down.right" : "arrow.right")
                Spacer(minLength: theme.space.s8)
                Text(verbatim: name)
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.tertiary)
            }
            chart
            if let start = points.first, let end = points.last {
                Text(verbatim: L("\(points.count) points, \(label(start)) to \(label(end))"))
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.tertiary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: accessibilitySummary(change: change, percent: percent)))
    }

    @ViewBuilder
    private var chart: some View {
        let plotted = points.enumerated().compactMap { index, point in
            point.date.map { Plotted(id: index, date: $0, value: point.value) }
        }
        let domain = WidgetChartAxis.yDomain(plotted.map(\.value), zeroBased: false) ?? 0...1
        Chart(plotted) { point in
            AreaMark(x: .value("date", point.date), yStart: .value("low", domain.lowerBound), yEnd: .value(name, point.value))
                .foregroundStyle(theme.dataInk(.blue).opacity(0.12))
                .interpolationMethod(.monotone)
            LineMark(x: .value("date", point.date), y: .value(name, point.value))
                .foregroundStyle(theme.dataInk(.blue))
                .interpolationMethod(.monotone)
        }
        .chartYScale(domain: domain)
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine().foregroundStyle(theme.border.subtle)
                AxisValueLabel {
                    Text(verbatim: value.as(Double.self).map { $0.formatted(.number.notation(.compactName)) } ?? "")
                        .textStyle(.micro, monospacedDigit: true)
                        .foregroundStyle(theme.text.tertiary)
                }
            }
        }
        .frame(height: theme.space.s64 + theme.space.s16)
    }

    /// A date-only value is a calendar day, not midnight in UTC, so it is
    /// shown in UTC; the year only when it is not this one.
    private func label(_ point: WorkflowValueShape.Point) -> String {
        guard let date = point.date else { return point.label }
        var style = Date.FormatStyle.dateTime.month(.abbreviated).day()
        if !point.label.contains("T"), let utc = TimeZone(identifier: "UTC") { style.timeZone = utc }
        var calendar = Calendar.current
        calendar.timeZone = style.timeZone
        if calendar.component(.year, from: date) != calendar.component(.year, from: Date()) { style = style.year() }
        return date.formatted(style)
    }

    private func changeText(_ change: Double, percent: Double?) -> String {
        let amount = change.formatted(.number.precision(.fractionLength(0...2)).sign(strategy: .always()))
        guard let percent else { return amount }
        return "\(amount) (\(percent.formatted(.percent.precision(.fractionLength(1)).sign(strategy: .always()))))"
    }

    /// The move with its direction in words, so it is never told by color
    /// or arrow alone.
    private func chipText(_ change: Double, percent: Double?) -> String {
        if change == 0 { return L("No change") }
        let amount = changeText(abs(change), percent: percent.map(abs))
            .replacingOccurrences(of: "+", with: "")
        return change > 0 ? L("Up \(amount)") : L("Down \(amount)")
    }

    private func accessibilitySummary(change: Double, percent: Double?) -> String {
        guard let start = points.first, let end = points.last else { return name }
        return L(
            "\(name): \(end.value.formatted()) on \(label(end)), \(changeText(change, percent: percent)) since \(label(start)), \(points.count) points"
        )
    }
}
